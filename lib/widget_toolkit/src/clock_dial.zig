//! Unit directions for a minute-resolution analog clock, with y increasing down.
const std = @import("std");
const turn = std.math.pi * 2.0;

pub const Direction = struct { x: f64, y: f64 };

// Unit vectors from twelve o'clock, clockwise. No per-frame trigonometry for
// the dial markings or the minute hand, even in a long list of world clocks.
pub const ticks = blk: {
    var points: [60]Direction = undefined;
    for (&points, 0..) |*point, index| point.* = direction(@as(f64, @floatFromInt(index)) / 60);
    break :blk points;
};

fn direction(turns: f64) Direction {
    return .{ .x = @sin(turns * turn), .y = -@cos(turns * turn) };
}

pub fn hourDirection(hour: u8, minute: u8) Direction {
    const minutes: f64 = @floatFromInt(minute);
    const hours: f64 = @floatFromInt(hour % 12);
    return direction((hours + minutes / 60) / 12);
}

test "clockwise ticks and the hour hand between hours" {
    const expect = std.testing.expectApproxEqAbs;
    try expect(@as(f64, -1), ticks[0].y, 1e-12);
    try expect(@as(f64, 1), ticks[15].x, 1e-12);
    try expect(@as(f64, 1), ticks[30].y, 1e-12);
    try expect(@as(f64, -1), ticks[45].x, 1e-12);

    const half_past_two = hourDirection(14, 30);
    try expect(@cos(std.math.pi / 12.0), half_past_two.x, 1e-12);
    try expect(-@sin(std.math.pi / 12.0), half_past_two.y, 1e-12);
}
