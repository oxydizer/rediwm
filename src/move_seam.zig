//! Spatial resistance for a window move, not pointer motion. A lease can
//! arm only while approaching a shared edge from its own output. The pointer
//! continues freely; the dragged window and target hold at the edge until
//! it enters the neighbor by more than resistance_px. A wider origin-side
//! drop zone previews the shared edge without moving the window off the
//! raw pointer. No time or delta debt.
const std = @import("std");
const snap = @import("snap_model.zig");

pub const resistance_px: f64 = 12;
/// Origin-side acquisition in logical layout pixels, only at shared edges.
pub const drop_zone_px: f64 = 24;
const inward: f64 = 1.0 / 256.0;
pub const Point = struct { x: f64, y: f64 };
pub const Box = struct { x: i32, y: i32, width: i32, height: i32 };
pub const Output = struct { id: u64, revision: u64 = 0, density: u32 = 0, box: Box, usable: Box };
pub const Side = enum(u32) { left = 1, right, top, bottom };
pub const Lease = struct { origin: Output, neighbor: Output, side: Side };
pub const Holding = struct { point: Point, output: Output, target: snap.Target };
pub const State = struct {
    previous: ?Point = null,
    lease: ?Lease = null,

    pub fn update(self: *State, p: Point, context: anytype, comptime at: anytype) ?Holding {
        const previous = self.previous;
        self.previous = p;
        if (self.lease) |lease| {
            if (resolve(lease, p, context, at)) |held| return held;
            self.lease = null;
            // Do not turn an exit/reversal into a new lease on this event.
            return null;
        }
        const old = previous orelse return null;
        const origin = at(context, old.x, old.y) orelse return null;
        const current = at(context, p.x, p.y) orelse return null;
        const stays = std.meta.eql(origin, current);
        for ([_]Side{ .left, .right, .top, .bottom }) |side| {
            const outward = switch (side) {
                .left => p.x < old.x,
                .right => p.x > old.x,
                .top => p.y < old.y,
                .bottom => p.y > old.y,
            };
            const distance = outside(origin.box, side, p);
            if (!outward) continue;
            if (stays) {
                if (distance > 0 or distance < -drop_zone_px) continue;
            } else if (distance < 0 or distance > resistance_px) continue;
            // Fast/high-DPI input may skip the origin zone. Arm on a crossing
            // landing within the strip, but only if its actual intersection
            // with the origin edge lies on the same shared segment.
            const crossing = if (stays) p else blk: {
                const from = outside(origin.box, side, old);
                const ratio = -from / (distance - from);
                if (ratio < 0 or ratio > 1) continue;
                break :blk Point{ .x = old.x + ratio * (p.x - old.x), .y = old.y + ratio * (p.y - old.y) };
            };
            const edge = edgePoints(origin.box, side, crossing);
            if (!same(at(context, edge.before.x, edge.before.y), origin)) continue;
            const neighbor = at(context, edge.after.x, edge.after.y) orelse continue;
            if (neighbor.id == origin.id) continue;
            const lease: Lease = .{ .origin = origin, .neighbor = neighbor, .side = side };
            if (resolve(lease, p, context, at)) |held| {
                self.lease = lease;
                return held;
            }
        }
        return null;
    }
};

fn outside(b: Box, side: Side, p: Point) f64 {
    const left: f64 = @floatFromInt(b.x);
    const top: f64 = @floatFromInt(b.y);
    const right = left + @as(f64, @floatFromInt(b.width));
    const bottom = top + @as(f64, @floatFromInt(b.height));
    return switch (side) {
        .left => left - p.x,
        .right => p.x - right,
        .top => top - p.y,
        .bottom => p.y - bottom,
    };
}

