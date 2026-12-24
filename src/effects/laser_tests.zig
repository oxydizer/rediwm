const std = @import("std");
const laser = @import("laser.zig");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApprox = std.testing.expectApproxEqAbs;

const trigger: laser.Rect = .{ .x = 100, .y = 1040, .w = 40, .h = 34 };

test "aperture is the inward edge inset two px at both ends" {
    const bottom = laser.aperture(trigger, .bottom);
    try expectEqual(laser.Point{ 102, 1040 }, bottom.a);
    try expectEqual(laser.Point{ 138, 1040 }, bottom.b);
    const top = laser.aperture(trigger, .top);
    try expectEqual(laser.Point{ 102, 1074 }, top.a);
    const left = laser.aperture(trigger, .left);
    try expectEqual(laser.Point{ 140, 1042 }, left.a);
    try expectEqual(laser.Point{ 140, 1072 }, left.b);
    const right = laser.aperture(trigger, .right);
    try expectEqual(laser.Point{ 100, 1042 }, right.a);
    // A trigger narrower than both insets keeps a non-negative aperture.
    const tiny = laser.aperture(.{ .x = 0, .y = 10, .w = 3, .h = 10 }, .bottom);
    try expect(tiny.b[0] >= tiny.a[0]);
}

test "animation endpoints: seed at the aperture, final rectangle at one" {
    const ap = laser.aperture(trigger, .bottom);
    const final: laser.Rect = .{ .x = 20, .y = 500, .w = 368, .h = 460 };
    const start = laser.rectAt(ap, final, 0);
    try expectEqual(@as(f32, 102), start.x);
    try expectEqual(@as(f32, 36), start.w);
    try expect(start.h <= 1);
    try expectEqual(@as(f32, 1040), start.y + start.h);
    try expect(laser.rectAt(ap, final, 1).eql(final));
    // Position and size share one progress value.
    const mid = laser.rectAt(ap, final, 0.5);
    try expectApprox(@as(f32, 61), mid.x, 0.001);
    try expectApprox((36 + 368) / 2.0, mid.w, 0.001);
}

test "easing is cubic-bezier(0.16,1,0.3,1): fast start, exact ends" {
    try expectEqual(@as(f32, 0), laser.ease(0));
    try expectEqual(@as(f32, 1), laser.ease(1));
    try expect(laser.ease(0.25) > 0.6);
    try expect(laser.ease(0.5) > laser.ease(0.25));
    try expect(laser.ease(0.9) < 1);
}

test "motion reverses smoothly from where opening reached" {
    var motion: laser.Motion = .{};
    motion.retarget(0, 1, 200);
    try expect(!motion.settled(100));
    try expectApprox(@as(f32, 0.5), motion.time(100), 0.001);
    motion.retarget(100, 0, 200);
    // No jump at the turn, and closing takes as long as opening ran.
    try expectApprox(@as(f32, 0.5), motion.time(100), 0.001);
    try expect(!motion.settled(150));
    try expect(motion.settled(200));
    try expectEqual(@as(f32, 0), motion.progress(200));
    // A zero duration (reduced motion) jumps.
    motion.retarget(300, 1, 0);
    try expect(motion.settled(300));
    try expectEqual(@as(f32, 1), motion.progress(300));
}

test "input maps from the animated box to natural coordinates" {
    const p = laser.toNatural(.{ 50, 20 }, .{ 100, 40 }, .{ 200, 400 });
    try expectEqual(laser.Point{ 100, 200 }, p);
    try expectEqual(laser.Point{ 0, 0 }, laser.toNatural(.{ 5, 5 }, .{ 0, 0 }, .{ 10, 10 }));
}

