//! A single timeline, sampled backwards for shutdown. The phosphor glow
//! is separate from the picture so the dot stays round at any aspect ratio.
const std = @import("std");
const ui = @import("ui");
const anim = ui.anim;
const sn = @import("../node.zig");
const Top = @import("../Toplevel.zig");
const World = @import("../World.zig");
const Server = @import("../Server.zig");
const projection = @import("../projection.zig");
const motion = @import("window_motion.zig");
const PanelBuffer = @import("../panel_buffer.zig").PanelBuffer;
const Straight = @import("../color.zig").Straight;
const duration_ms = 390;

const Phase = struct {
    picture: f32,
    line: f32,
    light: f32,

    fn ramp(t: f32, start: f32, end: f32) f32 {
        const u = std.math.clamp((t - start) / (end - start), 0, 1);
        return u * u * (3 - 2 * u);
    }

    fn sample(t: f32) Phase {
        return .{
            .picture = ramp(t, 0.53, 1),
            .line = ramp(t, 0.2, 0.49),
            .light = ramp(t, 0, 0.18) * (1 - ramp(t, 0.54, 0.79)),
        };
    }
};

fn allowed(server: *Server) bool {
    return !server.shutting_down and !server.greeter_mode and server.locker == null and anim.enabled() and !anim.reducedMotion() and anim.speed() > 0;
}

fn progress(now: i64, start: i64) f32 {
    return @as(f32, @floatFromInt(now - start)) * anim.speed() / duration_ms;
}

const Flash = struct {
    tree: *sn.Tree,
    core: *sn.Buffer,
    halo: *sn.Buffer,
    start: i64,

    fn create(top: *Top) !Flash {
        const tree = try top.server.world.tree.createSceneTree();
        errdefer tree.node.destroy();
        tree.node.setEnabled(false);
        if (!projection.setTreeInert(&tree.node, true) or
            !projection.setTreeOutput(&tree.node, @import("../workspaces.zig").outputFor(top)) or
            !projection.setTreeViewport(&tree.node, @import("../hybrid_zones.zig").forWindow(top)) or
            !projection.setTreeZoom(&tree.node, top.worldScale())) return error.NoOutput;
        tree.node.placeAbove(&top.frame_tree.node);
        const palette = ui.theme.shellPalette();
        const ink = palette.window_fg;
        const paper = palette.window_bg;
        const bright = if (ink[0] + ink[1] + ink[2] > paper[0] + paper[1] + paper[2]) ink else paper;
        const halo = try stripe(tree, palette.accent, true);
        const core = try stripe(tree, bright, false);
        return .{ .tree = tree, .halo = halo, .core = core, .start = anim.nowMs() };
    }

    fn stripe(tree: *sn.Tree, tint: [4]f32, soft: bool) !*sn.Buffer {
        const side = 64;
        const sprite = try PanelBuffer.createUnpooled(side, side, 1);
        defer sprite.base.drop();
        for (sprite.pixels, 0..) |*pixel, i| {
            const x = (@as(f32, @floatFromInt(i % side)) + 0.5) / 32 - 1;
            const y = (@as(f32, @floatFromInt(i / side)) + 0.5) / 32 - 1;
            const edge = @max(0, 1 - x * x - y * y);
            var color = Straight.fromRgba(tint);
            color.a *= if (soft) edge * edge else @min(1, edge * 7);
            pixel.* = color.argb();
        }
        const node = try tree.createSceneBuffer(&sprite.base);
        node.setFilterMode(.bilinear);
        node.point_accepts_input = Top.ignoreCloseInput;
        return node;
    }

    fn draw(self: *Flash, phase: Phase, width: i32, height: i32) void {
        const dot = 6;
        const span: i32 = dot + @as(i32, @intFromFloat(@round(phase.line * @as(f32, @floatFromInt(width - dot)))));
        const thickness: i32 = dot - @as(i32, @intFromFloat(@round(phase.line * 3)));
        for ([_]*sn.Buffer{ self.halo, self.core }, [_]i32{ 32, 0 }) |node, pad| {
            const w = span + pad;
            const h = thickness + pad;
            node.setDestSize(w, h);
            node.node.setPosition(@divFloor(width - w, 2), @divFloor(height - h, 2));
            node.setOpacity(phase.light);
            node.node.setEnabled(phase.light > 0);
        }
        self.tree.node.setEnabled(true);
    }
};

pub const Opening = struct {
    flash: Flash,
    hidden: bool = true,
};