// Samples either side of an exact shared edge at the motion's tangent
// coordinate; no seam exists across gaps or outside the overlapping span.
fn edgePoints(b: Box, side: Side, p: Point) struct { before: Point, after: Point } {
    const left: f64 = @floatFromInt(b.x);
    const top: f64 = @floatFromInt(b.y);
    const right = left + @as(f64, @floatFromInt(b.width));
    const bottom = top + @as(f64, @floatFromInt(b.height));
    return switch (side) {
        .left => .{ .before = .{ .x = left, .y = p.y }, .after = .{ .x = left - inward, .y = p.y } },
        .right => .{ .before = .{ .x = right - inward, .y = p.y }, .after = .{ .x = right, .y = p.y } },
        .top => .{ .before = .{ .x = p.x, .y = top }, .after = .{ .x = p.x, .y = top - inward } },
        .bottom => .{ .before = .{ .x = p.x, .y = bottom - inward }, .after = .{ .x = p.x, .y = bottom } },
    };
}

fn same(actual: ?Output, expected: Output) bool {
    return if (actual) |value| std.meta.eql(value, expected) else false;
}

// Read-only validation for preview/release. A lost/reconfigured output or a
// tangent move beyond the shared edge invalidates the lease, including when
// the cursor is stationary. The actual pointer must still be on one of the
// two leased heads, not a third head or disconnected space.
pub fn resolve(lease: Lease, p: Point, context: anytype, comptime at: anytype) ?Holding {
    const distance = outside(lease.origin.box, lease.side, p);
    if (distance < -drop_zone_px or distance > resistance_px) return null;
    const edge = edgePoints(lease.origin.box, lease.side, p);
    if (!same(at(context, edge.before.x, edge.before.y), lease.origin) or
        !same(at(context, edge.after.x, edge.after.y), lease.neighbor)) return null;
    const raw = at(context, p.x, p.y);
    const in_origin = same(raw, lease.origin);
    if (!in_origin and !same(raw, lease.neighbor)) return null;
    const effective = if (in_origin) p else edge.before;
    const open: snap.OpenEdges = .{
        .left = lease.side == .left,
        .right = lease.side == .right,
        .top = lease.side == .top,
        .bottom = lease.side == .bottom,
    };
    // Select the existing snap target at the seam, while retaining raw
    // motion on the origin side. Do not widen ordinary open edges.
    const target = snap.targetAt(edge.before.x, edge.before.y, lease.origin.box, lease.origin.usable, open) orelse return null;
    return .{ .point = effective, .output = lease.origin, .target = target };
}

const Layout = struct {
    heads: [2]Output,
    fn at(self: *const Layout, x: f64, y: f64) ?Output {
        for (self.heads) |head| {
            const b = head.box;
            const left: f64 = @floatFromInt(b.x);
            const top: f64 = @floatFromInt(b.y);
            if (x >= left and x < left + @as(f64, @floatFromInt(b.width)) and
                y >= top and y < top + @as(f64, @floatFromInt(b.height))) return head;
        }
        return null;
    }
};

fn fixture() Layout {
    return .{ .heads = .{
        .{ .id = 1, .density = @bitCast(@as(f32, 1.25)), .box = .{ .x = -1536, .y = -960, .width = 1536, .height = 960 }, .usable = .{ .x = -1536, .y = -960, .width = 1536, .height = 920 } },
        .{ .id = 2, .density = @bitCast(@as(f32, 1.0)), .box = .{ .x = 0, .y = -800, .width = 1920, .height = 1080 }, .usable = .{ .x = 0, .y = -800, .width = 1920, .height = 1040 } },
    } };
}

