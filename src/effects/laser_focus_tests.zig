const std = @import("std");
const laser = @import("laser.zig");
const focus = @import("laser_focus.zig");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApprox = std.testing.expectApproxEqAbs;

const button: focus.Target = .{ .id = 1, .rect = .{ .x = 100, .y = 400, .w = 120, .h = 32 }, .radius = 8 };
const row: focus.Target = .{ .id = 2, .rect = .{ .x = 100, .y = 500, .w = 300, .h = 40 }, .radius = 6 };
const trigger: laser.Rect = .{ .x = 20, .y = 1040, .w = 40, .h = 34 };

fn worldPoint(g: anytype, v: [4]f32) laser.Point {
    return .{
        @as(f32, @floatFromInt(g.x)) + v[0] * @as(f32, @floatFromInt(g.width)),
        @as(f32, @floatFromInt(g.y)) + v[1] * @as(f32, @floatFromInt(g.height)),
    };
}

test "hovering eases in on the control itself, leaving retracts" {
    var f: focus.Focus = .{};
    try expect(f.shown(0) == null and f.settled(0));
    f.aim(button, 0, .{});
    try expect(!f.settled(10));
    const early = f.shown(10).?;
    try expect(early.strength > 0 and early.strength < 1);
    // No glide from nowhere: the beams start on the control.
    try expect(early.rect.eql(button.rect));
    try expectEqual(early.strength, early.outline);
    const lit = f.shown(140).?;
    try expectEqual(@as(f32, 1), lit.strength);
    try expect(f.settled(140));
    f.aim(null, 200, .{});
    try expect(f.shown(250).?.strength < 1);
    // Retracting stays on the control it left.
    try expect(f.shown(250).?.rect.eql(button.rect));
    try expect(f.shown(380) == null and f.settled(380));
}

test "a new control: the beams glide there and the outline waits for them" {
    var f: focus.Focus = .{};
    f.aim(button, 0, .{});
    f.aim(row, 200, .{});
    const mid = f.shown(280).?;
    // Between the two, no outline over whatever lies there.
    try expectEqual(@as(f32, 0), mid.outline);
    try expect(mid.rect.y > button.rect.y and mid.rect.y < row.rect.y);
    try expect(mid.radius < button.radius and mid.radius > row.radius);
    const there = f.shown(360).?;
    try expect(there.rect.eql(row.rect));
    try expectEqual(@as(f32, 1), there.outline);
    // Turning back mid-glide continues from where the beams are.
    f.aim(row, 0, .{});
    f.aim(button, 400, .{});
    const before = f.shown(400).?.rect;
    f.aim(row, 480, .{});
    const turned = f.shown(480).?.rect;
    try expect(turned.y > before.y - 0.01 or turned.y < row.rect.y);
}

test "the same control moved by a scroll or rebuild is followed, not glided to" {
    var f: focus.Focus = .{};
    f.aim(button, 0, .{});
    var scrolled = button;
    scrolled.rect.y -= 40;
    f.aim(scrolled, 200, .{});
    const now = f.shown(200).?;
    try expect(now.rect.eql(scrolled.rect));
    try expectEqual(@as(f32, 1), now.outline);
    // Pointer back on it while retracting: it comes back.
    f.aim(null, 300, .{});
    f.aim(scrolled, 320, .{});
    try expect(f.shown(460).?.strength == 1);
}

test "reduced motion jumps, and clearing drops at once" {
    var f: focus.Focus = .{};
    f.aim(button, 0, .instant);
    try expectEqual(@as(f32, 1), f.shown(0).?.strength);
    f.aim(row, 1, .instant);
    try expect(f.shown(1).?.rect.eql(row.rect));
    try expectEqual(@as(f32, 1), f.shown(1).?.outline);
    f.aim(null, 2, .instant);
    try expect(f.shown(2) == null);
    f.aim(button, 3, .{});
    f.clear();
    try expect(f.shown(3) == null and f.settled(3));
}

const look_at: focus.Look = .{
    .shown = .{ .rect = button.rect, .radius = button.radius, .strength = 1, .outline = 1 },
    .color = .{ 1, 0.5, 0.2 },
};

test "the outline circles the control only once the beams have reached it" {
    const ap = laser.aperture(trigger, .bottom);
    const ring = focus.outline(ap, look_at).?;
    try expectEqual(@as(u32, 2 * (4 * (laser.rim_arc_steps + 1) + 1)), ring.mesh.count);
    try expectApprox(focus.outline_opacity, ring.mesh.color[3], 0.0001);
    for (ring.mesh.vertices[0..ring.mesh.count]) |v| {
        try expect(v[3] == 2 or v[3] == 3);
        const p = worldPoint(ring, v);
        // On or just outside the control, never across it.
        const inside_x = p[0] > button.rect.x + button.radius and p[0] < button.rect.x + button.rect.w - button.radius;
        const inside_y = p[1] > button.rect.y + 0.5 and p[1] < button.rect.y + button.rect.h - 0.5;
        try expect(!(inside_x and inside_y));
    }
    var gliding = look_at;
    gliding.shown.outline = 0;
    try expect(focus.outline(ap, gliding) == null);
    try expect(focus.beam(ap, gliding) != null);
    var gone = look_at;
    gone.shown.strength = 0;
    try expect(focus.beam(ap, gone) == null);
}

test "hover smoke contains no rays and uses the opening cone midpoint" {
    for ([_]laser.Edge{ .bottom, .top, .left, .right }) |edge| {
        const ap = laser.aperture(trigger, edge);
        const origin = laser.midpoint(ap);
        const axis: usize = if (edge == .bottom or edge == .top) 0 else 1;
        var look = look_at;
        look.shown.rect = switch (edge) {
            .bottom => .{ .x = origin[0] - 90, .y = origin[1] - 160, .w = 120, .h = 32 },
            .top => .{ .x = origin[0] - 90, .y = origin[1] + 160, .w = 120, .h = 32 },
            .left => .{ .x = origin[0] + 160, .y = origin[1] - 90, .w = 32, .h = 120 },
            .right => .{ .x = origin[0] - 160, .y = origin[1] - 90, .w = 32, .h = 120 },
        };
        const g = focus.beam(ap, look).?;
        try expect(g.mesh.count <= laser.max_beam_vertices);
        for (g.mesh.vertices[0..g.mesh.count]) |v| {
            try expect(v[3] >= 0 and v[3] <= 1);
            try expect(ap.depth(worldPoint(g, v)) >= -0.01);
        }
        const a = worldPoint(g, g.mesh.vertices[0]);
        const b = worldPoint(g, g.mesh.vertices[1]);
        try expectApprox(origin[axis], (a[axis] + b[axis]) / 2, 0.01);
        look.shown.strength = 0.5;
        try expectApprox(g.mesh.core_color[3] / 2, focus.beam(ap, look).?.mesh.core_color[3], 0.0001);
        look.haze = 0;
        try expect(focus.beam(ap, look) == null);
        try expect(focus.outline(ap, look) != null);
    }
}
