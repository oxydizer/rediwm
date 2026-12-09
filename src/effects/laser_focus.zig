//! Widget projection's animation (`laser.focusBeam` draws it): which control
//! the laser lights, how strongly, and where the beams are while they move
//! from one control to the next. Pure: targets and times in, what to draw out.
//!
//! The beams ease in on a newly hovered control, glide to the next one, and
//! retract when the pointer leaves every eligible control. The outline only
//! shows on a control the beams have reached, never in between.
const std = @import("std");
const laser = @import("laser.zig");
const ribbon = @import("ribbon.zig");

/// A control by value, in layout px: never a widget pointer.
pub const Target = struct {
    /// Tells controls apart; never dereferenced.
    id: u64,
    rect: laser.Rect,
    radius: f32,

    pub fn eql(a: Target, b: Target) bool {
        return a.id == b.id and a.rect.eql(b.rect) and a.radius == b.radius;
    }
};

pub const Timing = struct {
    in_ms: u32 = 140,
    move_ms: u32 = 160,
    out_ms: u32 = 180,

    /// Reduced motion or animations off: every change jumps.
    pub const instant: Timing = .{ .in_ms = 0, .move_ms = 0, .out_ms = 0 };
};

/// What to draw now.
pub const Shown = struct {
    rect: laser.Rect,
    radius: f32,
    /// Eased beam strength, 0 to 1.
    strength: f32,
    /// The outline's strength: the beam's once it has reached the control,
    /// none while it glides between two.
    outline: f32,
};

pub const Focus = struct {
    /// The control it lights or heads for; kept while it retracts.
    target: ?Target = null,
    /// Whether the pointer is still on `target`.
    held: bool = false,
    /// Where a glide started.
    from: laser.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    from_radius: f32 = 0,
    /// 0 to 1 from `from` to `target`.
    glide: laser.Motion = .{ .from = 1, .to = 1 },
    strength: laser.Motion = .{},

    /// Light `target` (null: nothing eligible under the pointer).
    pub fn aim(self: *Focus, target: ?Target, now_ms: i64, timing: Timing) void {
        const next = target orelse {
            if (self.held) self.strength.retarget(now_ms, 0, timing.out_ms);
            self.held = false;
            return;
        };
        if (self.target) |current| if (current.id == next.id) {
            // The same control, perhaps moved or resized (scroll, relayout):
            // follow it where it is; a glide in flight lands there.
            self.target = next;
            if (!self.held) self.strength.retarget(now_ms, 1, timing.in_ms);
            self.held = true;
            return;
        };
        const visible = self.strength.time(now_ms) > 0;
        if (visible) {
            // Glide from wherever the beams are now.
            const at = self.shown(now_ms).?;
            self.from = at.rect;
            self.from_radius = at.radius;
            self.glide = .{ .from = 0, .to = 0 };
            self.glide.retarget(now_ms, 1, timing.move_ms);
        } else {
            self.from = next.rect;
            self.from_radius = next.radius;
            self.glide = .{ .from = 1, .to = 1 };
        }
        self.target = next;
        self.held = true;
        self.strength.retarget(now_ms, 1, timing.in_ms);
    }

    /// Drop it at once (opening, closing, a drag): no retraction.
    pub fn clear(self: *Focus) void {
        self.* = .{};
    }

    pub fn settled(self: *const Focus, now_ms: i64) bool {
        return self.strength.settled(now_ms) and self.glide.settled(now_ms);
    }

    /// What shows now, or null for nothing.
    pub fn shown(self: *const Focus, now_ms: i64) ?Shown {
        const target = self.target orelse return null;
        const strength = self.strength.progress(now_ms);
        if (strength <= 0) return null;
        const t = self.glide.progress(now_ms);
        const arrived = self.glide.settled(now_ms);
        return .{
            .rect = if (arrived) target.rect else .{
                .x = std.math.lerp(self.from.x, target.rect.x, t),
                .y = std.math.lerp(self.from.y, target.rect.y, t),
                .w = std.math.lerp(self.from.w, target.rect.w, t),
                .h = std.math.lerp(self.from.h, target.rect.h, t),
            },
            .radius = if (arrived) target.radius else std.math.lerp(self.from_radius, target.radius, t),
            .strength = strength,
            .outline = if (arrived) strength else 0,
        };
    }
};

// ---- Geometry ---------------------------------------------------------------
//
// Relative opacities are tuning targets, not fixed shader constants: the
// beam's intensity and the shader's curves scale them all.

