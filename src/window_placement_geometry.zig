//! Backend-neutral placement geometry shared by Classic and Clint.
const std = @import("std");
pub const Point = struct { x: i32, y: i32 };

fn coordinate(value: i64) i32 {
    return @intCast(std.math.clamp(value, std.math.minInt(i32), std.math.maxInt(i32)));
}

/// Preserve the frame's offset from the source usable area, fitting it to
/// the target output. Inputs are actual logical layout rectangles.
pub fn transfer(frame: anytype, source: anytype, target: anytype) ?Point {
    if (target.width <= 0 or target.height <= 0) return null;
    const x: i64 = target.x;
    const y: i64 = target.y;
    const max_x = @max(x, x + target.width - @max(frame.width, 1));
    const max_y = @max(y, y + target.height - @max(frame.height, 1));
    return .{
        .x = coordinate(std.math.clamp(x + @as(i64, frame.x) - source.x, x, max_x)),
        .y = coordinate(std.math.clamp(y + @as(i64, frame.y) - source.y, y, max_y)),
    };
}

/// A grab strip may straddle displays, but must remain reachable somewhere.
pub fn reachable(frame: anytype, titlebar_height: i32, usable: anytype) bool {
    if (frame.width <= 0 or frame.height <= 0 or usable.width <= 0 or usable.height <= 0) return false;
    const x: i64 = frame.x;
    const y: i64 = frame.y;
    const strip = @min(frame.height, @max(titlebar_height, 24));
    const overlap_x = @min(x + frame.width, @as(i64, usable.x) + usable.width) - @max(x, usable.x);
    const overlap_y = @min(y + strip, @as(i64, usable.y) + usable.height) - @max(y, usable.y);
    return overlap_x >= @min(32, frame.width) and overlap_y >= @min(12, strip);
}

test "transfer retains offset on mixed negative outputs and fits oversized windows" {
    const t = std.testing;
    const Box = struct { x: i32, y: i32, width: i32, height: i32 };
    const src: Box = .{ .x = -1280, .y = 24, .width = 1280, .height = 680 };
    const dst: Box = .{ .x = 0, .y = -60, .width = 800, .height = 600 };
    const frame: Box = .{ .x = -1180, .y = 64, .width = 400, .height = 300 };
    try t.expectEqual(Point{ .x = 100, .y = -20 }, transfer(frame, src, dst).?);
    var outside = frame;
    outside.x = 3000;
    outside.y = 3000;
    try t.expectEqual(Point{ .x = 400, .y = 240 }, transfer(outside, src, dst).?);
    outside.width = 1400;
    outside.height = 900;
    try t.expectEqual(Point{ .x = 0, .y = -60 }, transfer(outside, src, dst).?);
    try t.expect(reachable(frame, 0, src));
    try t.expect(!reachable(outside, 0, dst));
    const edge: Box = .{ .x = -31, .y = -60, .width = 33, .height = 200 };
    try t.expect(!reachable(edge, 24, dst));
}
