//! One response per strip. A positive view velocity moves the columns left
//! (up on vertical strips), loading the trailing edge of each departing pane.
const std = @import("std");
const anim = @import("ui").anim;
const Server = @import("../Server.zig");
const Top = @import("../Toplevel.zig");
const scroll = @import("../scroll_layout.zig");
const tiling = @import("../scroll_tiling.zig");
const projection = @import("../projection.zig");
const Self = @This();

const lift_fraction = 0.55;
const recovery_frequency = 36;
const braking_impulse = 148;
const smoothing_s = 0.018;

const Spring = struct {
    value: f32 = 0,
    velocity: f32 = 0,

    fn step(self: *Spring, target: f32, frequency: f32, dt: f64) void {
        const curve = anim.springEval(self.value, target, self.velocity, .{
            .stiffness = frequency * frequency,
            .damping_ratio = 0.81,
        }).?;
        self.value = @floatCast(anim.springOscillate(curve, dt));
        self.velocity = @floatCast(anim.springVelocityAt(curve, dt));
        if (target == 0 and @abs(self.value) < 0.003 and @abs(self.velocity) < 0.12) self.* = .{};
    }
};

const Edge = struct {
    upper: Spring = .{},
    lower: Spring = .{},
    lift: Spring = .{},
    drive: f32 = 0,

    fn step(self: *Edge, speed: f32, dt: f64) bool {
        const next = std.math.clamp((speed - 320) / 1550, 0, 1);
        const change = next - self.drive;
        self.drive = next;
        // The top stays in contact while the bottom carries through the
        // stop. Add impulses to the existing velocities even on reversal.
        self.upper.velocity += @max(0, change) * 44;
        self.lower.velocity += change * (if (change < 0) @as(f32, braking_impulse) else 46);
        self.upper.step(next * 1.9, recovery_frequency * 0.87, dt);
        self.lower.step(next * 1.35, recovery_frequency * 0.84, dt);
        self.lift.step(next, recovery_frequency, dt);
        return self.upper.value != 0 or self.lower.value != 0 or self.lift.value != 0 or next > 0;
    }
};

sample_ms: ?i64 = null,
view: f64 = 0,
speed: f32 = 0,
edges: [2]Edge = @splat(.{}),
glide: ?scroll.Key = null,
active: bool = false,

pub fn begin(self: *Self, view: f64, glide: ?scroll.Key, now: i64) void {
    if (self.sample_ms == null) {
        self.sample_ms = now;
        self.view = view;
    }
    self.glide = glide;
}

pub fn tick(self: *Self, server: *Server, id: u8, now: i64, tracking: bool) bool {
    const last = self.sample_ms orelse return false;
    if (!server.config.compositor.liquid_collisions or !tiling.scrolling(server, id) or
        server.locker != null or server.greeter_mode or !anim.enabled() or anim.reducedMotion() or anim.speed() <= 0 or now < last)
    {
        self.* = .{};
        return false;
    }
    const strip = &server.world.workspaces.tiler.strips[id - 1];
    var view = strip.view;
    // Focus and wheel reveals set the target immediately and animate the
    // windows. Recover the displayed view from the revealed member.
    if (self.glide) |key| {
        self.glide = null;
        if (tiling.windowFor(server, id, key)) |top| {
            const vertical = strip.direction == .vertical;
            if (if (vertical) top.move_y.active() else top.move_x.active()) {
                self.glide = key;
                view += @floatFromInt(if (vertical) top.y - top.visualY(now) else top.x - top.visualX(now));
            }
        }
    }
    if (now == last) return self.active or view != self.view;
    const seconds = @as(f64, @floatFromInt(now - last)) / 1000;
    const speed: f32 = @floatCast(std.math.clamp((view - self.view) / seconds, -3200, 3200));
    self.sample_ms = now;
    self.view = view;
    self.speed += (speed - self.speed) * @as(f32, @floatCast(1 - @exp(-seconds / smoothing_s)));
    const dt = seconds * anim.speed();
    const left = self.edges[0].step(-self.speed, dt);
    const right = self.edges[1].step(self.speed, dt);
    self.active = left or right;
    if (!self.active and !tracking and self.glide == null) self.* = .{};
    return self.active;
}

// A reversal can load both sides of a seam. Their raised corners sit at
// different heights, so budget each side's greatest inward reach across
// the entire curve. A single loaded edge can use the whole gap.
fn contact(own: f32, reach: f32, opposite: f32) f32 {
    if (own <= 0) return @max(-1, own);
    return @min(own, reach / @max(1, reach + opposite));
}

pub fn deformation(top: *Top) ?projection.Liquid {
    if (!tiling.isMember(top) or top.maximized) return null;
    const manager = &top.server.world.workspaces.tiler;
    const self = &manager.motions[top.workspace_id - 1].liquid;
    if (!self.active) return null;
    const strip = &manager.strips[top.workspace_id - 1];
    const at = strip.locate(@import("../auto_tiling.zig").key(top)) orelse return null;
    const vertical = strip.direction == .vertical;
    const length: f32 = @floatFromInt(if (vertical) top.chrome_height else top.chrome_width);
    const gap = @min(0.12, @as(f32, @floatFromInt(strip.inner_gap)) / length);
    var result = projection.Liquid{
        .frame = .{ 0, 0, top.chrome_width, top.chrome_height },
        .upper = @splat(0),
        .lower = @splat(0),
        .lift = @splat(0),
        .vertical = vertical,
    };
    var reach: [2]f32 = undefined;
    for (self.edges, 0..) |edge, i| reach[i] = @max(0, edge.upper.value, edge.lower.value);
    var bent = false;
    for (self.edges, 0..) |edge, i| {
        const neighbor = strip.nextShown(at.column, if (i == 0) .before else .after) orelse continue;
        if (strip.columns.items[neighbor].cover != .none) continue;
        const scale = if (i == 0) -gap else gap;
        result.upper[i] = scale * contact(edge.upper.value, reach[i], reach[1 - i]);
        result.lower[i] = scale * contact(edge.lower.value, reach[i], reach[1 - i]);
        result.lift[i] = lift_fraction * std.math.clamp(edge.lift.value, 0, 1);
        bent = bent or result.upper[i] != 0 or result.lower[i] != 0 or result.lift[i] != 0;
    }
    return if (bent) result else null;
}