test "beam stays on the inward side of the emitter and within the mesh budget" {
    const look: laser.Look = .{ .color = .{ 1, 0.7, 0.2 } };
    inline for (.{ laser.Edge.bottom, laser.Edge.top, laser.Edge.left, laser.Edge.right }) |edge| {
        const ap = laser.aperture(trigger, edge);
        const final: laser.Rect = switch (edge) {
            .bottom => .{ .x = 20, .y = 500, .w = 368, .h = 460 },
            .top => .{ .x = 20, .y = 1120, .w = 368, .h = 200 },
            .left => .{ .x = 200, .y = 900, .w = 300, .h = 200 },
            .right => .{ .x = -300, .y = 900, .w = 300, .h = 200 },
        };
        for ([_]f32{ 0.01, 0.3, 1 }) |p| {
            const g = laser.beam(ap, laser.rectAt(ap, final, laser.ease(p)), look, p) orelse return error.NoBeam;
            try expect(g.mesh.count <= g.mesh.vertices.len);
            const rim_vertices = 2 * (4 * (laser.rim_arc_steps + 1) + 1);
            try expect(g.mesh.count >= rim_vertices);
            var rim_count: usize = 0;
            for (g.mesh.vertices[0..g.mesh.count]) |v| {
                if (v[3] == 8 or v[3] == 9) rim_count += 1;
            }
            // The join duplicates the first rim vertex when smoke precedes it.
            try expect(rim_count == rim_vertices or rim_count == rim_vertices + 1);
            try expectEqual(laser.beam_mode, g.mesh.edge);
            for (g.mesh.vertices[0..g.mesh.count]) |v| {
                const world: laser.Point = .{
                    @as(f32, @floatFromInt(g.x)) + v[0] * @as(f32, @floatFromInt(g.width)),
                    @as(f32, @floatFromInt(g.y)) + v[1] * @as(f32, @floatFromInt(g.height)),
                };
                try expect(ap.depth(world) >= -0.01);
            }
        }
    }
    try expect(laser.beam(laser.aperture(trigger, .bottom), .{ .x = 0, .y = 0, .w = 10, .h = 10 }, look, 0) == null);
}

const usable: laser.Rect = .{ .x = 0, .y = 0, .w = 1920, .h = 1026 };
const bounds: laser.Rect = .{ .x = 0, .y = 0, .w = 1920, .h = 1080 };

test "preview presets fit the source aspect in their box" {
    const r = laser.previewRect(.balanced, 1600, 1000, trigger, .bottom, usable, bounds).?;
    try expectApprox(@as(f32, 0.225 * 1920), r.w, 0.5);
    try expectApprox(r.w / 1.6, r.h, 0.5);
    // A tall source is limited by the box height instead.
    const tall = laser.previewRect(.balanced, 600, 1200, trigger, .bottom, usable, bounds).?;
    try expectApprox(0.225 * 1920 / 1.6, tall.h, 0.5);
    try expectApprox(tall.h / 2, tall.w, 0.5);
    // Presets grow in order.
    var last: f32 = 0;
    inline for (.{ laser.Preset.compact, .balanced, .detailed, .quarter_max }) |preset| {
        const p = laser.previewRect(preset, 1920, 1080, trigger, .bottom, usable, bounds).?;
        try expect(p.w > last);
        last = p.w;
    }
}

test "preview limits: width, height, area, room and margins" {
    const r = laser.previewRect(.quarter_max, 1920, 1080, trigger, .bottom, usable, bounds).?;
    try expect(r.w <= 0.475 * 1920 + 0.01);
    try expect(r.h <= 0.45 * 1080 + 0.01);
    try expect(r.w * r.h <= 0.245 * 1920 * 1080 + 1);
    // Sits above the trigger with the preferred gap, clamped to the output.
    try expect(r.y + r.h <= trigger.y);
    try expect(r.x >= 16);
    // Little room between trigger and far edge shrinks it uniformly; the gap gives way.
    const low: laser.Rect = .{ .x = 900, .y = 120, .w = 40, .h = 34 };
    const squeezed = laser.previewRect(.balanced, 1600, 1000, low, .bottom, usable, bounds).?;
    try expect(squeezed.y >= 16 - 0.01);
    try expectApprox(@as(f32, 1.6), squeezed.w / squeezed.h, 0.01);
    // A trigger at the right edge keeps the preview on the output.
    const corner: laser.Rect = .{ .x = 1900, .y = 1040, .w = 20, .h = 34 };
    const edge = laser.previewRect(.detailed, 1600, 1000, corner, .bottom, usable, bounds).?;
    try expect(edge.x + edge.w <= 1920 - 16 + 0.01);
    // A top panel projects downwards.
    const top_trigger: laser.Rect = .{ .x = 300, .y = 6, .w = 40, .h = 34 };
    const down = laser.previewRect(.balanced, 1600, 1000, top_trigger, .top, usable, bounds).?;
    try expect(down.y >= 40);
    // No room at all: no preview.
    try expect(laser.previewRect(.balanced, 1600, 1000, .{ .x = 0, .y = 10, .w = 40, .h = 34 }, .bottom, usable, bounds) == null);
    try expect(laser.previewRect(.balanced, 0, 1000, trigger, .bottom, usable, bounds) == null);
}

