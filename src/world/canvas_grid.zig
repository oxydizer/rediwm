//! A stationary lattice in world space, briefly visible behind the desktop
//! icons as the camera pans. Reuse one scene rectangle per visible line.
const std = @import("std");
const ui = @import("ui");
const sn = @import("../node.zig");
const col = @import("../color.zig");
const projection = @import("../projection.zig");
const camera = @import("../camera.zig");
const Output = @import("../Output.zig");
const gpa = @import("../main.zig").gpa;
const Self = @This();

const cell_size = 200;
const fade_ms = 240;

tree: ?*sn.Tree = null,
lines: std.ArrayList(*sn.Rect) = .empty,
previous: ?camera.Vec = null,
last_move_ms: ?i64 = null,

pub fn deinit(self: *Self) void {
    if (self.tree) |tree| tree.node.destroy();
    self.lines.deinit(gpa);
}

fn hide(self: *Self) bool {
    if (self.tree) |tree| tree.node.setEnabled(false);
    self.last_move_ms = null;
    return false;
}

pub fn tick(self: *Self, output: *Output, now_ms: i64) bool {
    const server = output.server;
    const world = &server.world;
    const cam = world.camera;
    const offset = camera.Vec{ .x = cam.offset_x, .y = cam.offset_y };
    const moved = if (self.previous) |previous| !std.meta.eql(offset, previous) else false;
    self.previous = offset;
    if (!server.config.compositor.canvas_scroll_grid or world.workspaces.mode != .canvas or
        server.greeter_mode or server.locker != null or world.overview.active() or world.panorama.output == output)
        return self.hide();

    if (moved) self.last_move_ms = now_ms;
    const last = self.last_move_ms orelse return false;
    const elapsed = @max(0, now_ms - last);
    if (elapsed >= fade_ms or (!moved and (!ui.anim.enabled() or ui.anim.reducedMotion()))) return self.hide();
    const remaining = 1 - @as(f32, @floatFromInt(elapsed)) / fade_ms;
    self.place(output, remaining * remaining) catch return self.hide();
    return true;
}

fn place(self: *Self, output: *Output, opacity: f32) !void {
    const tree = self.tree orelse blk: {
        const tree = try output.server.desktop_tree.createSceneTree();
        errdefer tree.node.destroy();
        if (!projection.setTreeOutput(&tree.node, output) or !projection.setTreeInert(&tree.node, true))
            return error.OutOfMemory;
        tree.node.lowerToBottom();
        self.tree = tree;
        break :blk tree;
    };
    const world = &output.server.world;
    const box = output.cached_box;
    const origin = world.camera.toLayout(world.bounds, 0, 0);
    const spacing = cell_size * world.camera.zoom();
    var color = col.Straight.fromRgba(ui.theme.shellPalette().accent);
    color.a *= 0.18 * opacity;
    const ink = color.premultiply();
    tree.node.setPosition(box.x, box.y);
    var used: usize = 0;
    for (0..2) |axis| {
        const vertical = axis == 0;
        const extent = if (vertical) box.width else box.height;
        const start = if (vertical) origin.x - @as(f64, @floatFromInt(box.x)) else origin.y - @as(f64, @floatFromInt(box.y));
        var at = @mod(start, spacing);
        while (@round(at) < @as(f64, @floatFromInt(extent))) : (at += spacing) {
            if (used == self.lines.items.len) {
                try self.lines.ensureUnusedCapacity(gpa, 1);
                self.lines.appendAssumeCapacity(try col.createRect(tree, 1, 1, ink));
            }
            const line = self.lines.items[used];
            used += 1;
            const coordinate: i32 = @intFromFloat(@round(at));
            line.setSize(if (vertical) 1 else box.width, if (vertical) box.height else 1);
            line.node.setPosition(if (vertical) coordinate else 0, if (vertical) 0 else coordinate);
            col.setRect(line, ink);
            line.node.setEnabled(true);
        }
    }
    for (self.lines.items[used..]) |line| line.node.setEnabled(false);
    tree.node.setEnabled(true);
}
