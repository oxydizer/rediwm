//! A taskbar mode choice changes the workspace immediately. Keep only the
//! departing desktop frozen. The output pass paints the new one into face 1.
const std = @import("std");
const wlr = @import("wlroots");
const ui = @import("ui");
const anim = ui.anim;
const sn = @import("../node.zig");
const col = @import("../color.zig");
const projection = @import("../projection.zig");
const cards = @import("../switcher/cover_flow.zig");
const Server = @import("../Server.zig");
const Output = @import("../Output.zig");
const SceneOutput = @import("../scene_outputs.zig").SceneOutput;
const Mode = @import("config").loader.DesktopMode;
const Self = @This();

const duration_ms = 520;
layer: *sn.Tree,
shade: *sn.Rect,
box: wlr.Box,
scale: f64,
mode: Mode,
reverse: bool,
started: i64,

fn allowed(server: *Server) bool {
    return server.config.compositor.desktop_mode_cube and !server.greeter_mode and server.locker == null and
        !server.switcher.active() and !server.world.overview.active() and server.world.panorama.output == null and
        anim.enabled() and !anim.reducedMotion() and anim.speed() > 0;
}

pub fn choose(server: *Server, mode: Mode) void {
    const previous = server.world.workspaces.mode;
    if (previous != mode) {
        cancelAll(server);
        if (allowed(server)) {
            server.world.syncPresentation();
            var outputs = server.outputs.iterator(.forward);
            while (outputs.next()) |output| {
                if (!output.isAvailable()) continue;
                start(output, mode, @backingInt(mode) < @backingInt(previous)) catch |err|
                    std.log.debug("desktop cube unavailable: {}", .{err});
            }
        }
    }
    @import("../config_runtime/workspace_controls.zig").chooseMode(server, mode);
}

fn start(output: *Output, mode: Mode, reverse: bool) !void {
    const server = output.server;
    const out = server.scene_outputs.get(output.wlr_output) orelse return error.NoOutput;
    const wallpaper = server.wallpaper orelse return error.NoWallpaper;
    var box: wlr.Box = undefined;
    server.output_layout.getBox(output.wlr_output, &box);
    if (box.width <= 0 or box.height <= 0) return error.NoGeometry;
    const layers: SceneOutput.DesktopLayers = .{ &server.background_tree.node, &server.desktop_tree.node, &server.world.tree.node };
    const layer = try server.nodes.tree.createSceneTree();
    errdefer layer.node.destroy();
    layer.node.placeBelow(&server.taskbar_tree.node);
    if (!projection.setTreeOutput(&layer.node, output)) return error.NoOutput;

    const background = try layer.createSceneTree();
    if (!projection.setTreeInert(&background.node, true)) return error.OutOfMemory;
    const image = try background.createSceneBuffer(null);
    image.setFilterMode(.bilinear);
    wallpaper.attachCover(image, box);

    const face = try layer.createSceneTree();
    if (!projection.setTreeCard(&face.node, 0)) return error.OutOfMemory;
    face.node.setPosition(box.x, box.y);
    const picture = try face.createSceneBuffer(null);
    try @import("snapshot.zig").capture(output, picture, box, .{ .desktop = layers });
    picture.setDestSize(box.width, box.height);
    picture.setFilterMode(.bilinear);
    const stage = try layer.createSceneTree();
    if (!projection.setTreeCard(&stage.node, -1)) return error.OutOfMemory;
    stage.node.setPosition(box.x, box.y);
    const shade = try col.createRect(stage, box.width, box.height, .transparent);
    output.desktop_cube = .{
        .layer = layer,
        .shade = shade,
        .box = box,
        .scale = output.wlr_output.scale,
        .mode = mode,
        .reverse = reverse,
        .started = anim.nowMs(),
    };
    out.setCubeLayers(&layers);
    output.desktop_cube.?.present(out, 0);
}

pub fn cancelAll(server: *Server) void {
    var outputs = server.outputs.iterator(.forward);
    while (outputs.next()) |output| cancel(output);
}

