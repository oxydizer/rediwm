//! Shared laser projection: the geometry, animation and beam mesh behind every
//! surface that grows out of a panel trigger (taskbar popups, the start menu,
//! live window previews). Pure: no scene, no compositor state. The scene side
//! is `laser_scene.zig`; the beam is drawn by the ribbon program (`edge` 5).
//!
//! Coordinates are layout-space logical px. A trigger sits on a panel edge and
//! emits from its inward-facing side, inset `aperture_inset` at both ends; all
//! light stays on the inward side of that line.
const std = @import("std");
const anim = @import("ui").anim;
const ribbon = @import("ribbon.zig");

pub const aperture_inset: f32 = 2;
/// The ribbon program's mode for a projection beam (`ribbon.h`).
pub const beam_mode: u32 = 5;
/// cubic-bezier(0.16, 1, 0.3, 1)
pub const curve = [4]f32{ 0.16, 1, 0.3, 1 };
/// How far the lit rim reaches outside the surface.
pub const rim_width: f32 = 9;
/// Rows per curtain: enough that the trapezoids interpolate without shearing.
pub const curtain_rows = 6;

/// The panel edge a trigger sits on; light goes the other way.
pub const Edge = enum { bottom, top, left, right };

pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn eql(a: Rect, b: Rect) bool {
        return a.x == b.x and a.y == b.y and a.w == b.w and a.h == b.h;
    }
};

pub const Point = [2]f32;

/// The emitting segment: two points on the trigger's inward-facing side.
pub const Aperture = struct {
    a: Point,
    b: Point,
    edge: Edge,

    /// Distance of `p` inward from the emitting line (negative: behind it).
    pub fn depth(self: Aperture, p: Point) f32 {
        return switch (self.edge) {
            .bottom => self.a[1] - p[1],
            .top => p[1] - self.a[1],
            .right => self.a[0] - p[0],
            .left => p[0] - self.a[0],
        };
    }

    /// `p` moved back onto the inward side of the emitting line.
    pub fn clip(self: Aperture, p: Point) Point {
        return switch (self.edge) {
            .bottom => .{ p[0], @min(p[1], self.a[1]) },
            .top => .{ p[0], @max(p[1], self.a[1]) },
            .right => .{ @min(p[0], self.a[0]), p[1] },
            .left => .{ @max(p[0], self.a[0]), p[1] },
        };
    }
};

pub fn aperture(trigger: Rect, edge: Edge) Aperture {
    const inset = @min(aperture_inset, @max(0, @min(trigger.w, trigger.h) / 2 - 0.5));
    return switch (edge) {
        .bottom => .{ .a = .{ trigger.x + inset, trigger.y }, .b = .{ trigger.x + trigger.w - inset, trigger.y }, .edge = edge },
        .top => .{ .a = .{ trigger.x + inset, trigger.y + trigger.h }, .b = .{ trigger.x + trigger.w - inset, trigger.y + trigger.h }, .edge = edge },
        .left => .{ .a = .{ trigger.x + trigger.w, trigger.y + inset }, .b = .{ trigger.x + trigger.w, trigger.y + trigger.h - inset }, .edge = edge },
        .right => .{ .a = .{ trigger.x, trigger.y + inset }, .b = .{ trigger.x, trigger.y + trigger.h - inset }, .edge = edge },
    };
}

/// Where the surface starts: as wide as the aperture, almost no height,
/// standing on the emitting line.
pub fn seed(ap: Aperture) Rect {
    const thin: f32 = 1;
    return switch (ap.edge) {
        .bottom => .{ .x = ap.a[0], .y = ap.a[1] - thin, .w = ap.b[0] - ap.a[0], .h = thin },
        .top => .{ .x = ap.a[0], .y = ap.a[1], .w = ap.b[0] - ap.a[0], .h = thin },
        .right => .{ .x = ap.a[0] - thin, .y = ap.a[1], .w = thin, .h = ap.b[1] - ap.a[1] },
        .left => .{ .x = ap.a[0], .y = ap.a[1], .w = thin, .h = ap.b[1] - ap.a[1] },
    };
}

pub fn ease(t: f32) f32 {
    const clamped = std.math.clamp(t, 0, 1);
    if (clamped == 0 or clamped == 1) return clamped;
    return anim.cubicBezierY(clamped, curve[0], curve[1], curve[2], curve[3]);
}

/// Position and size interpolated by one progress value (eased), from the
/// seed at the aperture to `final`.
pub fn rectAt(ap: Aperture, final: Rect, progress: f32) Rect {
    const from = seed(ap);
    const p = std.math.clamp(progress, 0, 1);
    return .{
        .x = std.math.lerp(from.x, final.x, p),
        .y = std.math.lerp(from.y, final.y, p),
        .w = std.math.lerp(from.w, final.w, p),
        .h = std.math.lerp(from.h, final.h, p),
    };
}

