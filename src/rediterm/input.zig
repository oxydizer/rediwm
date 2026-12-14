//! RediTerm keyboard, pointer and wheel input. Programs that ask for the
//! mouse get it unless Shift is held; otherwise the left button selects.
const controls = @import("controls.zig");
const menus = @import("menus.zig");
const find = @import("find.zig");
const hints = @import("hints.zig");
const sessions = @import("sessions.zig");
const c = @import("c_gfx");
const App = @import("app.zig").App;
const model = @import("../files/terminal/model.zig");
const links = @import("../files/terminal/links.zig");
const history_bar = @import("../files/terminal/history_bar.zig");
const scrollbar = @import("ui").widgets.scrollbar;
const tc = model.c;
const nowMs = @import("ui").key_repeat.nowMs;

pub fn translateKeysym(self: *const App, state: *c.xkb_state, key: u32, sym: u32) u32 {
    if (!self.ctrl) return sym;
    return @import("../files/terminal/keymap.zig").controlSymbol(state, key, sym, self.shift);
}

fn isModifier(sym: u32) bool {
    return switch (sym) {
        c.XKB_KEY_Shift_L,
        c.XKB_KEY_Shift_R,
        c.XKB_KEY_Control_L,
        c.XKB_KEY_Control_R,
        c.XKB_KEY_Alt_L,
        c.XKB_KEY_Alt_R,
        c.XKB_KEY_Meta_L,
        c.XKB_KEY_Meta_R,
        c.XKB_KEY_Super_L,
        c.XKB_KEY_Super_R,
        c.XKB_KEY_Hyper_L,
        c.XKB_KEY_Hyper_R,
        c.XKB_KEY_Caps_Lock,
        c.XKB_KEY_Num_Lock,
        c.XKB_KEY_Scroll_Lock,
        c.XKB_KEY_ISO_Level3_Shift,
        c.XKB_KEY_ISO_Level5_Shift,
        c.XKB_KEY_Mode_switch,
        => true,
        else => false,
    };
}

pub const Shortcut = enum { copy, paste, page_up, page_down, previous_prompt, next_prompt, new_window, new_tab, close_tab, zoom_in, zoom_out, zoom_reset, find, hints };

const TabShortcut = union(enum) {
    cycle: bool,
    move: bool,
    select: usize,
};

/// Tab keys belong to the tabs only while there is more than one: a single
/// tab passes Alt+1–9, Ctrl+Tab and Ctrl+(Shift+)Page Up/Down to its program
/// (Readline's numeric argument, IRC window switching, Vim's tab pages).
fn tabShortcutOf(self: *const App, sym: u32) ?TabShortcut {
    if (self.tabs.items.len < 2) return null;
    if (self.alt and !self.ctrl and sym >= c.XKB_KEY_1 and sym <= c.XKB_KEY_9)
        return .{ .select = sym - c.XKB_KEY_1 };
    if (!self.ctrl or self.alt) return null;
    return switch (sym) {
        c.XKB_KEY_Tab, c.XKB_KEY_ISO_Left_Tab => .{ .cycle = self.shift or sym == c.XKB_KEY_ISO_Left_Tab },
        c.XKB_KEY_Page_Up, c.XKB_KEY_KP_Page_Up => if (self.shift) .{ .move = true } else .{ .cycle = true },
        c.XKB_KEY_Page_Down, c.XKB_KEY_KP_Page_Down => if (self.shift) .{ .move = false } else .{ .cycle = false },
        else => null,
    };
}

