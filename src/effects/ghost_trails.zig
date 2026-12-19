//! Four input-transparent afterimages share one frozen window. Sample by
//! distance along the drag, so a slow output and a fast one leave the same
//! spacing and a turn follows the actual path.
const std = @import("std");
const anim = @import("ui").anim;
const sn = @import("../node.zig");
const Top = @import("../Toplevel.zig");
const Point = @import("../geometry.zig").Vec2;
const projection = @import("../projection.zig");
const Self = @This();
const opacity = [_]f32{ 0.38, 0.25, 0.15, 0.08 };
const spacing_px = 28;
const threshold_px_s = 720;
const fade_ms = 420;

tree: *sn.Tree,
copies: [opacity.len]*sn.Buffer,
points: [opacity.len]Point = undefined,
count: usize = 0,
until_next: f64 = 0,
last_fast: i64,
workspace: u8,

pub fn clear(top: *Top) void {
    if (top.motion_fx.trail) |*trail| trail.tree.node.destroy();
    top.motion_fx.trail = null;
}

fn create(top: *Top, now: i64) !Self {
    const output = top.currentOutput() orelse return error.NoOutput;
    const world = &top.server.world;
    // The frame may already have moved since the previous output pass.
    world.syncPresentationForInput();
    const tree = try world.tree.createSceneTree();
    errdefer tree.node.destroy();
    if (!projection.setTreeInert(&tree.node, true) or
        !projection.setTreeOutput(&tree.node, @import("../workspaces.zig").outputFor(top)) or
        !projection.setTreeViewport(&tree.node, @import("../hybrid_zones.zig").forWindow(top))) return error.NoOutput;
    tree.node.placeBelow(&top.frame_tree.node);
    var copies: [opacity.len]*sn.Buffer = undefined;
    const first = try tree.createSceneBuffer(null);
    const box = try @import("window_minimize.zig").captureWindow(top, output, first);
    const buffer = first.getBuffer() orelse return error.NoSnapshot;
    const zoom = world.camera.zoom();
    const width: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(box.width)) / zoom));
    const height: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(box.height)) / zoom));
    for (&copies, 0..) |*slot, i| {
        const node = if (i == 0) first else try tree.createSceneBuffer(buffer);
        node.node.lowerToBottom();
        node.node.setEnabled(false);
        node.setDestSize(@max(1, width), @max(1, height));
        node.setFilterMode(.bilinear);
        node.point_accepts_input = Top.ignoreCloseInput;
        slot.* = node;
    }
    return .{ .tree = tree, .copies = copies, .last_fast = now, .workspace = top.workspace_id };
}

fn advance(self: *Self, top: *Top, previous: Point, delta: Point, distance: f64, now: i64) void {
    self.last_fast = now;
    const lift = top.dragLiftOffset();
    // Skip positions that a single long flick would immediately displace.
    if (distance - self.until_next > spacing_px * opacity.len)
        self.until_next += @floor((distance - self.until_next) / spacing_px - opacity.len) * spacing_px;
    while (self.until_next < distance) : (self.until_next += spacing_px) {
        const fraction = self.until_next / distance;
        self.count = @min(self.count + 1, opacity.len);
        std.mem.copyBackwards(Point, self.points[1..self.count], self.points[0 .. self.count - 1]);
        self.points[0] = .{
            .x = previous.x + delta.x * fraction - @as(f64, @floatFromInt(lift.x)),
            .y = previous.y + delta.y * fraction - @as(f64, @floatFromInt(lift.y)),
        };
    }
    self.until_next -= distance;
}

pub fn tick(top: *Top, now: i64, moving: bool, previous: Point, delta: Point) bool {
    const server = top.server;
    const slot = &top.motion_fx.trail;
    if (!server.config.compositor.ghost_trails or !top.frame_tree.node.enabled or top.switch_leaving or
        server.world.overview.active() or server.world.panorama.output != null or
        !@import("../window_visibility.zig").visible(top))
    {
        clear(top);
        return false;
    }
    if (slot.*) |*trail| {
        if (trail.workspace != top.workspace_id or now < trail.last_fast or
            @as(f32, @floatFromInt(now - trail.last_fast)) * anim.speed() >= fade_ms) clear(top);
    }
    if (moving and (delta.x != 0 or delta.y != 0)) {
        const distance = @sqrt(delta.x * delta.x + delta.y * delta.y) * server.world.camera.zoom();
        // Measure between position changes. Repaints while the pointer is
        // still must not make its next small movement look like a flick.
        const elapsed = std.math.clamp(now - top.motion_fx.last_displacement_ms, 5, 100);
        top.motion_fx.last_displacement_ms = now;
        const seconds = @as(f64, @floatFromInt(elapsed)) / 1000;
        if (distance >= threshold_px_s * seconds) {
            if (slot.* == null) slot.* = create(top, now) catch return false;
            slot.*.?.advance(top, previous, delta, distance, now);
        }
    }
    const trail = if (slot.*) |*value| value else return false;
    const remaining = 1 - @as(f32, @floatFromInt(now - trail.last_fast)) * anim.speed() / fade_ms;
    const fade = remaining * remaining * (3 - 2 * remaining);
    for (0..trail.count) |i| {
        const node = trail.copies[i];
        node.node.setPosition(@intFromFloat(@round(trail.points[i].x)), @intFromFloat(@round(trail.points[i].y)));
        node.setOpacity(opacity[i] * fade);
        node.node.setEnabled(true);
    }
    return true;
}
