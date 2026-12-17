//! The colour picker popup (`ui.widgets.color_picker`) for a colour token:
//! opened from its row's swatch, beside it; edits reach the draft as they
//! happen (one undo step per gesture, by the draft's coalescing); typing in
//! the row's hex field moves the picker too. A click outside, Escape or
//! Enter closes it. Methods of `App` (`app.zig`).
const std = @import("std");
const ui = @import("ui");
const c = @import("c_gfx");
const catalogue = ui.theme_catalogue;
const picker_widget = ui.widgets.color_picker;
const draft_mod = @import("draft.zig");
const material = @import("material.zig");
const app = @import("app.zig");
const App = app.App;
const Rect = picker_widget.Rect;

pub const Pick = struct {
    /// The catalogue entry being picked.
    index: usize,
    state: picker_widget.Picker,
    box: Rect,
};

pub fn openPicker(self: *App, index: usize, anchor: ?*const ui.layout.Widget) void {
    const entry = catalogue.entries[index];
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
    self.dirty = true;
}

pub fn closePicker(self: *App) void {
    if (self.picker == null) return;
    self.picker = null;
    self.dirty = true;
}

/// Colours of the draft worth reusing: its accent and the main surfaces and
/// inks, so a theme keeps to a few colours.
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
    const key = catalogue.entries[pick.index].key;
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
        return was;
    }
    if (!pick.box.contains(self.px, self.py)) {
        // A click outside closes it, and does nothing else.
        self.closePicker();
        return true;
    }
    var buf: [picker_widget.max_suggestions][4]f32 = undefined;
    const changed = pick.state.press(layout(pick), self.px, self.py, self.suggestions(&buf));
    applyPick(self, changed);
    self.dirty = true;
    return true;
}

/// Pointer motion while the picker is open. Returns true when it took it.
pub fn pickerMotion(self: *App) bool {
    const pick = &(self.picker orelse return false);
    if (pick.state.dragging == null) return pick.box.contains(self.px, self.py);
    applyPick(self, pick.state.drag(layout(pick), self.px, self.py));
    return true;
}

/// Keys while the picker is open: Escape or Enter closes it, arrows nudge,
/// Tab moves between its parts. Returns true when it took the key.
pub fn pickerKey(self: *App, sym: u32) bool {
    const pick = &(self.picker orelse return false);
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

/// The draft changed elsewhere (the hex field, undo): the picker follows.
pub fn pickerFollow(self: *App) void {
    const pick = &(self.picker orelse return);
    if (pick.state.dragging != null) return;
    const value = draft_mod.colorOf(self.draft.tokens, catalogue.entries[pick.index].key) orelse return;
    pick.state.set(value);
}

pub fn paintPicker(self: *App, cr: *c.cairo_t) void {
    const pick = &(self.picker orelse return);
    var buf: [picker_widget.max_suggestions][4]f32 = undefined;
    picker_widget.paint(cr, layout(pick), pick.state, self.suggestions(&buf), ui.theme.global, true);
}
