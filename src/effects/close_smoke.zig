//! Keep the captured surface alive through breakup, then carry the cloud
//! down past the output. No client or output pointers survive unmap.
const anim = @import("ui").anim;
const sn = @import("../node.zig");
const Top = @import("../Toplevel.zig");
const smoke = @import("smoke.zig");
const Self = @This();
const gpa = @import("../main.zig").gpa;
const duration_ms = 440;

cloud: smoke.Cloud,
frame: smoke.Frame,
exit: smoke.Vec,
start: i64,
workspace: u8,
initial: f32,
color: @import("config").loader.SmokeColor,

pub fn begin(top: *Top, now: i64) bool {
    const server = top.server;
    if (!server.config.compositor.close_smoke or !smoke.allowed(top)) return false;
    for (&server.world.smoke) |*slot| {
        if (slot.* != null) continue;
        const frame = smoke.Frame.of(top, now);
        // An interrupted drag already owns the unmodified surface. Transfer
        // its tree before reset, then rebind the uniform storage immediately.
        const active = &top.motion_fx.smoke;
        const initial = if (active.*) |*motion| motion.amount else 0;
        const cloud = if (active.*) |*motion| motion.cloud else smoke.Cloud.create(top) catch return false;
        const self = gpa.create(Self) catch {
            if (active.* == null) cloud.tree.node.destroy();
            return false;
        };
        active.* = null;
        slot.* = self;
        self.* = .{ .cloud = cloud, .start = now, .frame = frame, .exit = smoke.bottom(top, frame), .workspace = top.workspace_id, .initial = initial, .color = server.config.compositor.smoke_color };
        self.draw(0);
        server.scheduleFrames();
        return true;
    }
    return false;
}

pub fn deinit(self: *Self) void {
    self.cloud.tree.node.destroy();
    gpa.destroy(self);
}

pub fn tick(world: *@import("../World.zig"), now: i64) bool {
    var above: ?*sn.Node = null;
    for (&world.smoke) |*slot| {
        const self = slot.* orelse continue;
        const age = @as(f32, @floatFromInt(now - self.start)) * anim.speed() / duration_ms;
        const home = if (world.workspaces.active and self.workspace != 0) world.workspaces.slots[self.workspace - 1].output else null;
        if (!world.server.config.compositor.close_smoke or world.server.locker != null or world.server.shutting_down or
            !anim.enabled() or anim.reducedMotion() or anim.speed() <= 0 or age >= 1 or age < 0 or
            (home != null and home.?.workspace_id != self.workspace))
        {
            self.deinit();
            slot.* = null;
            continue;
        }
        const node = &self.cloud.tree.node;
        if (above) |other| node.placeBelow(other) else node.raiseToTop();
        above = node;
        self.draw(age);
    }
    return above != null;
}

fn draw(self: *Self, age: f32) void {
    const frame = self.frame;
    const amount = @max(self.initial, smoke.smooth(age / 0.41));
    const fall = smoke.smooth((age - 0.24) / 0.63);
    const target = self.exit + smoke.pair(0, frame.size[1] * 0.58);
    const body = frame.center() + (target - frame.center()) * smoke.both(fall);
    const size = frame.size * smoke.pair(1 - 0.67 * fall, 1 - 0.36 * fall);
    for (self.cloud.data[5..], 0..) |*knot, i| {
        const t = @as(f32, @floatFromInt(i)) / (smoke.trail_count - 1);
        const point = body + (frame.center() - body) * smoke.both(t * 0.56);
        knot.* = .{ point[0] + @sin(t * 9 + age * 3) * frame.size[0] * 0.09, point[1], frame.size[1] * (0.26 - t * 0.21), fall * (1 - smoke.smooth((age - 0.64) / 0.36)) * (1 - t) };
    }
    self.cloud.render(frame, body, size, .{ amount, age * 0.58, 2, age }, self.color);
}
