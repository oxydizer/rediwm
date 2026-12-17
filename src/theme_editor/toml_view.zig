//! The TOML drawer's text: the pack as the theme writer writes it, editable.
//! While untouched it follows the draft; once typed into it keeps the user's
//! text until applied (parsed as a pack) or reverted. Geometry and painting
//! come from `ui.text_area`/`text_area_paint` in the monospace font; the
//! storage and caret are here. Only depends on `ui`.
const std = @import("std");
const ui = @import("ui");
const text_area = ui.text_area;
const area_paint = ui.text_area_paint;
const A = std.mem.Allocator;

pub const Rect = area_paint.Rect;

pub const View = struct {
    gpa: A,
    text: std.ArrayList(u8) = .empty,
    cursor: usize = 0,
    /// The other end of the selection, or null for none.
    anchor: ?usize = null,
    /// A press in the text that has not been released: drags select.
    dragging: bool = false,
    layout: text_area.Layout = .{},
    revision: usize = 0,
    scroll: f64 = 0,
    goal_x: ?f64 = null,
    focused: bool = false,
    /// Typed into since the draft last set it.
    edited: bool = false,
    /// The scale and box of the last paint, so keys measure as drawn.
    scale: f32 = 1,
    area: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    size: f64 = 12,

    pub fn deinit(self: *View) void {
        self.text.deinit(self.gpa);
        self.layout.deinit(self.gpa);
    }

    /// Shows `value` unless the user's own edit is pending (`force` drops it).
    pub fn set(self: *View, value: []const u8, force: bool) void {
        if (self.edited and !force) return;
        if (std.mem.eql(u8, self.text.items, value)) {
            self.edited = false;
            return;
        }
        self.text.clearRetainingCapacity();
        self.text.appendSlice(self.gpa, value) catch return;
        self.cursor = @min(self.cursor, self.text.items.len);
        self.anchor = null;
        self.edited = false;
        self.revision +%= 1;
    }

    fn measurer(self: *const View) area_paint.ScaledFont {
        return .{ .scale = self.scale, .size = self.size, .font = .mono };
    }

    fn changed(self: *View) void {
        self.edited = true;
        self.revision +%= 1;
        self.goal_x = null;
    }

    /// The selected bytes, ordered; empty when nothing is selected.
    pub fn selection(self: *const View) [2]usize {
        const other = self.anchor orelse return .{ self.cursor, self.cursor };
        return .{ @min(other, self.cursor), @max(other, self.cursor) };
    }

    pub fn selectedText(self: *const View) []const u8 {
        const range = self.selection();
        return self.text.items[range[0]..range[1]];
    }

    pub fn selectAll(self: *View) void {
        self.anchor = 0;
        self.cursor = self.text.items.len;
    }

    /// Removes the selection, if any. Returns whether there was one.
    fn deleteSelection(self: *View) bool {
        const range = self.selection();
        self.anchor = null;
        if (range[0] == range[1]) return false;
        self.text.replaceRange(self.gpa, range[0], range[1] - range[0], "") catch return false;
        self.cursor = range[0];
        self.changed();
        return true;
    }

    /// Types `bytes` over the selection.
    pub fn insert(self: *View, bytes: []const u8) void {
        _ = self.deleteSelection();
        self.text.insertSlice(self.gpa, self.cursor, bytes) catch return;
        self.cursor += bytes.len;
        self.changed();
    }

    pub const Key = enum { backspace, delete, left, right, up, down, home, end, page_up, page_down, enter, tab, doc_start, doc_end };

    /// A key; with `extend`, a movement grows the selection.
    pub fn key(self: *View, k: Key, extend: bool) void {
        const measure_state = self.measurer();
        const measure = measure_state.measure();
        self.ensureLayout(measure);
        switch (k) {
            .backspace, .delete => if (self.deleteSelection()) return self.followCaret(measure),
            .enter, .tab => {},
            else => if (extend) {
                if (self.anchor == null) self.anchor = self.cursor;
            } else if (self.anchor != null) {
                // Without Shift, a sideways move lands at that end of the selection.
                const range = self.selection();
                self.anchor = null;
                if (k == .left or k == .right) {
                    self.cursor = if (k == .left) range[0] else range[1];
                    return self.followCaret(measure);
                }
            },
        }
        const items = self.text.items;
        switch (k) {
            .backspace => if (self.cursor > 0) {
                const start = text_area.prevBoundary(items, self.cursor);
                self.text.replaceRange(self.gpa, start, self.cursor - start, "") catch return;
                self.cursor = start;
                self.changed();
            },
            .delete => if (self.cursor < items.len) {
                const end = text_area.nextBoundary(items, self.cursor);
                self.text.replaceRange(self.gpa, self.cursor, end - self.cursor, "") catch return;
                self.changed();
            },
            .left => {
                self.cursor = text_area.prevBoundary(items, self.cursor);
                self.goal_x = null;
            },
            .right => {
                self.cursor = text_area.nextBoundary(items, self.cursor);
                self.goal_x = null;
            },
            .up, .down, .page_up, .page_down => {
                const lines: isize = switch (k) {
                    .up => -1,
                    .down => 1,
                    .page_up => -self.pageLines(),
                    else => self.pageLines(),
                };
                const moved = self.layout.vertical(items, self.cursor, lines, self.goal_x, measure);
                self.cursor = moved.pos;
                self.goal_x = moved.goal_x;
            },
            .home, .end => {
                const bounds = self.layout.lineBounds(items, self.cursor);
                self.cursor = if (k == .home) bounds.start else bounds.end;
                self.goal_x = null;
            },
            .doc_start => self.cursor = 0,
            .doc_end => self.cursor = items.len,
            .enter => self.insert("\n"),
            .tab => self.insert("  "),
        }
        self.followCaret(measure);
    }

    fn pageLines(self: *const View) isize {
        const pitch = self.measurer().pitch();
        return @max(1, @as(isize, @intFromFloat(self.area.h / pitch)) - 1);
    }

    fn ensureLayout(self: *View, measure: text_area.Measure) void {
        self.layout.update(self.gpa, self.text.items, self.revision, self.area.w, measure) catch {};
    }

    fn followCaret(self: *View, measure: text_area.Measure) void {
        self.ensureLayout(measure);
        const pitch = self.measurer().pitch();
        const line = self.layout.lineOf(self.cursor);
        self.scroll = text_area.scrollToLine(self.scroll, line, pitch, self.area.h, self.layout.lines.items.len);
    }

    /// Puts the caret under a click at (`x`, `y`) (window coordinates);
    /// `extend` (Shift) selects up to it. A drag then selects.
    pub fn click(self: *View, x: f32, y: f32, extend: bool) void {
        const at = self.positionAt(x, y);
        if (extend) {
            if (self.anchor == null) self.anchor = self.cursor;
        } else self.anchor = at;
        self.cursor = at;
        self.dragging = true;
        self.goal_x = null;
    }

    pub fn drag(self: *View, x: f32, y: f32) void {
        if (!self.dragging) return;
        self.cursor = self.positionAt(x, y);
    }

    pub fn release(self: *View) void {
        self.dragging = false;
        if (self.anchor == self.cursor) self.anchor = null;
    }

    fn positionAt(self: *View, x: f32, y: f32) usize {
        const measure_state = self.measurer();
        const measure = measure_state.measure();
        self.ensureLayout(measure);
        return self.layout.positionAt(self.text.items, x - self.area.x, y - self.area.y + self.scroll, measure_state.pitch(), measure);
    }

    pub fn wheel(self: *View, dy: f64) void {
        const pitch = self.measurer().pitch();
        const total = @as(f64, @floatFromInt(self.layout.lines.items.len)) * pitch;
        self.scroll = std.math.clamp(self.scroll + dy, 0, @max(0, total - self.area.h));
    }

    pub fn contains(self: *const View, x: f32, y: f32) bool {
        return x >= self.area.x and x < self.area.x + self.area.w and y >= self.area.y and y < self.area.y + self.area.h;
    }

    /// Paints the text in `area` with the app's colours.
    pub fn paint(self: *View, cr: *anyopaque, area: Rect, palette: ui.theme.Theme) void {
        self.area = area;
        self.scale = ui.cairo.scaleOf(cr);
        self.size = palette.app_status_size;
        const measure_state = self.measurer();
        self.ensureLayout(measure_state.measure());
        var highlight = palette.selection orelse palette.accent;
        highlight[3] = palette.selection_alpha;
        area_paint.paint(cr, area, self.text.items, &self.layout, .{
            .size = self.size,
            .font = .mono,
            .focused = self.focused,
            .cursor = self.cursor,
            .selection = self.selection(),
            .scroll = self.scroll,
            .fg = palette.window_fg,
            .selection_color = highlight,
            .caret_color = palette.caret orelse palette.window_fg,
            .caret_width = palette.caret_width,
            .accent = palette.accent,
        });
    }
};