pub fn shortcutOf(self: *const App, sym: u32) ?Shortcut {
    // Ctrl+= and Ctrl++ both grow the font; Ctrl+- shrinks it. Ctrl+_ stays
    // the shell's undo. Keypad + − 0 do the same.
    if (self.ctrl and !self.alt) switch (sym) {
        c.XKB_KEY_equal, c.XKB_KEY_plus, c.XKB_KEY_KP_Add, c.XKB_KEY_KP_Equal => return .zoom_in,
        c.XKB_KEY_minus, c.XKB_KEY_KP_Subtract => return .zoom_out,
        c.XKB_KEY_0, c.XKB_KEY_KP_0 => return .zoom_reset,
        else => {},
    };
    if (self.ctrl and !self.shift and !self.alt and (sym == c.XKB_KEY_n or sym == c.XKB_KEY_N)) return .new_window;
    if (self.ctrl and self.shift and !self.alt and (sym == c.XKB_KEY_t or sym == c.XKB_KEY_T)) return .new_tab;
    if (self.ctrl and self.shift and !self.alt and (sym == c.XKB_KEY_w or sym == c.XKB_KEY_W)) return .close_tab;
    if (self.ctrl and self.shift and !self.alt and (sym == c.XKB_KEY_f or sym == c.XKB_KEY_F)) return .find;
    if (self.ctrl and self.shift and !self.alt and (sym == c.XKB_KEY_o or sym == c.XKB_KEY_O)) return .hints;
    if (self.ctrl and self.shift and (sym == c.XKB_KEY_c or sym == c.XKB_KEY_C)) return .copy;
    if (self.ctrl and (self.shift or (self.paste_preference.on and !self.alt)) and (sym == c.XKB_KEY_v or sym == c.XKB_KEY_V)) return .paste;
    if (self.shift and !self.ctrl and sym == c.XKB_KEY_Insert) return .paste;
    // Ctrl+Shift+Page Up/Down move tabs, or reach the program of a single tab.
    if (self.shift and !self.ctrl and sym == c.XKB_KEY_Page_Up) return .page_up;
    if (self.shift and !self.ctrl and sym == c.XKB_KEY_Page_Down) return .page_down;
    if (self.ctrl and self.shift and !self.alt and (sym == c.XKB_KEY_Up or sym == c.XKB_KEY_KP_Up)) return .previous_prompt;
    if (self.ctrl and self.shift and !self.alt and (sym == c.XKB_KEY_Down or sym == c.XKB_KEY_KP_Down)) return .next_prompt;
    return null;
}

/// Prompt jumps need shell-integration marks and the normal screen. Without
/// them the keys go to the program.
fn jumpsPrompts(action: ?Shortcut, session: *tc.FT) bool {
    return (action == .previous_prompt or action == .next_prompt) and tc.ft_prompt_jumps(session);
}

/// Scrolls the active tab to its previous or next prompt. False when the tab
/// has no prompt marks (the key then goes elsewhere).
pub fn jumpToPrompt(self: *App, previous: bool) bool {
    const tab = self.inputTab() orelse return false;
    const session = tab.session orelse return false;
    if (!tc.ft_prompt_jumps(session)) return false;
    if (tc.ft_scroll_to_prompt(session, previous)) self.dirty = true;
    return true;
}

fn takeZoom(self: *App, sym: u32) bool {
    switch (shortcutOf(self, sym) orelse return false) {
        .zoom_in => self.adjustFont(1),
        .zoom_out => self.adjustFont(-1),
        .zoom_reset => self.adjustFont(0),
        else => return false,
    }
    return true;
}

fn modifiers(self: *const App) c_int {
    return @as(c_int, if (self.shift) 1 else 0) | @as(c_int, if (self.alt) 2 else 0) | @as(c_int, if (self.ctrl) 4 else 0);
}

