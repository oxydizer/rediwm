//! Geometry for presenting a desired tile size while the client's last
//! acquired buffer is still a different size. All units are logical; these
//! calculations neither acknowledge a configure nor own a scene or input.
const std = @import("std");
pub const Rect = struct { x: i32, y: i32, width: i32, height: i32 };

pub const Edge = enum {
    left,
    right,
    top,
    bottom,

    pub fn horizontal(edge: Edge) bool {
        return edge == .left or edge == .right;
    }

    pub fn leading(edge: Edge) bool {
        return edge == .left or edge == .top;
    }
};

pub const Directions = struct {
    width: ?Edge = null,
    height: ?Edge = null,

    pub fn fromEdge(edge: Edge) Directions {
        return if (edge.horizontal()) .{ .width = edge } else .{ .height = edge };
    }
};

pub const Size = struct { width: i32, height: i32 };
pub const Offset = struct { x: i32 = 0, y: i32 = 0 };

/// Keep the opposite (outer) edge of the committed pixels anchored.
fn offsetFor(toward_leading_edge: bool, desired: i32, committed: i32) i32 {
    return if (toward_leading_edge) desired - committed else 0;
}

pub fn contentOffset(directions: Directions, desired: Size, committed: Size) Offset {
    return .{
        .x = if (directions.width) |edge| offsetFor(edge.leading(), desired.width, committed.width) else 0,
        .y = if (directions.height) |edge| offsetFor(edge.leading(), desired.height, committed.height) else 0,
    };
}

const feather_px = 6;
const Bands = struct { gap_x: i32, gap_width: i32, feather_x: i32, feather_width: i32 };

fn bands(toward_leading_edge: bool, desired: i32, committed: i32) ?Bands {
    if (committed <= 0 or desired <= committed) return null;
    const missing = desired - committed;
    // Keep the overlap narrow even if the app falls far behind.
    const feather = @min(feather_px, committed, missing);
    return .{
        .gap_x = if (toward_leading_edge) 0 else committed,
        .gap_width = missing,
        .feather_x = if (toward_leading_edge) missing else committed - feather,
        .feather_width = feather,
    };
}

pub const Strips = struct {
    edge: Edge,
    gap: Rect,
    feather: Rect,
};

fn strips(edge: Edge, desired: i32, actual: i32, across_start: i32, across_size: i32) ?Strips {
    if (across_size <= 0) return null;
    const b = bands(edge.leading(), desired, actual) orelse return null;
    return if (edge.horizontal()) .{
        .edge = edge,
        .gap = .{ .x = b.gap_x, .y = across_start, .width = b.gap_width, .height = across_size },
        .feather = .{ .x = b.feather_x, .y = across_start, .width = b.feather_width, .height = across_size },
    } else .{
        .edge = edge,
        .gap = .{ .x = across_start, .y = b.gap_x, .width = across_size, .height = b.gap_width },
        .feather = .{ .x = across_start, .y = b.feather_x, .width = across_size, .height = b.feather_width },
    };
}

pub const Fill = struct { horizontal: ?Strips, vertical: ?Strips };

/// Rectangles relative to the desired CLIENT origin, not the outer rim.
/// At a two-axis corner the vertical strip owns the corner. Horizontal
/// strips span only the rows still covered by the old content.
pub fn fill(directions: Directions, desired: Size, committed: Size) Fill {
    const offset = contentOffset(directions, desired, committed);
    const staged_height = if (directions.height != null) @min(committed.height, desired.height) else desired.height;
    return .{
        .horizontal = if (directions.width) |edge| strips(edge, desired.width, committed.width, @max(0, offset.y), staged_height) else null,
        .vertical = if (directions.height) |edge| strips(edge, desired.height, committed.height, 0, desired.width) else null,
    };
}

test "the missing strip follows the committed content on either side" {
    try std.testing.expectEqual(Bands{ .gap_x = 100, .gap_width = 20, .feather_x = 94, .feather_width = 6 }, bands(false, 120, 100).?);
    try std.testing.expectEqual(Bands{ .gap_x = 0, .gap_width = 20, .feather_x = 20, .feather_width = 6 }, bands(true, 120, 100).?);
    try std.testing.expectEqual(@as(i32, 5), bands(true, 120, 115).?.gap_width);
    try std.testing.expect(bands(true, 120, 120) == null);
    try std.testing.expect(bands(false, 95, 100) == null);
    try std.testing.expectEqual(@as(i32, -5), offsetFor(true, 95, 100));
    try std.testing.expectEqual(@as(i32, 0), offsetFor(false, 95, 100));
}

