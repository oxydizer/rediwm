//! RediWM sizing, widget state and callbacks for the numeric stepper.
const stepper = @import("widget_toolkit").stepper;
const std = @import("std");
const layout = @import("../layout.zig");
const Widget = layout.Widget;

pub const button_width: f32 = 28;

pub fn geometry(widget: *const Widget) stepper.Layout {
    return stepper.Layout.init(.{
        .x = widget.computed_x,
        .y = widget.computed_y,
        .w = widget.computed_width,
        .h = widget.computed_height,
    }, button_width);
}

pub fn changeBy(widget: *Widget, delta: f32) void {
    switch (widget.kind) {
        .stepper => |*data| {
            const value = stepper.changeBy(data.value, delta, data.min, data.max);
            if (value == data.value) return;
            data.value = value;
            widget.markDirty();
            data.on_change(data.owner, data.id, value);
        },
        else => {},
    }
}

/// Routes a click at `pointer_x` (widget-tree coordinates) to the minus or
/// plus zone; a click on the middle label is a no-op.
pub fn clickAt(widget: *Widget, pointer_x: f32) void {
    const data = switch (widget.kind) {
        .stepper => |data| data,
        else => return,
    };
    switch (geometry(widget).targetAt(pointer_x)) {
        .minus => changeBy(widget, -data.step),
        .plus => changeBy(widget, data.step),
        .label => {},
    }
}

test "clickAt increments and decrements, clamped to [min, max]" {
    const Recorder = struct {
        var last: f32 = 0;
        fn call(_: ?*anyopaque, _: usize, v: f32) void {
            last = v;
        }
    };
    var widget = Widget{ .kind = .{ .stepper = .{ .value = 400, .min = 0, .max = 1000, .step = 50, .on_change = &Recorder.call } } };
    widget.computed_x = 0;
    widget.computed_width = 112;

    clickAt(&widget, 10); // minus zone
    try std.testing.expectEqual(@as(f32, 350), widget.kind.stepper.value);
    try std.testing.expectEqual(@as(f32, 350), Recorder.last);

    clickAt(&widget, 100); // plus zone
    try std.testing.expectEqual(@as(f32, 400), widget.kind.stepper.value);

    clickAt(&widget, 56); // middle label: no-op
    try std.testing.expectEqual(@as(f32, 400), widget.kind.stepper.value);
}