test "preview at a fractional-scale output stays proportional" {
    // 2560x1440 at 1.25: 2048x1152 logical.
    const big: laser.Rect = .{ .x = 0, .y = 0, .w = 2048, .h = 1152 };
    const t: laser.Rect = .{ .x = 1000, .y = 1110, .w = 40, .h = 34 };
    const r = laser.previewRect(.balanced, 1600, 1000, t, .bottom, big, big).?;
    try expectApprox(@as(f32, 0.225 * 2048), r.w, 0.5);
    try expect(r.y + r.h <= t.y - 54.0 * 1152.0 / 1080.0 + 0.5);
}

test "snap rounds edges and is never empty" {
    try expectEqual([4]i32{ 10, 20, 31, 1 }, laser.snap(.{ .x = 10.4, .y = 19.6, .w = 30.7, .h = 0.2 }));
}

test "side curtains show only when the aperture is beside the surface" {
    const look: laser.Look = .{ .color = .{ 1, 1, 1 } };
    const ap = laser.aperture(trigger, .bottom);
    // Trigger under the surface: both sides are slivers behind it.
    const over = laser.beam(ap, .{ .x = 20, .y = 500, .w = 368, .h = 460 }, look, 1).?;
    // Trigger right of the surface: its right side becomes a visible curtain.
    const beside = laser.beam(ap, .{ .x = -400, .y = 500, .w = 368, .h = 460 }, look, 1).?;
    try expect(beside.mesh.count > over.mesh.count);
}

test "a moved aperture changes the beam even when the surface stays" {
    const rect: laser.Rect = .{ .x = 20, .y = 500, .w = 368, .h = 460 };
    const look: laser.Look = .{ .color = .{ 1, 1, 1 } };
    const before = laser.beam(laser.aperture(trigger, .bottom), rect, look, 1).?;
    var moved = trigger;
    moved.x += 1;
    const after = laser.beam(laser.aperture(moved, .bottom), rect, look, 1).?;
    try expect(!std.meta.eql(before.mesh.vertices, after.mesh.vertices));
}

test "a scan-in reveal shows the part nearest the trigger at full size" {
    const final: laser.Rect = .{ .x = 900, .y = 227, .w = 368, .h = 410 };
    const half = laser.revealRect(final, .bottom, 0.5);
    try expectEqual(@as(f32, 368), half.w);
    try expectApprox(@as(f32, 205), half.h, 0.001);
    try expectApprox(final.y + final.h, half.y + half.h, 0.001);
    try expect(laser.revealRect(final, .bottom, 1).eql(final));
    const from_top = laser.revealRect(final, .top, 0.25);
    try expectEqual(final.y, from_top.y);
    // Input: the shown part starts lower down in the panel's own coordinates.
    try expectEqual(laser.Point{ 0, 205 }, laser.revealOffset(.bottom, .{ 368, 205 }, .{ 368, 410 }));
    try expectEqual(laser.Point{ 0, 0 }, laser.revealOffset(.top, .{ 368, 205 }, .{ 368, 410 }));
}

test "the trace dot runs on the rim's inner edge" {
    const rect: laser.Rect = .{ .x = 0, .y = 0, .w = 200, .h = 100 };
    const corners = [4]laser.Point{ .{ 0, 0 }, .{ 200, 0 }, .{ 200, 100 }, .{ 0, 100 } };
    const inward = [4]laser.Point{ .{ 1, 1 }, .{ -1, 1 }, .{ -1, -1 }, .{ 1, -1 } };
    _ = rect;
    // The middle of the top side, of the right side, and a corner's arc.
    const top = laser.perimeterPoint(corners, inward, 10, 0.125);
    try expectApprox(@as(f32, 100), top[0], 0.5);
    try expectApprox(@as(f32, 0), top[1], 0.001);
    const right = laser.perimeterPoint(corners, inward, 10, 0.375);
    try expectApprox(@as(f32, 200), right[0], 0.001);
    const corner = laser.perimeterPoint(corners, inward, 10, 0.25);
    try expectApprox(@as(f32, 10), std.math.hypot(corner[0] - 190, corner[1] - 10), 0.01);
    // Wraps.
    const once = laser.perimeterPoint(corners, inward, 10, 0.2);
    const again = laser.perimeterPoint(corners, inward, 10, 1.2);
    try expectApprox(once[0], again[0], 0.01);
    try expectApprox(once[1], again[1], 0.01);
}

