//! Only the rendered body follows the pointer with inertia. All knots are
//! stored in layout pixels so a reversal cannot drag the old wake along.
const std = @import("std");
const anim = @import("ui").anim;
const Top = @import("../Toplevel.zig");
const Point = @import("../geometry.zig").Vec2;
const smoke = @import("smoke.zig");
const Vec = smoke.Vec;
const pair = smoke.pair;
const both = smoke.both;
const Self = @This();

const Knot = struct { at: Vec, velocity: Vec, born: f32, strength: f32 };
cloud: smoke.Cloud,
kind: enum { drag, open, gather } = .drag,
source: ?smoke.Frame = null,
capturing: bool = false,
refreshed: bool = false,
body: Vec,
velocity: Vec = @splat(0),
knots: [smoke.trail_count - 1]Knot = undefined,
count: usize = 0,
last_ms: i64,
time: f32 = 0,
next: f32 = 0,
speed: f32 = 0,
amount: f32 = 0,
last_motion: f32 = 0,
peak: f32 = 0,

pub fn clear(top: *Top) void {
    if (top.motion_fx.smoke) |*self| self.cloud.tree.node.destroy();
    top.motion_fx.smoke = null;
}

fn length(v: Vec) f32 {
    return @sqrt(@reduce(.Add, v * v));
}

fn advance(self: *Self, goal: Vec, dt: f32, follow: f32) void {
    // Exact critically damped response with carried velocity, including
    // through a reversal.
    const rate = 2 / follow;
    const offset = self.body - goal;
    const slope = self.velocity + offset * both(rate);
    const decay = both(@exp(-rate * dt));
    self.body = goal + (offset + slope * both(dt)) * decay;
    self.velocity = (self.velocity - slope * both(rate * dt)) * decay;
}

fn wake(self: *Self, prev: Vec, dt: f32, lifetime: f32, span: f32) void {
    const interval = lifetime / self.knots.len;
    self.next = @max(self.next, self.time - lifetime);
    while (self.next <= self.time) : (self.next += interval) {
        if (self.amount < 0.14 or self.time - self.last_motion > 90) continue;
        const t = std.math.clamp(1 - (self.time - self.next) / @max(dt, 1), 0, 1);
        self.count = @min(self.count + 1, self.knots.len);
        std.mem.copyBackwards(Knot, self.knots[1..self.count], self.knots[0 .. self.count - 1]);
        self.knots[0] = .{ .at = prev + (self.body - prev) * both(t), .born = self.next, .velocity = self.velocity, .strength = self.amount };
    }
    const path = self.cloud.data[5..];
    @memset(path, @splat(0));
    path[0] = .{ self.body[0], self.body[1], span * 0.19 * self.amount, self.amount };
    for (self.knots[0..self.count], 1..) |knot, i| {
        const age = (self.time - knot.born) / lifetime;
        if (age >= 1) {
            self.count = i - 1;
            break;
        }
        const phase = knot.born * 0.009;
        const drift = pair(@sin(phase + age * 3.1), @cos(phase * 0.72 - age * 3.7));
        const at = knot.at + knot.velocity * both(60 * age * (1 - age)) + drift * both(span * age * 0.29);
        const width = span * (0.21 - age * 0.17) * (1 + 0.34 * @sin(phase * 1.8 + age * 4)) * @sqrt(knot.strength);
        path[i] = .{ at[0], at[1], width, knot.strength * @min(1, (1 - age) * 2.1) };
    }
}

pub fn open(top: *Top) void {
    if (!top.server.config.compositor.open_smoke or !smoke.allowed(top) or top.crt_open != null) return;
    top.launch_origin = null;
    top.map_motion.cancel(1);
    top.map_opacity.cancel(1);
    top.motion_fx.opening = true;
    top.server.scheduleFrames();
}

pub fn gather(top: *Top) void {
    if (!top.in_world or !top.server.config.compositor.move_smoke or top.motion_fx.smoke != null or
        top.crt_open != null or !smoke.allowed(top)) return;
    const now = anim.nowMs();
    const frame = smoke.Frame.of(top, now);
    top.server.world.syncPresentationForInput();
    top.motion_fx.smoke = .{ .cloud = smoke.Cloud.create(top) catch return, .last_ms = now, .body = frame.center(), .source = frame, .kind = .gather };
    top.server.scheduleFrames();
}

// Replace the old snapshot once the smaller client has committed, while
// fully obscured. The projection is synchronized only for this capture.
fn refresh(self: *Self, top: *Top, now: i64) void {
    self.capturing = true;
    defer self.capturing = false;
    top.applyOpacity(now);
    top.server.world.syncPresentationForInput();
    const replacement = @import("window_minimize.zig").captureClosingFrame(top, self.cloud.tree) catch return;
    self.cloud.picture.node.destroy();
    self.cloud.picture = replacement;
    self.refreshed = true;
}

