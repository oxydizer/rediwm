//! Logical-to-device geometry for isolated client-content capture.
//! Snap both edges: adjoining buffers keep a common pixel boundary.
const std = @import("std");

pub const Box = struct { x: i32, y: i32, width: i32, height: i32 };

pub fn scaledBox(x: f64, y: f64, width: i32, height: i32, scale: f64) ?Box {
    if (!(scale > 0) or !std.math.isFinite(scale) or width <= 0 or height <= 0) return null;
    const left = @round(x * scale);
    const top = @round(y * scale);
    const right = @round((x + @as(f64, @floatFromInt(width))) * scale);
    const bottom = @round((y + @as(f64, @floatFromInt(height))) * scale);
    const low: f64 = @floatFromInt(std.math.minInt(i32));
    const high: f64 = @floatFromInt(std.math.maxInt(i32));
    for ([_]f64{ left, top, right, bottom }) |edge| {
        if (!std.math.isFinite(edge) or edge < low or edge > high) return null;
    }
    if (right <= left or bottom <= top or right - left > high or bottom - top > high) return null;
    return .{ .x = @intFromFloat(left), .y = @intFromFloat(top), .width = @intFromFloat(right - left), .height = @intFromFloat(bottom - top) };
}

pub fn dimensions(width: i32, height: i32, scale: f64) ?Box {
    const box = scaledBox(0, 0, width, height, scale) orelse return null;
    if (@as(u64, @intCast(box.width)) * @as(u64, @intCast(box.height)) > 32_000_000) return null;
    return box;
}

test "client raster ignores desktop coordinates and snaps shared fractional edges" {
    try std.testing.expectEqual(Box{ .x = 0, .y = 0, .width = 602, .height = 392 }, dimensions(401, 261, 1.5).?);
    const left = scaledBox(-1, 0, 4, 5, 1.25).?;
    const right = scaledBox(3, 0, 4, 5, 1.25).?;
    try std.testing.expectEqual(left.x + left.width, right.x);
    try std.testing.expectEqual(@as(i32, -1), left.x);
    try std.testing.expectEqual(@as(i32, 6), left.height);
}

test "reject empty geometry invalid scale and oversized offscreen raster" {
    try std.testing.expect(dimensions(0, 10, 1) == null);
    try std.testing.expect(dimensions(10, 10, 0) == null);
    try std.testing.expect(dimensions(10, 10, std.math.inf(f64)) == null);
    try std.testing.expect(dimensions(100_000, 100_000, 1) == null);
    try std.testing.expect(dimensions(std.math.maxInt(i32), 2, 2) == null);
}
