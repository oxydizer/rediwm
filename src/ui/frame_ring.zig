//! Shared perimeter geometry and inner-ring signed distance. Hosts own pixels and scene state.
const std = @import("std");
const shape = @import("window_shape.zig");

pub fn strips(comptime Rect: type, width: i32, height: i32, radius: f32, depth: i32, polygon: ?shape.Resolved) [4]Rect {
    return partition(Rect, width, height, reach(width, height, radius, depth, polygon), 0);
}

/// How far in from the frame's sides a ring `depth` deep along its outline is.
pub fn reach(width: i32, height: i32, radius: f32, depth: i32, polygon: ?shape.Resolved) i32 {
    const w: f64 = @floatFromInt(width);
    const h: f64 = @floatFromInt(height);
    var furthest: f64 = @min(radius, @min(w, h) / 2);
    if (polygon) |poly| {
        furthest = 0;
        for (poly.points[0..poly.count], 0..) |from, i| {
            const to = poly.points[(i + 1) % poly.count];
            const edge_reach = @min(@max(from[0], to[0]), @max(w - from[0], w - to[0]), @max(from[1], to[1]), @max(h - from[1], h - to[1]));
            furthest = @max(furthest, edge_reach);
        }
    }
    return @intFromFloat(@ceil(furthest + @as(f64, @floatFromInt(depth)) + 1));
}

// Top and bottom cover the full width; sides fill between without overlap.
// A nonzero middle reserves a straight client seam for the native exterior.
pub fn partition(comptime Rect: type, width: i32, height: i32, depth: i32, middle: i32) [4]Rect {
    const sy = @min(depth, @divTrunc(height + 1 - middle, 2));
    const sx = @min(depth, @divTrunc(width + 1, 2));
    const bottom = @min(depth, height - sy - middle);
    const right = @min(depth, width - sx);
    return .{
        .{ .x = 0, .y = 0, .w = width, .h = sy },
        .{ .x = 0, .y = height - bottom, .w = width, .h = bottom },
        .{ .x = 0, .y = sy, .w = sx, .h = height - sy - bottom },
        .{ .x = width - right, .y = sy, .w = right, .h = height - sy - bottom },
    };
}

pub inline fn innerRingDistance(distance: f32, outer: f32, inner: f32, scale: f32) f32 {
    return (@abs(distance + outer + inner / 2) - inner / 2) * scale;
}

test "shared strips preserve Classic inner and control band partitions" {
    const t = std.testing;
    const Box = struct { x: i32, y: i32, w: i32, h: i32 };
    for (1..65) |wi| for (1..65) |hi| for ([_]f32{ 0, 1, 8, 14.5, 40 }) |radius| for ([_]i32{ 0, 1, 4, 12 }) |depth| {
        const w: i32 = @intCast(wi);
        const h: i32 = @intCast(hi);
        const curve = @min(@as(f64, radius), @as(f64, @floatFromInt(@min(w, h))) / 2);
        const band: i32 = @intFromFloat(@ceil(curve + @as(f64, @floatFromInt(depth)) + 1));
        const sx = @min(band, @divTrunc(w + 1, 2));
        const sy = @min(band, @divTrunc(h + 1, 2));
        const right = @min(band, w - sx);
        const bottom = @min(band, h - sy);
        const old = [4]Box{
            .{ .x = 0, .y = 0, .w = w, .h = sy },
            .{ .x = 0, .y = h - bottom, .w = w, .h = bottom },
            .{ .x = 0, .y = sy, .w = sx, .h = h - sy - bottom },
            .{ .x = w - right, .y = sy, .w = right, .h = h - sy - bottom },
        };
        try t.expectEqualDeep(old, strips(Box, w, h, radius, depth, null));
    };
    var poly: shape.Resolved = .{};
    poly.count = 5;
    poly.points[0..5].* = .{ .{ 0, 0 }, .{ 80, 0 }, .{ 80, 60 }, .{ 35, 60 }, .{ 0, 40 } };
    const w: i32 = 80;
    const h: i32 = 60;
    var cut: f64 = 0;
    for (poly.points[0..poly.count], 0..) |from, i| {
        const to = poly.points[(i + 1) % poly.count];
        const edge_reach = @min(@max(from[0], to[0]), @max(80.0 - from[0], 80.0 - to[0]), @max(from[1], to[1]), @max(60.0 - from[1], 60.0 - to[1]));
        cut = @max(cut, edge_reach);
    }
    const band: i32 = @intFromFloat(@ceil(cut + 7 + 1));
    try t.expectEqualDeep(partition(Box, w, h, band, 0), strips(Box, w, h, 0, 7, poly));
}