/// What a scan-in reveal shows of `final` at `progress`: the part nearest
/// the trigger, at full size, growing towards the far edge.
pub fn revealRect(final: Rect, edge: Edge, progress: f32) Rect {
    const p = std.math.clamp(progress, 0, 1);
    return switch (edge) {
        .bottom => .{ .x = final.x, .y = final.y + (1 - p) * final.h, .w = final.w, .h = p * final.h },
        .top => .{ .x = final.x, .y = final.y, .w = final.w, .h = p * final.h },
        .right => .{ .x = final.x + (1 - p) * final.w, .y = final.y, .w = p * final.w, .h = final.h },
        .left => .{ .x = final.x, .y = final.y, .w = p * final.w, .h = final.h },
    };
}

/// Where the shown part of a reveal starts inside the surface, in its
/// natural coordinates, for a shown box of `shown` px of a `natural` one.
pub fn revealOffset(edge: Edge, shown: [2]f32, natural: [2]f32) Point {
    return switch (edge) {
        .bottom => .{ 0, natural[1] - shown[1] },
        .right => .{ natural[0] - shown[0], 0 },
        .top, .left => .{ 0, 0 },
    };
}

/// Integer box for a scene node at `rect`: edges rounded, never empty.
pub fn snap(rect: Rect) [4]i32 {
    const x0: i32 = @intFromFloat(@round(rect.x));
    const y0: i32 = @intFromFloat(@round(rect.y));
    const x1: i32 = @intFromFloat(@round(rect.x + rect.w));
    const y1: i32 = @intFromFloat(@round(rect.y + rect.h));
    return .{ x0, y0, @max(1, x1 - x0), @max(1, y1 - y0) };
}

/// The gap between the taskbar and the base of a projected surface, as the
/// taskbar popups keep (`Output.taskbarPopupY`): Start and previews stand
/// on the same line.
pub const popup_base_gap: i32 = 12;

/// A point on the animated surface mapped back into its natural (settled)
/// local coordinates, so input agrees with what is drawn mid-animation.
pub fn toNatural(local: Point, shown: [2]f32, natural: [2]f32) Point {
    return .{
        if (shown[0] > 0) local[0] * natural[0] / shown[0] else 0,
        if (shown[1] > 0) local[1] * natural[1] / shown[1] else 0,
    };
}

/// Linear time driving the eased progress, reversible mid-flight: closing
/// runs back from wherever opening reached, at the same rate.
pub const Motion = struct {
    from: f32 = 0,
    to: f32 = 0,
    start_ms: i64 = 0,
    duration_ms: u32 = 225,

    pub fn time(self: Motion, now_ms: i64) f32 {
        if (self.from == self.to) return self.to;
        const span: f32 = @abs(self.to - self.from) * @as(f32, @floatFromInt(self.duration_ms));
        if (span <= 0) return self.to;
        const elapsed: f32 = @floatFromInt(@max(0, now_ms - self.start_ms));
        const f = std.math.clamp(elapsed / span, 0, 1);
        return std.math.lerp(self.from, self.to, f);
    }

    pub fn progress(self: Motion, now_ms: i64) f32 {
        return ease(self.time(now_ms));
    }

    pub fn settled(self: Motion, now_ms: i64) bool {
        return self.time(now_ms) == self.to;
    }

    /// When it reaches its target (its start, for a jump).
    pub fn endMs(self: Motion) i64 {
        const span: f32 = @abs(self.to - self.from) * @as(f32, @floatFromInt(self.duration_ms));
        return self.start_ms + @as(i64, @intFromFloat(@ceil(span)));
    }

    /// Head for `target` (0 closed, 1 open) from where it is now. A zero
    /// duration (reduced motion, animations off) jumps there.
    pub fn retarget(self: *Motion, now_ms: i64, target: f32, duration_ms: u32) void {
        const at = self.time(now_ms);
        self.* = .{ .from = if (duration_ms == 0) target else at, .to = target, .start_ms = now_ms, .duration_ms = duration_ms };
    }
};

/// The configured duration, or zero when motion is off.
pub fn duration(configured_ms: u32) u32 {
    if (!anim.enabled() or anim.reducedMotion()) return 0;
    return std.math.clamp(configured_ms, 140, 360);
}

pub const Look = struct {
    /// Independent outline-tracing progress.
    outline_progress: f32 = 1,
    /// Emitter geometry only; surface rim and scan remain independent.
    beams: bool = true,
    /// Straight RGB of the beam.
    color: [3]f32,
    intensity: f32 = 1,
    haze: f32 = 1,
    sheen: bool = true,
    /// Corner radius of the surface as shown, logical px: the rim follows
    /// it and the rays end on its arcs.
    radius: f32 = 0,
    /// Drift angle in radians, wrapped at 2 pi by the caller (the shader is periodic in it).
    drift: f32 = 0,
    /// The moving highlight this frame, if any (`laser_motion.zig` times it).
    pass: Pass = .{},
};

