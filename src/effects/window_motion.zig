//! Transient presentation only. Sample the unmodified frame so a rebounding
//! neighbor cannot start another collision or feed its own wake.
const std = @import("std");
const anim = @import("ui").anim;
const Top = @import("../Toplevel.zig");
const Server = @import("../Server.zig");
const projection = @import("../projection.zig");
const Self = @This();

const Point = @import("../geometry.zig").Vec2;
const ripple_limit = 6;
const ripple_delay_ms = 58;
const attenuation = 0.68;
const Impact = struct { start: i64, strength: f64, vertical: bool };
const Trail = @import("ghost_trails.zig");
const MoveSmoke = @import("move_smoke.zig");
smoke: ?MoveSmoke = null,
opening: bool = false,
trail: ?Trail = null,
last_displacement_ms: i64 = 0,
previous: ?Point = null,
sample_ms: i64 = 0,
impact: ?Impact = null,
cloth: Cloth = .{},
vertical: bool = false,
applied: bool = false,
liquid: bool = false,
shift: [2]i32 = .{ 0, 0 },

fn allowed(server: *Server) bool {
    return !server.greeter_mode and server.locker == null and anim.enabled() and !anim.reducedMotion() and anim.speed() > 0;
}

pub fn reset(top: *Top) void {
    MoveSmoke.clear(top);
    Trail.clear(top);
    if (top.motion_fx.liquid) _ = projection.setLiquid(&top.frame_tree.node, null);
    if (top.motion_fx.applied) _ = projection.setTreeMotion(&top.frame_tree.node, 1, 1, null, 0, 0, false);
    top.motion_fx = .{};
}

fn position(top: *Top, now: i64) Point {
    return .{ .x = @floatFromInt(top.visualX(now)), .y = @floatFromInt(top.visualY(now)) };
}

pub fn grabbed(top: *Top) void {
    const config = top.server.config.compositor;
    Trail.clear(top);
    if (!config.move_smoke and !config.ghost_trails and !config.liquid_collisions and !config.underwater and !config.window_cloth) return;
    const now = anim.nowMs();
    top.motion_fx.previous = position(top, now);
    top.motion_fx.sample_ms = now;
    top.motion_fx.last_displacement_ms = now;
}

fn extent(top: *Top, vertical: bool) f64 {
    return @as(f64, @floatFromInt(if (vertical) top.chrome_height else top.chrome_width)) * top.worldScale();
}

fn axis(point: Point, vertical: bool) f64 {
    return if (vertical) point.y else point.x;
}

// Sweep the leading edge, including a fast drag that crosses a whole window
// between frames. A ripple can bridge a gutter but not empty desktop space.
fn collide(top: *Top, previous: Point, delta: Point, now: i64) void {
    const vertical = @abs(delta.y) > @abs(delta.x);
    const travel = axis(delta, vertical);
    const sign: f64 = if (travel > 0) 1 else -1;
    var current = top;
    var origin = previous;
    var reach = @abs(travel);
    var strength = sign * std.math.clamp(reach / 42, 0.34, 1);
    for (0..ripple_limit) |step| {
        const edge = axis(origin, vertical) + if (sign > 0) extent(current, vertical) else 0;
        const cross = axis(origin, !vertical);
        var closest: ?*Top = null;
        var iterator = top.server.world.toplevels.iterator(.forward);
        while (iterator.next()) |other| {
            if (other == top or other == current or other.workspace_id != top.workspace_id or !other.frame_tree.node.enabled or
                other.closing or other.minimized or other.isFullscreen() or other.isMaximized()) continue;
            const at = position(other, now);
            const side = axis(at, !vertical);
            if (side >= cross + extent(current, !vertical) or side + extent(other, !vertical) <= cross) continue;
            const near = axis(at, vertical) + if (sign < 0) extent(other, vertical) else 0;
            const gap = (near - edge) * sign;
            if (gap < 0 or gap > reach) continue;
            closest = other;
            reach = gap;
        }
        const next = closest orelse break;
        if (step == 0) top.motion_fx.impact = .{ .start = now, .strength = -strength, .vertical = vertical };
        next.motion_fx.impact = .{ .start = now + @as(i64, @intCast(step)) * ripple_delay_ms, .strength = strength, .vertical = vertical };
        strength *= attenuation;
        reach = 64;
        current = next;
        origin = position(next, now);
    }
}

fn wake(top: *Top, previous: Point, delta: Point, now: i64) void {
    const world = &top.server.world;
    const zone = @import("../hybrid_zones.zig").forWindow(top);
    const zoom = if (zone) |view| view.scale else world.camera.zoom();
    const lift = top.dragLiftOffset();
    const x = previous.x + @as(f64, @floatFromInt(top.rail.dx - lift.x));
    const y = previous.y + @as(f64, @floatFromInt(top.rail.dy - lift.y));
    const origin = if (zone) |view| view.display(x, y) else world.toLayout(x, y);
    const scale = zoom * top.worldScale() * top.drag_lift_value;
    const width = @as(f64, @floatFromInt(top.chrome_width)) * scale;
    const height = @as(f64, @floatFromInt(top.chrome_height)) * scale;
    const travel = @sqrt(delta.x * delta.x + delta.y * delta.y) * zoom;
    const home = @import("../workspaces.zig").outputFor(top);
    var outputs = top.server.outputs.iterator(.forward);
    while (outputs.next()) |output| {
        if (home != null and home != output) continue;
        @import("../output/wallpaper.zig").ripple(output, .{
            .start = now,
            .x = origin.x + width / 2,
            .y = origin.y + height / 2,
            .half_width = width / 2,
            .half_height = height / 2,
            .radius = @min(top.cornerRadius() * scale, @min(width, height) / 2),
            .strength = @floatCast(@min(18, 9 + travel * 0.45)),
        });
    }
}