test "origin seam arms on outward approach, holds and releases with no delta debt" {
    const layout = fixture();
    var s: State = .{};
    try std.testing.expect(s.update(.{ .x = -20, .y = -400 }, &layout, Layout.at) == null);
    const armed = s.update(.{ .x = -1.25, .y = -400 }, &layout, Layout.at).?;
    try std.testing.expectEqual(snap.Target{ .tile = .right }, armed.target);
    for ([_]f64{ 0, 1.5, 7.5, 12 }) |x| {
        const held = s.update(.{ .x = x, .y = -400 }, &layout, Layout.at).?;
        try std.testing.expectEqual(@as(u64, 1), held.output.id);
        try std.testing.expectEqual(-inward, held.point.x);
        try std.testing.expectEqual(held, resolve(s.lease.?, .{ .x = x, .y = -400 }, &layout, Layout.at).?);
    }
    try std.testing.expect(s.update(.{ .x = 12.25, .y = -400 }, &layout, Layout.at) == null);
    try std.testing.expect(s.lease == null);
    try std.testing.expect(s.update(.{ .x = 25, .y = -400 }, &layout, Layout.at) == null);
}

test "jump across unarmed, reverse, partial seam, corner and topology change" {
    var layout = fixture();
    var s = State{ .previous = .{ .x = -20, .y = -400 } };
    const cross = s.update(.{ .x = 2, .y = -400 }, &layout, Layout.at).?;
    try std.testing.expectEqual(@as(u64, 1), cross.output.id); // skipped narrow origin strip
    try std.testing.expect(s.update(.{ .x = 13, .y = -400 }, &layout, Layout.at) == null);
    s = .{ .previous = .{ .x = -20, .y = -400 } };
    try std.testing.expect(s.update(.{ .x = 20, .y = -400 }, &layout, Layout.at) == null);
    try std.testing.expect(s.update(.{ .x = 1, .y = -400 }, &layout, Layout.at) != null); // reverse approach
    try std.testing.expectEqual(@as(u64, 2), s.lease.?.origin.id);
    const held = s.update(.{ .x = -3, .y = -400 }, &layout, Layout.at).?;
    try std.testing.expectEqual(@as(f64, 0), held.point.x);
    try std.testing.expect(s.update(.{ .x = 24.25, .y = -400 }, &layout, Layout.at) == null);
    s = .{ .previous = .{ .x = -20, .y = -900 } };
    try std.testing.expect(s.update(.{ .x = -1, .y = -900 }, &layout, Layout.at) == null); // exposed partial seam
    try std.testing.expect(s.update(.{ .x = 10, .y = -790 }, &layout, Layout.at) == null); // diagonal crossed exposed edge, not shared segment
    s = .{ .previous = .{ .x = -20, .y = -400 } };
    _ = s.update(.{ .x = -1, .y = -400 }, &layout, Layout.at).?;
    try std.testing.expect(resolve(s.lease.?, .{ .x = 2, .y = -900 }, &layout, Layout.at) == null);
    // A stationary cursor cannot commit a previous lease after hotplug or
    // a logical geometry/usable area change.
    layout.heads[1].revision += 1;
    try std.testing.expect(resolve(s.lease.?, .{ .x = 2, .y = -400 }, &layout, Layout.at) == null);
    layout.heads[1].revision -= 1;
    layout.heads[1].density = @bitCast(@as(f32, 1.5));
    try std.testing.expect(resolve(s.lease.?, .{ .x = 2, .y = -400 }, &layout, Layout.at) == null);
    layout.heads[1].density = @bitCast(@as(f32, 1.0));
    layout.heads[1].id = 3;
    try std.testing.expect(resolve(s.lease.?, .{ .x = 2, .y = -400 }, &layout, Layout.at) == null);
    try std.testing.expectEqual(@as(?Holding, null), s.update(.{ .x = 2, .y = -400 }, &layout, Layout.at));
    try std.testing.expect(s.lease == null);
}

