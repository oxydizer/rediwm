//! Switch thumb geometry independent of painting and animation.
const Rect = @import("geometry.zig").Rect;

pub const Profile = enum { flat, shaded };

/// Without an animated position, the thumb rests at the selected end.
pub fn position(on: bool, animated: ?f32) f32 {
    return animated orelse if (on) 1 else 0;
}

/// Place the thumb in the track's coordinate space at the supplied position.
/// Pass a zero-origin track when the painter uses track-local coordinates.
pub fn thumb(track: Rect, profile: Profile, at: f32) Rect {
    const inset: f32 = switch (profile) {
        .flat => 2,
        .shaded => track.h * 0.14,
    };
    const room = track.h - 2 * inset;
    const side = if (profile == .flat) @max(0, room) else room;
    return .{
        .x = track.x + inset + (track.w - 2 * inset - side) * at,
        .y = track.y + inset,
        .w = side,
        .h = side,
    };
}

test "flat thumb follows its animation within an offset track" {
    const testing = @import("std").testing;
    const track: Rect = .{ .x = 5.5, .y = 10, .w = 40, .h = 20 };
    try testing.expectEqual(Rect{ .x = 7.5, .y = 12, .w = 16, .h = 16 }, thumb(track, .flat, position(false, null)));
    try testing.expectEqual(Rect{ .x = 27.5, .y = 12, .w = 16, .h = 16 }, thumb(track, .flat, position(true, null)));
    try testing.expectEqual(Rect{ .x = 12.5, .y = 12, .w = 16, .h = 16 }, thumb(track, .flat, position(true, 0.25)));
    try testing.expectEqual(@as(f32, 0), thumb(.{ .x = 0, .y = 0, .w = 12, .h = 2 }, .flat, 0).w);
}

test "shaded thumb keeps the proportional track inset" {
    const testing = @import("std").testing;
    const track: Rect = .{ .x = 0, .y = 0, .w = 40, .h = 20 };
    const off = thumb(track, .shaded, 0);
    const middle = thumb(track, .shaded, 0.5);
    const on = thumb(track, .shaded, 1);
    try testing.expectApproxEqAbs(@as(f32, 2.8), off.x, 0.0001);
    try testing.expectApproxEqAbs(off.x, off.y, 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 14.4), off.w, 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 12.8), middle.x, 0.0001);
    try testing.expectApproxEqAbs(track.w - off.x, on.x + on.w, 0.0001);
}
