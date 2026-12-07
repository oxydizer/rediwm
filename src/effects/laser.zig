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

/// Integer box for a scene node at `rect`: edges rounded, never empty.
pub fn snap(rect: Rect) [4]i32 {
    const x0: i32 = @intFromFloat(@round(rect.x));
    const y0: i32 = @intFromFloat(@round(rect.y));
    const x1: i32 = @intFromFloat(@round(rect.x + rect.w));
    const y1: i32 = @intFromFloat(@round(rect.y + rect.h));
    return .{ x0, y0, @max(1, x1 - x0), @max(1, y1 - y0) };
}

/// Extra distance a projected popup keeps from its trigger, at the 1080p
/// reference, so the beam shows between them; less where there is no room.
pub const popup_gap: f32 = 40;

/// `final` moved away from the emitting edge by up to `popup_gap` (scaled to
/// the output), without leaving `bounds` minus `edge_margin`.
pub fn lift(final: Rect, edge: Edge, bounds: Rect) Rect {
    const gap = popup_gap * bounds.h / reference_height;
    var r = final;
    switch (edge) {
        .bottom => r.y -= std.math.clamp(final.y - (bounds.y + edge_margin), 0, gap),
        .top => r.y += std.math.clamp(bounds.y + bounds.h - edge_margin - (final.y + final.h), 0, gap),
        .right => r.x -= std.math.clamp(final.x - (bounds.x + edge_margin), 0, gap),
        .left => r.x += std.math.clamp(bounds.x + bounds.w - edge_margin - (final.x + final.w), 0, gap),
    }
    return r;
}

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
    /// Straight RGB of the beam.
    color: [3]f32,
    intensity: f32 = 1,
    haze: f32 = 1,
    sheen: bool = true,
    /// Drift angle in radians, wrapped at 2 pi by the caller (the shader is periodic in it).
    drift: f32 = 0,
};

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
    // Each corner is fed by the aperture end on its side of the beam's axis.
    var feed: [4]Point = undefined;
    for (corners, 0..) |corner, i| feed[i] = if (nearA(ap, corner)) ap.a else ap.b;
    const axis = edgeDirection(ap);
    const center: Point = .{ rect.x + rect.w / 2, rect.y + rect.h / 2 };
    for (0..4) |side| {
        const i = side;
        const j = (side + 1) % 4;
        // A side fed by one aperture end that lies within the surface's span
        // is a sliver behind the surface on the front curtain's edge: skip it.
        const across = @abs(dot(corners[j], axis) - dot(corners[i], axis)) < 0.5;
        if (across and std.meta.eql(feed[i], feed[j])) {
            const along = dot(feed[i], axis) - dot(corners[i], axis);
            if (along * (dot(center, axis) - dot(corners[i], axis)) >= 0) continue;
        }
        if (m.count > 0) {
            // Degenerate joins between strips.
            push(m, ap, m.vertices[m.count - 1][0..2].*, m.vertices[m.count - 1][2..4].*);
            push(m, ap, feed[i], .{ 1, 0 });
        }
        for (0..curtain_rows + 1) |row| {
            const v: f32 = @as(f32, @floatFromInt(row)) / curtain_rows;
            const row_left = lerp2(feed[i], corners[i], v);
            const row_right = lerp2(feed[j], corners[j], v);
            // Each row reaches `aa_margin` past both edges, so the edges
            // are faded by coverage instead of cut by the rasterizer.
            const span = std.math.hypot(row_right[0] - row_left[0], row_right[1] - row_left[1]);
            const dir: Point = if (span > 0.001) .{ (row_right[0] - row_left[0]) / span, (row_right[1] - row_left[1]) / span } else edgeDirection(ap);
            const left: Point = .{ row_left[0] - dir[0] * aa_margin, row_left[1] - dir[1] * aa_margin };
            const right: Point = .{ row_right[0] + dir[0] * aa_margin, row_right[1] + dir[1] * aa_margin };
            const outside = aa_margin / @max(span, aa_margin);
            // The row's length rides along (`ribbon.vert.glsl` mode 5) so
            // the shader interpolates u straight across the trapezoid.
            const length = 4 * @floor(@max(1, span + 2 * aa_margin));
            push(m, ap, left, .{ length + 1 - outside, v });
            push(m, ap, right, .{ length + 2 + outside, v });
        }
    }
    // The rim: a mitred band just outside the surface, closing on its start.
    const out = [4]Point{ .{ -1, -1 }, .{ 1, -1 }, .{ 1, 1 }, .{ -1, 1 } };
    const first_inner = corners[0];
    push(m, ap, m.vertices[m.count - 1][0..2].*, m.vertices[m.count - 1][2..4].*);
    push(m, ap, first_inner, .{ 0, 2 });
    for (0..5) |k| {
        const c = k % 4;
        const s: f32 = @as(f32, @floatFromInt(k)) / 4;
        push(m, ap, corners[c], .{ s, 2 });
        push(m, ap, .{ corners[c][0] + out[c][0] * rim_width, corners[c][1] + out[c][1] * rim_width }, .{ s, 3 });
    }
    g.enclose();
    return g;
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

fn nearA(ap: Aperture, p: Point) bool {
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

fn push(m: *ribbon.Mesh, ap: Aperture, p: Point, attr: [2]f32) void {
    if (m.count >= m.vertices.len) return;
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
}
