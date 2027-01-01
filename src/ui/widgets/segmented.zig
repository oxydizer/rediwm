// State transitions for a `.segmented` widget: N equal-width cells packed
// into the widget's own rect (see paint.zig's `paintSegmented` for the
// matching draw geometry).
const std = @import("std");
const layout = @import("../layout.zig");
const Widget = layout.Widget;

/// Full cell bounds, without the paint-only highlight insets.
pub const Geometry = struct {
    bounds: @import("../paint.zig").ClipRect,
    count: usize,
    cell_width: f32,

    pub fn cell(self: Geometry, index: usize) @import("../paint.zig").ClipRect {
        std.debug.assert(index < self.count);
        return .{
            .x = self.bounds.x + self.cell_width * @as(f32, @floatFromInt(index)),
            .y = self.bounds.y,
            .w = self.cell_width,
            .h = self.bounds.h,
        };
    }
};

pub fn geometry(widget: *const Widget, count: usize) Geometry {
    return .{
        .bounds = .{ .x = widget.computed_x, .y = widget.computed_y, .w = widget.computed_width, .h = widget.computed_height },
        .count = count,
        .cell_width = if (count == 0) 0 else widget.computed_width / @as(f32, @floatFromInt(count)),
    };
}

pub fn indexAt(widget: *const Widget, pointer_x: f32) ?usize {
    const data = widget.kind.segmented;
    const g = geometry(widget, data.labels.len);
    if (g.count == 0 or g.cell_width <= 0) return null;
    const rel = pointer_x - g.bounds.x;
    const index = std.math.clamp(@divFloor(rel, g.cell_width), 0, @as(f32, @floatFromInt(g.count - 1)));
    return @intFromFloat(index);
}

pub fn selectAt(widget: *Widget, pointer_x: f32) void {
    select(widget, indexAt(widget, pointer_x) orelse return);
}

/// Scan in one direction, skipping disabled options without wrapping.
pub fn selectRelative(widget: *Widget, forward: bool, from_edge: bool) void {
    const data = widget.kind.segmented;
    if (data.disabled_options.len == 0) {
        // Keep the established Custom/no-preset and endpoint behavior.
        const first = if (data.selected < data.labels.len) data.selected else 0;
        const next = if (from_edge) (if (forward) 0 else data.labels.len -| 1)
            else if (forward) @min(first + 1, data.labels.len -| 1) else first -| 1;
        select(widget, next);
        return;
    }
    var cursor: usize = if (from_edge or data.selected >= data.labels.len)
        (if (forward) 0 else data.labels.len)
    else if (forward) data.selected + 1 else data.selected;
    while (if (forward) cursor < data.labels.len else cursor > 0) {
        const index = if (forward) cursor else cursor - 1;
        if (data.optionEnabled(index)) {
            select(widget, index);
            return;
        }
        if (forward) cursor += 1 else cursor -= 1;
    }
}

pub fn setHover(widget: *Widget, pointer_x: ?f32) void {
    const data = widget.kind.segmented;
    const next = if (data.hasChoice()) blk: {
        const index = if (pointer_x) |x| indexAt(widget, x) else null;
        break :blk if (index) |i| (if (data.optionEnabled(i)) i else null) else null;
    } else null;
    if (widget.kind.segmented.hovered == next) return;
    widget.kind.segmented.hovered = next;
    if (@import("../theme.zig").button_underglow.enabled) widget.markPaintDirty();
}

pub fn select(widget: *Widget, index: usize) void {
    const data = &widget.kind.segmented;
    if (!data.optionEnabled(index) or index == data.selected) return;
    data.selected = index;
    widget.markDirty();
    data.on_change(data.owner, data.id, index);
}

test "selectAt resolves the cell under the pointer" {
    const Recorder = struct {
        var last: usize = 0;
        fn call(_: ?*anyopaque, _: usize, i: usize) void {
            last = i;
        }
    };
    var widget = Widget{ .kind = .{ .segmented = .{ .labels = &.{ "S", "M", "L" }, .selected = 1, .on_change = &Recorder.call } } };
    widget.computed_x = 0;
    widget.computed_width = 90;

    selectAt(&widget, 5);
    try std.testing.expectEqual(@as(usize, 0), widget.kind.segmented.selected);
    try std.testing.expectEqual(@as(usize, 0), Recorder.last);

    selectAt(&widget, 65);
    try std.testing.expectEqual(@as(usize, 2), widget.kind.segmented.selected);
}

test "disabled segments reject pointers, skip keyboard navigation, and cannot change a forced selection" {
    const Recorder = struct {
        var calls: usize = 0;
        fn call(_: ?*anyopaque, _: usize, _: usize) void {
            calls += 1;
        }
    };
    Recorder.calls = 0;
    var widget = Widget{ .kind = .{ .segmented = .{ .labels = &.{ "A", "B", "C" }, .selected = 0, .disabled_options = &.{1}, .on_change = &Recorder.call } } };
    widget.computed_width = 90;
    setHover(&widget, 45);
    try std.testing.expect(widget.kind.segmented.hovered == null);
    setHover(&widget, 15);
    try std.testing.expectEqual(@as(?usize, 0), widget.kind.segmented.hovered);
    selectAt(&widget, 45);
    try std.testing.expectEqual(@as(usize, 0), Recorder.calls);
    selectRelative(&widget, true, false);
    try std.testing.expectEqual(@as(usize, 2), widget.kind.segmented.selected);
    selectRelative(&widget, false, false);
    try std.testing.expectEqual(@as(usize, 0), widget.kind.segmented.selected);
    try std.testing.expectEqual(@as(usize, 2), Recorder.calls);
    widget.kind.segmented.selected = 1;
    widget.kind.segmented.disabled_options = &.{ 0, 2 };
    try std.testing.expect(!widget.kind.segmented.hasChoice());
    setHover(&widget, 45);
    try std.testing.expect(widget.kind.segmented.hovered == null);
    selectAt(&widget, 10);
    selectAt(&widget, 45);
    selectAt(&widget, 80);
    selectRelative(&widget, true, true);
    selectRelative(&widget, false, true);
    try std.testing.expectEqual(@as(usize, 1), widget.kind.segmented.selected);
    try std.testing.expectEqual(@as(usize, 2), Recorder.calls);
}

test "segmented cell geometry matches input at fractional boundaries" {
    const widget = Widget{
        .computed_x = 4.25,
        .computed_y = 9,
        .computed_width = 91.5,
        .computed_height = 20,
        .kind = .{ .segmented = .{ .labels = &.{ "S", "M", "L" }, .selected = 0, .on_change = struct {
            fn call(_: ?*anyopaque, _: usize, _: usize) void {}
        }.call } },
    };
    const g = geometry(&widget, 3);
    const middle = g.cell(1);
    try std.testing.expectEqual(@as(f32, 34.75), middle.x);
    try std.testing.expectEqual(@as(f32, 30.5), middle.w);
    for (0..g.count) |i| {
        const box = g.cell(i);
        try std.testing.expectEqual(@as(?usize, i), indexAt(&widget, box.x));
        try std.testing.expectEqual(@as(?usize, i), indexAt(&widget, box.x + box.w / 2));
    }
}
