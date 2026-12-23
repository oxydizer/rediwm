//! Centered picker. Reuse the launcher's input, rendering and lifetime rather
//! than spawning a toolkit process or injecting keys through a privileged API.
const std = @import("std");
const ui = @import("ui");
const xkb = @import("xkbcommon");
const wlr = @import("wlroots");
const Output = @import("../Output.zig");
const StartMenu = @import("StartMenu.zig");
const catalog = @import("../emoji/model.zig");
const clipboard = @import("../clipboard.zig");
const shell_input = @import("../input/shell_text_input.zig");
const view = @import("emoji_view.zig");

pub const Picker = struct {
    focus_generation: u64 = 0,
    shell_field: ?shell_input.Field = null,
    category: catalog.Category = .smileys,
    tones: bool = false,
    query: [256]u8 = undefined,
    length: usize = 0,
    selected: usize = 0,
    column_count: usize = 1,
    result: catalog.Result = .{},
    navigating: bool = false,
    secondary_id: usize = 0,

    pub fn text(self: *const Picker) []const u8 {
        return self.query[0..self.length];
    }

    pub fn update(self: *Picker, history: *const catalog.History) void {
        self.result = catalog.filter(history, self.category, self.text(), self.tones, self.result.page);
        if (std.mem.indexOfScalar(usize, self.result.visible(), self.selected) == null) {
            self.selected = if (self.result.len > 0) self.result.ids[0] else 0;
        }
    }
};

pub fn prepare(menu: *StartMenu) void {
    const server = menu.server;
    menu.emoji_picker.focus_generation = server.clipboard_history.focus_generation;
    if (shell_input.current(server)) |field| {
        if (field.target != .start_menu) menu.emoji_picker.shell_field = field;
    }
    if (server.emoji_history.recent[0] != 0) menu.emoji_picker.category = .recent;
}

pub fn build(menu: *StartMenu) void {
    _ = menu.tree_arena.reset(.retain_capacity);
    menu.emoji_picker.update(&menu.server.emoji_history);
    menu.root = view.build(menu, menu.tree_arena.allocator(), @import("menu_start.zig").panelPalette(menu)) catch .{ .kind = .container };
}

fn refresh(menu: *StartMenu, reveal: bool) void {
    const offset = menu.currentScrollOffset();
    menu.buildTree();
    menu.restoreScrollOffset(offset);
    if (reveal) {
        if (menu.resultsScroll()) |list| {
            if (@import("menu_start.zig").findRow(list, "emoji_cell", menu.emoji_picker.selected)) |cell| ui.widgets.scroll_container.ensureVisibleChild(list, cell);
        }
    }
    menu.requestRepaint();
}

pub fn search(menu: *StartMenu, value: []const u8) void {
    const picker = &menu.emoji_picker;
    var len = @min(value.len, picker.query.len);
    while (len > 0 and len < value.len and value[len] & 0xc0 == 0x80) len -= 1;
    @memcpy(picker.query[0..len], value[0..len]);
    picker.length = len;
    picker.result.page = 0;
    picker.selected = 0;
    picker.navigating = false;
    menu.buildTree();
    menu.requestRepaint();
}

fn move(menu: *StartMenu, delta: isize) void {
    const picker = &menu.emoji_picker;
    const result = &picker.result;
    if (result.len == 0) return;
    const index = std.mem.indexOfScalar(usize, result.visible(), picker.selected) orelse 0;
    const at = @as(isize, @intCast(index)) + delta;
    if (at < 0 and result.page > 0) {
        result.page -= 1;
        picker.update(&menu.server.emoji_history);
        picker.selected = picker.result.ids[picker.result.len - 1];
    } else if (at >= result.len and (result.page + 1) * catalog.page_size < result.total) {
        result.page += 1;
        picker.update(&menu.server.emoji_history);
        picker.selected = picker.result.ids[0];
    } else {
        const safe = std.math.clamp(at, 0, @as(isize, @intCast(result.len - 1)));
        picker.selected = result.ids[@intCast(safe)];
    }
    picker.navigating = true;
    refresh(menu, true);
}

pub fn key(menu: *StartMenu, sym: xkb.Keysym, mods: wlr.Keyboard.ModifierMask) bool {
    const picker = &menu.emoji_picker;
    if (mods.ctrl or mods.alt or mods.logo) {
        if (mods.ctrl and !mods.alt and !mods.logo and sym.toLower() == xkb.Keysym.c and picker.navigating) {
            copy(menu, picker.selected);
            return true;
        }
        return false;
    }
    switch (sym) {
        .Escape => close(menu, 0),
        .Return, .KP_Enter => insert(menu, picker.selected),
        .Up => move(menu, -@as(isize, @intCast(picker.column_count))),
        .Down => move(menu, @intCast(picker.column_count)),
        .Tab => move(menu, if (mods.shift) -1 else 1),
        .ISO_Left_Tab => move(menu, -1),
        .Left => if (picker.navigating and !mods.shift) move(menu, -1) else return false,
        .Right => if (picker.navigating and !mods.shift) move(menu, 1) else return false,
        .Page_Up => page(menu, 0),
        .Page_Down => page(menu, 1),
        else => return false,
    }
    return true;
}