const Cloth = struct {
    offsets: projection.ClothOffsets = @splat(0),
    velocities: projection.ClothOffsets = @splat(0),
    peak: f32 = 0,
    active: bool = false,

    fn step(self: *Cloth, travel: f32, dt: f64) void {
        self.active = false;
        self.peak = 0;
        for (&self.offsets, &self.velocities, 1..) |*offset, *velocity, i| {
            // The pinned end follows promptly. Progressively softer springs
            // let a turn travel down the fabric instead of rotating one curve.
            const distance = @as(f32, @floatFromInt(i)) / self.offsets.len;
            const weight = distance * distance * (3 - 2 * distance);
            const frequency = 58 - 35 * distance;
            const limit = 36 * weight;
            const displaced = std.math.clamp(offset.* - travel * 0.60 * weight, -limit, limit);
            const spring = anim.springEval(displaced, 0, velocity.*, .{
                .stiffness = frequency * frequency,
                .damping_ratio = 0.50,
            }).?;
            offset.* = @floatCast(std.math.clamp(anim.springOscillate(spring, dt), -limit, limit));
            velocity.* = @floatCast(anim.springVelocityAt(spring, dt));
            if (@abs(offset.*) < 0.25 and @abs(velocity.*) < 6) {
                offset.* = 0;
                velocity.* = 0;
            } else {
                self.peak = @max(self.peak, @abs(offset.*));
                self.active = true;
            }
        }
    }
};

pub fn tick(top: *Top, now: i64) bool {
    const self = &top.motion_fx;
    const server = top.server;
    const config = &server.config.compositor;
    if (!self.opening and !config.move_smoke and self.smoke == null and !config.ghost_trails and self.trail == null and !config.liquid_collisions and !config.window_cloth and !config.underwater and self.previous == null and !self.applied and self.impact == null) return false;
    if (!allowed(server) or top.minimized or top.closing or top.isFullscreen() or top.chrome_width <= 0 or top.chrome_height <= 0 or (!top.frame_tree.node.enabled and self.impact == null)) {
        reset(top);
        return false;
    }
    const moving = server.input.cursor_mode == .move and server.input.grabbed_toplevel == top;
    const at = position(top, now);
    const previous = self.previous orelse at;
    const delta = Point{ .x = at.x - previous.x, .y = at.y - previous.y };
    const elapsed = std.math.clamp(now - self.sample_ms, 0, 40);
    const trailing = if ((config.ghost_trails and moving) or self.trail != null)
        Trail.tick(top, now, moving, previous, delta)
    else
        false;
    const billowing = if (self.opening or (config.move_smoke and moving) or self.smoke != null)
        MoveSmoke.tick(top, now, moving, delta)
    else
        false;
    self.sample_ms = now;
    self.previous = if (moving or config.underwater) at else null;
    if (@max(@abs(delta.x), @abs(delta.y)) >= 1) {
        if (config.underwater) wake(top, previous, delta, now);
        if (moving and config.liquid_collisions) collide(top, previous, delta, now);
    }
    if (!config.window_cloth) {
        self.cloth = .{};
    } else if (moving or self.cloth.active) {
        if (moving and (delta.x != 0 or delta.y != 0) and
            (self.cloth.peak < 1 or @abs(axis(delta, !self.vertical)) > self.cloth.peak * 2))
        {
            const vertical = @abs(delta.y) > @abs(delta.x);
            if (vertical != self.vertical) self.cloth = .{};
            self.vertical = vertical;
        }
        self.cloth.step(if (moving) @floatCast(axis(delta, self.vertical)) else 0, @as(f64, @floatFromInt(elapsed)) * anim.speed() / 1000);
    }
    self.shift = .{ 0, 0 };
    var sx: f64 = 1;
    var sy: f64 = 1;
    if (!config.liquid_collisions) self.impact = null;
    if (self.impact) |impact| {
        const age = @as(f64, @floatFromInt(now - impact.start)) * anim.speed() / 1000;
        if (age >= 0.43) {
            self.impact = null;
        } else if (age >= 0) {
            const squeeze = @abs(impact.strength) * 0.135 * @sin(27 * age) * @exp(-10 * age);
            if (impact.strength > 0) self.shift[@intFromBool(impact.vertical)] = @intFromFloat(@round(squeeze * extent(top, impact.vertical)));
            sx = if (impact.vertical) 1 + squeeze * 0.4 else 1 - squeeze;
            sy = if (impact.vertical) 1 - squeeze else 1 + squeeze * 0.4;
        }
    }
    const flow = if (config.liquid_collisions and !moving and self.impact == null and !self.cloth.active)
        @import("scroll_liquid.zig").deformation(top)
    else
        null;
    if (flow != null or self.liquid) {
        _ = projection.setLiquid(&top.frame_tree.node, if (flow) |*value| value else null);
        self.liquid = flow != null;
    }
    const active = self.impact != null or self.cloth.active or self.liquid;
    if (active or self.applied) {
        const anchor = top.drag_lift_anchor;
        const length: f64 = @floatFromInt(if (self.vertical) top.chrome_width else top.chrome_height);
        const pin = std.math.clamp(if (self.vertical) anchor.x else anchor.y, 0, length);
        _ = projection.setTreeMotion(&top.frame_tree.node, sx, sy, if (self.cloth.active) &self.cloth.offsets else null, pin, @max(pin, length - pin), self.vertical);
        self.applied = active;
    }
    return active or trailing or billowing;
}
