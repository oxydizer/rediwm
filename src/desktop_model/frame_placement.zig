//! Convert a logical frame to client geometry. Manual placements use zoom
//! and a host-provided origin transform. Automatic tiles are already in
//! world coordinates and clamp undersized clients to one pixel.
const std = @import("std");

pub const Insets = struct { horizontal: i32, title: i32, footer: i32 };

pub fn projected(comptime Geometry: type, rect: anytype, scale: f64, frame: Insets, world: anytype) ?Geometry {
    const width = @as(i32, @intFromFloat(@floor(@as(f64, @floatFromInt(rect.width)) / scale))) - frame.horizontal;
    const height = @as(i32, @intFromFloat(@floor(@as(f64, @floatFromInt(rect.height)) / scale))) - frame.title - frame.footer;
    if (width <= 0 or height <= 0) return null;
    const point = world.toWorld(@floatFromInt(rect.x), @floatFromInt(rect.y));
    return .{ .x = @intFromFloat(@round(point.x)), .y = @intFromFloat(@round(point.y)), .width = width, .height = height };
}

pub fn automatic(comptime Geometry: type, rect: anytype, frame: Insets) Geometry {
    return .{
        .x = rect.x,
        .y = rect.y,
        .width = @max(1, rect.width - frame.horizontal),
        .height = @max(1, rect.height - frame.title - frame.footer),
    };
}

pub const Change = enum { unchanged, move, configure };

/// Tab handoff can move a window independently of its cached tile.
pub fn change(previous: anytype, target: @TypeOf(previous), x: i32, y: i32) Change {
    if (x == target.x and y == target.y and std.meta.eql(previous, target)) return .unchanged;
    if (previous.width == target.width and previous.height == target.height) return .move;
    return .configure;
}

test "manual placement rejects tiny frames while automatic tiles clamp and repair drift" {
    const Box = struct { x: i32, y: i32, width: i32, height: i32 };
    const World = struct {
        pub fn toWorld(_: @This(), _: f64, _: f64) struct { x: f64, y: f64 } {
            unreachable;
        }
    };
    const rect: Box = .{ .x = -3, .y = 7, .width = 8, .height = 10 };
    const frame: Insets = .{ .horizontal = 8, .title = 9, .footer = 1 };
    try std.testing.expect(projected(Box, rect, 1.25, frame, World{}) == null);
    const tile = automatic(Box, rect, frame);
    try std.testing.expectEqual(Box{ .x = -3, .y = 7, .width = 1, .height = 1 }, tile);
    try std.testing.expect(change(tile, tile, -3, 7) == .unchanged);
    try std.testing.expect(change(tile, tile, -2, 7) == .move);
    try std.testing.expect(change(rect, tile, -3, 7) == .configure);
}
