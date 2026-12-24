//! Integer path for a wholly visible, constant-size overlay. This exercises
//! coordinates alone; no new buffers, scaling, or clipping between moves.
const std = @import("std");
pub const width: u32 = 320;
pub const height: u32 = 240;
pub const moves: u32 = 180;
pub const Point = struct { x: u32, y: u32 };

pub fn point(screen_width: u32, screen_height: u32, step: u32) ?Point {
    if (screen_width < width + 180 or screen_height < height + 120 or step > moves) return null;
    const phase = step % 120;
    const triangle = if (phase <= 60) phase else 120 - phase;
    const available_x = screen_width - width;
    const available_y = screen_height - height;
    return .{
        .x = @intCast(@as(u64, available_x) * triangle / 60),
        .y = @intCast(@as(u64, available_y) * step / moves),
    };
}

test "overlay path stays fully visible and changes position every step" {
    var previous = point(1920, 1200, 0).?;
    for (1..moves + 1) |i| {
        const next = point(1920, 1200, @intCast(i)).?;
        try std.testing.expect(next.x + width <= 1920 and next.y + height <= 1200);
        try std.testing.expect(!std.meta.eql(previous, next));
        previous = next;
    }
    try std.testing.expect(point(320, 240, 0) == null);
    try std.testing.expect(point(1920, 1200, moves + 1) == null);
}

// The bullseye center remains the actual pointer hotspot. At an edge the
// experiment excludes the sample instead of moving either coordinate.
pub fn centered(screen_width: u32, screen_height: u32, x: i32, y: i32) ?Point {
    if (screen_width < width or screen_height < height or x < 0 or y < 0) return null;
    const px: u32 = @intCast(x);
    const py: u32 = @intCast(y);
    if (px < width / 2 or py < height / 2) return null;
    const left = px - width / 2;
    const top = py - height / 2;
    if (left > screen_width - width or top > screen_height - height) return null;
    return .{ .x = left, .y = top };
}

pub fn bullseye(x: usize, y: usize) u32 {
    const dx = @as(i64, @intCast(x)) - width / 2;
    const dy = @as(i64, @intCast(y)) - height / 2;
    const r2 = dx * dx + dy * dy;
    if (r2 <= 4 * 4) return 0x00ff3030;
    if (@abs(dx) <= 1 or @abs(dy) <= 1) return 0x00000000;
    if (r2 < 12 * 12) return 0x00ffffff;
    if (r2 < 20 * 20) return 0x00bc2020;
    if (r2 < 36 * 36) return 0x00ffffff;
    if (r2 < 52 * 52) return 0x00101c30;
    if (r2 < 76 * 76) return 0x00ffffff;
    if (r2 < 100 * 100) return 0x00bc2020;
    return 0x00d7dfeb;
}

test "centered movement preserves the hotspot and excludes edges" {
    const at = centered(1920, 1200, 960, 600).?;
    try std.testing.expectEqual(@as(u32, 960), at.x + width / 2);
    try std.testing.expectEqual(@as(u32, 600), at.y + height / 2);
    try std.testing.expect(centered(1920, 1200, 20, 600) == null);
    try std.testing.expect(centered(1920, 1200, 1900, 600) == null);
    try std.testing.expectEqual(@as(u32, 0x00ff3030), bullseye(width / 2, height / 2));
}
