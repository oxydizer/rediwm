//! Pane dividers with a wider pointer target than their painted line.
const Rect = @import("geometry.zig").Rect;

pub const Geometry = struct {
    x: f64,
    y: f64,
    h: f64,
    w: f64 = 0,
    axis: enum { vertical, horizontal } = .vertical,

    pub fn contains(self: Geometry, x: f64, y: f64) bool {
        return if (self.axis == .horizontal)
            @abs(y - self.y) <= 4 and x >= self.x and x < self.x + self.w
        else
            @abs(x - self.x) <= 4 and y >= self.y and y < self.y + self.h;
    }

    pub fn line(self: Geometry, engaged: bool) Rect {
        const width: f32 = if (engaged) 2 else 1;
        if (self.axis == .horizontal) return .{ .x = @floatCast(self.x), .y = @as(f32, @floatCast(self.y)) - width, .w = @floatCast(self.w), .h = width };
        return .{ .x = @as(f32, @floatCast(self.x)) - width, .y = @floatCast(self.y), .w = width, .h = @floatCast(self.h) };
    }
};

pub const Drag = struct {
    origin: f64,
    width: i32,

    pub fn widthAt(self: Drag, x: f64, minimum: i32, maximum: i32) i32 {
        const value = @as(f64, @floatFromInt(self.width)) + x - self.origin;
        return @intFromFloat(@round(@min(@max(value, @as(f64, @floatFromInt(minimum))), @as(f64, @floatFromInt(maximum)))));
    }

    /// A bottom pane grows as its top edge moves upward.
    pub fn heightAt(self: Drag, y: f64, minimum: i32, maximum: i32) i32 {
        return self.widthAt(2 * self.origin - y, minimum, maximum);
    }
};

test "vertical divider paint and hit boxes use the same geometry" {
    const testing = @import("std").testing;
    const divider: Geometry = .{ .x = 20, .y = 10, .h = 30 };
    try testing.expectEqual(Rect{ .x = 19, .y = 10, .w = 1, .h = 30 }, divider.line(false));
    try testing.expectEqual(Rect{ .x = 18, .y = 10, .w = 2, .h = 30 }, divider.line(true));
    try testing.expect(divider.contains(16, 10));
    try testing.expect(divider.contains(24, 39));
    try testing.expect(!divider.contains(24.01, 39));
    try testing.expect(!divider.contains(20, 40));
}

test "horizontal divider supports a bottom pane" {
    const testing = @import("std").testing;
    const divider: Geometry = .{ .x = 8, .y = 20, .h = 0, .w = 30, .axis = .horizontal };
    try testing.expectEqual(Rect{ .x = 8, .y = 18, .w = 30, .h = 2 }, divider.line(true));
    try testing.expect(divider.contains(8, 16));
    try testing.expect(!divider.contains(38, 20));
    try testing.expect(!divider.contains(8, 24.01));

    const drag: Drag = .{ .origin = 20, .width = 100 };
    try testing.expectEqual(@as(i32, 112), drag.heightAt(8, 75, 140));
    try testing.expectEqual(@as(i32, 75), drag.heightAt(55, 75, 140));
}

test "divider drag rounds and clamps the new pane width" {
    const testing = @import("std").testing;
    const drag: Drag = .{ .origin = 20, .width = 100 };
    try testing.expectEqual(@as(i32, 101), drag.widthAt(20.5, 75, 140));
    try testing.expectEqual(@as(i32, 75), drag.widthAt(-10, 75, 140));
    try testing.expectEqual(@as(i32, 140), drag.widthAt(100, 75, 140));
}