test "typing, moving and following the draft" {
    var view: View = .{ .gpa = std.testing.allocator, .area = .{ .x = 0, .y = 0, .w = 400, .h = 200 } };
    defer view.deinit();
    view.set("[theme]\naccent = \"#fff\"\n", false);
    try std.testing.expect(!view.edited);
    view.key(.doc_end, false);
    view.insert("font_size = 12\n");
    try std.testing.expect(view.edited);
    // The draft no longer overwrites a pending edit.
    view.set("[theme]\n", false);
    try std.testing.expect(std.mem.endsWith(u8, view.text.items, "font_size = 12\n"));
    view.key(.backspace, false);
    view.key(.backspace, false);
    try std.testing.expect(std.mem.endsWith(u8, view.text.items, "font_size = 1"));
    view.key(.doc_start, false);
    view.key(.end, false);
    try std.testing.expectEqual(@as(usize, 7), view.cursor);
    view.key(.down, false);
    try std.testing.expect(view.cursor > 8);
    // Shift+End selects to the end of the line; typing replaces it.
    view.key(.doc_start, false);
    view.key(.end, true);
    try std.testing.expectEqualStrings("[theme]", view.selectedText());
    view.insert("[meta]");
    try std.testing.expect(std.mem.startsWith(u8, view.text.items, "[meta]\n"));
    view.selectAll();
    view.key(.backspace, false);
    try std.testing.expectEqualStrings("", view.text.items);
    view.set("[theme]\n", true);
    try std.testing.expect(!view.edited);
    try std.testing.expectEqualStrings("[theme]\n", view.text.items);
}