/// A moving highlight on the beam: a scan line across the surface and/or a
/// dot tracing its outline, each fed by its own fan of rays.
pub const Pass = struct {
    /// Scan line depth across the surface: 0 on the far edge, 1 on the edge
    /// nearest the trigger. Passes run from 1 to 0, away from the trigger.
    /// Null: no scan line.
    scan: ?f32 = null,
    /// Trace dot position around the rim, s in [0, 1) (0 the top-left
    /// corner, clockwise). Null: no trace.
    trace: ?f32 = null,
    /// How strongly it shows, 0 to 1; the rest of the beam dims under it.
    strength: f32 = 0,
};

/// A rect's corners clockwise from the top-left, and the direction into it
/// from each.
pub fn cornersOf(rect: Rect) [4]Point {
    return .{ .{ rect.x, rect.y }, .{ rect.x + rect.w, rect.y }, .{ rect.x + rect.w, rect.y + rect.h }, .{ rect.x, rect.y + rect.h } };
}
pub const inward_dirs = [4]Point{ .{ 1, 1 }, .{ -1, 1 }, .{ -1, -1 }, .{ 1, -1 } };

/// The lighter core colour the rays and rim mix towards.
pub fn coreColor(rgb: [3]f32) [3]f32 {
    return .{ std.math.lerp(rgb[0], 1, 0.6), std.math.lerp(rgb[1], 1, 0.55), std.math.lerp(rgb[2], 1, 0.45) };
}

/// The beam from `ap` to `rect`: four curtains (one per side of the surface,
/// each fed by the aperture end nearer to it) and a rim around the surface.
/// Curtain vertices carry (u + 1 + 4 * the row's length, v along the beam:
/// 0 aperture, 1 surface), u running 0 to 1 across the curtain and a little
/// past both edges, where the shader fades it out (antialiasing);
/// rim vertices (s around the perimeter, 2 + t outward). Every vertex is
/// clipped to the inward side of the emitting line. Null when nothing shows.
pub fn beam(ap: Aperture, rect: Rect, look: Look, progress: f32) ?ribbon.Geometry {
    if (rect.w <= 0 or rect.h <= 0 or progress <= 0) return null;
    var g: ribbon.Geometry = .{};
    const m = &g.mesh;
    m.edge = beam_mode;
    m.color = .{ look.color[0], look.color[1], look.color[2], std.math.clamp(look.intensity, 0, 1) };
    const core = coreColor(look.color);
    m.core_color = .{ core[0], core[1], core[2], std.math.clamp(look.haze, 0, 1) };
    // fade.x: opening progress, +2 with the sheen on; fade.y: drift.
    m.fade = .{ std.math.clamp(progress, 0, 1) + @as(f32, if (look.sheen) 2 else 0), look.drift };

    const corners = [4]Point{
        .{ rect.x, rect.y },
        .{ rect.x + rect.w, rect.y },
        .{ rect.x + rect.w, rect.y + rect.h },
        .{ rect.x, rect.y + rect.h },
    };
    // Rounded corners: rays end on the middle of each arc, not on the
    // square corner outside the surface.
    const radius = std.math.clamp(look.radius, 0, @min(rect.w, rect.h) / 2);
    const inward = [4]Point{ .{ 1, 1 }, .{ -1, 1 }, .{ -1, -1 }, .{ 1, -1 } };
    // Passes: a fan from the aperture to the scan line (w 4 + v) and one to
    // the trace dot (w 6 + v), between the curtains and the rim.
    m.motion = .{ -1, -1, -1, 0 };
    const strength = std.math.clamp(look.pass.strength, 0, 1);
    if (strength > 0) {
        m.motion[3] = strength;
        if (look.pass.scan) |depth| {
            const crossing = scanCrossings(rect, radius, ap.edge, std.math.clamp(depth, 0, 1));
            m.motion[0] = crossing[0];
            m.motion[1] = crossing[1];
            if (look.beams and look.outline_progress >= 1) {
                const line = scanLine(rect, radius, ap.edge, std.math.clamp(depth, 0, 1));
                strip(m, ap, ap.a, line[0], ap.b, line[1], curtain_rows, 4);
            }
        }
        if (look.pass.trace) |at| {
            // Aperture to the dot on the perimeter: its own fan, not one of
            // the opening's outline rays.
            if (look.beams and look.outline_progress >= 1) {
                const dot_at = perimeterPoint(corners, inward, radius, at);
                strip(m, ap, ap.a, dot_at, ap.b, dot_at, fan_rows, 6);
            }
            m.motion[2] = at - @floor(at);
        }
    }
    // The original curtain fades while its independent filaments travel
    // along the rounded far edge toward their nearest corner.
    if (look.beams and look.outline_progress < 0.35) {
        const t = std.math.clamp(look.outline_progress / 0.35, 0, 1);
        const collapse = t * t * (3 - 2 * t);
        m.collapse = collapse;
        curtains(m, ap, rect, corners, inward, radius, null);

        // Separate geometry per filament: no shader-space squeezing.
        // Fade the extras out as they join the two persistent corner rays.
        const emerge = std.math.clamp(collapse * 5, 0, 1);
        const merge = 1 - std.math.clamp((collapse - 0.8) / 0.2, 0, 1);
        const opacity = 0.7 * emerge * merge;
        if (opacity > 0) {
            for (0..filament_count) |i| {
                const u = @as(f32, @floatFromInt(i + 1)) /
                    @as(f32, @floatFromInt(filament_count + 1));
                const target = perimeterPoint(corners, inward, radius, filamentRimPosition(ap.edge, u, collapse));
                outlineRay(m, ap, if (u < 0.5) ap.a else ap.b, target, opacity);
            }
        }
    }
    // Two independent rays retract along the rounded outline.
    if (look.beams and look.outline_progress < 1) {
        const retract = std.math.clamp((look.outline_progress - 0.35) / 0.65, 0, 1);
        const traces = outlineTracePositions(ap.edge, retract);
        const t = std.math.clamp((look.outline_progress - 0.85) / 0.15, 0, 1);
        const opacity = 1 - t * t * (3 - 2 * t);
        outlineRay(m, ap, ap.a, perimeterPoint(corners, inward, radius, traces[0]), opacity);
        outlineRay(m, ap, ap.b, perimeterPoint(corners, inward, radius, traces[1]), opacity);
    }
    // The rim: a band just outside the surface that follows its rounded
    // corners (`rim_arc_steps` per arc, the arc's middle at s = corner / 4),
    // closing on its start.
    const start = rimPoint(corners, inward, radius, 0, 0);
    if (m.count > 0) {
        push(m, ap, m.vertices[m.count - 1][0..2].*, m.vertices[m.count - 1][2..4].*);
        push(m, ap, start.inner, .{ start.s, 2 });
    }
    for (0..4 * (rim_arc_steps + 1) + 1) |n| {
        const t = @as(f32, @floatFromInt(n % (rim_arc_steps + 1))) / rim_arc_steps;
        const point = rimPoint(corners, inward, radius, n / (rim_arc_steps + 1), t);
        push(m, ap, point.inner, .{ point.s, 2 });
        push(m, ap, point.outer, .{ point.s, 3 });
    }
    g.enclose();
    return g;
}

