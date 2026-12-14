const std = @import("std");
const ui = @import("ui");
const c = @import("c_gfx");
const window = @import("app_kit").window;
const controls = @import("controls.zig");
const App = @import("app.zig").App;
const menus = @import("menus.zig");
const dialog = @import("dialog.zig");
const a = std.heap.c_allocator;
pub fn cancelDrag(self: *App) void {
    const panel = self.active();
    const input = &panel.dispatcher;
    if (input.pressed) |pressed| ui.input.setButtonOrRowState(pressed, .idle);
    if (input.scroll_drag) |list| ui.widgets.scroll_container.endDrag(list);
    input.scroll_drag = null;
    input.text_drag = null;
    input.pressed = null;
    pointerLeave(self);
}
pub fn pointerLeave(self: *App) void {
    self.px = -1;
    self.py = -1;
    self.tip = null;
    self.tooltip_at = null;
    const panel = self.active();
    panel.dispatcher.pointerLeave(&panel.root);
    self.invalidate();
}
pub fn cursorName(self: *App) [*:0]const u8 {
    if (self.menu.hit(self.px, self.py) != null) return "pointer";
    const input = &self.active().dispatcher;
    if (input.overText()) return "text";
    return if (input.hovered != null) "pointer" else "default";
}
pub fn hoveredNavigation(self: *App) ?usize {
    const hover = self.panel.dispatcher.hovered orelse return null;
    return if (hover.kind == .row) hover.kind.row.id else null;
}
pub fn handleMotion(self: *App, x: f64, y: f64) void {
    self.initialize();
    const old_x = self.px;
    const old_y = self.py;
    self.px = @floatCast(x);
    self.py = @floatCast(y);
    if (self.menu.hit(self.px, self.py)) |index| {
        if (self.menu.selected != index) {
            self.menu.select(index);
            self.repaint(.{ .x = @floatCast(self.menu.area.x), .y = @floatCast(self.menu.area.y), .w = @floatCast(self.menu.area.w), .h = @floatCast(self.menu.area.h) });
        }
        return;
    }
    const panel = self.active();
    const old = panel.dispatcher.hovered;
    panel.dispatcher.pointerMotion(&panel.root, self.px, self.py);
    const hover = panel.dispatcher.hovered;
    if (old != hover) {
        if (old) |widget| self.repaint(controls.rect(widget));
        if (hover) |widget| self.repaint(controls.rect(widget));
        if (self.geometry.compact and self.dialog_kind == .none) {
            self.tooltip_at = if (hoveredNavigation(self) != null) ui.anim.nowMs() + 500 else null;
            if (self.tip != null) self.invalidate();
            self.tip = null;
        }
    }
    if (panel.dispatcher.text_drag) |field| self.repaint(controls.rect(field));
    if (panel.list) |list| {
        if (panel.dispatcher.scroll_drag != null) self.repaint(controls.rect(list));
        if (ui.widgets.scroll_container.geometry(list)) |geometry| {
            const track = geometry.track;
            if (track.contains(old_x, old_y) or track.contains(self.px, self.py))
                self.repaint(controls.box(track.x, track.y, track.w, track.h));
        }
    }
    if (ui.widgets.button.proximityGlowVisible(ui.theme.global)) {
        for (panel.root.children) |*widget| {
            if (widget.kind == .scroll_container) {
                const clip = controls.rect(widget);
                for (widget.children) |*row| for (row.children) |*child| {
                    const area = ui.widgets.button.intersectRect(clip, controls.rect(child));
                    if (area.w > 0 and area.h > 0) self.damage.addProximity(area, old_x, old_y, self.px, self.py);
                };
            } else self.damage.addProximity(controls.rect(widget), old_x, old_y, self.px, self.py);
        }
    }
}

