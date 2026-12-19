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
const pressure_impulse = 42;
const pressure_fraction = 0.078; // Plus the 12% gap allowance stays below the projection limit.
const pressure_limit_px = 64;

const Spring = struct {
    value: f32 = 0,
    velocity: f32 = 0,

    fn step(self: *Spring, target: f32, frequency: f32, damping: f32, dt: f64) void {
        const curve = anim.springEval(self.value, target, self.velocity, .{
            .stiffness = frequency * frequency,
            .damping_ratio = damping,
        }).?;
        self.value = @floatCast(anim.springOscillate(curve, dt));
        self.velocity = @floatCast(anim.springVelocityAt(curve, dt));
        if (target == 0 and @abs(self.value) < 0.003 and @abs(self.velocity) < 0.12) self.* = .{};
    }
};

// The leading pane stops against the viewport. Its trailing seam carries
// on, then pushes back. Each subsequent spring lags behind its neighbor.
const Wave = struct {
    const Seam = struct { column: ?usize = null, spring: Spring = .{} };
    seams: [4]Seam = @splat(.{}),

    fn load(self: *Wave, strip: *const scroll.Strip, view: f64, side: scroll.Side, braking: f32) void {
        // Include a partly visible pane, but skip a sliver on its way out.
        var current: ?usize = null;
        for (strip.columns.items, 0..) |column, index| {
            if (column.size == 0) continue;
            const start = @as(f64, @floatFromInt(column.start)) - view;
            const size: f64 = @floatFromInt(column.size);
            const visible = @min(start + size, @as(f64, @floatFromInt(strip.content))) - @max(start, 0);
            if (visible < @min(size * 0.25, pressure_limit_px)) continue;
            current = index;
            if (side == .after) break;
        }
        for (&self.seams) |*seam| {
            if (current) |index| {
                if (strip.columns.items[index].cover != .none) current = null;
            }
            if (seam.column != current) seam.* = .{ .column = current };
            if (current) |index| current = strip.nextShown(index, side);
        }
        self.seams[0].spring.velocity += braking * pressure_impulse;
    }

    fn step(self: *Wave, dt: f64) bool {
        if (self.seams[0].column == null) return false;
        // Sample the moving targets between slow frames. A long pause
        // must settle the whole chain rather than advance just one seam.
        var remaining = @min(dt, 1.0);
        while (remaining > 0) {
            const interval = @min(remaining, 1.0 / 60.0);
            var active = false;
            var previous: f32 = 0;
            for (&self.seams, 0..) |*seam, i| {
                if (seam.column == null) break;
                const spring = &seam.spring;
                const before = spring.value;
                if (i == 0) spring.step(0, 25, 0.36, interval) else spring.step(previous * 0.72, 38, 0.81, interval);
                previous = (before + spring.value) * 0.5;
                active = active or spring.value != 0 or spring.velocity != 0;
            }
            if (!active) {
                self.* = .{};
                return false;
            }
            remaining -= interval;
        }
        return true;
    }

    fn pressure(self: *const Wave, column: usize) f32 {
        for (self.seams) |seam| if (seam.column == column) return seam.spring.value;
        return 0;
    }
};

const Edge = struct {
    upper: Spring = .{},
    lower: Spring = .{},
    lift: Spring = .{},
    drive: f32 = 0,
    wave: Wave = .{},

    fn step(self: *Edge, speed: f32, dt: f64, strip: *const scroll.Strip, view: f64, side: scroll.Side) bool {
        const next = std.math.clamp((speed - 320) / 1550, 0, 1);
        const change = next - self.drive;
        self.drive = next;
        // The top stays in contact while the bottom carries through the
        // stop. Add impulses to the existing velocities even on reversal.
        self.upper.velocity += @max(0, change) * 44;
        self.lower.velocity += change * (if (change < 0) @as(f32, braking_impulse) else 46);
        self.upper.step(next * 1.9, recovery_frequency * 0.87, 0.81, dt);
        self.lower.step(next * 1.35, recovery_frequency * 0.84, 0.81, dt);
        self.lift.step(next, recovery_frequency, 0.81, dt);
        if (change < 0) self.wave.load(strip, view, side, -change);
        return self.wave.step(dt) or self.upper.value != 0 or self.lower.value != 0 or self.lift.value != 0 or next > 0;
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
    const motion = &server.world.workspaces.tiler.motions[id - 1];
    const stop = if (motion.snap.active()) motion.target else strip.view;
    const left = self.edges[0].step(-self.speed, dt, strip, stop, .before);
    const right = self.edges[1].step(self.speed, dt, strip, stop, .after);
    self.active = left or right;
    if (!self.active and !tracking and self.glide == null) self.* = .{};
    return self.active;
}

// A reversal can load both sides of a seam. Their raised corners sit at
// different heights, so budget each side's greatest inward reach across
// the entire curve. A single loaded edge can use the whole gap.
fn contact(own: f32, reach: f32, opposite: f32, compression: f32) f32 {
    const free = std.math.clamp(own, -1, reach / @max(1, reach + opposite));
    // At peak compression each pane fills half the gutter.
    return free + compression * (0.5 - free);
}

fn spansCrossAxis(column: *const scroll.Column, strip: *const scroll.Strip) bool {
    for (column.cells.items) |cell| {
        const rect = cell.rect orelse continue;
        return scroll.Axes.of(strip.direction).crossLen(rect) == strip.crossExtent();
    }
    return false;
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
        .bow = @splat(0),
        .vertical = vertical,
    };
    var reach: [2]f32 = undefined;
    for (&self.edges, 0..) |*edge, i| reach[i] = @max(0, edge.upper.value, edge.lower.value);
    var bent = false;
    const column = &strip.columns.items[at.column];
    if (column.cover != .none) return null;
    for (&self.edges, 0..) |*edge, i| {
        const sign: f32 = if (i == 0) -1 else 1;
        var pressure = edge.wave.pressure(at.column);
        var span = column.size;
        var curve = spansCrossAxis(column, strip);
        if (strip.nextShown(at.column, if (i == 0) .before else .after)) |neighbor| {
            const other = &strip.columns.items[neighbor];
            if (other.cover != .none) continue;
            const opposite = self.edges[1 - i].wave.pressure(neighbor);
            const compression = @min(1, @max(0, pressure, opposite));
            result.upper[i] = sign * gap * contact(edge.upper.value, reach[i], reach[1 - i], compression);
            result.lower[i] = sign * gap * contact(edge.lower.value, reach[i], reach[1 - i], compression);
            result.lift[i] = lift_fraction * std.math.clamp(edge.lift.value, 0, 1);
            pressure -= opposite;
            span = @min(span, other.size);
            curve = curve and spansCrossAxis(other, strip);
        }
        // Both sides move by the same logical pixels, even at zero gap.
        // A stack has no shared midpoint, so move that seam as a whole.
        const travel = @min(pressure_limit_px, pressure_fraction * @as(f32, @floatFromInt(span)));
        const offset = -sign * std.math.clamp(pressure, -1, 1) * @min(pressure_fraction, travel / length);
        const shift = if (curve) offset * 0.25 else offset;
        result.upper[i] += shift;
        result.lower[i] += shift;
        result.bow[i] = offset - shift;
        bent = bent or result.upper[i] != 0 or result.lower[i] != 0 or result.lift[i] != 0 or result.bow[i] != 0;
    }
    return if (bent) result else null;
}
