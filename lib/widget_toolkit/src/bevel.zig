//! Straight 45-degree cuts for selection outlines and filled highlights.
const std = @import("std");

pub const Point = struct { x: f64, y: f64 };

/// Clockwise from the top edge. A null outline leaves the host's usual
/// corner treatment in place. Preserve double precision for vector paths.
pub fn outline(x: f64, y: f64, w: f64, h: f64, wanted: f64) ?[8]Point {
    const cut = @min(wanted, @min(w, h) / 2);
    if (cut <= 0) return null;
    return .{
        .{ .x = x + cut, .y = y },
        .{ .x = x + w - cut, .y = y },
        .{ .x = x + w, .y = y + cut },
        .{ .x = x + w, .y = y + h - cut },
        .{ .x = x + w - cut, .y = y + h },
        .{ .x = x + cut, .y = y + h },
        .{ .x = x, .y = y + h - cut },
        .{ .x = x, .y = y + cut },
    };
}

/// Symmetric geometry in logical units. Both queries take absolute offsets
/// from the center so each row can reuse its vertical offset.
pub const Box = struct {
    half_w: f32,
    half_h: f32,
    cut: f32,

    pub inline fn init(w: f32, h: f32, wanted: f32) Box {
        return .{ .half_w = w / 2, .half_h = h / 2, .cut = @min(wanted, @min(w, h) / 2) };
    }

    /// Signed edge distance, negative inside.
    pub inline fn distance(box: Box, dx: f32, dy: f32) f32 {
        return @max(@max(dx - box.half_w, dy - box.half_h), (dx + dy - box.half_w - box.half_h + box.cut) / std.math.sqrt2);
    }

    /// Half the width remaining at this height after insetting every edge.
    /// Negative means the row has no interior.
    pub inline fn halfSpan(box: Box, dy: f32, inset: f32) f32 {
        if (dy > box.half_h - inset) return -1;
        return @min(box.half_w - inset, box.half_w + box.half_h - box.cut - inset * std.math.sqrt2 - dy);
    }
};

test "an oversized bevel meets at the midpoint of each short side" {
    try std.testing.expect(outline(0, 0, 20, 8, 0) == null);
    try std.testing.expect(outline(0, 0, 20, 0, 4) == null);
    const points = outline(0.25, 1.5, 20, 8, 30).?;
    try std.testing.expectEqual(Point{ .x = 4.25, .y = 1.5 }, points[0]);
    try std.testing.expectEqual(Point{ .x = 20.25, .y = 5.5 }, points[2]);
    try std.testing.expectEqual(points[2], points[3]);
    const box = Box.init(20, 8, 30);
    for (points) |point| {
        const dx: f32 = @floatCast(@abs(point.x - 10.25));
        const dy: f32 = @floatCast(@abs(point.y - 5.5));
        try std.testing.expectEqual(@as(f32, 0), box.distance(dx, dy));
    }
}

test "inset spans end at the requested distance from straight and diagonal edges" {
    const box = Box.init(36, 20, 7);
    const inset: f32 = 1.25;
    try std.testing.expectEqual(@as(f32, 16.75), box.halfSpan(0, inset));
    const reach = box.halfSpan(8, inset);
    try std.testing.expectApproxEqAbs(-inset, box.distance(reach, 8), 0.00001);
    try std.testing.expect(box.halfSpan(9, inset) < 0);
}
