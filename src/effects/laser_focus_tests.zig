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

test "four fine rays from the aperture midpoint to the control rounded corners" {
    inline for (.{ laser.Edge.bottom, .top, .left, .right }) |edge| {
        const ap = laser.aperture(trigger, edge);
        const g = focus.beam(ap, look_at).?;
        try expect(g.mesh.count <= g.mesh.vertices.len);
        var rays: usize = 0;
        var filaments: usize = 0;
        for (g.mesh.vertices[0..g.mesh.count]) |v| {
            try expect(ap.depth(worldPoint(g, v)) >= -0.01);
            if (@abs(v[3] - (10 + focus.ray_opacity)) < 0.0001) rays += 1;
            if (@abs(v[3] - (10 + focus.filament_opacity)) < 0.0001) filaments += 1;
            // Curtains (0-1) and rays (10-11) only: no rim, smoke or material rows.
            try expect(v[3] < 1.5 or (v[3] > 9.5 and v[3] < 11.5));
        }
        // Four vertices a ray (and their joins).
        try expect(rays >= 4 * 4 and rays <= 4 * 6);
        try expect(filaments >= focus.filament_count * 4);
        // Curtains collapse to a trace of themselves.
        try expectApprox(1 - focus.curtain_light, g.mesh.collapse, 0.0001);
        try expectEqual(@as(f32, 0), g.mesh.core_color[3]);
    }
}

test "the corner rays end on the arcs, the filaments on the perimeter" {
    const ap = laser.aperture(trigger, .bottom);
    const g = focus.beam(ap, look_at).?;
    const corners = laser.cornersOf(button.rect);
    var tips: [4]laser.Point = undefined;
    for (corners, laser.inward_dirs, 0..) |corner, inward, i| tips[i] = laser.cornerTip(corner, inward, button.radius);
    // A ray's last two vertices straddle its tip by its width.
    var ends: usize = 0;
    var i: usize = 0;
    while (i + 1 < g.mesh.count) : (i += 1) {
        const v = g.mesh.vertices[i];
        if (@abs(v[3] - (10 + focus.ray_opacity)) > 0.0001 or v[2] != -1) continue;
        const next = g.mesh.vertices[i + 1];
        if (next[2] != 1) continue;
        const a = worldPoint(g, v);
        const b = worldPoint(g, next);
        const mid: laser.Point = .{ (a[0] + b[0]) / 2, (a[1] + b[1]) / 2 };
        for (tips) |tip| if (std.math.hypot(mid[0] - tip[0], mid[1] - tip[1]) < 0.6) {
            ends += 1;
        };
    }
    try expect(ends >= 4);
}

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

test "faint at low strength, in budget with the largest controls" {
    const ap = laser.aperture(trigger, .bottom);
    var half = look_at;
    half.shown.strength = 0.5;
    const g = focus.beam(ap, half).?;
    var brightest: f32 = 0;
    for (g.mesh.vertices[0..g.mesh.count]) |v| if (v[3] > 9.5) {
        brightest = @max(brightest, v[3] - 10);
    };
    try expectApprox(focus.ray_opacity * 0.5, brightest, 0.0001);
    var wide = look_at;
    wide.shown.rect = .{ .x = -400, .y = 0, .w = 1200, .h = 900 };
    wide.shown.radius = 400;
    try expect(focus.beam(ap, wide).?.mesh.count < 256);
}

test "hover rays and filaments share the aperture midpoint across positions" {
    inline for (.{ laser.Edge.bottom, .top, .left, .right }) |edge| {
        const ap = laser.aperture(trigger, edge);
        const axis: usize = if (edge == .bottom or edge == .top) 0 else 1;
        const midpoint = (ap.a[axis] + ap.b[axis]) / 2;
        for ([_]f32{ -160, -60, 80 }) |offset| {
            var look = look_at;
            look.shown.rect = switch (edge) {
                .bottom => .{ .x = midpoint + offset, .y = trigger.y - 180, .w = 120, .h = 32 },
                .top => .{ .x = midpoint + offset, .y = trigger.y + trigger.h + 180, .w = 120, .h = 32 },
                .left => .{ .x = trigger.x + trigger.w + 180, .y = midpoint + offset, .w = 32, .h = 120 },
                .right => .{ .x = trigger.x - 180, .y = midpoint + offset, .w = 32, .h = 120 },
            };
            const g = focus.beam(ap, look).?;
            var origins: usize = 0;
            const vertices = g.mesh.vertices[0..g.mesh.count];
            for (0..vertices.len - 3) |i| {
                const v = vertices[i];
                if (v[3] < 10 or v[2] != -1 or vertices[i + 1][2] != 1 or vertices[i + 2][2] != -1 or vertices[i + 3][2] != 1) continue;
                const first = worldPoint(g, v);
                const second = worldPoint(g, vertices[i + 1]);
                if (ap.depth(first) > focus.ray_width + 0.01 or ap.depth(second) > focus.ray_width + 0.01) continue;
                try expectApprox(midpoint, (first[axis] + second[axis]) / 2, 0.01);
                origins += 1;
            }
            try expectEqual(@as(usize, 4 + focus.filament_count), origins);
        }
    }
}