/// Four curtains, one per side of `rect`, each fed by the aperture end nearer
/// to its corners and ending on the middle of their arcs. A side whose two
/// corners share a feed and face away from it would be a sliver behind the
/// surface: skipped.
pub fn curtains(m: *ribbon.Mesh, ap: Aperture, rect: Rect, corners: [4]Point, inward: [4]Point, radius: f32, origin: ?Point) void {
    var feeds: [4]Point = undefined;
    var tips: [4]Point = undefined;
    for (corners, 0..) |corner, i| {
        feeds[i] = origin orelse (if (nearA(ap, corner)) ap.a else ap.b);
        tips[i] = cornerTip(corner, inward[i], radius);
    }
    const axis = edgeDirection(ap);
    const center: Point = .{ rect.x + rect.w / 2, rect.y + rect.h / 2 };
    for (0..4) |i| {
        const j = (i + 1) % 4;
        const across = @abs(dot(corners[j], axis) - dot(corners[i], axis)) < 0.5;
        if (across and std.meta.eql(feeds[i], feeds[j])) {
            const along = dot(feeds[i], axis) - dot(corners[i], axis);
            if (along * (dot(center, axis) - dot(corners[i], axis)) >= 0) continue;
        }
        strip(m, ap, feeds[i], tips[i], feeds[j], tips[j], curtain_rows, 0);
    }
}

/// The middle of a rounded corner's arc: where rays end, not on the square
/// corner outside the surface.
pub fn cornerTip(corner: Point, inward: Point, radius: f32) Point {
    const inset = radius * (1 - std.math.sqrt1_2);
    return .{ corner[0] + inward[0] * inset, corner[1] + inward[1] * inset };
}

/// Rows of a pass fan.
pub const fan_rows = 3;

/// Filaments that converge on the far corners while the outline collapses.
pub const filament_count = 8;