pub fn host(owner: ?*anyopaque) *StartMenu {
    return @ptrCast(@alignCast(owner.?));
}

pub fn close(owner: ?*anyopaque, _: usize) void {
    const menu = host(owner);
    if (Output.fromWlr(menu.wlr_output)) |output| output.closeStartMenu();
}

pub fn category(owner: ?*anyopaque, id: usize) void {
    const menu = host(owner);
    if (id >= @typeInfo(catalog.Category).@"enum".fields.len) return;
    menu.emoji_picker.category = @fromBackingInt(@intCast(id));
    menu.query_cursor = 0;
    menu.query_anchor = null;
    search(menu, "");
}

pub fn toggleTones(owner: ?*anyopaque, _: usize) void {
    const menu = host(owner);
    menu.emoji_picker.tones = !menu.emoji_picker.tones;
    menu.emoji_picker.result.page = 0;
    menu.emoji_picker.selected = 0;
    menu.buildTree();
    menu.requestRepaint();
}

pub fn page(owner: ?*anyopaque, next: usize) void {
    const menu = host(owner);
    const picker = &menu.emoji_picker;
    if (next != 0) {
        if ((picker.result.page + 1) * catalog.page_size >= picker.result.total) return;
        picker.result.page += 1;
    } else {
        if (picker.result.page == 0) return;
        picker.result.page -= 1;
    }
    picker.selected = 0;
    menu.buildTree();
    menu.requestRepaint();
}

pub fn favorite(owner: ?*anyopaque, id: usize) void {
    const menu = host(owner);
    menu.server.emoji_history.toggleFavorite(id);
    refresh(menu, true);
}

pub fn secondary(menu: *StartMenu, x: f32, y: f32, pressed: bool) void {
    const hit = ui.input.findInteractive(ui.input.hitTest(&menu.root, x, y));
    const id: usize = if (hit) |cell| if (cell.kind == .row and cell.kind.row.on_click == insert) cell.kind.row.id else 0 else 0;
    if (pressed) {
        menu.emoji_picker.secondary_id = id;
        return;
    }
    const previous = menu.emoji_picker.secondary_id;
    menu.emoji_picker.secondary_id = 0;
    if (id != 0 and id == previous) {
        menu.emoji_picker.selected = id;
        menu.emoji_picker.navigating = true;
        refresh(menu, true);
    }
}

fn allowed(menu: *StartMenu) bool {
    const server = menu.server;
    return server.input.open_start_menu == menu and server.locker == null and server.polkit_dialog == null and !server.greeter_mode and server.input.seat.drag == null and !server.input.shortcuts_inhibit.inhibiting();
}

pub fn copy(owner: ?*anyopaque, id: usize) void {
    const menu = host(owner);
    if (!allowed(menu)) return;
    const entry = catalog.get(id) orelse return;
    clipboard.publishText(menu.server, entry.glyph) catch return;
    menu.server.emoji_history.remember(id);
    close(menu, 0);
}

pub fn insert(owner: ?*anyopaque, id: usize) void {
    const menu = host(owner);
    if (!allowed(menu)) return;
    const server = menu.server;
    const seat = server.input.seat;
    if (server.clipboard_history.focus_generation != menu.emoji_picker.focus_generation or seat.keyboardHasGrab()) {
        close(menu, 0);
        return;
    }
    const entry = catalog.get(id) orelse return;
    const shell_field = menu.emoji_picker.shell_field;
    close(menu, 0);
    if (shell_field) |original| {
        if (shell_input.insertText(server, original, entry.glyph)) server.emoji_history.remember(id);
        return;
    } else if (seat.keyboard_state.focused_surface == null) {
        // No client (or known shell text field): make the emoji available
        // for manual paste, but never send a paste to a desktop file view.
        clipboard.publishText(server, entry.glyph) catch return;
        server.emoji_history.remember(id);
        return;
    }
    clipboard.publishText(server, entry.glyph) catch return;
    server.emoji_history.remember(id);
    const top = @import("../ipc/handlers.zig").findFocusedToplevel(server);
    const terminal = if (top) |window| std.mem.eql(u8, window.appId(), "rediwm-terminal") else false;
    @import("menu_clipboard.zig").sendPaste(seat, terminal);
}
