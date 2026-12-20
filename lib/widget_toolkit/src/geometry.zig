//! Logical-pixel geometry shared by layout and its consumers.
const std = @import("std");

/// Pointer position along a logical axis, clamped to [0, 1].
/// A collapsed or reversed span stays at its start.
pub fn axisFraction(at: f32, start: f32, length: f32) f32 {
    if (length <= 0) return 0;
    return std.math.clamp((at - start) / length, 0, 1);
}

test "axis fraction clamps drags and preserves subpixel spans" {
    const start: f32 = -2.5;
    const length: f32 = 0.5;
    try std.testing.expectEqual(@as(f32, 0), axisFraction(start - 1, start, length));
    try std.testing.expectEqual(@as(f32, 0), axisFraction(start, start, length));
    try std.testing.expectEqual(@as(f32, 0.25), axisFraction(start + 0.125, start, length));
    try std.testing.expectEqual(@as(f32, 1), axisFraction(start + length, start, length));
    try std.testing.expectEqual(@as(f32, 1), axisFraction(start + 1, start, length));
    try std.testing.expectEqual(@as(f32, 0), axisFraction(start + 1, start, 0));
    try std.testing.expectEqual(@as(f32, 0), axisFraction(start - 1, start, -length));
}

pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn contains(rect: Rect, x: f32, y: f32) bool {
        return x >= rect.x and x < rect.x + rect.w and y >= rect.y and y < rect.y + rect.h;
    }
};

/// Width in logical pixels. A positive fill stays visible up to the track edge.
pub fn progressFillWidth(track_width: f32, fraction: f64, minimum: f32) f32 {
    const amount: f32 = @floatCast(@min(1, @max(0, fraction)));
    if (track_width <= 0 or amount <= 0) return 0;
    return @min(track_width, @max(minimum, track_width * amount));
}

test "progress fill keeps a visible minimum only for positive progress" {
    const expectEqual = @import("std").testing.expectEqual;
    try expectEqual(0, progressFillWidth(274, 0, 4));
    try expectEqual(0, progressFillWidth(80, -0.1, 3));
    try expectEqual(0, progressFillWidth(-1, 0.5, 3));
    try expectEqual(4, progressFillWidth(274, 0.001, 4));
    try expectEqual(3, progressFillWidth(80, 0.001, 3));
    try expectEqual(2, progressFillWidth(2, 0.5, 4));
    try expectEqual(39.625, progressFillWidth(79.25, 0.5, 3));
    try expectEqual(274, progressFillWidth(274, 1.5, 4));
}