/// The most vertices `beam` can emit: every part at once, each joined to
/// the one before by two degenerate vertices. `push` asserts the mesh never
/// overflows, so the budget must hold with room to spare.
pub const max_beam_vertices = blk: {
    const join = 2;
    const curtain_strips = 4 * (2 * (curtain_rows + 1) + join);
    const filaments = filament_count * (4 + join);
    const outline_rays = 2 * (4 + join);
    const scan_fan = 2 * (curtain_rows + 1) + join;
    const trace_fan = 2 * (fan_rows + 1) + join;
    const rim = join + 2 * (4 * (rim_arc_steps + 1) + 1);
    break :blk curtain_strips + filaments + outline_rays + scan_fan + trace_fan + rim;
};

comptime {
    std.debug.assert(max_beam_vertices <= @typeInfo(@FieldType(ribbon.Mesh, "vertices")).array.len);
}

/// The far edge in perimeter coordinates, ordered from aperture a to b.
/// Values over one preserve the short path across the top edge.
pub fn farEdgePositions(edge: Edge) [2]f32 {
    return switch (edge) {
        .bottom => .{ 1, 1.25 },
        .top => .{ 0.75, 0.5 },
        .left => .{ 0.25, 0.5 },
        .right => .{ 1, 0.75 },
    };
}

/// An individual filament tip moves along the far rim to its nearest corner.
pub fn filamentRimPosition(edge: Edge, u: f32, collapse: f32) f32 {
    const far = farEdgePositions(edge);
    const along = std.math.clamp(u, 0, 1);
    const from = std.math.lerp(far[0], far[1], along);
    const corner = if (along < 0.5) far[0] else far[1];
    return std.math.lerp(from, corner, std.math.clamp(collapse, 0, 1));
}

/// Perimeter positions ordered by aperture endpoint.
pub fn outlineTracePositions(edge: Edge, progress: f32) [2]f32 {
    const p = std.math.clamp(progress, 0, 1);
    return switch (edge) {
        .bottom => .{ 1 - 0.25 * p, 0.25 + 0.25 * p },
        .top => .{ 0.75 + 0.25 * p, 0.5 - 0.25 * p },
        .left => .{ 0.25 - 0.25 * p, 0.5 + 0.25 * p },
        .right => .{ 0.25 * p, 0.75 - 0.25 * p },
    };
}

/// Half-width of an outline ray, logical px.
pub const outline_ray_width: f32 = 3;

/// Constant-width ray with independent shader coordinates.
fn outlineRay(m: *ribbon.Mesh, ap: Aperture, origin: Point, target: Point, opacity: f32) void {
    ray(m, ap, origin, target, opacity, outline_ray_width);
}

/// A ray `width` px either side of its line, `opacity` riding in w (10 + opacity).
pub fn ray(m: *ribbon.Mesh, ap: Aperture, origin: Point, target: Point, opacity: f32, width: f32) void {
    const dx = target[0] - origin[0];
    const dy = target[1] - origin[1];
    const len = std.math.hypot(dx, dy);
    if (len < 0.001) return;
    const nx = -dy / len * width;
    const ny = dx / len * width;
    const first: Point = .{ origin[0] - nx, origin[1] - ny };
    if (m.count > 0) {
        push(m, ap, m.vertices[m.count - 1][0..2].*, m.vertices[m.count - 1][2..4].*);
        push(m, ap, first, .{ -1, 10 + opacity });
    }
    push(m, ap, first, .{ -1, 10 + opacity });
    push(m, ap, .{ origin[0] + nx, origin[1] + ny }, .{ 1, 10 + opacity });
    push(m, ap, .{ target[0] - nx, target[1] - ny }, .{ -1, 10 + opacity });
    push(m, ap, .{ target[0] + nx, target[1] + ny }, .{ 1, 10 + opacity });
}

/// The scan line drawn over the surface, above its controls (the laser's
/// foreground effect): null without a scan, or before the outline has
/// finished. The smoke is the popup's background material now
/// (`popup_material.zig`), behind the controls.
pub fn scanOverlay(ap: Aperture, rect: Rect, look: Look, progress: f32) ?ribbon.Geometry {
    if (rect.w <= 0 or rect.h <= 0 or progress <= 0) return null;
    const depth = look.pass.scan orelse return null;
    const strength = std.math.clamp(look.pass.strength, 0, 1);
    if (look.outline_progress < 1 or strength <= 0) return null;
    var g: ribbon.Geometry = .{};
    const m = &g.mesh;
    m.edge = beam_mode;
    m.color = .{ look.color[0], look.color[1], look.color[2], std.math.clamp(look.intensity, 0, 1) };
    const core = coreColor(look.color);
    m.core_color = .{ core[0], core[1], core[2], std.math.clamp(look.haze, 0, 1) };
    m.fade = .{ std.math.clamp(progress, 0, 1) + @as(f32, if (look.sheen) 2 else 0), look.drift };
    const radius = std.math.clamp(look.radius, 0, @min(rect.w, rect.h) / 2);
    const line = scanLine(rect, radius, ap.edge, std.math.clamp(depth, 0, 1));
    outlineRay(m, ap, line[0], line[1], strength);
    g.enclose();
    return g;
}