/// The four corner rays.
pub const ray_opacity: f32 = 0.2;
/// The fainter filaments converging on the perimeter.
pub const filament_opacity: f32 = 0.065;
/// What is left of the diffuse curtains (the shader's curtain light times
/// this, through `Mesh.collapse`): about 3 % at full strength.
pub const curtain_light: f32 = 0.06;
/// The outline's alpha at full strength.
pub const outline_opacity: f32 = 0.35;
/// Half-width of a corner ray or filament, logical px: fine lines.
pub const ray_width: f32 = 1.25;
pub const filament_count = 6;
/// How far the outline's glow reaches outside the control, logical px.
pub const outline_width: f32 = 3;

pub const Look = struct {
    shown: Shown,
    /// Straight RGB of the beam.
    color: [3]f32,
    intensity: f32 = 1,
    drift: f32 = 0,
};

/// The beams onto a control, drawn behind the controls: four fine rays from
/// the aperture's ends to its corners (each from the nearer end), fainter
/// filaments converging on its perimeter and extremely faint curtains. No
/// fill: nothing covers the control itself. Null when nothing shows.
pub fn beam(ap: laser.Aperture, look: Look) ?ribbon.Geometry {
    const rect = look.shown.rect;
    const strength = std.math.clamp(look.shown.strength, 0, 1);
    if (rect.w <= 0 or rect.h <= 0 or strength <= 0) return null;
    var g: ribbon.Geometry = .{};
    const m = &g.mesh;
    meshLook(m, look);
    // Curtains: the shader's curtain light, collapsed to a trace of itself.
    m.collapse = 1 - curtain_light * strength;
    const corners = laser.cornersOf(rect);
    const radius = std.math.clamp(look.shown.radius, 0, @min(rect.w, rect.h) / 2);
    laser.curtains(m, ap, rect, corners, laser.inward_dirs, radius);
    for (corners, laser.inward_dirs) |corner, inward| {
        const tip = laser.cornerTip(corner, inward, radius);
        laser.ray(m, ap, if (laser.nearA(ap, corner)) ap.a else ap.b, tip, ray_opacity * strength, ray_width);
    }
    for (0..filament_count) |i| {
        // Around the perimeter, between the corners.
        const s = (@as(f32, @floatFromInt(i)) + 0.5) / filament_count;
        const target = laser.perimeterPoint(corners, laser.inward_dirs, radius, s);
        laser.ray(m, ap, if (laser.nearA(ap, target)) ap.a else ap.b, target, filament_opacity * strength, ray_width);
    }
    g.enclose();
    return g;
}

/// A thin accent outline just outside the control, following its rounded
/// corners with a glint on each: the one part drawn above the controls.
/// Null until the beams have reached the control.
pub fn outline(ap: laser.Aperture, look: Look) ?ribbon.Geometry {
    const rect = look.shown.rect;
    const strength = std.math.clamp(look.shown.outline, 0, 1);
    if (rect.w <= 0 or rect.h <= 0 or strength <= 0) return null;
    var g: ribbon.Geometry = .{};
    const m = &g.mesh;
    meshLook(m, look);
    m.color[3] = std.math.clamp(look.intensity, 0, 1) * outline_opacity * strength;
    const corners = laser.cornersOf(rect);
    const radius = std.math.clamp(look.shown.radius, 0, @min(rect.w, rect.h) / 2);
    for (0..4 * (laser.rim_arc_steps + 1) + 1) |n| {
        const t = @as(f32, @floatFromInt(n % (laser.rim_arc_steps + 1))) / laser.rim_arc_steps;
        const point = laser.rimPointWidth(corners, laser.inward_dirs, radius, n / (laser.rim_arc_steps + 1), t, outline_width);
        laser.push(m, ap, point.inner, .{ point.s, 2 });
        laser.push(m, ap, point.outer, .{ point.s, 3 });
    }
    g.enclose();
    return g;
}

fn meshLook(m: *ribbon.Mesh, look: Look) void {
    m.edge = laser.beam_mode;
    m.color = .{ look.color[0], look.color[1], look.color[2], std.math.clamp(look.intensity, 0, 1) };
    const core = laser.coreColor(look.color);
    // No smoke and no sheen: the beams only.
    m.core_color = .{ core[0], core[1], core[2], 0 };
    m.fade = .{ 1, look.drift };
    m.motion = .{ -1, -1, -1, 0 };
}

test {
    _ = @import("laser_focus_tests.zig");
}
