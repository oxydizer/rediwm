//! Only visible zone overrides own textures. The normal wallpaper shows through
//! an unset zone, and desktop icons and their input always stay above the image.
const std = @import("std");
const wl = @import("wayland").server.wl;
const Box = @import("wlroots").Box;
const sn = @import("node.zig");
const projection = @import("projection.zig");
const Output = @import("Output.zig");
const Wallpaper = @import("server/wallpaper.zig").Wallpaper;
const Loader = @import("wallpaper_load.zig").Loader;
const gpa = @import("main.zig").gpa;

const Self = @This();
tree: ?*sn.Tree = null,
layers: [2]Layer = .{ .{}, .{} },

pub fn deinit(self: *Self) void {
    for (&self.layers) |*layer| layer.clear();
    if (self.tree) |tree| tree.node.destroy();
    self.* = .{};
}

pub fn forZone(self: *Self, id: u8) *Layer {
    return &self.layers[@intFromBool(id <= @import("workspaces.zig").count)];
}

pub fn sync(self: *Self, out: *Output, id: u8, path: ?[]const u8, box: Box) void {
    const layer = self.forZone(id);
    const wanted = path orelse {
        layer.clear();
        return;
    };
    if (layer.path == null or !std.mem.eql(u8, layer.path.?, wanted)) {
        layer.clear();
        layer.path = gpa.dupe(u8, wanted) catch return;
        layer.start(self, out, wanted) catch |err| {
            std.log.warn("zone wallpaper '{s}': {}", .{ wanted, err });
            layer.stop();
        };
    }
    if (layer.image) |image| {
        if (layer.box) |prev| if (std.meta.eql(prev, box)) return;
        const node = layer.node.?;
        if (box.width > 0 and box.height > 0) image.attachCover(node, box);
        node.node.setEnabled(box.width > 0 and box.height > 0);
        layer.box = box;
    }
}

fn ensureTree(self: *Self, out: *Output) !*sn.Tree {
    if (self.tree) |tree| return tree;
    const tree = try out.server.world_desktop_tree.createSceneTree();
    errdefer tree.node.destroy();
    if (!projection.setTreeInert(&tree.node, true) or !projection.setTreeOutput(&tree.node, out)) return error.OutOfMemory;
    if (out.server.desktop) |desktop| tree.node.placeBelow(&desktop.tree.node);
    self.tree = tree;
    return tree;
}

const Layer = struct {
    path: ?[]u8 = null,
    out: ?*Output = null,
    source: ?*wl.EventSource = null,
    loader: ?*Loader = null,
    node: ?*sn.Buffer = null,
    image: ?Wallpaper = null,
    box: ?Box = null,

    fn start(layer: *Layer, self: *Self, out: *Output, path: []const u8) !void {
        layer.out = out;
        const tree = try self.ensureTree(out);
        layer.node = try tree.createSceneBuffer(null);
        layer.node.?.setFilterMode(.bilinear);
        const loader = try Loader.start(gpa, out.server.io, &.{path}, .{ .make_thumbnail = false });
        layer.loader = loader;
        layer.source = try out.server.wl_server.getEventLoop().addFd(*Layer, loader.wakeFd(), .{ .readable = true }, ready, layer);
    }

    fn ready(_: c_int, _: wl.EventMask, layer: *Layer) c_int {
        const loader = layer.loader.?;
        const out = layer.out.?;
        if (loader.take()) |result| {
            layer.image = Wallpaper.fromDecoded(out.server, result.image);
        } else if (!loader.takeFailed()) return 0;
        layer.stop();
        out.wlr_output.scheduleFrame();
        if (out.server.input.open_control_center) |cc| if (cc.showingPage(.desktop)) cc.refresh();
        return 0;
    }

    fn stop(layer: *Layer) void {
        if (layer.source) |source| source.remove();
        if (layer.loader) |loader| loader.deinit();
        layer.source = null;
        layer.loader = null;
    }

    pub fn failed(layer: *const Layer, path: []const u8) bool {
        return layer.path != null and std.mem.eql(u8, layer.path.?, path) and layer.loader == null and layer.image == null;
    }

    pub fn clear(layer: *Layer) void {
        layer.stop();
        if (layer.path) |path| gpa.free(path);
        if (layer.node) |node| node.node.destroy();
        if (layer.image) |image| image.release();
        layer.* = .{};
    }
};