/// One curtain or fan: `rows` rows from the feeds to the targets, each
/// reaching `aa_margin` past both edges so the shader fades the edges by
/// coverage instead of the rasterizer cutting them, carrying (u + 1 + 4 *
/// row length, offset + v). Joined to what came before by degenerate
/// triangles.
fn strip(m: *ribbon.Mesh, ap: Aperture, feed_left: Point, left_end: Point, feed_right: Point, right_end: Point, rows: usize, offset: f32) void {
    if (m.count > 0) {
        push(m, ap, m.vertices[m.count - 1][0..2].*, m.vertices[m.count - 1][2..4].*);
        push(m, ap, feed_left, .{ 1, offset });
    }
    for (0..rows + 1) |row| {
        const v: f32 = @as(f32, @floatFromInt(row)) / @as(f32, @floatFromInt(rows));
        const row_left = lerp2(feed_left, left_end, v);
        const row_right = lerp2(feed_right, right_end, v);
        const span = std.math.hypot(row_right[0] - row_left[0], row_right[1] - row_left[1]);
        const dir: Point = if (span > 0.001) .{ (row_right[0] - row_left[0]) / span, (row_right[1] - row_left[1]) / span } else edgeDirection(ap);
        const left: Point = .{ row_left[0] - dir[0] * aa_margin, row_left[1] - dir[1] * aa_margin };
        const right: Point = .{ row_right[0] + dir[0] * aa_margin, row_right[1] + dir[1] * aa_margin };
        const outside = aa_margin / @max(span, aa_margin);
        // The row's length rides along (`ribbon.vert.glsl` mode 5) so the
        // shader interpolates u straight across the trapezoid.
        const length = 4 * @floor(@max(1, span + 2 * aa_margin));
        push(m, ap, left, .{ length + 1 - outside, offset + v });
        push(m, ap, right, .{ length + 2 + outside, offset + v });
    }
}

/// Segments per rounded corner of the rim.
pub const rim_arc_steps = 3;
/// How much of the perimeter parameter s each arc spans around its middle.
pub const rim_arc_span: f32 = 0.02;

pub const RimPoint = struct { inner: Point, outer: Point, s: f32 };

/// The point `t` (0 to 1) along corner `corner`'s arc (4 wraps to the
/// first) on the rim: on the arc of `radius` around the corner's centre, and
/// `rim_width` outside it.
fn rimPoint(corners: [4]Point, inward: [4]Point, radius: f32, corner: usize, t: f32) RimPoint {
    return rimPointWidth(corners, inward, radius, corner, t, rim_width);
}

/// `rimPoint` for a rim `width` px wide.
pub fn rimPointWidth(corners: [4]Point, inward: [4]Point, radius: f32, corner: usize, t: f32, width: f32) RimPoint {
    const c = corner % 4;
    const centre: Point = .{ corners[c][0] + inward[c][0] * radius, corners[c][1] + inward[c][1] * radius };
    // Corner c's arc turns from the side before it to the side after it:
    // TL from left to up, TR from up to right, and so on (y down).
    const first = std.math.pi * (1 + 0.5 * @as(f32, @floatFromInt(c)));
    const angle = first + t * std.math.pi / 2;
    const dir: Point = .{ @cos(angle), @sin(angle) };
    return .{
        .inner = .{ centre[0] + dir[0] * radius, centre[1] + dir[1] * radius },
        .outer = .{ centre[0] + dir[0] * (radius + width), centre[1] + dir[1] * (radius + width) },
        .s = @as(f32, @floatFromInt(corner)) / 4 + (t - 0.5) * rim_arc_span,
    };
}

/// The point at perimeter position `s` on the rim's inner edge, with the
/// same s as the rim's vertices: arcs around s = corner / 4, straight sides
/// between them.
pub fn perimeterPoint(corners: [4]Point, inward: [4]Point, radius: f32, s: f32) Point {
    const s4 = (s - @floor(s)) * 4;
    const nearest = @round(s4);
    const local = s4 - nearest;
    const c: usize = @intFromFloat(nearest);
    const half = rim_arc_span * 2;
    if (@abs(local) <= half) return rimPoint(corners, inward, radius, c, local / (2 * half) + 0.5).inner;
    if (local > 0) {
        const from = rimPoint(corners, inward, radius, c, 1).inner;
        const to = rimPoint(corners, inward, radius, c + 1, 0).inner;
        return lerp2(from, to, (local - half) / (1 - 2 * half));
    }
    const from = rimPoint(corners, inward, radius, c + 3, 1).inner;
    const to = rimPoint(corners, inward, radius, c, 0).inner;
    return lerp2(from, to, (local + 1 - half) / (1 - 2 * half));
}