test "vertical seams preserve top maximize and bottom quarter policy" {
    const layout: Layout = .{ .heads = .{
        .{ .id = 1, .box = .{ .x = -800, .y = -600, .width = 800, .height = 600 }, .usable = .{ .x = -800, .y = -600, .width = 800, .height = 600 } },
        .{ .id = 2, .box = .{ .x = -800, .y = 0, .width = 800, .height = 600 }, .usable = .{ .x = -800, .y = 0, .width = 800, .height = 552 } },
    } };
    var s: State = .{ .previous = .{ .x = -400, .y = 20 } };
    const top = s.update(.{ .x = -400, .y = -5 }, &layout, Layout.at).?;
    try std.testing.expectEqual(snap.Target.maximize, top.target);
    try std.testing.expectEqual(@as(f64, 0), top.point.y);
    s = .{ .previous = .{ .x = -400, .y = -20 } };
    // Bottom-center is not an existing snap target, so never resist.
    try std.testing.expect(s.update(.{ .x = -400, .y = 1 }, &layout, Layout.at) == null);
    s = .{ .previous = .{ .x = -795, .y = -20 } };
    const corner = s.update(.{ .x = -795, .y = 4 }, &layout, Layout.at).?;
    try std.testing.expectEqual(snap.Target{ .tile = .bottom_left }, corner.target);
    try std.testing.expectEqual(@as(f64, -inward), corner.point.y);
    s = .{}; // cancellation drops the entire lease, with no carried delta
    try std.testing.expect(s.update(.{ .x = -795, .y = 4 }, &layout, Layout.at) == null);
}

test "shared seam acquisition includes 24 logical origin pixels without extending penetration" {
    const layout = fixture(); // 125% left, 100% right, non-origin partial overlap
    for ([_]struct { side: Side, direction: f64, origin: u64 }{
        .{ .side = .right, .direction = 1, .origin = 1 },
        .{ .side = .left, .direction = -1, .origin = 2 },
    }) |arm| {
        const d = arm.direction;
        var s = State{ .previous = .{ .x = -40 * d, .y = -400 } };
        try std.testing.expect(s.update(.{ .x = -24.25 * d, .y = -400 }, &layout, Layout.at) == null);
        const near = Point{ .x = -24 * d, .y = -400 };
        const candidate = s.update(near, &layout, Layout.at);
        try std.testing.expect(candidate != null);
        const held = candidate.?;
        try std.testing.expectEqual(near, held.point); // no window/cursor warp
        try std.testing.expectEqual(arm.origin, held.output.id);
        try std.testing.expectEqual(snap.Target{ .tile = if (arm.side == .right) .right else .left }, held.target);
        try std.testing.expectEqual(held, resolve(s.lease.?, near, &layout, Layout.at).?);
        const cross = s.update(.{ .x = 12 * d, .y = -400 }, &layout, Layout.at).?;
        try std.testing.expectEqual(arm.origin, cross.output.id);
        try std.testing.expect(s.update(.{ .x = 12.25 * d, .y = -400 }, &layout, Layout.at) == null);
        try std.testing.expect(s.lease == null);
        try std.testing.expect(s.update(.{ .x = 30 * d, .y = -400 }, &layout, Layout.at) == null);
        // No resistance or target if a raw move jumps beyond penetration.
        s = .{ .previous = .{ .x = -40 * d, .y = -400 } };
        try std.testing.expect(s.update(.{ .x = 13 * d, .y = -400 }, &layout, Layout.at) == null);
        // Leaving the origin acquisition zone invalidates a live preview.
        s = .{ .previous = .{ .x = -40 * d, .y = -400 } };
        _ = s.update(near, &layout, Layout.at).?;
        try std.testing.expect(s.update(.{ .x = -24.25 * d, .y = -400 }, &layout, Layout.at) == null);
        try std.testing.expect(s.lease == null);
    }
    // An exposed part of the same edge never gains the shared seam zone.
    var s = State{ .previous = .{ .x = -40, .y = -900 } };
    try std.testing.expect(s.update(.{ .x = -10, .y = -900 }, &layout, Layout.at) == null);
    // Ordinary open edges still have their original narrow snap zone.
    try std.testing.expect(snap.targetAt(-10, -900, layout.heads[0].box, layout.heads[0].usable, .{}) == null);
}