// ---- Geometry regression coverage -----------------------------------------

const all_edges = [_]laser.Edge{ .bottom, .top, .left, .right };

/// A surface on the inward side of `edge`'s trigger, beside it when `beside`.
fn surfaceFor(edge: laser.Edge, beside: bool) laser.Rect {
    return switch (edge) {
        .bottom => if (beside) .{ .x = -400, .y = 500, .w = 368, .h = 460 } else .{ .x = 20, .y = 500, .w = 368, .h = 460 },
        .top => if (beside) .{ .x = -400, .y = 1120, .w = 368, .h = 200 } else .{ .x = 20, .y = 1120, .w = 368, .h = 200 },
        .left => if (beside) .{ .x = 200, .y = 1200, .w = 300, .h = 200 } else .{ .x = 200, .y = 900, .w = 300, .h = 200 },
        .right => if (beside) .{ .x = -300, .y = 1200, .w = 300, .h = 200 } else .{ .x = -300, .y = 900, .w = 300, .h = 200 },
    };
}

fn worldPoint(g: anytype, v: [4]f32) laser.Point {
    return .{
        @as(f32, @floatFromInt(g.x)) + v[0] * @as(f32, @floatFromInt(g.width)),
        @as(f32, @floatFromInt(g.y)) + v[1] * @as(f32, @floatFromInt(g.height)),
    };
}

fn countIn(g: anytype, lo: f32, hi: f32) usize {
    var n: usize = 0;
    for (g.mesh.vertices[0..g.mesh.count]) |v| {
        if (v[3] >= lo and v[3] <= hi) n += 1;
    }
    return n;
}

test "curtains end on the transformed corners while the outline has not started" {
    const ap = laser.aperture(trigger, .bottom);
    const rect: laser.Rect = .{ .x = 30, .y = 400, .w = 300, .h = 200 };
    const g = laser.beam(ap, rect, .{ .color = .{ 1, 1, 1 } }, 1).?;
    // The first curtain's far row ends on the top-left and top-right corners.
    const row = 2 * laser.curtain_rows;
    const far_left = worldPoint(g, g.mesh.vertices[row]);
    const far_right = worldPoint(g, g.mesh.vertices[row + 1]);
    try expectApprox(30 - laser.aa_margin, far_left[0], 0.01);
    try expectApprox(@as(f32, 400), far_left[1], 0.01);
    try expectApprox(330 + laser.aa_margin, far_right[0], 0.01);
    try expectEqual(@as(f32, 1), g.mesh.vertices[row][3]);
    // Its first row starts at the aperture midpoint.
    try expectApprox(ap.a[1], worldPoint(g, g.mesh.vertices[0])[1], 0.01);
    try expectEqual(@as(f32, 0), g.mesh.vertices[0][3]);
}

test "the rim follows rounded corners and curtains end on the arcs" {
    const ap = laser.aperture(trigger, .bottom);
    const rect: laser.Rect = .{ .x = 30, .y = 400, .w = 300, .h = 200 };
    const radius: f32 = 12;
    const g = laser.beam(ap, rect, .{ .color = .{ 1, 1, 1 }, .radius = radius }, 1).?;
    // No curtain or rim vertex reaches the square corner outside the rounded
    // surface.
    const center: laser.Point = .{ rect.x + radius, rect.y + radius };
    for (g.mesh.vertices[0..g.mesh.count]) |v| {
        const p = worldPoint(g, v);
        if (p[0] < rect.x + radius - 0.01 and p[1] < rect.y + radius - 0.01) {
            const d = std.math.hypot(p[0] - center[0], p[1] - center[1]);
            try expect(d >= radius - laser.aa_margin - 0.01);
        }
    }
    // The far curtain's last row ends on the top-left arc's middle.
    const row = 2 * laser.curtain_rows;
    const tip = radius * (1 - std.math.sqrt1_2);
    try expectApprox(rect.y + tip, worldPoint(g, g.mesh.vertices[row])[1], 0.05);
}