/// Where a pass's trace starts: the middle of the surface's far side.
pub fn traceStart(edge: Edge) f32 {
    return switch (edge) {
        .bottom => 0.125,
        .right => 0.875,
        .top => 0.625,
        .left => 0.375,
    };
}

/// How far the rounded corner cuts into a line `along` from a corner's side,
/// for a corner of `radius`.
pub fn cornerInset(radius: f32, depth_into_corner: f32) f32 {
    if (depth_into_corner <= 0 or radius <= 0) return 0;
    const dy = @min(depth_into_corner, radius);
    return radius - @sqrt(@max(0, radius * radius - dy * dy));
}

/// The scan line at `depth` (0 far edge, 1 near edge), across the surface
/// between its rounded sides: left then right for a horizontal line, top
/// then bottom for a vertical one.
pub fn scanLine(rect: Rect, radius: f32, edge: Edge, depth: f32) [2]Point {
    switch (edge) {
        .bottom, .top => {
            const y = if (edge == .bottom) rect.y + depth * rect.h else rect.y + rect.h - depth * rect.h;
            const into = @max(rect.y + radius - y, y - (rect.y + rect.h - radius));
            const inset = cornerInset(radius, into);
            return .{ .{ rect.x + inset, y }, .{ rect.x + rect.w - inset, y } };
        },
        .left, .right => {
            const x = if (edge == .right) rect.x + depth * rect.w else rect.x + rect.w - depth * rect.w;
            const into = @max(rect.x + radius - x, x - (rect.x + rect.w - radius));
            const inset = cornerInset(radius, into);
            return .{ .{ x, rect.y + inset }, .{ x, rect.y + rect.h - inset } };
        },
    }
}

/// The rim positions where the scan line at `depth` meets the surface's
/// sides, ordered for the shader's afterglow as the line moves away from
/// the trigger: first the crossing whose trail
/// (where the line has been) lies towards smaller s, then the one whose
/// trail lies towards larger s.
pub fn scanCrossings(rect: Rect, radius: f32, edge: Edge, depth: f32) [2]f32 {
    const side_span = 0.25 - rim_arc_span;
    const lo = rim_arc_span / 2;
    switch (edge) {
        .bottom, .top => {
            const y = if (edge == .bottom) rect.y + depth * rect.h else rect.y + rect.h - depth * rect.h;
            const f = std.math.clamp((y - (rect.y + radius)) / @max(1, rect.h - 2 * radius), 0, 1);
            const right = 0.25 + lo + f * side_span;
            const left = 1 - lo - f * side_span;
            // The line moves away from the trigger. Moving up (bottom edge),
            // it has been below: larger s on the right side, smaller on the
            // left. Moving down, the other way round.
            return if (edge == .bottom) .{ left, right } else .{ right, left };
        },
        .left, .right => {
            const x = if (edge == .right) rect.x + depth * rect.w else rect.x + rect.w - depth * rect.w;
            const f = std.math.clamp((x - (rect.x + radius)) / @max(1, rect.w - 2 * radius), 0, 1);
            const top = lo + f * side_span;
            const bottom = 0.75 - lo - f * side_span;
            return if (edge == .left) .{ top, bottom } else .{ bottom, top };
        },
    }
}

/// How far curtains reach past their edges to be antialiased, logical px.
pub const aa_margin: f32 = 1.5;

/// Along the emitting line, a to b.
fn edgeDirection(ap: Aperture) Point {
    const dx = ap.b[0] - ap.a[0];
    const dy = ap.b[1] - ap.a[1];
    const len = @max(0.001, std.math.hypot(dx, dy));
    return .{ dx / len, dy / len };
}

pub fn nearA(ap: Aperture, p: Point) bool {
    // Project onto the aperture's direction; the midpoint splits it.
    const dx = ap.b[0] - ap.a[0];
    const dy = ap.b[1] - ap.a[1];
    const mid: Point = .{ (ap.a[0] + ap.b[0]) / 2, (ap.a[1] + ap.b[1]) / 2 };
    return (p[0] - mid[0]) * dx + (p[1] - mid[1]) * dy < 0;
}

fn dot(a: Point, b: Point) f32 {
    return a[0] * b[0] + a[1] * b[1];
}

fn lerp2(a: Point, b: Point, t: f32) Point {
    return .{ std.math.lerp(a[0], b[0], t), std.math.lerp(a[1], b[1], t) };
}

