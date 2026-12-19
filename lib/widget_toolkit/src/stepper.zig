//! Numeric stepper. The host chooses the button width and signed delta.
const std = @import("std");
const Rect = @import("geometry.zig").Rect;

pub fn changeBy(value: f32, delta: f32, min: f32, max: f32) f32 {
    return std.math.clamp(value + delta, min, max);
}

pub const Target = enum { minus, label, plus };

pub const Layout = struct {
    bounds: Rect,
    minus: Rect,
    label: Rect,
    plus: Rect,

    pub fn init(bounds: Rect, button_width: f32) Layout {
        var minus = bounds;
        minus.w = button_width;
        var plus = minus;
        plus.x = bounds.x + bounds.w - button_width;
        var label = bounds;
        label.x += button_width;
        label.w = @max(0, bounds.w - 2 * button_width);
        return .{ .bounds = bounds, .minus = minus, .label = label, .plus = plus };
    }

    /// The host has already hit-tested the widget. Keep comparisons local
    /// to its origin and give minus priority when fixed-width buttons overlap.
    pub fn targetAt(self: Layout, pointer_x: f32) Target {
        const x = pointer_x - self.bounds.x;
        if (x < self.minus.w) return .minus;
        if (x >= self.bounds.w - self.plus.w) return .plus;
        return .label;
    }
};

test "stepper applies signed fractional steps and clamps overshoot at either bound" {
    try std.testing.expectEqual(@as(f32, 1.75), changeBy(1.5, 0.25, -2, 2));
    try std.testing.expectEqual(@as(f32, -1.75), changeBy(-1.5, -0.25, -2, 2));
    try std.testing.expectEqual(@as(f32, 2), changeBy(1.75, 1, -2, 2));
    try std.testing.expectEqual(@as(f32, -2), changeBy(-1.75, -1, -2, 2));
    try std.testing.expectEqual(@as(f32, 3), changeBy(3, 1, 3, 3));
    try std.testing.expectEqual(@as(f32, 4), changeBy(4, 0, 1, 5));
}

test "stepper targets follow the painted buttons at a fractional origin" {
    const row = Layout.init(.{ .x = 10.5, .y = 4, .w = 80, .h = 30 }, 16);
    try std.testing.expectEqual(Rect{ .x = 10.5, .y = 4, .w = 16, .h = 30 }, row.minus);
    try std.testing.expectEqual(Rect{ .x = 26.5, .y = 4, .w = 48, .h = 30 }, row.label);
    try std.testing.expectEqual(Rect{ .x = 74.5, .y = 4, .w = 16, .h = 30 }, row.plus);
    try std.testing.expectEqual(Target.minus, row.targetAt(row.label.x - 0.25));
    try std.testing.expectEqual(Target.label, row.targetAt(row.label.x));
    try std.testing.expectEqual(Target.label, row.targetAt(row.plus.x - 0.25));
    try std.testing.expectEqual(Target.plus, row.targetAt(row.plus.x));
}

test "stepper preserves fixed button widths and minus priority on narrow rows" {
    const row = Layout.init(.{ .x = 8, .y = 0, .w = 24, .h = 16 }, 16);
    try std.testing.expectEqual(@as(f32, 0), row.label.w);
    try std.testing.expectEqual(@as(f32, 16), row.plus.w);
    try std.testing.expectEqual(Target.minus, row.targetAt(row.plus.x));
    try std.testing.expectEqual(Target.plus, row.targetAt(row.minus.x + row.minus.w));
}
