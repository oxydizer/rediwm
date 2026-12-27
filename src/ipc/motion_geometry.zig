//! Backend-neutral conversion of a wire motion request to layout coordinates.
const std = @import("std");

pub const Point = struct { x: f64, y: f64 };

pub fn absolute(box: anytype, x: i32, y: i32) !Point {
    if (x < 0 or y < 0 or x >= box.width or y >= box.height) return error.InvalidCoordinates;
    return .{ .x = @floatFromInt(@as(i64, box.x) + x), .y = @floatFromInt(@as(i64, box.y) + y) };
}

pub fn relative(point: Point, dx: i32, dy: i32) Point {
    return .{ .x = point.x + @as(f64, @floatFromInt(dx)), .y = point.y + @as(f64, @floatFromInt(dy)) };
}

test "native read IPC motion geometry is half-open and preserves fractional origin" {
    const t = std.testing;
    const box = .{ .x = @as(i32, -800), .y = @as(i32, 100), .width = @as(i32, 800), .height = @as(i32, 400) };
    try t.expectEqual(Point{ .x = -1, .y = 499 }, try absolute(box, 799, 399));
    try t.expectError(error.InvalidCoordinates, absolute(box, 800, 399));
    try t.expectError(error.InvalidCoordinates, absolute(box, 799, 400));
    try t.expectError(error.InvalidCoordinates, absolute(box, -1, 0));
    try t.expectEqual(Point{ .x = -2.5, .y = 7.25 }, relative(.{ .x = -5.5, .y = 2.25 }, 3, 5));
}
