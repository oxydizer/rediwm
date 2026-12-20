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
