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