pub fn handleKey(self: *App, sym: u32, text: []const u8) void {
    // Modifier presses carry no input, and Ctrl+Shift must keep the
    // selection until the copy key arrives.
    if (isModifier(sym) or self.closing) return;
    find.interrupt(self);
    if (self.close_dialog.target != null) return self.close_dialog.key(self, sym);
    if (tabShortcutOf(self, sym)) |shortcut| {
        menus.dismiss(self);
        switch (shortcut) {
            .cycle => |backwards| sessions.cycleTab(self, backwards),
            .move => |backwards| sessions.moveSelectedTab(self, backwards),
            .select => |index| if (index < self.tabs.items.len) self.selectTab(self.tabs.items[index].id),
        }
        return;
    }
    if (takeZoom(self, sym)) return;
    if (shortcutOf(self, sym) == .new_window) return menus.activate(self, .new_window);
    if (self.menu.isOpen()) {
        if (shortcutOf(self, sym) == .find) return menus.activate(self, .find);
        switch (sym) {
            c.XKB_KEY_Escape => menus.dismiss(self),
            c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => menus.activateSelected(self),
            c.XKB_KEY_Up, c.XKB_KEY_Down => menus.moveSelection(self, sym == c.XKB_KEY_Up),
            c.XKB_KEY_Right => menus.enterOptions(self),
            c.XKB_KEY_Left => menus.leaveOptions(self),
            else => if (shortcutOf(self, sym) == .new_tab) menus.activate(self, .new_tab),
        }
        return;
    }
    if (self.hints.active) return hints.onKey(self, sym, text);
    if (self.find_open) return find.onKey(self, sym, text);
    var action = shortcutOf(self, sym);
    if (action == .new_tab) return self.newTab();
    if (action == .find) return find.open(self);
    if (action == .hints) return hints.open(self);
    const tab = self.inputTab() orelse return;
    if (action == .close_tab) return self.closeTab(tab.id);
    const session = tab.session orelse return;
    const running = tc.ft_running(session);

    self.repeat_tab = tab.id;
    // An image-aware program reads the clipboard itself on Ctrl+V.
    // Send the original key through the program's chosen keyboard protocol.
    if (self.kitty.pending) |key| {
        if (action == .paste and self.ctrl and !self.shift and key.clipboard_image_only) action = null;
    }
    if (action == .previous_prompt or action == .next_prompt) {
        if (jumpToPrompt(self, action == .previous_prompt)) return;
        action = null;
    }
    // The echo (or anything else the key changes in the engine) asks for a frame.
    if (action) |wanted| switch (wanted) {
        .copy => self.copySelection(),
        .paste => self.requestPaste(),
        .page_up, .page_down => {
            const page: c_int = @max(1, tc.ft_rows(session) - 1);
            tc.ft_scroll(session, if (wanted == .page_up) page else -page);
            self.dirty = true;
        },
        .previous_prompt, .next_prompt, .new_window, .new_tab, .close_tab, .zoom_in, .zoom_out, .zoom_reset, .find, .hints => unreachable,
    } else if (running) {
        if (tab.selection != null) self.dirty = true;
        tab.selection = null;
        self.selection_drag.cancel();
        @import("busy.zig").input(self);
        @import("kitty_keys.zig").send(self, tab.id, session, sym, text, modifiers(self));
    }
}

pub fn keyRepeats(self: *App, sym: u32, text: []const u8) bool {
    if (isModifier(sym) or self.closing or self.close_dialog.target != null or self.hints.active) return false;
    if (tabShortcutOf(self, sym) != null) return false;
    if (shortcutOf(self, sym)) |action| switch (action) {
        .zoom_in, .zoom_out => return true,
        .find => return self.find_open,
        .page_up, .page_down, .previous_prompt, .next_prompt => if (self.find_open) return true,
        .zoom_reset, .copy, .paste, .new_window, .new_tab, .close_tab, .hints => return false,
    } else if (self.find_open) {
        switch (sym) {
            c.XKB_KEY_Return,
            c.XKB_KEY_KP_Enter,
            c.XKB_KEY_BackSpace,
            c.XKB_KEY_Delete,
            c.XKB_KEY_Left,
            c.XKB_KEY_Right,
            c.XKB_KEY_Up,
            c.XKB_KEY_Down,
            c.XKB_KEY_Home,
            c.XKB_KEY_End,
            c.XKB_KEY_F3,
            => return true,
            else => return text.len > 0 and text[0] >= 32 and !self.ctrl and !self.alt,
        }
    }
    if (self.menu.isOpen()) return false;
    const tab = self.inputTab() orelse return false;
    if (self.repeat_tab != tab.id) return false;
    const session = tab.session orelse return false;
    const action = shortcutOf(self, sym);
    if (jumpsPrompts(action, session)) return true;
    if (action) |wanted| if (wanted != .previous_prompt and wanted != .next_prompt) return wanted == .page_up or wanted == .page_down;
    return tc.ft_running(session);
}