fn transition(self: *Self, top: *Top, frame: smoke.Frame, now: i64) bool {
    const opening = self.kind == .open;
    const age = self.time / (if (opening) @as(f32, 630) else 960);
    if (age >= 1) {
        clear(top);
        return false;
    }
    const config = top.server.config.compositor;
    if (opening) {
        if (age >= 0.28 and !self.refreshed) self.refresh(top, now);
        const rise = smoke.smooth(age / 0.63);
        const spread = smoke.smooth((age - 0.12) / 0.66);
        const start = smoke.bottom(top, frame) + pair(0, frame.size[1] * 0.11);
        self.body = start + (frame.center() - start) * both(rise);
        self.amount = 1 - smoke.smooth((age - 0.30) / 0.70);
        const size = frame.size * pair(0.18 + 0.82 * spread, 0.60 + 0.40 * rise);
        self.cloud.render(frame, self.body, size, .{ self.amount, self.time * 0.001, 1, age }, config.smoke_color);
    } else {
        if (age > 0.36 and !self.refreshed) self.refresh(top, now);
        const source = self.source.?;
        const gather_fraction = smoke.smooth(age / 0.50);
        self.amount = smoke.smooth(age / 0.21) * (1 - smoke.smooth((age - 0.47) / 0.53));
        self.body = source.center() + (frame.center() - source.center()) * both(gather_fraction);
        const size = (source.size + (frame.size - source.size) * both(gather_fraction)) *
            both(1 - (1 - config.smoke_body_size) * self.amount);
        // Four unequal tethers run from the core toward the old corners.
        for (self.cloud.data[5..], 0..) |*knot, i| {
            const t: f32 = if (i % 4 == 0 or i % 4 == 3) 0 else if (i % 4 == 1) 0.55 else 1;
            const index: f32 = @floatFromInt(i / 4);
            const angle = index * 1.57 + 0.80 + 0.31 * @sin(index * 7 + age * 4 + t * 1.7);
            const reach = t * (0.74 + 0.21 * @cos(index * 4 + age)) * (1 - smoke.smooth((age - 0.18) / 0.55));
            const at = self.body + source.size * pair(@cos(angle), @sin(angle)) * both(reach * 0.62);
            knot.* = .{ at[0], at[1], frame.size[1] * (0.26 - 0.13 * t) * (1 + 0.26 * @sin(index + age * 6)), self.amount * (1 - age) };
        }
        self.cloud.render(if (self.refreshed) frame else source, self.body, size, .{ self.amount, self.time * 0.001, 3, age }, config.move_smoke_color);
    }
    return true;
}

pub fn tick(top: *Top, now: i64, moving: bool, delta: Point) bool {
    const server = top.server;
    const config = &server.config.compositor;
    const opening = top.motion_fx.opening or (top.motion_fx.smoke != null and top.motion_fx.smoke.?.kind == .open);
    top.motion_fx.opening = false;
    if (!(if (opening) config.open_smoke else config.move_smoke) or !top.frame_tree.node.enabled or top.switch_leaving or
        server.world.overview.active() or server.world.panorama.output != null or
        !@import("../window_visibility.zig").visible(top))
    {
        clear(top);
        return false;
    }
    const frame = smoke.Frame.of(top, now);
    const travel = if (moving) pair(@floatCast(delta.x), @floatCast(delta.y)) * both(frame.zoom) else both(0);
    const distance = length(travel);
    const slot = &top.motion_fx.smoke;
    if (slot.* == null) {
        if (!opening and distance < 1) return false;
        if (opening) {
            top.applyVisualTransform(now);
            top.applyOpacity(now);
        }
        server.world.syncPresentationForInput();
        slot.* = .{ .cloud = smoke.Cloud.create(top) catch return false, .body = frame.center() - travel, .last_ms = @max(now - 32, top.motion_fx.sample_ms) };
    }
    const self = &slot.*.?;
    if (opening) self.kind = .open;
    const dt = @as(f32, @floatFromInt(@max(now - self.last_ms, 0))) * anim.speed();
    self.time += dt;
    self.last_ms = now;
    if (self.kind != .drag) {
        if (!moving or distance == 0 or !config.move_smoke) return self.transition(top, frame, now);
        self.kind = .drag;
        @memset(self.cloud.data[5..], @splat(0));
        self.next = self.time;
    }
    const span = @reduce(.Min, frame.size);
    const decay = @exp(-dt / 65);
    self.speed = self.speed * decay + distance * (if (dt > 0) (1 - decay) / dt else 1.0 / 65.0);
    if (distance > 0 and self.speed > 0.12) {
        self.last_motion = self.time;
        self.peak = self.amount;
    }
    const idle = self.time - self.last_motion;
    const target = std.math.clamp((self.speed - 0.06) / 0.62, 0, 1);
    if (idle <= 65) {
        const response: f32 = if (target >= self.amount) 68 else config.smoke_reform_ms * 0.48;
        self.amount += (target - self.amount) * (1 - @exp(-dt / response));
        self.peak = self.amount;
    } else {
        const fraction = @min(1, (idle - 65) / config.smoke_reform_ms);
        self.amount = self.peak * (1 - fraction * fraction * (3 - 2 * fraction));
    }
    const prev = self.body;
    self.advance(frame.center(), dt, config.smoke_follow_ms);
    self.wake(prev, dt, config.smoke_trail_ms, span);
    if (self.amount == 0 and self.count == 0 and idle > 65) {
        clear(top);
        return false;
    }
    const projection = @import("../projection.zig");
    if (!projection.setTreeOutput(&self.cloud.tree.node, @import("../workspaces.zig").outputFor(top)) or
        !projection.setTreeViewport(&self.cloud.tree.node, @import("../hybrid_zones.zig").forWindow(top)))
    {
        clear(top);
        return false;
    }
    self.cloud.tree.node.placeAbove(&top.frame_tree.node);
    const size = frame.size * both(1 - (1 - config.smoke_body_size) * self.amount);
    const center = frame.center() + (self.body - frame.center()) * both(self.amount);
    self.cloud.render(frame, center, size, .{ self.amount, self.time * 0.001, 0, 0 }, config.move_smoke_color);
    return true;
}