pub fn cancel(output: *Output) void {
    const cube = output.desktop_cube orelse return;
    output.desktop_cube = null;
    if (output.server.scene_outputs.get(output.wlr_output)) |out| {
        out.setCubeLayers(null);
        out.setCoverFlow(null);
    }
    cube.layer.node.destroy();
    output.server.output_renderer.releaseCoverFlow();
}

pub fn tick(output: *Output, now: i64) bool {
    const self = if (output.desktop_cube) |*cube| cube else return false;
    const server = output.server;
    const elapsed = @as(f64, @floatFromInt(now - self.started)) * anim.speed();
    if (!allowed(server) or self.mode != server.world.workspaces.mode or elapsed >= duration_ms or
        !std.meta.eql(output.cached_box, self.box))
    {
        cancel(output);
        return false;
    }
    const out = server.scene_outputs.get(output.wlr_output) orelse return false;
    const progress = std.math.clamp(elapsed / duration_ms, 0, 1);
    self.present(out, progress * progress * (3 - 2 * progress));
    return true;
}

const Edge = struct { x: f64, half_height: f64 };

// Project three vertical edges of a unit cube. Move the camera back during
// the turn so the near corner stays inside the output at 45 degrees.
fn edge(self: *const Self, x: f64, z: f64, retreat: f64) Edge {
    const focal = 2.35;
    const scale = focal / (focal + 0.5 + retreat - z);
    const width: f64 = @floatFromInt(self.box.width);
    const height: f64 = @floatFromInt(self.box.height);
    const center = @as(f64, @floatFromInt(self.box.x)) + width / 2;
    return .{ .x = center + width * scale * (if (self.reverse) -x else x), .half_height = height * scale / 2 };
}

fn shadow(strength: f64) col.Premul {
    var color = col.Straight.fromRgba(ui.theme.global.shadow);
    color.a *= @floatCast(strength);
    return color.premultiply();
}

fn present(self: *const Self, out: *SceneOutput, progress: f64) void {
    const angle = progress * std.math.pi / 2;
    const cosine = @cos(angle);
    const sine = @sin(angle);
    const turn = 2 * sine * cosine;
    const retreat = 0.96 * turn;
    const far = (cosine + sine) / 2;
    const near = (cosine - sine) / 2;
    const edges = [_]Edge{
        self.edge(-far, near, retreat),
        self.edge(near, far, retreat),
        self.edge(far, -near, retreat),
    };
    const center = @as(f64, @floatFromInt(self.box.y)) + @as(f64, @floatFromInt(self.box.height)) / 2;
    var flow = std.mem.zeroes(cards.Flow);
    flow.source = self.box;
    flow.count = 2;
    flow.accent = ui.theme.global.shadow;
    col.setRect(self.shade, shadow(turn * 0.85));
    for (0..2) |i| {
        const left = edges[i + @intFromBool(self.reverse)];
        const right = edges[i + @intFromBool(!self.reverse)];
        const fold_right = (i == 0) != self.reverse;
        // Extend the first face under the second by one device pixel. Only
        // the second edge blends at the join, keeping wallpaper out of it.
        const overlap: f64 = if (i == 0 and edges[2].x != edges[1].x and
            (edges[2].x > edges[1].x) != self.reverse) 1.0 / self.scale else 0;
        flow.cards[i] = .{
            .left = left.x - if (fold_right) 0 else overlap,
            .right = right.x + if (fold_right) overlap else 0,
            .left_top = center - left.half_height,
            .left_bottom = center + left.half_height,
            .right_top = center - right.half_height,
            .right_bottom = center + right.half_height,
            .capture = self.box,
            .vanish = 0.5,
            .opacity = 1,
            .depth = 0,
            .radius = 0,
            .fold = if (fold_right) 1 else -1,
            .accent = @floatCast(if (i == 0) sine else cosine * 0.53),
        };
    }
    out.setCoverFlow(&flow);
}
