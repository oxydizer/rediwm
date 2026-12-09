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
                if (v[3] == 2 or v[3] == 3) rim_count += 1;
            }
            try expectEqual(@as(usize, rim_vertices), rim_count);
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

test "smoke covers the full rounded surface without beam geometry" {
    const rect: laser.Rect = .{ .x = 30, .y = 400, .w = 300, .h = 200 };
    const look: laser.Look = .{ .color = .{ 1, 1, 1 }, .radius = 12 };
    const ap = laser.aperture(trigger, .bottom);
    const smoke = laser.haze(ap, rect, look, 1).?;
    try expect(smoke.mesh.count < smoke.mesh.vertices.len);
    // Mesh uses only haze UVs (w 8..9), never rim or laser coordinates.
    for (smoke.mesh.vertices[0..smoke.mesh.count]) |v| {
        try expect(v[3] >= 8 and v[3] <= 9);
    }
    // There is one continuous strip, including the full-height middle.
    try expectEqual(@as(u32, 36), smoke.mesh.count);
    const top_row: usize = 16;
    const bottom_row: usize = top_row + 2;
    const fy: f32 = @floatFromInt(smoke.y);
    const fh: f32 = @floatFromInt(smoke.height);
    try expectApprox(rect.y + look.radius, fy + smoke.mesh.vertices[top_row][1] * fh, 0.01);
    try expectApprox(rect.y + rect.h - look.radius, fy + smoke.mesh.vertices[bottom_row][1] * fh, 0.01);
    try expect(laser.haze(ap, rect, .{ .color = .{ 1, 1, 1 }, .haze = 0 }, 1) == null);
}

test "filaments move along the far edge into their nearest corner" {
    inline for (.{ laser.Edge.bottom, .top, .left, .right }) |edge| {
        const far = laser.farEdgePositions(edge);
        const outline = laser.outlineTracePositions(edge, 0);
        for (0..2) |i| {
            // The perimeter wraps at one.
            try expectApprox(@as(f32, 0), @mod(far[i] - outline[i], 1.0), 0.001);
        }
        for ([_]f32{ 0.125, 0.375, 0.625, 0.875 }) |u| {
            const start = laser.filamentRimPosition(edge, u, 0);
            const halfway = laser.filamentRimPosition(edge, u, 0.5);
            const end = laser.filamentRimPosition(edge, u, 1);
            const corner = if (u < 0.5) far[0] else far[1];
            try expectApprox(std.math.lerp(far[0], far[1], u), start, 0.001);
            try expectApprox(std.math.lerp(start, corner, 0.5), halfway, 0.001);
            try expectApprox(corner, end, 0.001);
        }
    }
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
    const look: laser.Look = .{ .color = .{ 1, 1, 1 }, .outline_progress = 0 };
    const ap = laser.aperture(trigger, .bottom);
    // Trigger under the surface: both sides are slivers behind it.
    const over = laser.beam(ap, .{ .x = 20, .y = 500, .w = 368, .h = 460 }, look, 1).?;
    // Trigger right of the surface: its right side becomes a visible curtain.
    const beside = laser.beam(ap, .{ .x = -400, .y = 500, .w = 368, .h = 460 }, look, 1).?;
    try expect(beside.mesh.count > over.mesh.count);
}

test "a moved aperture changes the beam even when the surface stays" {
    const rect: laser.Rect = .{ .x = 20, .y = 500, .w = 368, .h = 460 };
    const look: laser.Look = .{ .color = .{ 1, 1, 1 }, .outline_progress = 0 };
    const before = laser.beam(laser.aperture(trigger, .bottom), rect, look, 1).?;
    var moved = trigger;
    moved.x += 1;
    const after = laser.beam(laser.aperture(moved, .bottom), rect, look, 1).?;
    try expect(!std.meta.eql(before.mesh.vertices, after.mesh.vertices));
}