test "opening smoke shares its midpoint and trace never emits a ray" {
    for (all_edges) |edge| {
        const ap = laser.aperture(trigger, edge);
        const axis: usize = if (edge == .bottom or edge == .top) 0 else 1;
        const origin = laser.midpoint(ap);
        for ([_]bool{ false, true }) |beside| {
            const rect = surfaceFor(edge, beside);
            for ([_]f32{ 0, 0.35, 0.8, 1 }) |phase| {
                const g = laser.beam(ap, rect, .{ .color = .{ 1, 1, 1 }, .outline_phase = phase, .radius = 12 }, 1).?;
                try expect(g.mesh.count <= laser.max_beam_vertices);
                try expect(countIn(g, 0, 1) > 0);
                try expectEqual(@as(usize, 0), countIn(g, 4, 7));
                try expectEqual(@as(usize, 0), countIn(g, 9.5, 11));
                try expectEqual(@as(f32, -1), g.mesh.motion[0]);
                try expectEqual(@as(f32, -1), g.mesh.motion[1]);
                for (g.mesh.vertices[0..g.mesh.count]) |v| try expect(ap.depth(worldPoint(g, v)) >= -0.01);
                const a = worldPoint(g, g.mesh.vertices[0]);
                const b = worldPoint(g, g.mesh.vertices[1]);
                try expectApprox(origin[axis], (a[axis] + b[axis]) / 2, 0.01);
                try expectApprox(@as(f32, 0), ap.depth(a), 0.01);
                {
                    try expectApprox(@mod(laser.traceStart(edge) + phase, 1), g.mesh.motion[2], 0.001);
                    try expectApprox(@as(f32, 0.65), g.mesh.motion[3], 0.001);
                }
            }
        }
    }
}

test "outer rim remains when the trace is off and is independent of smoke" {
    const ap = laser.aperture(trigger, .bottom);
    const rect = surfaceFor(.bottom, false);
    const look: laser.Look = .{ .color = .{ 1, 1, 1 }, .beams = false, .outline_phase = 0.5 };
    const moving = laser.beam(ap, rect, look, 1).?;
    try expectEqual(@as(f32, 0), moving.mesh.core_color[3]);
    for (moving.mesh.vertices[0..moving.mesh.count]) |v| try expect(v[3] == 8 or v[3] == 9);
    try expectApprox(@as(f32, 0.625), moving.mesh.motion[2], 0.001);
    var fading = look;
    fading.outline_strength = 0.25;
    const faded = laser.beam(ap, rect, fading, 1).?;
    try expectApprox(moving.mesh.motion[3] * 0.25, faded.mesh.motion[3], 0.001);
    try expectEqual(moving.mesh.motion[2], faded.mesh.motion[2]);
    try expectEqual(moving.mesh.color, faded.mesh.color);
    try expectEqual(moving.mesh.core_color, faded.mesh.core_color);
    fading.outline_strength = 1.35;
    const flare = laser.beam(ap, rect, fading, 1).?;
    try expect(flare.mesh.motion[3] > moving.mesh.motion[3]);
    var settled = look;
    settled.outline_phase = null;
    const still = laser.beam(ap, rect, settled, 1).?;
    try expectEqual([4]f32{ -1, -1, -1, 0 }, still.mesh.motion);
    try std.testing.expectEqualSlices([4]f32, moving.mesh.vertices[0..moving.mesh.count], still.mesh.vertices[0..still.mesh.count]);
}

test "outer rim accent is independent of the smoke color" {
    const ap = laser.aperture(trigger, .bottom);
    const rect = surfaceFor(.bottom, false);
    const smoke: [3]f32 = .{ 0.12, 0.16, 0.20 };
    const red: [3]f32 = .{ 0.9, 0.1, 0.2 };
    const blue: [3]f32 = .{ 0.1, 0.3, 0.9 };
    const before = laser.beam(ap, rect, .{ .color = smoke, .rim_color = red }, 1).?;
    const after = laser.beam(ap, rect, .{ .color = smoke, .rim_color = blue }, 1).?;
    try expectEqual(red, before.mesh.color[0..3].*);
    try expectEqual(blue, after.mesh.color[0..3].*);
    try expectEqual(before.mesh.core_color, after.mesh.core_color);
    const old_smoke = laser.smoke(ap, rect, 0, smoke, 1, 0).?;
    try expectEqual(old_smoke.mesh.core_color, after.mesh.core_color);
    try expectApprox(std.math.lerp(smoke[0], laser.coreColor(smoke)[0], 0.32), after.mesh.core_color[0], 0.0001);
}
