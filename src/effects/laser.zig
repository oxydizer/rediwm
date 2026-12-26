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
/// the trigger, at full size, growing toward the far edge.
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
    outline_phase: ?f32 = null,
    /// Relative intensity of the moving dot alone (not the static rim).
    outline_strength: f32 = 1,
    /// Enable the emitter smoke; the rim remains independent.
    beams: bool = true,
    /// Straight RGB of the smoke and, unless set separately, the rim.
    color: [3]f32,
    rim_color: ?[3]f32 = null,
    intensity: f32 = 1,
    haze: f32 = 1,
    sheen: bool = true,
    /// Corner radius of the surface as shown, in logical px.
    radius: f32 = 0,
    /// Drift angle in radians, wrapped at 2 pi by the caller (the shader is periodic in it).
    drift: f32 = 0,
};

/// A rect's corners clockwise from the top-left, and the direction into it
/// from each.
pub fn cornersOf(rect: Rect) [4]Point {
    return .{ .{ rect.x, rect.y }, .{ rect.x + rect.w, rect.y }, .{ rect.x + rect.w, rect.y + rect.h }, .{ rect.x, rect.y + rect.h } };
}
pub const inward_dirs = [4]Point{ .{ 1, 1 }, .{ -1, 1 }, .{ -1, -1 }, .{ 1, -1 } };

/// The lighter core color the rays and rim mix toward.
pub fn coreColor(rgb: [3]f32) [3]f32 {
    return .{ std.math.lerp(rgb[0], 1, 0.6), std.math.lerp(rgb[1], 1, 0.55), std.math.lerp(rgb[2], 1, 0.45) };
}

/// Opening projection: smoke behind the surface, and a separate rim trace.
pub fn beam(ap: Aperture, rect: Rect, look: Look, progress: f32) ?ribbon.Geometry {
    if (rect.w <= 0 or rect.h <= 0 or progress <= 0) return null;
    var g: ribbon.Geometry = .{};
    const m = &g.mesh;
    setLight(m, look.color, look.rim_color orelse look.color, look.intensity, if (look.beams) look.haze else 0, progress, look.drift);
    if (look.sheen) m.fade[0] += 2;
    const corners = cornersOf(rect);
    const radius = std.math.clamp(look.radius, 0, @min(rect.w, rect.h) / 2);
    if (m.core_color[3] > 0) {
        curtains(m, ap, rect, corners, radius);
    }

    if (look.outline_phase) |phase| {
        // Wrap the dot's position, not its opacity, so it never blinks
        // at the seam. No mesh links the outline to the emitter.
        m.motion[2] = @mod(traceStart(ap.edge) + phase, 1);
        m.motion[3] = 0.65 * std.math.clamp(look.outline_strength, 0, 1.4);
    }

    // The outer rim has its own rows; its color is independent of smoke.
    const width = rim_width;
    const start = rimPointWidth(corners, inward_dirs, radius, 0, 0, width);
    if (m.count > 0) {
        push(m, ap, m.vertices[m.count - 1][0..2].*, m.vertices[m.count - 1][2..4].*);
        push(m, ap, start.inner, .{ start.s, 8 });
    }
    for (0..4 * (rim_arc_steps + 1) + 1) |n| {
        const t = @as(f32, @floatFromInt(n % (rim_arc_steps + 1))) / rim_arc_steps;
        const point = rimPointWidth(corners, inward_dirs, radius, n / (rim_arc_steps + 1), t, width);
        push(m, ap, point.inner, .{ point.s, 8 });
        push(m, ap, point.outer, .{ point.s, 9 });
    }
    g.enclose();
    return g;
}

pub fn midpoint(ap: Aperture) Point {
    return .{ (ap.a[0] + ap.b[0]) / 2, (ap.a[1] + ap.b[1]) / 2 };
}

/// Smoke alone, behind the hovered control. The outline is a separate node.
pub fn smoke(ap: Aperture, rect: Rect, radius: f32, color: [3]f32, density: f32, drift: f32) ?ribbon.Geometry {
    if (rect.w <= 0 or rect.h <= 0 or density <= 0) return null;
    var g: ribbon.Geometry = .{};
    setLight(&g.mesh, color, color, 0, density, 1, drift);
    curtains(&g.mesh, ap, rect, cornersOf(rect), std.math.clamp(radius, 0, @min(rect.w, rect.h) / 2));
    if (g.mesh.count == 0) return null;
    g.enclose();
    return g;
}