fn row(session: *tc.FT, point: model.Point) c_int {
    return @intCast(point.line - tc.ft_line(session) + tc.ft_offset(session));
}

fn reportsMouse(self: *const App, session: *tc.FT) bool {
    return !self.shift and tc.ft_running(session) and tc.ft_mouse_mode(session) != 0;
}

pub fn handleMotion(self: *App, x: f64, y: f64) void {
    const old_y = self.mouse_y;
    self.mouse_x = x;
    self.mouse_y = y;
    self.pointer_hover = true;
    if (self.close_dialog.target != null) return self.close_dialog.motion(self);
    controls.motion(self, old_y);
    if (self.menu.isOpen()) return menus.motion(self);
    find.motion(self);
    if (find.drag(self) or self.find_primary_down) return;
    const tab = self.inputTab() orelse return;
    const session = tab.session orelse return;
    if (self.scrollbar_drag.active) {
        if (self.scrollbarGeometry(session)) |bar|
            history_bar.setOffset(session, self.scrollbar_drag.offsetAt(bar, @floatCast(x), @floatCast(y)));
    } else if (self.selection_drag.active) {
        tab.selection = self.selection_drag.move(session, self.selectionGrid(), x, y, nowMs());
        self.dirty = true;
    } else if (self.mouse_buttons != 0 or (!self.overScrollbar() and y >= controls.inset(self) and reportsMouse(self, session))) {
        const point = self.pointAt(session, x, y);
        tc.ft_mouse(session, row(session, point), point.col, 0, false, modifiers(self));
    }
}

pub fn handleButton(self: *App, button: u32, pressed: bool) void {
    if (self.closing) return;
    if (!pressed and button == 0x110 and self.find_primary_down) {
        self.find_primary_down = false;
        self.find_dragging = false;
        return;
    }
    if (pressed) self.find_paste_owner = null;
    if (pressed and button == 0x110) self.find_primary_down = false;
    if (pressed and (button != 0x110 or !find.overQuery(self) or self.menu.isOpen() or self.close_dialog.target != null)) find.interrupt(self);
    if (self.close_dialog.target != null) {
        if (button == 0x110) self.close_dialog.handleButton(self, pressed);
        return;
    }
    if (pressed) hints.close(self);
    if (pressed and menus.press(self, button == 0x110)) {
        find.interrupt(self);
        return;
    }
    if (pressed and controls.press(self, button == 0x110)) {
        find.interrupt(self);
        return;
    }
    if (pressed and find.press(self, button)) return;
    const tab = self.inputTab() orelse return;
    const session = tab.session orelse return;
    const mouse_button: c_int = switch (button) {
        0x110 => 1,
        0x112 => 2,
        0x111 => 3,
        else => 0,
    };
    const bit: u8 = if (mouse_button > 0) @as(u8, 1) << @intCast(mouse_button - 1) else 0;
    const point = self.pointAt(session, self.mouse_x, self.mouse_y);
    if (!pressed) {
        if (button == 0x110 and self.scrollbar_drag.active) {
            self.scrollbar_drag.end();
            return;
        }
        if (self.mouse_buttons & bit != 0) {
            tc.ft_mouse(session, row(session, point), point.col, mouse_button, false, modifiers(self));
            self.mouse_buttons &= ~bit;
        } else if (button == 0x110 and self.selection_drag.active) {
            self.selection_drag.finish();
            self.primary_copy_requested = true;
            if (self.auto_copy_preference.on) self.copySelection();
        }
        return;
    }
    if (self.scrollbarGeometry(session)) |bar| {
        const x: f32 = @floatCast(self.mouse_x);
        const y: f32 = @floatCast(self.mouse_y);
        if (bar.overTrack(x, y)) {
            if (button == 0x110) if (scrollbar.press(bar, x, y, history_bar.offset(session))) |action| switch (action) {
                .grab => self.scrollbar_drag.begin(bar, x, y, history_bar.offset(session)),
                .page => |offset| history_bar.setOffset(session, offset),
            };
            return;
        }
    }
    if (button == 0x110 and self.ctrl) {
        var buffer: [links.buffer_size]u8 = undefined;
        if (self.linkAt(&buffer)) |uri| {
            self.openLink(uri);
            return;
        }
    }
    if (mouse_button != 0 and reportsMouse(self, session)) {
        tc.ft_mouse(session, row(session, point), point.col, mouse_button, true, modifiers(self));
        self.mouse_buttons |= bit;
    } else if (self.mouse_y >= controls.inset(self) and self.mouse_y < @as(f64, @floatFromInt(self.h))) {
        if (button == 0x110) {
            tab.selection = self.selection_drag.begin(session, tab.selection, point, self.mouse_x, self.mouse_y, self.shift, nowMs());
            self.dirty = true;
        } else if (button == 0x112) {
            self.primary_paste_tab = tab.id;
            self.primary_paste_requested = true;
        } else if (button == 0x111) {
            menus.openTerminal(self);
        }
    }
}

