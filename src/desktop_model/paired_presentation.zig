//! Geometry for presenting a desired tile size while the client's last
//! acquired buffer is still a different size. All units are logical; these
//! calculations neither acknowledge a configure nor own a scene or input.
const std = @import("std");
pub const Rect = @import("geometry.zig").Rect;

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

/// Opaque backing for an ordinary size transition, with the old client
/// anchored at the top-left. Only the exposed target region is returned.
/// Never cover the client's own transparent pixels or feather over its ink.
pub const BackingGaps = struct {
    right: ?Rect = null,
    bottom: ?Rect = null,
};

pub fn trailingGaps(displayed: Size, committed: Size) BackingGaps {
    if (displayed.width <= 0 or displayed.height <= 0 or committed.width <= 0 or committed.height <= 0) return .{};
    const geometry = fill(.{ .width = .right, .height = .bottom }, displayed, committed);
    return .{
        .right = if (geometry.horizontal) |strip| strip.gap else null,
        .bottom = if (geometry.vertical) |strip| strip.gap else null,
    };
}

pub const Retained = struct {
    /// In the old committed client geometry (not a texture pixel rect).
    source: Rect,
    /// In the desired client geometry. Both extents are identical.
    destination: Rect,

    /// Inverse translation for a visible retained pixel only. This is
    /// geometry, not input eligibility, region checks or serial authority.
    pub fn mapPoint(self: Retained, x: f64, y: f64) ?struct { x: f64, y: f64 } {
        if (!self.destination.containsPoint(x, y)) return null;
        return .{
            .x = x - @as(f64, @floatFromInt(self.destination.x)) + @as(f64, @floatFromInt(self.source.x)),
            .y = y - @as(f64, @floatFromInt(self.destination.y)) + @as(f64, @floatFromInt(self.source.y)),
        };
    }
};