pub fn handleButton(self: *App, code: u32, pressed: bool) void {
    self.initialize();
    if (code != 0x110) return;
    const panel = self.active();
    if (self.menu.kind != .none and pressed) {
        if (self.menu.hit(self.px, self.py)) |index| {
            self.menu.select(index);
            menus.choose(self);
            return;
        }
        const search = self.menu.kind == .search;
        const target = ui.input.hitTest(&panel.root, self.px, self.py);
        const add = if (target) |widget| widget.kind == .button and widget.kind.button.on_click != controls.more and widget.kind.button.id == @backingInt(@import("app.zig").Action.add) else false;
        if (!search or (!add and target != panel.field)) {
            self.menu.close();
            self.invalidate();
            if (!search) return;
        }
    }
    if (pressed) panel.dispatcher.pointerButtonDownWithMods(&panel.root, self.px, self.py, .{ .shift = self.shift }) else panel.dispatcher.pointerButtonUp(&panel.root, self.px, self.py);
    self.invalidate();
}
pub fn handleAxis(self: *App, _: f64, dy: f64) void {
    if (dy == 0) return;
    if (self.menu.kind != .none) {
        moveMenu(self, if (dy > 0) 1 else -1);
        return;
    }
    const panel = self.active();
    _ = panel.dispatcher.scrollWheel(&panel.root, self.px, self.py, @floatCast(dy), null);
    if (panel.list) |list| self.repaint(controls.rect(list));
}
fn moveMenu(self: *App, delta: i32) void {
    const next = @as(i32, @intCast(self.menu.selected)) + delta;
    self.menu.select(@intCast(@max(0, next)));
    self.invalidate();
}
fn dispatch(self: *App, key: ui.input.Key) void {
    const panel = self.active();
    if (panel.editing()) {
        const field = panel.field.?.kind.text_input;
        const limit: usize = if (self.dialog_kind == .alarm) @import("alerts.zig").max_label else 256;
        const selected = if (field.selection()) |range| range.end - range.start else 0;
        switch (key) {
            .char, .paste => |value| if (value.len + field.value.len - selected > limit or !std.unicode.utf8ValidateSlice(value) or std.mem.indexOfAny(u8, value, "\x00\r\n") != null) return,
            else => {},
        }
    }
    const result = panel.dispatcher.keyEvent(a, key, .{ .shift = self.shift }) catch return;
    if (result.copy) |copy| {
        a.free(self.clipboard);
        self.clipboard = copy;
        self.clipboard_revision +%= 1;
    }
    self.invalidate();
}
pub fn handleKey(self: *App, sym: u32, text: []const u8) void {
    self.initialize();
    defer self.invalidate();
    const panel = self.active();
    if (self.ctrl and (sym == c.XKB_KEY_q or sym == c.XKB_KEY_w)) return self.requestClose();
    if (self.dialog_kind == .none and self.ctrl) {
        switch (sym) {
            c.XKB_KEY_1...c.XKB_KEY_4 => return self.navigate(@fromBackingInt(@as(u2, @intCast(sym - c.XKB_KEY_1)))),
            c.XKB_KEY_f => {
                if (self.page != .world) self.navigate(.world);
                menus.search(self);
                ui.widgets.text_input.selectAll(panel.field.?);
                return;
            },
            c.XKB_KEY_z => if (self.page == .world) return menus.undo(self),
            c.XKB_KEY_n => if (self.page == .alarms and self.client.state.count < self.client.state.alarms.len) return self.action(.add_alarm),
            else => {},
        }
    }
    if (self.menu.kind != .none) switch (sym) {
        c.XKB_KEY_Escape => return self.menu.close(),
        c.XKB_KEY_Up => return moveMenu(self, -1),
        c.XKB_KEY_Down => return moveMenu(self, 1),
        c.XKB_KEY_Page_Up => return moveMenu(self, -@as(i32, @intCast(self.menu.page.len))),
        c.XKB_KEY_Page_Down => return moveMenu(self, @intCast(self.menu.page.len)),
        c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => return menus.choose(self),
        c.XKB_KEY_Tab, c.XKB_KEY_ISO_Left_Tab => self.menu.close(),
        else => if (self.menu.kind != .search) return,
    };
    if (sym == c.XKB_KEY_Tab or sym == c.XKB_KEY_ISO_Left_Tab) {
        _ = panel.dispatcher.focusNext(&panel.root, self.shift or sym == c.XKB_KEY_ISO_Left_Tab);
        return;
    }
    if (sym == c.XKB_KEY_Escape) {
        if (self.dialog_kind != .none) return dialog.cancel(self);
        if (panel.editing()) ui.widgets.text_input.clear(a, panel.field.?) catch {};
        return panel.focus(null);
    }
    if (self.ctrl) {
        if (!panel.editing()) return;
        switch (sym) {
            c.XKB_KEY_a => dispatch(self, .select_all),
            c.XKB_KEY_x => dispatch(self, .cut),
            c.XKB_KEY_c => dispatch(self, .copy),
            c.XKB_KEY_v => self.paste_requested = true,
            else => {},
        }
        return;
    }
    if (self.alt) return;
    const enter = sym == c.XKB_KEY_Return or sym == c.XKB_KEY_KP_Enter;
    if (!panel.editing() and self.page == .stopwatch and self.dialog_kind == .none) switch (sym) {
        c.XKB_KEY_l => return self.action(.lap),
        c.XKB_KEY_r => if (self.stopwatch.started_ns == null) return self.action(.reset_watch),
        c.XKB_KEY_space => if (panel.dispatcher.focused == null or panel.dispatcher.focused.?.kind == .row) return self.action(.toggle_watch),
        else => {},
    };
    if (enter or sym == c.XKB_KEY_space) {
        if (panel.dispatcher.focused) |widget| switch (widget.kind) {
            .button => return ui.widgets.button.press(widget),
            .row => return ui.input.fireRowClick(widget),
            .toggle => return ui.widgets.toggle.toggle(widget),
            else => {},
        };
        if (enter) {
            if (self.dialog_kind == .alarm) return dialog.save(self);
            if (panel.editing()) return menus.search(self);
        }
    }
    if (panel.dispatcher.focused) |widget| if (widget.kind == .row and (sym == c.XKB_KEY_Up or sym == c.XKB_KEY_Down)) {
        const page = widget.kind.row.id;
        return controls.selectPage(self, if (sym == c.XKB_KEY_Up) page -| 1 else @min(page + 1, 3));
    };
    if (!panel.editing() and (sym == c.XKB_KEY_Page_Up or sym == c.XKB_KEY_Page_Down)) {
        if (panel.list) |list| ui.widgets.scroll_container.scrollBy(list, if (sym == c.XKB_KEY_Page_Up) -list.computed_height else list.computed_height);
        return;
    }
    dispatch(self, switch (sym) {
        c.XKB_KEY_Left => .left,
        c.XKB_KEY_Right => .right,
        c.XKB_KEY_Up => .up,
        c.XKB_KEY_Down => .down,
        c.XKB_KEY_Home => .home,
        c.XKB_KEY_End => .end,
        c.XKB_KEY_BackSpace => .backspace,
        c.XKB_KEY_Delete => .delete,
        else => if (text.len > 0) .{ .char = text } else return,
    });
}

