//! Four output-local corner marks for the desktop zoom OSD. They share one
//! raster and follow the camera by moving and sizing the scene buffers.
const std = @import("std");
const ui = @import("ui");
const wl = @import("wayland").server.wl;
const sn = @import("node.zig");
const Output = @import("Output.zig");
const PanelBuffer = @import("panel_buffer.zig").PanelBuffer;
const Self = @This();

tree: ?*sn.Tree = null,
corners: [4]*sn.Buffer = undefined,
raster: ?Raster = null,
const Raster = struct { scale: f32, accent: [4]f32 };
const size = 40;

fn ensure(self: *Self, output: *Output) !void {
    if (self.tree != null) return;
    const tree = try output.server.overlay_tree.createSceneTree();
    errdefer tree.node.destroy();
    if (!@import("projection.zig").setTreeInert(&tree.node, true)) return error.OutOfMemory;
    for (&self.corners, [_]wl.Output.Transform{ .normal, .flipped, .flipped_180, .@"180" }) |*corner, transform| {
        corner.* = try tree.createSceneBuffer(null);
        corner.*.setTransform(transform);
        corner.*.setFilterMode(.bilinear);
    }
    self.tree = tree;
}

fn stroke(renderer: *ui.paint.Renderer, inset: f32, width: f32, reach: f32, color: [4]f32) void {
    renderer.fillRect(inset, inset, reach, width, .{ .color = color });
    renderer.fillRect(inset, inset + width, width, reach - width, .{ .color = color });
}

fn paint(self: *Self, key: Raster) !void {
    const image = try PanelBuffer.createUnpooled(size, size, key.scale);
    defer image.base.drop();
    var renderer = ui.paint.Renderer.init(image.pixels, image.width, image.height, key.scale);
    // A dark keyline keeps a light accent legible on white client content.
    stroke(&renderer, 1, 4, 35, .{ 0, 0, 0, 0.48 });
    var tip = key.accent;
    tip[3] *= 0.52;
    stroke(&renderer, 2, 2, 33, tip);
    stroke(&renderer, 2, 2, 23, key.accent);
    for (self.corners) |corner| corner.setBuffer(&image.base);
    self.raster = key;
}

pub fn update(self: *Self, output: *Output, level: f32, opacity: f32) !void {
    const area = output.usableBox();
    const short = @min(area.width, area.height);
    if (short < size * 2) return self.hide();
    try self.ensure(output);
    const key = Raster{ .scale = output.wlr_output.scale, .accent = ui.theme.shellPalette().accent };
    if (self.raster == null or !std.meta.eql(self.raster.?, key)) try self.paint(key);

    const pullback = if (ui.anim.enabled() and !ui.anim.reducedMotion()) 1 - level else 0;
    const arm = @min(size + @as(i32, @intFromFloat(@round(22 * pullback))), @divTrunc(short, 2));
    // Keep the strokes in the margin outside the mini-map.
    const inset = @min(@as(i32, @intFromFloat(@round(4 + 8 * pullback))), @divTrunc(short, 2) - arm);
    for (self.corners, 0..) |corner, i| {
        corner.setDestSize(arm, arm);
        corner.node.setPosition(
            area.x + (if (i % 2 == 0) inset else area.width - inset - arm),
            area.y + (if (i < 2) inset else area.height - inset - arm),
        );
        corner.setOpacity(opacity);
    }
    self.tree.?.node.setEnabled(true);
}

pub fn hide(self: *Self) void {
    if (self.tree) |tree| tree.node.setEnabled(false);
}

pub fn deinit(self: *Self) void {
    if (self.tree) |tree| tree.node.destroy();
}