test "rounded far-edge filaments remain on the perimeter and fit the mesh" {
    const rect: laser.Rect = .{ .x = 30, .y = 400, .w = 300, .h = 200 };
    const corners = [4]laser.Point{
        .{ rect.x, rect.y },
        .{ rect.x + rect.w, rect.y },
        .{ rect.x + rect.w, rect.y + rect.h },
        .{ rect.x, rect.y + rect.h },
    };
    const inward = [4]laser.Point{ .{ 1, 1 }, .{ -1, 1 }, .{ -1, -1 }, .{ 1, -1 } };
    const radius: f32 = 12;
    inline for ([_]laser.Edge{ .bottom, .top, .left, .right }) |edge| {
        const ap = laser.aperture(trigger, edge);
        for ([_]f32{ 0.125, 0.375, 0.625, 0.875 }) |u| {
            const s = laser.filamentRimPosition(edge, u, 0.5);
            const point = laser.perimeterPoint(corners, inward, radius, s);
            switch (edge) {
                .bottom => try expect(point[1] <= rect.y + radius),
                .top => try expect(point[1] >= rect.y + rect.h - radius),
                .left => try expect(point[0] >= rect.x + rect.w - radius),
                .right => try expect(point[0] <= rect.x + radius),
            }
        }
        for ([_]f32{ 0, 0.1, 0.2, 0.34, 0.35, 0.8, 1 }) |phase| {
            const look: laser.Look = .{ .color = .{ 1, 1, 1 }, .radius = radius, .outline_progress = phase };
            const g = laser.beam(ap, rect, look, 1).?;
            try expect(g.mesh.count <= g.mesh.vertices.len);
        }
    }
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

test "passes: the scan line keeps inside the rounded sides, fans stay in budget" {
    const rect: laser.Rect = .{ .x = 30, .y = 400, .w = 300, .h = 200 };
    const line = laser.scanLine(rect, 12, .bottom, 0);
    // On the far edge the rounded corners pull the line's ends in.
    try expect(line[0][0] > rect.x + 6 and line[1][0] < rect.x + rect.w - 6);
    const middle = laser.scanLine(rect, 12, .bottom, 0.5);
    try expectEqual(laser.Point{ rect.x, 500 }, middle[0]);
    // Moving up, away from the trigger, the left side's crossing trails
    // towards smaller s.
    const crossing = laser.scanCrossings(rect, 12, .bottom, 0.5);
    try expect(crossing[0] > 0.75 and crossing[0] < 1);
    try expect(crossing[1] > 0.25 and crossing[1] < 0.5);
    const look: laser.Look = .{ .color = .{ 1, 1, 1 }, .radius = 12, .pass = .{ .scan = 0.4, .trace = 0.6, .strength = 1 } };
    // Every fan at once still leaves room for the whole rim.
    inline for (.{ laser.Edge.bottom, laser.Edge.left }) |edge| {
        const ap = laser.aperture(trigger, edge);
        const beside: laser.Rect = if (edge == .left) .{ .x = 200, .y = 900, .w = 300, .h = 200 } else .{ .x = -400, .y = 500, .w = 368, .h = 460 };
        const g = laser.beam(ap, beside, look, 1).?;
        try expect(g.mesh.count < g.mesh.vertices.len);
        try expectEqual(@as(f32, 1), g.mesh.motion[3]);
        try expect(g.mesh.motion[2] > 0.59 and g.mesh.motion[2] < 0.61);
    }
    // No pass: the shader sees none.
    const quiet = laser.beam(laser.aperture(trigger, .bottom), rect, .{ .color = .{ 1, 1, 1 } }, 1).?;
    try expectEqual([4]f32{ -1, -1, -1, 0 }, quiet.mesh.motion);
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
    const g = laser.beam(ap, rect, .{ .color = .{ 1, 1, 1 }, .outline_progress = 0 }, 1).?;
    // The first curtain's far row ends on the top-left and top-right corners.
    const row = 2 * laser.curtain_rows;
    const far_left = worldPoint(g, g.mesh.vertices[row]);
    const far_right = worldPoint(g, g.mesh.vertices[row + 1]);
    try expectApprox(30 - laser.aa_margin, far_left[0], 0.01);
    try expectApprox(@as(f32, 400), far_left[1], 0.01);
    try expectApprox(330 + laser.aa_margin, far_right[0], 0.01);
    try expectEqual(@as(f32, 1), g.mesh.vertices[row][3]);
    // Its first row starts on the aperture's two ends.
    try expectApprox(ap.a[1], worldPoint(g, g.mesh.vertices[0])[1], 0.01);
    try expectEqual(@as(f32, 0), g.mesh.vertices[0][3]);
}

test "the rim follows rounded corners and curtains end on the arcs" {
    const ap = laser.aperture(trigger, .bottom);
    const rect: laser.Rect = .{ .x = 30, .y = 400, .w = 300, .h = 200 };
    const radius: f32 = 12;
    const g = laser.beam(ap, rect, .{ .color = .{ 1, 1, 1 }, .radius = radius, .outline_progress = 0 }, 1).?;
    // No curtain or rim vertex reaches the square corner outside the rounded
    // surface (outline rays are 3 px wide lines centred on the arc).
    const centre: laser.Point = .{ rect.x + radius, rect.y + radius };
    for (g.mesh.vertices[0..g.mesh.count]) |v| {
        if (v[3] > 3.5) continue;
        const p = worldPoint(g, v);
        if (p[0] < rect.x + radius - 0.01 and p[1] < rect.y + radius - 0.01) {
            const d = std.math.hypot(p[0] - centre[0], p[1] - centre[1]);
            try expect(d >= radius - laser.aa_margin - 0.01);
        }
    }
    // The far curtain's last row ends on the top-left arc's middle.
    const row = 2 * laser.curtain_rows;
    const tip = radius * (1 - std.math.sqrt1_2);
    try expectApprox(rect.y + tip, worldPoint(g, g.mesh.vertices[row])[1], 0.05);
}

test "every edge, opening fraction, outline phase and pass stays clipped and in budget" {
    var most: u32 = 0;
    const passes = [_]laser.Pass{
        .{},
        .{ .scan = 0.4, .strength = 1 },
        .{ .trace = 0.6, .strength = 1 },
        .{ .scan = 0.1, .trace = 0.95, .strength = 1 },
        .{ .scan = 0.4, .trace = 0.6, .strength = 0 },
    };
    for (all_edges) |edge| {
        const ap = laser.aperture(trigger, edge);
        for ([_]bool{ false, true }) |beside| {
            const final = surfaceFor(edge, beside);
            for ([_]f32{ 0.01, 0.25, 0.5, 0.75, 1 }) |p| {
                const rect = laser.rectAt(ap, final, laser.ease(p));
                for ([_]f32{ 0, 0.1, 0.2, 0.34, 0.35, 0.5, 0.85, 0.95, 1 }) |outline| {
                    for ([_]f32{ 0, 12 }) |radius| for (passes) |pass| {
                        const look: laser.Look = .{ .color = .{ 1, 1, 1 }, .radius = radius, .outline_progress = outline, .pass = pass };
                        const g = laser.beam(ap, rect, look, p).?;
                        try expect(g.mesh.count <= laser.max_beam_vertices);
                        most = @max(most, g.mesh.count);
                        for (g.mesh.vertices[0..g.mesh.count]) |v| try expect(ap.depth(worldPoint(g, v)) >= -0.01);
                        // Collapse: curtains while the outline starts, none after.
                        if (outline >= 0.35) try expectEqual(@as(usize, 0), countIn(g, 0, 1));
                        // Retraction: outline rays until the outline completes.
                        if (outline >= 1) try expectEqual(@as(usize, 0), countIn(g, 9.5, 11));
                        if (outline > 0.35 and outline < 0.85) try expect(countIn(g, 9.5, 11) > 0);
                    };
                }
            }
        }
    }
    try expect(most < laser.max_beam_vertices);
}

test "a surface clipped by the emitting line keeps every vertex inward" {
    // Half the surface lies behind the emitter: clipping folds it onto the line.
    for (all_edges) |edge| {
        const ap = laser.aperture(trigger, edge);
        const across: laser.Rect = .{ .x = ap.a[0] - 50, .y = ap.a[1] - 50, .w = 100, .h = 100 };
        for ([_]f32{ 0, 0.5, 1 }) |outline| {
            const look: laser.Look = .{ .color = .{ 1, 1, 1 }, .radius = 8, .outline_progress = outline, .pass = .{ .scan = 0.5, .trace = 0.3, .strength = 1 } };
            const g = laser.beam(ap, across, look, 1).?;
            for (g.mesh.vertices[0..g.mesh.count]) |v| try expect(ap.depth(worldPoint(g, v)) >= -0.01);
            const smoke = laser.haze(ap, across, look, 1).?;
            for (smoke.mesh.vertices[0..smoke.mesh.count]) |v| try expect(ap.depth(worldPoint(smoke, v)) >= -0.01);
        }
    }
}

test "scan-only, haze-only and combined smoke meshes" {
    const rect: laser.Rect = .{ .x = 30, .y = 400, .w = 300, .h = 200 };
    const ap = laser.aperture(trigger, .bottom);
    const scan: laser.Pass = .{ .scan = 0.5, .strength = 1 };
    // Haze only: the smoke strip, no scan line.
    const smoke = laser.haze(ap, rect, .{ .color = .{ 1, 1, 1 }, .radius = 12 }, 1).?;
    try expect(countIn(smoke, 8, 9) > 0);
    try expectEqual(@as(usize, 0), countIn(smoke, 9.5, 11));
    // Scan only: the line, no smoke.
    const line = laser.haze(ap, rect, .{ .color = .{ 1, 1, 1 }, .radius = 12, .haze = 0, .pass = scan }, 1).?;
    try expectEqual(@as(usize, 0), countIn(line, 8, 9));
    try expect(countIn(line, 9.5, 11) > 0);
    // Both: every smoke vertex plus the line.
    const both = laser.haze(ap, rect, .{ .color = .{ 1, 1, 1 }, .radius = 12, .pass = scan }, 1).?;
    // (Plus the degenerate vertex joining the line to the smoke.)
    try expectEqual(countIn(smoke, 8, 9) + 1, countIn(both, 8, 9));
    try expect(countIn(both, 9.5, 11) > 0);
    // The scan line waits for the outline; the beam's fan does too.
    try expect(laser.haze(ap, rect, .{ .color = .{ 1, 1, 1 }, .haze = 0, .outline_progress = 0.5, .pass = scan }, 1) == null);
    const tracing = laser.beam(ap, rect, .{ .color = .{ 1, 1, 1 }, .outline_progress = 0.5, .pass = scan }, 1).?;
    try expectEqual(@as(usize, 0), countIn(tracing, 4, 5));
    const at_rest = laser.beam(ap, rect, .{ .color = .{ 1, 1, 1 }, .pass = scan }, 1).?;
    try expect(countIn(at_rest, 4, 5) >= 2 * (laser.curtain_rows + 1));
}

test "the trace fan runs from the aperture to the dot, apart from the outline rays" {
    const inward = [4]laser.Point{ .{ 1, 1 }, .{ -1, 1 }, .{ -1, -1 }, .{ 1, -1 } };
    const radius: f32 = 12;
    const fan_rows = 2 * (laser.fan_rows + 1);
    for (all_edges) |edge| {
        const ap = laser.aperture(trigger, edge);
        const final = surfaceFor(edge, false);
        const local_corners = [4]laser.Point{
            .{ final.x, final.y },
            .{ final.x + final.w, final.y },
            .{ final.x + final.w, final.y + final.h },
            .{ final.x, final.y + final.h },
        };
        // Trace alone, and both trace and scan.
        for ([_]bool{ false, true }) |both| {
            const at = laser.traceStart(edge) + 0.3;
            const pass: laser.Pass = .{ .trace = at, .scan = if (both) 0.6 else null, .strength = 1 };
            const g = laser.beam(ap, final, .{ .color = .{ 1, 1, 1 }, .radius = radius, .pass = pass }, 1).?;
            // Present: its own fan (w 6 + v), no outline rays.
            // (Degenerate joins may repeat a row's vertex.)
            try expect(countIn(g, 6, 7) >= fan_rows and countIn(g, 6, 7) <= fan_rows + 2);
            try expectEqual(@as(usize, 0), countIn(g, 9.5, 11));
            if (both) try expect(countIn(g, 4, 5) > 0);
            try expect(g.mesh.count <= laser.max_beam_vertices);
            // Converges on the dot: the far row (w 7) straddles it.
            var tips: [2]laser.Point = undefined;
            var found: usize = 0;
            for (g.mesh.vertices[0..g.mesh.count]) |v| if (v[3] == 7 and found < 2) {
                tips[found] = worldPoint(g, v);
                found += 1;
            };
            try expectEqual(@as(usize, 2), found);
            const dot_at = laser.perimeterPoint(local_corners, inward, radius, at);
            try expectApprox(dot_at[0], (tips[0][0] + tips[1][0]) / 2, 0.05);
            try expectApprox(dot_at[1], (tips[0][1] + tips[1][1]) / 2, 0.05);
            try expectApprox(at - @floor(at), g.mesh.motion[2], 0.0001);
        }
        // Absent: no trace, no strength, or the outline still tracing.
        const none = laser.beam(ap, final, .{ .color = .{ 1, 1, 1 }, .pass = .{ .scan = 0.5, .strength = 1 } }, 1).?;
        try expectEqual(@as(usize, 0), countIn(none, 6, 7));
        const faded = laser.beam(ap, final, .{ .color = .{ 1, 1, 1 }, .pass = .{ .trace = 0.2, .strength = 0 } }, 1).?;
        try expectEqual(@as(usize, 0), countIn(faded, 6, 7));
        const tracing = laser.beam(ap, final, .{ .color = .{ 1, 1, 1 }, .outline_progress = 0.6, .pass = .{ .trace = 0.2, .strength = 1 } }, 1).?;
        try expectEqual(@as(usize, 0), countIn(tracing, 6, 7));
    }
}

test "disabled emitter beams retain rim motion and surface scan" {
    for (all_edges) |edge| {
        const ap = laser.aperture(trigger, edge);
        const rect = surfaceFor(edge, false);
        for ([_]f32{ 0, 0.2, 0.5, 1 }) |phase| {
            const look: laser.Look = .{ .color = .{ 1, 1, 1 }, .beams = false, .outline_progress = phase, .radius = 12, .haze = 0, .pass = .{ .scan = 0.5, .trace = 0.6, .strength = 1 } };
            const g = laser.beam(ap, rect, look, 1).?;
            try expectEqual(@as(u32, 2 * (4 * (laser.rim_arc_steps + 1) + 1)), g.mesh.count);
            for (g.mesh.vertices[0..g.mesh.count]) |v| try expect(v[3] == 2 or v[3] == 3);
            try expectApprox(@as(f32, 0.6), g.mesh.motion[2], 0.001);
            try expectEqual(@as(f32, 1), g.mesh.motion[3]);
            if (phase == 1) {
                const line = laser.haze(ap, rect, look, 1).?;
                try expect(countIn(line, 9.5, 11) > 0);
            }
        }
    }
}