pub fn keyRepeats(self: *App, sym: u32, text: []const u8) bool {
    return !self.ctrl and !self.alt and switch (sym) {
        c.XKB_KEY_Left, c.XKB_KEY_Right, c.XKB_KEY_Up, c.XKB_KEY_Down, c.XKB_KEY_BackSpace, c.XKB_KEY_Delete => true,
        else => self.active().editing() and ui.key_repeat.editingKey(false, text),
    };
}
pub fn pasteText(self: *App, text: []const u8) void {
    if (self.active().editing()) dispatch(self, .{ .paste = text });
}
pub fn clipboardText(self: *App) []const u8 {
    return self.clipboard;
}
pub fn commitComposition(self: *App, text: []const u8) void {
    self.preedit_len = 0;
    if (self.active().editing()) dispatch(self, .{ .char = text });
}
pub fn setPreedit(self: *App, value: window.Preedit) void {
    self.preedit_len = @min(value.text.len, self.preedit.len);
    @memcpy(self.preedit[0..self.preedit_len], value.text[0..self.preedit_len]);
    self.invalidate();
}
pub fn composition(self: *App) ?window.Composition {
    const panel = self.active();
    if (!panel.editing()) return null;
    const field = panel.field.?;
    const area = controls.rect(field);
    const inner = ui.widgets.field.arrange(area, field.kind.text_input.field, ui.theme.shellPalette());
    const caret = panel.dispatcher.caret;
    return .{ .target = if (self.dialog_kind == .none) 1 else 2, .caret = .{
        .x = @intFromFloat(inner.text.x + caret.offset(ui.anim.nowMs()) - caret.scroll),
        .y = @intFromFloat(area.y + 5),
        .w = 1,
        .h = @intFromFloat(area.h - 10),
    } };
}
pub fn caretDeadline(self: *App, now: i64) ?i64 {
    const panel = self.active();
    if (!self.focused or !panel.editing()) return null;
    const caret = panel.dispatcher.caret;
    const half: i64 = ui.input.caret_config.blink_ms / 2;
    if (half == 0 or caret.blinkExpired(now)) return null;
    return now + half - @mod(now - caret.last_edit_ms, half);
}
pub fn caretDue(self: *App, now: i64) ?ui.cairo.Rect {
    const panel = self.active();
    if (!panel.editing() or !self.focused) return null;
    const visible = panel.dispatcher.caret.visible(now);
    if (panel.caret_visible == visible) return null;
    panel.caret_visible = visible;
    return controls.rect(panel.field.?);
}