fn setLight(m: *ribbon.Mesh, color: [3]f32, rim: [3]f32, intensity: f32, haze: f32, progress: f32, drift: f32) void {
    m.edge = beam_mode;
    m.color = .{ rim[0], rim[1], rim[2], std.math.clamp(intensity, 0, 1) };
    // Keep the smoke's original tint when its rim uses a different color.
    const core = coreColor(color);
    m.core_color = .{
        std.math.lerp(color[0], core[0], 0.32),
        std.math.lerp(color[1], core[1], 0.32),
        std.math.lerp(color[2], core[2], 0.32),
        std.math.clamp(haze, 0, 1),
    };
    m.fade = .{ std.math.clamp(progress, 0, 1), drift };
}

/// Smoke sheets fan out from one point. Skip sides hidden by the surface.
fn curtains(m: *ribbon.Mesh, ap: Aperture, rect: Rect, corners: [4]Point, radius: f32) void {
    const origin = midpoint(ap);
    var tips: [4]Point = undefined;
    for (corners, inward_dirs, 0..) |corner, inward, i| tips[i] = cornerTip(corner, inward, radius);
    const axis = edgeDirection(ap);
    const center: Point = .{ rect.x + rect.w / 2, rect.y + rect.h / 2 };
    for (0..4) |i| {
        const j = (i + 1) % 4;
        const across = @abs(dot(corners[j], axis) - dot(corners[i], axis)) < 0.5;
        if (across) {
            const along = dot(origin, axis) - dot(corners[i], axis);
            if (along * (dot(center, axis) - dot(corners[i], axis)) >= 0) continue;
        }
        strip(m, ap, origin, tips[i], origin, tips[j], curtain_rows, 0);
    }
}

/// The middle of a rounded corner's arc: where rays end, not on the square
/// corner outside the surface.
pub fn cornerTip(corner: Point, inward: Point, radius: f32) Point {
    const inset = radius * (1 - std.math.sqrt1_2);
    return .{ corner[0] + inward[0] * inset, corner[1] + inward[1] * inset };
}

/// Worst case: four smoke strips and a rounded rim.
pub const max_beam_vertices = 4 * (2 * (curtain_rows + 1) + 2) + 2 * (4 * (rim_arc_steps + 1) + 1) + 2;
comptime {
    std.debug.assert(max_beam_vertices <= @typeInfo(@FieldType(ribbon.Mesh, "vertices")).array.len);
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
/// first) on the rim: on the arc of `radius` around the corner's center, and
/// `rim_width` outside it.
fn rimPoint(corners: [4]Point, inward: [4]Point, radius: f32, corner: usize, t: f32) RimPoint {
    return rimPointWidth(corners, inward, radius, corner, t, rim_width);
}

/// `rimPoint` for a rim `width` px wide.
pub fn rimPointWidth(corners: [4]Point, inward: [4]Point, radius: f32, corner: usize, t: f32, width: f32) RimPoint {
    const c = corner % 4;
    const center: Point = .{ corners[c][0] + inward[c][0] * radius, corners[c][1] + inward[c][1] * radius };
    // Corner c's arc turns from the side before it to the side after it:
    // TL from left to up, TR from up to right, and so on (y down).
    const first = std.math.pi * (1 + 0.5 * @as(f32, @floatFromInt(c)));
    const angle = first + t * std.math.pi / 2;
    const dir: Point = .{ @cos(angle), @sin(angle) };
    return .{
        .inner = .{ center[0] + dir[0] * radius, center[1] + dir[1] * radius },
        .outer = .{ center[0] + dir[0] * (radius + width), center[1] + dir[1] * (radius + width) },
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

/// How far curtains reach past their edges to be antialiased, logical px.
pub const aa_margin: f32 = 1.5;

/// Along the emitting line, a to b.
fn edgeDirection(ap: Aperture) Point {
    const dx = ap.b[0] - ap.a[0];
    const dy = ap.b[1] - ap.a[1];
    const len = @max(0.001, std.math.hypot(dx, dy));
    return .{ dx / len, dy / len };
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
/// trigger and the output's far edge, centered on the trigger along the panel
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
    _ = @import("popup_material.zig");
    _ = @import("laser_focus.zig");
}