pub fn push(m: *ribbon.Mesh, ap: Aperture, p: Point, attr: [2]f32) void {
    std.debug.assert(m.count < m.vertices.len);
    const q = ap.clip(p);
    m.vertices[m.count] = .{ q[0], q[1], attr[0], attr[1] };
    m.count += 1;
}

// ---- Window preview sizing ------------------------------------------------

pub const Preset = @import("config").types.PreviewSize;

pub const PresetSpec = struct {
    /// Box width as a fraction of the output's usable width at the 1080p reference.
    width: f32,
    /// Box aspect (width / height).
    aspect: f32,
    /// Preferred gap from the trigger at the 1080p reference, logical px.
    gap: f32,
};

pub fn presetSpec(preset: Preset) PresetSpec {
    return switch (preset) {
        .compact => .{ .width = 0.165, .aspect = 16.0 / 10.0, .gap = 46 },
        .balanced => .{ .width = 0.225, .aspect = 16.0 / 10.0, .gap = 54 },
        .detailed => .{ .width = 0.30, .aspect = 16.0 / 10.0, .gap = 60 },
        .quarter_max => .{ .width = 0.43, .aspect = 16.0 / 9.0, .gap = 66 },
    };
}

pub const reference_height: f32 = 1080;
pub const edge_margin: f32 = 16;
pub const max_width_fraction: f32 = 0.475;
pub const max_height_fraction: f32 = 0.45;
pub const max_area_fraction: f32 = 0.245;

/// Where a window preview goes: the source's aspect fitted in the preset's
/// box, uniformly capped by the output limits and the room between the
/// trigger and the output's far edge, centred on the trigger along the panel
/// and clamped to the output with `edge_margin` where it fits. `usable` is
/// the output's usable area in layout px; `bounds` the whole output.
pub fn previewRect(preset: Preset, source_w: f32, source_h: f32, trigger: Rect, edge: Edge, usable: Rect, bounds: Rect) ?Rect {
    if (source_w <= 0 or source_h <= 0 or usable.w <= 0 or usable.h <= 0) return null;
    const spec = presetSpec(preset);
    const unit = usable.h / reference_height;
    // The preset box, then the source fitted inside it.
    const box_w = spec.width * usable.w;
    const box_h = box_w / spec.aspect;
    const aspect = source_w / source_h;
    var w = @min(box_w, box_h * aspect);
    var h = w / aspect;
    // Room between the trigger and the far edge, keeping a margin.
    const vertical = edge == .bottom or edge == .top;
    const room = switch (edge) {
        .bottom => trigger.y - bounds.y - edge_margin,
        .top => bounds.y + bounds.h - (trigger.y + trigger.h) - edge_margin,
        .right => trigger.x - bounds.x - edge_margin,
        .left => bounds.x + bounds.w - (trigger.x + trigger.w) - edge_margin,
    };
    if (room <= 2) return null;
    const across = if (vertical) usable.w - 2 * edge_margin else usable.h - 2 * edge_margin;
    var factor: f32 = 1;
    factor = @min(factor, max_width_fraction * bounds.w / w);
    factor = @min(factor, max_height_fraction * bounds.h / h);
    factor = @min(factor, @sqrt(max_area_fraction * bounds.w * bounds.h / (w * h)));
    factor = @min(factor, (if (vertical) room else across) / h);
    factor = @min(factor, (if (vertical) across else room) / w);
    if (factor <= 0) return null;
    w *= factor;
    h *= factor;
    // A gap where there is room for it, else as much as there is.
    const along_room = if (vertical) room - h else room - w;
    const gap = std.math.clamp(spec.gap * unit, 0, @max(0, along_room));
    const center_x = trigger.x + trigger.w / 2;
    const center_y = trigger.y + trigger.h / 2;
    var x: f32 = undefined;
    var y: f32 = undefined;
    switch (edge) {
        .bottom => y = trigger.y - gap - h,
        .top => y = trigger.y + trigger.h + gap,
        .right => x = trigger.x - gap - w,
        .left => x = trigger.x + trigger.w + gap,
    }
    if (vertical) {
        x = clampSpan(center_x - w / 2, w, bounds.x, bounds.w);
    } else {
        y = clampSpan(center_y - h / 2, h, bounds.y, bounds.h);
    }
    return .{ .x = x, .y = y, .w = w, .h = h };
}

/// Start of a span of `len` kept inside [lo, lo + size], `edge_margin` in where it fits.
fn clampSpan(start: f32, len: f32, lo: f32, size: f32) f32 {
    const margin = @min(edge_margin, @max(0, (size - len) / 2));
    return std.math.clamp(start, lo + margin, @max(lo + margin, lo + size - margin - len));
}

test {
    _ = @import("laser_tests.zig");
    _ = @import("laser_motion.zig");
    _ = @import("popup_material.zig");
    _ = @import("laser_focus.zig");
}