/// Intersect the translated old client rect with the desired client area.
/// The old pixels are not stretched. A host must still intersect its actual
/// surface/subsurface input regions and obey buffer acquisition and clipping.
pub fn retained(directions: Directions, desired: Size, committed: Size) ?Retained {
    if (desired.width <= 0 or desired.height <= 0 or committed.width <= 0 or committed.height <= 0) return null;
    const offset = contentOffset(directions, desired, committed);
    const target: Rect = .{ .x = 0, .y = 0, .width = desired.width, .height = desired.height };
    const translated: Rect = .{ .x = offset.x, .y = offset.y, .width = committed.width, .height = committed.height };
    const visible = target.intersection(translated) orelse return null;
    return .{
        .source = .{ .x = visible.x - offset.x, .y = visible.y - offset.y, .width = visible.width, .height = visible.height },
        .destination = visible,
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

test "one desired divider keeps both outer anchors with either paused side" {
    const left_rim = 2;
    const right_rim = 6;
    const left_x = -137;
    const y = 23;
    const old_left_width = 388;
    const old_right_width = 388;
    const gap = 8;
    const old_right_x = left_x + old_left_width + gap;
    const old_right_end = old_right_x + old_right_width;
    const height = 560;
    const scales = [_]f64{ 1, 1.25, 1.5, 2 };
    for ([_]i32{ -92, -54, 54, 92 }) |delta| {
        const left = Rect{ .x = left_x, .y = y, .width = old_left_width + delta, .height = height };
        const right = Rect{ .x = old_right_x + delta, .y = y, .width = old_right_width - delta, .height = height };
        try std.testing.expectEqual(@as(i64, gap), right.x - left.right());
        try std.testing.expectEqual(@as(i64, old_right_end), right.right());
        // Test the paused growing client and the still-old shrinking one,
        // then independently replace the shrinking client with its new ACK.
        for ([_]Rect{ left, right }, [_]i32{ left_rim, right_rim }, [_]i32{ old_left_width, old_right_width }, [_]Edge{ .right, .left }) |outer, rim, old_width, edge| {
            const desired: Size = .{ .width = outer.width - 2 * rim, .height = height - 2 * rim };
            const before: Size = .{ .width = old_width - 2 * rim, .height = desired.height };
            const dir = Directions.fromEdge(edge);
            const pixels = retained(dir, desired, before).?;
            const client_origin = Offset{ .x = outer.x + rim, .y = y + rim };
            const actual: Rect = .{ .x = 0, .y = 0, .width = before.width, .height = before.height };
            const target: Rect = .{ .x = 0, .y = 0, .width = desired.width, .height = desired.height };
            try std.testing.expect(actual.containsRect(pixels.source) and target.containsRect(pixels.destination));
            try std.testing.expectEqual(pixels.source.width, pixels.destination.width);
            try std.testing.expectEqual(pixels.source.height, pixels.destination.height);
            if (edge == .right) {
                try std.testing.expectEqual(@as(i32, 0), pixels.destination.x);
                try std.testing.expectEqual(@as(i32, 0), pixels.source.x);
            } else {
                try std.testing.expectEqual(target.right(), pixels.destination.right());
                try std.testing.expectEqual(actual.right(), pixels.source.right());
            }
            const mapped = pixels.mapPoint(@as(f64, @floatFromInt(pixels.destination.x)) + 0.25, 0.25).?;
            try std.testing.expectEqual(@as(f64, @floatFromInt(pixels.source.x)) + 0.25, mapped.x);
            try std.testing.expect(pixels.mapPoint(@floatFromInt(pixels.destination.right()), 0.25) == null);
            const layer = fill(dir, desired, before).horizontal;
            if (desired.width > before.width) {
                const b = layer.?;
                try std.testing.expect(target.containsRect(b.gap) and pixels.destination.containsRect(b.feather));
                try std.testing.expect(b.gap.intersection(pixels.destination) == null);
                try std.testing.expectEqual(@as(i32, 6), b.feather.width);
                try std.testing.expect(pixels.mapPoint(@as(f64, @floatFromInt(b.gap.x)) + 0.25, 0.25) == null);
                for (scales) |scale| {
                    const body = projected(pixels.destination, client_origin, scale);
                    const missing = projected(b.gap, client_origin, scale);
                    const client = projected(target, client_origin, scale);
                    try std.testing.expectEqual(client.width, body.width + missing.width);
                    try std.testing.expect(if (edge == .left) missing.right() == body.x else body.right() == missing.x);
                }
            } else try std.testing.expect(layer == null);
            // Matching acquired size replaces only this client's strips.
            const settled = retained(dir, desired, desired).?;
            try std.testing.expectEqual(target, settled.source);
            try std.testing.expectEqual(target, settled.destination);
            try std.testing.expect(fill(dir, desired, desired).horizontal == null);
        }
        for (scales) |scale| {
            const physical_left = projected(left, .{}, scale);
            const physical_right = projected(right, .{}, scale);
            // Gap measured from common snapped logical endpoints.
            try std.testing.expectEqual(@as(i64, @intFromFloat(@round(@as(f64, @floatFromInt(right.x)) * scale) - @round(@as(f64, @floatFromInt(left.right())) * scale))), physical_right.x - physical_left.right());
        }
    }
}

test "two-axis corner belongs to vertical strip and inverse map stays within retained content" {
    const d = Directions{ .width = .left, .height = .top };
    const desired = Size{ .width = 20, .height = 30 };
    const committed = Size{ .width = 18, .height = 24 };
    const b = fill(d, desired, committed);
    try std.testing.expectEqual(Rect{ .x = 0, .y = 6, .width = 2, .height = 24 }, b.horizontal.?.gap);
    try std.testing.expectEqual(Rect{ .x = 0, .y = 0, .width = 20, .height = 6 }, b.vertical.?.gap);
    try std.testing.expect(b.horizontal.?.gap.intersection(b.vertical.?.gap) == null);
    const visible = retained(d, desired, committed).?;
    try std.testing.expectEqual(Rect{ .x = 2, .y = 6, .width = 18, .height = 24 }, visible.destination);
    try std.testing.expectEqual(Rect{ .x = 0, .y = 0, .width = 18, .height = 24 }, visible.source);
    try std.testing.expect(visible.mapPoint(1.75, 6) == null and visible.mapPoint(2, 5.75) == null and visible.mapPoint(20, 10) == null);
    const point = visible.mapPoint(2.25, 6.5).?;
    try std.testing.expectEqual(@as(f64, 0.25), point.x);
    try std.testing.expectEqual(@as(f64, 0.5), point.y);
    try std.testing.expect(retained(d, .{ .width = 0, .height = 30 }, committed) == null);
}

test "ordinary backing covers exactly the exposed pixels, not retained content" {
    const t = std.testing;
    for (0..21) |wanted_w| for (0..17) |wanted_h| for (0..21) |old_w| for (0..17) |old_h| {
        const displayed: Size = .{ .width = @intCast(wanted_w), .height = @intCast(wanted_h) };
        const committed: Size = .{ .width = @intCast(old_w), .height = @intCast(old_h) };
        const gap = trailingGaps(displayed, committed);
        if (wanted_w == 0 or wanted_h == 0 or old_w == 0 or old_h == 0) {
            try t.expectEqual(BackingGaps{}, gap);
            continue;
        }
        const target: Rect = .{ .x = 0, .y = 0, .width = displayed.width, .height = displayed.height };
        const client: Rect = .{ .x = 0, .y = 0, .width = committed.width, .height = committed.height };
        var area: usize = 0;
        for ([_]?Rect{ gap.right, gap.bottom }) |maybe| if (maybe) |rect| {
            try t.expect(target.containsRect(rect));
            try t.expect(client.intersection(rect) == null);
            area += @intCast(rect.width * rect.height);
        };
        if (gap.right != null and gap.bottom != null) try t.expect(gap.right.?.intersection(gap.bottom.?) == null);
        try t.expectEqual(wanted_w * wanted_h - @min(old_w, wanted_w) * @min(old_h, wanted_h), area);
        if (wanted_w <= old_w and wanted_h <= old_h) try t.expectEqual(BackingGaps{}, gap);
    };
}