// Frozen reference of the old Classic syncFill/syncLayer placement math.
// Compare the actual shared geometry called by Classic, not a second new
// implementation of the retained intersection or the host's raster code.
fn oldLayer(edge: Edge, desired: i32, committed: i32, across_start: i32, across_size: i32) ?Strips {
    if (across_size <= 0 or committed <= 0 or desired <= committed) return null;
    const leading = edge == .left or edge == .top;
    const horizontal = edge == .left or edge == .right;
    const missing = desired - committed;
    const feather = @min(6, committed, missing);
    const gap_x = if (leading) 0 else committed;
    const feather_x = if (leading) missing else committed - feather;
    return if (horizontal) .{
        .edge = edge,
        .gap = .{ .x = gap_x, .y = across_start, .width = missing, .height = across_size },
        .feather = .{ .x = feather_x, .y = across_start, .width = feather, .height = across_size },
    } else .{
        .edge = edge,
        .gap = .{ .x = across_start, .y = gap_x, .width = across_size, .height = missing },
        .feather = .{ .x = across_start, .y = feather_x, .width = across_size, .height = feather },
    };
}

fn oldOffset(directions: Directions, desired: Size, committed: Size) Offset {
    return .{
        .x = if (directions.width) |edge| (if (edge == .left or edge == .top) desired.width - committed.width else 0) else 0,
        .y = if (directions.height) |edge| (if (edge == .left or edge == .top) desired.height - committed.height else 0) else 0,
    };
}

fn oldFill(directions: Directions, desired: Size, committed: Size) Fill {
    const offset = oldOffset(directions, desired, committed);
    const staged_height = if (directions.height != null) @min(committed.height, desired.height) else desired.height;
    return .{
        .horizontal = if (directions.width) |edge| oldLayer(edge, desired.width, committed.width, @max(0, offset.y), staged_height) else null,
        .vertical = if (directions.height) |edge| oldLayer(edge, desired.height, committed.height, 0, desired.width) else null,
    };
}

// Only the test projects logical endpoints. Production model does not know
// output density or choose a host's rounding policy. Translating both sides
// to the same non-origin before snapping avoids rounding shared edges twice.
fn projected(rect: Rect, origin: Offset, scale: f64) Rect {
    const x1: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(rect.x + origin.x)) * scale));
    const y1: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(rect.y + origin.y)) * scale));
    const x2: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(rect.x + rect.width + origin.x)) * scale));
    const y2: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(rect.y + rect.height + origin.y)) * scale));
    return .{ .x = x1, .y = y1, .width = x2 - x1, .height = y2 - y1 };
}

test "Classic old and shared strips/offsets are identical at all four densities" {
    const sizes = [_]i32{ 1, 2, 5, 6, 7, 31, 94, 100, 101, 120, 1536 };
    const widths = [_]?Edge{ null, .left, .right };
    const heights = [_]?Edge{ null, .top, .bottom };
    const scales = [_]f64{ 1, 1.25, 1.5, 2 };
    const origin = Offset{ .x = -137, .y = 23 };
    for (widths) |width| for (heights) |height| for (sizes) |wanted_width| for (sizes) |wanted_height| for (sizes) |old_width| for (sizes) |old_height| {
        const directions = Directions{ .width = width, .height = height };
        const desired = Size{ .width = wanted_width, .height = wanted_height };
        const committed = Size{ .width = old_width, .height = old_height };
        try std.testing.expectEqual(oldOffset(directions, desired, committed), contentOffset(directions, desired, committed));
        const old = oldFill(directions, desired, committed);
        const new = fill(directions, desired, committed);
        try std.testing.expectEqual(old, new);
        for ([_]?Strips{ old.horizontal, old.vertical }, [_]?Strips{ new.horizontal, new.vertical }) |prior, actual| {
            if (prior) |a| for (scales) |scale| {
                const b = actual.?;
                try std.testing.expectEqual(projected(a.gap, origin, scale), projected(b.gap, origin, scale));
                try std.testing.expectEqual(projected(a.feather, origin, scale), projected(b.feather, origin, scale));
            };
        }
    };
}