/// Releases buttons a program saw pressed; a selection being dragged stays.
pub fn cancelDrag(self: *App) void {
    find.interrupt(self);
    self.selection_drag.cancel();
    self.scrollbar_drag.end();
    if (self.mouse_buttons != 0) if (self.current()) |tab| if (tab.session) |session| {
        const point = self.pointAt(session, self.mouse_x, self.mouse_y);
        for (0..3) |index| {
            if (self.mouse_buttons & (@as(u8, 1) << @intCast(index)) != 0)
                tc.ft_mouse(session, row(session, point), point.col, @intCast(index + 1), false, modifiers(self));
        }
    };
    self.mouse_buttons = 0;
    self.pointer_hover = false;
    self.close_dialog.cancelPointer(self);
    controls.motion(self, self.mouse_y);
    menus.motion(self);
}

pub fn stepSelection(self: *App, now: i64) void {
    const tab = self.inputTab() orelse return;
    const session = tab.session orelse return;
    if (self.selection_drag.step(session, self.selectionGrid(), self.mouse_x, self.mouse_y, now)) |selection| {
        tab.selection = selection;
        self.dirty = true;
    }
}

/// Positive dy is down. History scrolls on the normal screen; full-screen
/// programs get wheel buttons when they take the mouse, else arrow keys.
pub fn handleAxis(self: *App, _: f64, dy: f64) void {
    if (self.closing or self.close_dialog.target != null or self.menu.isOpen() or controls.axis(self, dy) or find.over(self)) return;
    const tab = self.inputTab() orelse return;
    const session = tab.session orelse return;
    self.wheel += dy;
    const lines: i32 = @intFromFloat(@trunc(self.wheel / @import("app.zig").wheel_step));
    if (lines == 0) return;
    self.wheel -= @as(f64, @floatFromInt(lines)) * @import("app.zig").wheel_step;
    const count: usize = @intCast(@min(@abs(lines), 16));
    if (reportsMouse(self, session) and !self.overScrollbar()) {
        const point = self.pointAt(session, self.mouse_x, self.mouse_y);
        for (0..count) |_| tc.ft_mouse(session, row(session, point), point.col, if (lines < 0) 4 else 5, true, modifiers(self));
    } else if (tc.ft_alternate(session)) {
        if (!tc.ft_running(session)) return;
        const sym: u32 = if (lines < 0) c.XKB_KEY_Up else c.XKB_KEY_Down;
        for (0..count) |_| tc.ft_key(session, sym, "", 0, 0);
    } else tc.ft_scroll(session, -lines);
    self.dirty = true;
}
