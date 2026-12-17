//! The color picker popup (`ui.widgets.color_picker`) for a color token:
//! opened from its row's swatch, beside it; edits reach the draft as they
//! happen (one undo step per gesture, by the draft's coalescing). Its hex
//! box holds a shared text field; typing there or in the row's own field
//! moves the picker. A click outside, Escape or Enter closes it. Methods of
//! `App` (`app.zig`).
const std = @import("std");
const ui = @import("ui");
const c = @import("c_gfx");
const catalog = ui.theme_catalog;
const picker_widget = ui.widgets.color_picker;
const draft_mod = @import("draft.zig");
const material = @import("material.zig");
const app = @import("app.zig");
const App = app.App;
const Rect = picker_widget.Rect;

pub const Pick = struct {
    /// The catalog entry being picked.
    index: usize,
    state: picker_widget.Picker,
    box: Rect,
};

pub fn openPicker(self: *App, index: usize, anchor: ?*const ui.layout.Widget) void {
    const entry = catalog.entries[index];
    const value = draft_mod.colorOf(self.draft.tokens, entry.key) orelse self.draft.tokens.accent;
    const w = picker_widget.Layout.preferred_width;
    const h = picker_widget.Layout.preferred_height;
    const width: f32 = @floatFromInt(self.w);
    const height: f32 = @floatFromInt(self.h);
    // Beside the swatch, kept inside the window.
    var x: f32 = 240;
    var y: f32 = self.top();
    if (anchor) |swatch| {
        x = swatch.computed_x + swatch.computed_width + 10;
        y = swatch.computed_y - 8;
    }
    x = std.math.clamp(x, 8, @max(8, width - w - 8));
    y = std.math.clamp(y, 8, @max(8, height - h - 8));
    self.picker = .{ .index = index, .state = .init(value), .box = .{ .x = x, .y = y, .w = w, .h = h } };
    self.picker_input.reset();
    _ = self.picker_arena.reset(.retain_capacity);
    var buf: [9]u8 = undefined;
    const text = self.picker_arena.allocator().dupe(u8, picker_widget.formatHex(value, &buf)) catch "";
    // A hex template, the same in every language. i18n: raw
    self.picker_field = .{ .kind = .{ .text_input = .{ .owner = self, .id = 0, .placeholder = "#rrggbb", .value = @constCast(text), .cursor_pos = text.len, .on_change = onHex } } };
    self.layoutPicker();
    self.dirty = true;
}

pub fn closePicker(self: *App) void {
    if (self.picker == null) return;
    self.picker_input.reset();
    self.picker = null;
    self.dirty = true;
}

/// Puts the hex field in the picker's hex box.
pub fn layoutPicker(self: *App) void {
    const pick = &(self.picker orelse return);
    const box = layout(pick).hex;
    ui.measure.measure(&self.picker_field, box.w, box.h);
    ui.arrange.arrange(&self.picker_field, box.x, box.y, box.w, box.h);
}

/// Typed hex applies as soon as it parses.
fn onHex(owner: ?*anyopaque, _: usize, value: []const u8) void {
    const self: *App = @ptrCast(@alignCast(owner.?));
    const pick = &(self.picker orelse return);
    const parsed = picker_widget.parseHex(value) orelse return;
    pick.state.set(parsed);
    applyPick(self, true);
}

fn hexFocused(self: *const App) bool {
    return self.picker != null and self.picker_input.focused != null;
}

/// Colors of the draft worth reusing: its accent and the main surfaces and
/// inks, so a theme keeps to a few colors.
pub fn suggestions(self: *const App, buf: *[picker_widget.max_suggestions][4]f32) []const [4]f32 {
    const t = self.draft.tokens;
    const wanted = [_][4]f32{ t.accent, t.danger, t.fg, t.bg, material.surfaceOf(t), t.app_bg, t.window_fg, t.window_dim, t.border, t.field_bg };
    var count: usize = 0;
    for (wanted) |value| {
        const opaque_value: [4]f32 = .{ value[0], value[1], value[2], 1 };
        const seen = for (buf[0..count]) |other| {
            if (std.meta.eql(ui.theme.quantize(other), ui.theme.quantize(opaque_value))) break true;
        } else false;
        if (seen) continue;
        buf[count] = opaque_value;
        count += 1;
    }
    return buf[0..count];
}

fn layout(pick: *const Pick) picker_widget.Layout {
    return .of(pick.box);
}

fn applyPick(self: *App, changed: bool) void {
    const pick = &(self.picker orelse return);
    if (!changed) return;
    const key = catalog.entries[pick.index].key;
    self.draft.setColor(key, pick.state.color(), ui.anim.nowMs());
    self.panel.last_key = key;
    self.draftChanged(false);
}

