// State transitions for a segmented widget.
const std = @import("std");
const layout = @import("../layout.zig");
const Widget = layout.Widget;
const core = @import("widget_toolkit").segmented;

pub fn geometry(widget: *const Widget, count: usize) core.Layout {
    return core.Layout.init(.{ .x = widget.computed_x, .y = widget.computed_y, .w = widget.computed_width, .h = widget.computed_height }, count);
}

pub fn selectAt(widget: *Widget, pointer_x: f32) void {
    const data = widget.kind.segmented;
    if (geometry(widget, data.labels.len).indexAt(pointer_x)) |index| select(widget, index);
}

pub fn select(widget: *Widget, index: usize) void {
    const data = &widget.kind.segmented;
    if (index >= data.labels.len or index == data.selected) return;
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
