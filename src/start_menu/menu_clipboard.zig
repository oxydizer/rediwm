//! Clipboard picker in the centered launcher host. The search text lives here
//! instead of the app model, whose query is part of the public shell state.
const std = @import("std");
const ui = @import("ui");
const xkb = @import("xkbcommon");
const wlr = @import("wlroots");
const Output = @import("../Output.zig");
const StartMenu = @import("StartMenu.zig");
const view = @import("clipboard_view.zig");

pub const Picker = struct {
    focus_generation: u64 = 0,
    query: [256]u8 = undefined,
    length: usize = 0,
    selected: ?usize = null,
    visible: []const usize = &.{},
    collapsed_pins: bool = false,
    collapsed_recent: bool = false,
    searching: bool = false,

    pub fn text(self: *const Picker) []const u8 {
        return self.query[0..self.length];
    }
};

pub fn build(menu: *StartMenu) void {
    _ = menu.tree_arena.reset(.retain_capacity);
    menu.clipboard_picker.visible = &.{};
    menu.root = view.build(menu, menu.tree_arena.allocator(), @import("menu_start.zig").panelPalette(menu)) catch .{ .kind = .container };
}

pub fn refresh(menu: *StartMenu) void {
    const offset = menu.currentScrollOffset();
    menu.buildTree();
    menu.restoreScrollOffset(offset);
    menu.requestRepaint();
}

fn reveal(menu: *StartMenu) void {
    const id = menu.clipboard_picker.selected orelse return;
    const list = menu.resultsScroll() orelse return;
    const row = @import("menu_start.zig").findRow(list, "clipboard_row", id) orelse return;
    ui.widgets.scroll_container.ensureVisibleChild(list, row);
}

pub fn search(menu: *StartMenu, value: []const u8) void {
    const picker = &menu.clipboard_picker;
    var len = @min(picker.query.len, value.len);
    while (len > 0 and len < value.len and value[len] & 0xc0 == 0x80) len -= 1;
    @memcpy(picker.query[0..len], value[0..len]);
    picker.length = len;
    picker.searching = true;
    picker.selected = null;
    menu.buildTree();
    menu.requestRepaint();
}

fn move(menu: *StartMenu, delta: isize) void {
    const picker = &menu.clipboard_picker;
    const ids = picker.visible;
    if (ids.len == 0) return;
    const at = std.mem.indexOfScalar(usize, ids, picker.selected orelse 0) orelse 0;
    const index = std.math.clamp(@as(isize, @intCast(at)) + delta, 0, @as(isize, @intCast(ids.len - 1)));
    picker.selected = ids[@intCast(index)];
    picker.searching = false;
    refresh(menu);
    reveal(menu);
}

/// P acts on a selected row. Ctrl+F or clicking the field lets a query
/// start with P, and Ctrl+P always works while entering a query.
pub fn pinKey(menu: *const StartMenu, sym: xkb.Keysym) bool {
    const picker = &menu.clipboard_picker;
    return !picker.searching and picker.selected != null and sym.toLower() == xkb.Keysym.fromUTF32('p');
}

pub fn key(menu: *StartMenu, sym: xkb.Keysym, mods: wlr.Keyboard.ModifierMask) bool {
    const picker = &menu.clipboard_picker;
    const id = picker.selected orelse 0;
    if (mods.ctrl and sym.toLower() == xkb.Keysym.c) {
        copy(menu, id);
    } else if (mods.ctrl and sym.toLower() == xkb.Keysym.f) {
        picker.searching = true;
        _ = menu.editKey(.select_all, .{});
    } else if (pinKey(menu, sym) or (mods.ctrl and sym.toLower() == xkb.Keysym.fromUTF32('p'))) {
        pin(menu, id);
    } else switch (sym) {
        xkb.Keysym.Escape => close(menu, 0),
        xkb.Keysym.Return, xkb.Keysym.KP_Enter => paste(menu, id),
        xkb.Keysym.Up, xkb.Keysym.ISO_Left_Tab => move(menu, -1),
        xkb.Keysym.Down, xkb.Keysym.Tab => move(menu, 1),
        xkb.Keysym.Page_Up => move(menu, -5),
        xkb.Keysym.Page_Down => move(menu, 5),
        xkb.Keysym.Delete => remove(menu, id),
        else => return false,
    }
    return true;
}