pub fn powerOn(top: *Top) void {
    const server = top.server;
    const interrupted = cancelShutdown(&server.world, top.id);
    if (!server.config.compositor.crt_power_on or !allowed(server) or !top.frame_tree.node.enabled or
        top.backend == .placeholder or top.chrome_width <= 0 or top.chrome_height <= 0) return;
    cancelOpening(top);
    var flash = Flash.create(top) catch return;
    // On a quick restore, reverse from the currently displayed picture.
    if (interrupted) |start| {
        const elapsed = progress(flash.start, start);
        if (elapsed >= 0 and elapsed < 1)
            flash.start -= @intFromFloat(@round((1 - elapsed) * duration_ms / anim.speed()));
    }
    motion.reset(top);
    top.crt_open = .{ .flash = flash };
    top.launch_origin = null;
    top.map_motion.cancel(1);
    top.map_opacity.cancel(1);
    top.frame_tree.node.setEnabled(false);
    server.scheduleFrames();
}

pub fn cancelOpening(top: *Top) void {
    const opening = top.crt_open orelse return;
    opening.flash.tree.node.destroy();
    top.crt_open = null;
    motion.reset(top);
    top.applyVisualTransform(anim.nowMs());
}

// Use the live client during power-on. It can still configure and draw while
// the beam warms up, and the projection picks the same compressed frame.
pub fn tickOpening(top: *Top, now: i64) bool {
    const opening = if (top.crt_open) |*value| value else return false;
    const t = progress(now, opening.flash.start);
    const server = top.server;
    if (t < 0 or t >= 1 or !allowed(server) or !server.config.compositor.crt_power_on or
        !@import("../window_visibility.zig").visible(top) or server.world.overview.active() or
        server.input.grabbed_toplevel == top)
    {
        cancelOpening(top);
        return false;
    }
    const phase = Phase.sample(t);
    opening.hidden = phase.picture < 0.02;
    const sy = @max(0.02, phase.picture);
    const height = @as(f64, @floatFromInt(top.chrome_height)) * top.worldScale();
    top.motion_fx.shift[1] = @intFromFloat(@round(height * (1 - sy) / 2));
    top.motion_fx.applied = true;
    _ = projection.setTreeMotion(&top.frame_tree.node, 1, sy, null, 0, 0, false);
    _ = projection.setTreeZoom(&opening.flash.tree.node, top.worldScale());
    opening.flash.draw(phase, top.chrome_width, top.chrome_height);
    return true;
}

pub const Shutdown = struct {
    flash: Flash,
    picture: *sn.Buffer,
    id: u64,
    workspace: u8,
    width: i32,
    height: i32,

    fn create(top: *Top) !Shutdown {
        const flash = try Flash.create(top);
        errdefer flash.tree.node.destroy();
        const picture = try @import("window_minimize.zig").captureClosingFrame(top, flash.tree);
        flash.tree.node.setPosition(top.frame_tree.node.x, top.frame_tree.node.y);
        return .{ .flash = flash, .picture = picture, .id = top.id, .workspace = top.workspace_id, .width = top.chrome_width, .height = top.chrome_height };
    }

    fn draw(self: *Shutdown, phase: Phase) void {
        self.flash.draw(phase, self.width, self.height);
        const h = @max(1, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(self.height)) * phase.picture))));
        self.picture.setDestSize(self.width, h);
        self.picture.node.setPosition(0, @divFloor(self.height - h, 2));
        self.picture.node.setEnabled(phase.picture >= 0.02);
    }
};

pub fn shutdown(top: *Top) bool {
    cancelOpening(top);
    if (!top.server.config.compositor.crt_shutdown or !allowed(top.server) or top.minimized or
        !top.frame_tree.node.enabled or !@import("../workspaces.zig").visible(top)) return false;
    for (&top.server.world.crt_shutdowns) |*slot| {
        if (slot.* != null) continue;
        slot.* = Shutdown.create(top) catch return false;
        slot.*.?.draw(Phase.sample(1));
        top.server.scheduleFrames();
        return true;
    }
    return false;
}

pub fn cancelShutdown(world: *World, id: ?u64) ?i64 {
    var start: ?i64 = null;
    for (&world.crt_shutdowns) |*slot| {
        const effect = slot.* orelse continue;
        if (id != null and id.? != effect.id) continue;
        start = effect.flash.start;
        effect.flash.tree.node.destroy();
        slot.* = null;
    }
    return start;
}

pub fn tickShutdown(world: *World, now: i64) bool {
    var active = false;
    for (&world.crt_shutdowns) |*slot| {
        const effect = if (slot.*) |*value| value else continue;
        const t = progress(now, effect.flash.start);
        const home = if (world.workspaces.active and effect.workspace != 0) world.workspaces.slots[effect.workspace - 1].output else null;
        if (!allowed(world.server) or !world.server.config.compositor.crt_shutdown or t < 0 or t >= 1 or
            (home != null and home.?.workspace_id != effect.workspace))
        {
            effect.flash.tree.node.destroy();
            slot.* = null;
            continue;
        }
        effect.draw(Phase.sample(1 - t));
        active = true;
    }
    return active;
}