/// A press while the picker is open. Returns true when the picker took it.
pub fn pickerButton(self: *App, pressed: bool) bool {
    const pick = &(self.picker orelse return false);
    if (!pressed) {
        const was = pick.state.dragging != null;
        pick.state.release();
        self.picker_input.pointerButtonUp(&self.picker_field, self.px, self.py);
        return was or pick.box.contains(self.px, self.py);
    }
    if (!pick.box.contains(self.px, self.py)) {
        // A click outside closes it, and does nothing else.
        self.closePicker();
        return true;
    }
    self.layoutPicker();
    if (layout(pick).hex.contains(self.px, self.py)) {
        self.picker_input.pointerButtonDown(&self.picker_field, self.px, self.py);
        self.dirty = true;
        return true;
    }
    // Anywhere else in the picker leaves the field.
    self.picker_input.focus(&self.picker_field, null);
    var buf: [picker_widget.max_suggestions][4]f32 = undefined;
    const changed = pick.state.press(layout(pick), self.px, self.py, self.suggestions(&buf));
    applyPick(self, changed);
    self.dirty = true;
    return true;
}

/// Pointer motion while the picker is open. Returns true when it took it.
pub fn pickerMotion(self: *App) bool {
    const pick = &(self.picker orelse return false);
    self.picker_input.pointerMotion(&self.picker_field, self.px, self.py);
    if (pick.state.dragging == null) return pick.box.contains(self.px, self.py);
    applyPick(self, pick.state.drag(layout(pick), self.px, self.py));
    return true;
}

/// Keys while the picker is open: Escape or Enter closes it, arrows nudge,
/// Tab moves between its parts. Returns true when it took the key.
pub fn pickerKey(self: *App, sym: u32, text: []const u8) bool {
    const pick = &(self.picker orelse return false);
    if (hexFocused(self)) return hexKey(self, sym, text);
    const key: picker_widget.Picker.Key = switch (sym) {
        c.XKB_KEY_Escape, c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => {
            self.closePicker();
            return true;
        },
        c.XKB_KEY_Left => .left,
        c.XKB_KEY_Right => .right,
        c.XKB_KEY_Up => .up,
        c.XKB_KEY_Down => .down,
        c.XKB_KEY_Tab => if (self.shift) .back_tab else .tab,
        c.XKB_KEY_ISO_Left_Tab => .back_tab,
        // Other keys (typing in the hex field) go on.
        else => return false,
    };
    applyPick(self, pick.state.key(key, self.shift));
    self.dirty = true;
    return true;
}

/// Keys for the focused hex field: Enter closes the picker, Escape and Tab
/// leave the field, the rest edit it.
fn hexKey(self: *App, sym: u32, text: []const u8) bool {
    switch (sym) {
        c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => {
            self.closePicker();
            return true;
        },
        c.XKB_KEY_Escape, c.XKB_KEY_Tab, c.XKB_KEY_ISO_Left_Tab => {
            self.picker_input.focus(&self.picker_field, null);
            self.dirty = true;
            return true;
        },
        else => {},
    }
    const key: ?ui.input.Key = switch (sym) {
        c.XKB_KEY_BackSpace => .backspace,
        c.XKB_KEY_Delete => .delete,
        c.XKB_KEY_Left => .left,
        c.XKB_KEY_Right => .right,
        c.XKB_KEY_Home => .home,
        c.XKB_KEY_End => .end,
        else => if (self.ctrl and sym == c.XKB_KEY_a) .select_all else if (!self.ctrl and !self.alt and text.len > 0) .{ .char = text } else null,
    };
    const k = key orelse return true;
    const previous = ui.input.active_dispatcher;
    defer ui.input.active_dispatcher = previous;
    ui.input.active_dispatcher = &self.picker_input;
    _ = self.picker_input.keyEvent(self.picker_arena.allocator(), k, .{ .shift = self.shift }) catch {};
    self.dirty = true;
    return true;
}

/// The draft changed elsewhere (the row's hex field, undo): the picker and
/// its own hex field follow, unless that field is being typed in.
pub fn pickerFollow(self: *App) void {
    const pick = &(self.picker orelse return);
    if (pick.state.dragging == null) {
        const value = draft_mod.colorOf(self.draft.tokens, catalog.entries[pick.index].key) orelse return;
        pick.state.set(value);
    }
    if (hexFocused(self)) return;
    var buf: [9]u8 = undefined;
    const shown = picker_widget.formatHex(pick.state.color(), &buf);
    const field = &self.picker_field.kind.text_input;
    if (std.mem.eql(u8, field.value, shown)) return;
    const owned = self.picker_arena.allocator().dupe(u8, shown) catch return;
    field.value = owned;
    field.cursor_pos = owned.len;
    field.selection_anchor = null;
    self.picker_field.markPaintDirty();
}

pub fn paintPicker(self: *App, cr: *c.cairo_t) void {
    const pick = &(self.picker orelse return);
    var buf: [picker_widget.max_suggestions][4]f32 = undefined;
    picker_widget.paint(cr, layout(pick), pick.state, self.suggestions(&buf), ui.theme.global, !hexFocused(self));
    self.layoutPicker();
    const width: f32 = @floatFromInt(self.w);
    const height: f32 = @floatFromInt(self.h);
    var layer = ui.cairo.Layer.begin(cr, .{ .x = 0, .y = 0, .w = width, .h = height }) orelse return;
    const previous = ui.input.active_dispatcher;
    defer ui.input.active_dispatcher = previous;
    ui.input.active_dispatcher = &self.picker_input;
    ui.paint.paint(&self.picker_field, &layer.renderer);
    layer.finish();
}