fn host(owner: ?*anyopaque) *StartMenu {
    return @ptrCast(@alignCast(owner.?));
}

pub fn close(owner: ?*anyopaque, _: usize) void {
    const menu = host(owner);
    if (Output.fromWlr(menu.wlr_output)) |output| output.closeStartMenu();
}

pub fn collapse(owner: ?*anyopaque, pinned: usize) void {
    const menu = host(owner);
    const picker = &menu.clipboard_picker;
    const collapsed = if (pinned != 0) &picker.collapsed_pins else &picker.collapsed_recent;
    collapsed.* = !collapsed.*;
    refresh(menu);
}

pub fn pin(owner: ?*anyopaque, id: usize) void {
    if (id == 0) return;
    const menu = host(owner);
    menu.server.clipboard_history.togglePin(id);
    menu.clipboard_picker.selected = id;
    refresh(menu);
    reveal(menu);
}

pub fn remove(owner: ?*anyopaque, id: usize) void {
    if (id == 0) return;
    const menu = host(owner);
    const picker = &menu.clipboard_picker;
    const ids = picker.visible;
    const index = std.mem.indexOfScalar(usize, ids, id) orelse return;
    picker.selected = if (ids.len > 1) ids[if (index + 1 < ids.len) index + 1 else index - 1] else null;
    menu.server.clipboard_history.forget(id);
    refresh(menu);
    reveal(menu);
}

pub fn copy(owner: ?*anyopaque, id: usize) void {
    const menu = host(owner);
    if (!menu.server.clipboard_history.restore(id)) return;
    menu.clipboard_picker.selected = id;
    refresh(menu);
    reveal(menu);
}

pub fn paste(owner: ?*anyopaque, id: usize) void {
    const menu = host(owner);
    const server = menu.server;
    const seat = server.input.seat;
    // The panel never takes seat focus. If a different app gained focus
    // while it was open, don't offer it the item or send it a paste.
    if (server.clipboard_history.focus_generation != menu.clipboard_picker.focus_generation or seat.keyboardHasGrab()) {
        close(menu, 0);
        return;
    }
    if (!server.clipboard_history.restore(id)) return;
    close(menu, 0);
    if (seat.keyboard_state.focused_surface == null) {
        if (server.input.open_control_center) |cc| if (cc.hasKeyboardFocus()) return cc.pasteText();
        if (server.desktop) |desktop| if (desktop.keyboard_focused) desktop.app.paste();
        return;
    }
    const top = @import("../ipc/handlers.zig").findFocusedToplevel(server);
    const terminal = if (top) |window| std.mem.eql(u8, window.appId(), "rediwm-terminal") else false;
    sendPaste(seat, terminal);
}

/// Send only to the focused client, leaving the physical keyboard, shortcut
/// dispatcher and the user's held modifiers untouched.
pub fn sendPaste(seat: *wlr.Seat, terminal: bool) void {
    const keyboard = seat.getKeyboard() orelse return;
    const map = keyboard.keymap orelse return;
    const ctrl = map.modGetIndex("Control");
    const shift = map.modGetIndex("Shift");
    if (ctrl >= 32 or (terminal and shift >= 32)) return;
    var mods = keyboard.modifiers;
    mods.depressed = @as(u32, 1) << @intCast(ctrl);
    if (terminal) mods.depressed |= @as(u32, 1) << @intCast(shift);
    mods.latched = 0;
    const code = pasteCode(map, mods.group) orelse blk: {
        mods.group = 0;
        break :blk pasteCode(map, 0) orelse return;
    };
    const now: u64 = @intCast(@import("platform").clock.monotonicMs());
    seat.keyboardSendModifiers(&mods);
    seat.keyboardNotifyKey(@truncate(now), code, .pressed);
    seat.keyboardNotifyKey(@truncate(now), code, .released);
    seat.keyboardSendModifiers(&keyboard.modifiers);
}

fn pasteCode(map: *xkb.Keymap, group: u32) ?u32 {
    const offset = 8;
    var code = @max(map.minKeycode(), offset);
    while (code <= map.maxKeycode()) : (code += 1) {
        for (map.keyGetSymsByLevel(code, group, 0)) |sym| {
            if (sym.toLower() == xkb.Keysym.v) return code - offset;
        }
    }
    return null;
}
