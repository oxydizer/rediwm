//! Pointer geometry in logical pixels. The host supplies the visible clip.
const std = @import("std");
const Rect = @import("geometry.zig").Rect;

pub const ProximitySample = struct {
    distance: f32,
    x: f32,
    y: f32,
};

/// Intersects two logical-pixel rectangles.
pub fn intersectRect(first: Rect, second: Rect) Rect {
    const x0 = @max(first.x, second.x);
    const y0 = @max(first.y, second.y);
    const x1 = @min(first.x + first.w, second.x + second.w);
    const y1 = @min(first.y + first.h, second.y + second.h);
    return .{
        .x = x0,
        .y = y0,
        .w = @max(0, x1 - x0),
        .h = @max(0, y1 - y0),
    };
}

/// Samples pointer proximity to the visible portion of a button.
/// Returned x/y coordinates are local to the original button rectangle.
pub fn sampleProximity(box: Rect, pointer_x: f32, pointer_y: f32, clip: Rect) ProximitySample {
    const visible = intersectRect(box, clip);
    if (visible.w <= 0 or visible.h <= 0) {
        return .{
            .distance = std.math.inf(f32),
            .x = pointer_x - box.x,
            .y = pointer_y - box.y,
        };
    }

    const right = visible.x + visible.w;
    const bottom = visible.y + visible.h;
    const dx = if (pointer_x < visible.x) visible.x - pointer_x else if (pointer_x > right) pointer_x - right else 0;
    const dy = if (pointer_y < visible.y) visible.y - pointer_y else if (pointer_y > bottom) pointer_y - bottom else 0;

    return .{
        .distance = @sqrt(dx * dx + dy * dy),
        .x = pointer_x - box.x,
        .y = pointer_y - box.y,
    };
}

test "clipped corners measure distance from the clip and coordinates from the button" {
    const box: Rect = .{ .x = -2.5, .y = 5.25, .w = 40, .h = 20 };
    const clip: Rect = .{ .x = 1, .y = 8, .w = 8, .h = 9 };
    const corner = sampleProximity(box, 12, 21, clip);
    try std.testing.expectEqual(ProximitySample{ .distance = 5, .x = 14.5, .y = 15.75 }, corner);
    try std.testing.expectEqual(@as(f32, 0), sampleProximity(box, 9, 17, clip).distance);

    const touching: Rect = .{ .x = 37.5, .y = 8, .w = 10, .h = 10 };
    const hidden = sampleProximity(box, 37.5, 8, touching);
    try std.testing.expectEqual(ProximitySample{ .distance = std.math.inf(f32), .x = 40, .y = 2.75 }, hidden);
}
