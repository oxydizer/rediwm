//! Three live viewports over one output. Tiled modes use their numbered
//! workspaces; stacking modes group windows without changing their geometry.
const std = @import("std");
const Server = @import("../Server.zig");
const Top = @import("../Toplevel.zig");
const Output = @import("../Output.zig");
const projection = @import("../projection.zig");
const sn = @import("../node.zig");
const workspaces = @import("../workspaces.zig");
const wlr = @import("wlroots");
const anim = @import("ui").anim;
const Vec = @import("../camera.zig").Vec;
const Self = @This();

pub const Pane = enum(c_uint) { none, left, center, right, background, desktop };
/// A pane's displayed edges, the box of the layout it shows (`sample`), and
/// the part its texture holds (`capture`, larger when zoomed out).
const Edges = extern struct { left: f64, right: f64, left_height: f64, right_height: f64, sample: wlr.Box, capture: wlr.Box };
pub const View = extern struct {
    source: wlr.Box,
    panes: [3]Edges,
    accent: [3]f32,
    progress: f32,
    border_growth: f32,
    sample_span: [3]f32,

    fn edges(view: View, pane: Pane) Edges {
        return view.panes[@backingInt(pane) - 1];
    }

    /// The part of the layout `pane` shows. Zoomed in, it is anchored at the
    /// top right for window controls; zoomed out, centered. Matches
    /// `rediwm_pane_shown`.
    fn shown(view: View, pane: Pane) struct { x: f64, y: f64, width: f64, height: f64 } {
        const sample = view.edges(pane).sample;
        const span: f64 = view.sample_span[@backingInt(pane) - 1];
        const ax: f64 = if (span > 1) 0.5 else 1;
        const ay: f64 = if (span > 1) 0.5 else 0;
        return .{
            .x = f(sample.x) + f(sample.width) * ax * (1 - span),
            .y = f(sample.y) + f(sample.height) * ay * (1 - span),
            .width = f(sample.width) * span,
            .height = f(sample.height) * span,
        };
    }

    fn inverse(view: View, pane: Pane, x: f64, y: f64) Vec {
        const quad = view.edges(pane);
        const span = quad.right - quad.left;
        if (span <= 0) return .{ .x = x, .y = y };
        const edge_x = std.math.clamp(x, quad.left, quad.right);
        const edge = (edge_x - quad.left) / span;
        const h = quad.left_height + (quad.right_height - quad.left_height) * edge;
        // A pane can be subpixel-wide during the opening/closing animation.
        const beyond = (x - edge_x) / @max(span, 1);
        const across = edge * quad.right_height / h + beyond * (quad.left_height * quad.right_height) / (h * h);
        const down = 0.5 + (y - view.mid()) / h;
        const onscreen = view.shown(pane);
        return .{ .x = onscreen.x + onscreen.width * across, .y = onscreen.y + onscreen.height * down };
    }

    fn forward(view: View, pane: Pane, point: Vec) Vec {
        const quad = view.edges(pane);
        const span = quad.right - quad.left;
        if (span <= 0) return point;
        const onscreen = view.shown(pane);
        const across = (point.x - onscreen.x) / onscreen.width;
        const down = (point.y - onscreen.y) / onscreen.height;
        const edge = std.math.clamp(across, 0, 1);
        const fraction = edge * quad.left_height / (quad.right_height + (quad.left_height - quad.right_height) * edge);
        const h = quad.left_height + (quad.right_height - quad.left_height) * fraction;
        const beyond = (across - edge) * h * h / (quad.left_height * quad.right_height);
        return .{ .x = quad.left + fraction * span + beyond * @max(span, 1), .y = view.mid() + (down - 0.5) * h };
    }

    fn mid(view: View) f64 {
        return f(view.source.y) + f(view.source.height) / 2;
    }

    fn at(view: View, x: f64, y: f64) Pane {
        for (view.panes, [_]Pane{ .left, .center, .right }) |bounds, pane| {
            if (x < bounds.left or x >= bounds.right) continue;
            const across = (x - bounds.left) / (bounds.right - bounds.left);
            const height = bounds.left_height + (bounds.right_height - bounds.left_height) * across;
            if (@abs(y - view.mid()) < height / 2) return pane;
        }
        return .none;
    }

    fn contains(view: View, x: f64, y: f64) bool {
        const source = view.source;
        return x >= f(source.x) and x < f(source.x + source.width) and y >= f(source.y) and y < f(source.y + source.height);
    }
};

output: ?*Output = null,
mat: ?*sn.Tree = null,
anchor: ?*sn.Rect = null,
wallpaper: ?struct { tree: *sn.Tree, buffer: *sn.Buffer } = null,
view: ?View = null,
center_zoom: u32 = 100,
peripheral_zoom: u32 = 100,
transition: anim.Anim = .{},
progress: f64 = 0,
look: anim.Anim = .{},
look_value: f32 = 0, // positive turns toward the left pane
flat_pane: Pane = .none,
ids: [3]u8 = .{ 1, 2, 3 },
stacking_center: u8 = 2,
stacking_focus: [3]?u64 = @splat(null),

pub fn toggle(server: *Server) void {
    if (server.greeter_mode or server.locker != null or server.polkit_dialog != null) return;
    workspaces.cancelGestures(server);
    const self = &server.world.panorama;
    if (self.output) |output| {
        self.holdLook();
        const target: f32 = if (self.requested()) 0 else 1;
        if (target == 0) self.flat_pane = .none;
        self.transition.retargetTo(anim.nowMs(), target, anim.curveFor(.camera_zoom));
        if (self.transition.completesInstantly()) {
            self.finishTransition(server);
        } else {
            output.wlr_output.scheduleFrame();
        }
        if (self.output != null) refreshSettings(server);
    } else if (server.getDefaultOutput()) |output| {
        open(server, output) catch |err| std.log.warn("Panorama: {s}", .{@errorName(err)});
    }
    server.input.processCursorMotion(0);
}

pub fn requested(self: *const Self) bool {
    return self.output != null and self.transition.to == 1;
}

fn open(server: *Server, output: *Output) !void {
    const self = &server.world.panorama;
    const layer = try server.desktop_tree.createSceneTree();
    errdefer layer.node.destroy();
    // Anchor the panes in the paint order and catch input over empty space.
    const anchor = try @import("../color.zig").createRect(layer, 1, 1, .{ .rgba = @splat(0) });
    if (!projection.setTreeOutput(&layer.node, output) or !projection.setTreePane(&layer.node, .background))
        return error.OutOfMemory;
    const wallpaper_tree = try server.background_tree.createSceneTree();
    errdefer wallpaper_tree.node.destroy();
    if (!projection.setTreeOutput(&wallpaper_tree.node, output) or
        !projection.setTreePane(&wallpaper_tree.node, .center) or
        !projection.setTreeInert(&wallpaper_tree.node, true)) return error.OutOfMemory;
    const wallpaper = try wallpaper_tree.createSceneBuffer(null);
    wallpaper.setFilterMode(.bilinear);

    if (!server.world.workspaces.active) if (@import("../ipc/handlers.zig").findFocusedToplevel(server)) |top| {
        if (top.currentOutput() == output) self.stacking_center = top.panorama_workspace;
    };
    self.output = output;
    self.mat = layer;
    self.anchor = anchor;
    self.wallpaper = .{ .tree = wallpaper_tree, .buffer = wallpaper };
    const now = anim.nowMs();
    self.transition.pulseTo(now, 0, 1, anim.curveFor(.camera_zoom));
    self.progress = self.transition.value(now);
    if (self.transition.completesInstantly()) self.transition.cancel(1);
    server.world.mini_map.hide();
    server.world.snapCamera();
    workspaces.finishTransitions(server);
    self.sync(server);
    self.refresh(server);
}

pub fn close(server: *Server) void {
    const self = &server.world.panorama;
    const output = self.output orelse return;
    if (server.scene_outputs.get(output.wlr_output)) |out| out.setPanorama(null);
    server.output_renderer.releasePanorama();
    if (self.mat) |layer| layer.node.destroy();
    if (self.wallpaper) |wallpaper| wallpaper.tree.node.destroy();
    const refocus = server.world.workspaces.active and if (@import("../ipc/handlers.zig").findFocusedToplevel(server)) |top| side(membership(top)) else false;
    self.output = null;
    if (!server.world.workspaces.active) if (server.xwayland) |xwayland| {
        xwayland.pointer_queue.reset(xwayland);
        xwayland.preferWorkspace(0);
    };
    self.mat = null;
    self.anchor = null;
    self.wallpaper = null;
    self.view = null;
    self.transition.cancel(0);
    self.progress = 0;
    self.look.cancel(0);
    self.look_value = 0;
    self.flat_pane = .none;
    server.world.presented = null;
    // Side workspaces return to the full usable box.
    refitCovers(server, output, self.ids, self.center_zoom != 100, false);
    self.center_zoom = 100;
    self.peripheral_zoom = 100;
    server.world.workspaces.tiler.schedule(server);
    self.refresh(server);
    if (refocus and !server.shutting_down) workspaces.focusFallback(server, output.workspace_id);
}

fn finishTransition(self: *Self, server: *Server) void {
    if (!self.requested()) return close(server);
    self.transition.cancel(1);
    self.progress = 1;
    server.world.presented = null;
}

const Frame = struct { active: bool = false, refresh_pointer: bool = false };

pub fn tick(self: *Self, output: *Output, now: i64) Frame {
    if (self.output != output) return .{};
    if (self.transition.active()) {
        _ = self.transition.sampleChanged(now, 0.001);
        self.progress = std.math.clamp(self.transition.value(now), 0, 1);
        if (!self.transition.settled(now)) return .{ .active = true };
        self.finishTransition(output.server);
        return .{ .refresh_pointer = true };
    }
    if (!self.look.active() and self.look_value == self.look.to) return .{};
    if (self.lookHeld(&output.server.input)) {
        self.holdLook();
        return .{};
    }
    if (self.look.settled(now)) self.look.cancel(self.look.to);
    const value = std.math.clamp(self.look.value(now), -1, 1);
    const changed = self.look_value != value;
    self.look_value = value;
    return .{ .active = self.look.active(), .refresh_pointer = changed };
}

fn sideWidth(area: wlr.Box, percent: u32) f64 {
    return f(area.width) * f(percent) / 100 + 2 * verticalMargin(area);
}

fn verticalMargin(area: wlr.Box) f64 {
    return @min(14, f(@min(area.width, area.height)) * 0.025);
}

fn lookHeld(_: *const Self, input: *const @import("../Input.zig")) bool {
    return input.panorama_buttons != 0 or input.active_buttons != 0 or
        input.cursor_mode != .passthrough or input.tiling_grab != null or input.seat.drag != null;
}

pub fn pointerHover(self: *Self, unobstructed: bool) void {
    const output = self.output orelse return;
    const view = self.view orelse return;
    if (!self.requested() or self.transition.active()) return;
    const input = &output.server.input;
    if (self.lookHeld(input)) return;
    const x = input.cursor.x;
    const pane = view.at(x, input.cursor.y);
    if (self.flat_pane != pane) self.flat_pane = .none;
    var target: f32 = 0;
    if (side(pane) and (unobstructed or self.flat_pane == pane)) {
        // Measure from the fixed screen edge. A moving fold must never
        // deepen its own turn while the pointer is stationary.
        const from_edge = if (pane == .left) x - f(view.source.x) else f(view.source.x + view.source.width) - x;
        // Reaching the outermost logical pixel keeps this pane flat until
        // the pointer leaves its displayed bounds.
        if (from_edge <= 1) self.flat_pane = pane;
        const direction: f32 = if (pane == .left) 1 else -1;
        const span = sideWidth(view.source, output.server.config.compositor.panorama_width);
        const distance = if (self.flat_pane == pane) 0 else std.math.clamp(from_edge / span, 0, 1);
        target = direction * @as(f32, @floatCast(1 - distance * distance));
    }
    if (self.look.to == target) return;
    self.look.retargetTo(anim.nowMs(), target, anim.curveFor(.camera_zoom));
    output.wlr_output.scheduleFrame();
}

/// Pin the displayed geometry before a press records its hit and drag offset.
pub fn holdLook(self: *Self) void {
    if (self.output != null) self.look.cancel(self.look_value);
}

const Config = @import("config").loader.CompositorConfig;

/// The displayed panes: the two folds and the four edge heights, from the
/// outer left edge to the outer right one.
const Shape = struct { b: f64, c: f64, left_outer: f64, left_fold: f64, right_fold: f64, right_outer: f64 };

/// `widening` is how much wider, as a fraction of its resting width, a side
/// pane gets when fully turned toward the viewer (`turnWidening`).
fn shape(area: wlr.Box, config: *const Config, progress: f64, turn: f64, widening: f64) Shape {
    const width = f(area.width);
    const height = f(area.height);
    const side_span = sideWidth(area, config.panorama_width) * progress;
    const rest_height = height * (width - 2 * side_span) / width;
    const perspective_height = rest_height + (height - 2 * verticalMargin(area) * progress - rest_height) * f(config.panorama_angle) / 100;
    // Turn toward one monitor: its fold opens and the far side recedes.
    // The center shares both seams for input and paint.
    const shift = side_span * widening * turn;
    const grow = @min(side_span * 0.15, (perspective_height - rest_height) * width / height) * @abs(turn);
    const left_edge = f(area.x) + side_span + shift - (if (turn < 0) grow else 0);
    const right_edge = f(area.x + area.width) - side_span + shift + (if (turn > 0) grow else 0);
    const taper = height * (right_edge - left_edge) / (width * perspective_height);
    const overall_scale = 1 + (f(config.panorama_height) / 100 - 1) * progress;
    const peripheral_scale = 1 + (f(config.panorama_peripheral_height) / 100 - 1) * progress;
    const center_height = height * taper * overall_scale;
    // The full height the perspective gives an edge.
    const full_height = height * overall_scale;
    // The side panes share the center's edges at the folds, so the borders
    // run on unbroken. Only the outer edges grow, toward the full height.
    // All edges meet the midline at the same y.
    const side_inner = center_height;
    const side_outer = side_inner + (full_height - side_inner) * peripheral_scale;
    // A side pane turned toward the viewer stands upright at the full
    // height. The center's shared edge follows the fold so the seam stays closed.
    const left: f64 = @max(0, turn);
    const right: f64 = @max(0, -turn);
    return .{
        .b = left_edge,
        .c = right_edge,
        .left_outer = side_outer + (full_height - side_outer) * left,
        .left_fold = side_inner + (full_height - side_inner) * left,
        .right_fold = side_inner + (full_height - side_inner) * right,
        .right_outer = side_outer + (full_height - side_outer) * right,
    };
}

/// A fully open side pane at rest: its width over its mean edge height.
fn restingAspect(area: wlr.Box, config: *const Config) f64 {
    const rest = shape(area, config, 1, 0, 0);
    return (rest.b - f(area.x)) / ((rest.left_outer + rest.left_fold) / 2);
}

/// How much wider a side pane gets when turned toward the viewer: enough to
/// keep its proportions at the full height. The far pane keeps some width.
fn turnWidening(area: wlr.Box, config: *const Config) f64 {
    const rest = shape(area, config, 1, 0, 0);
    const full_height = f(area.height) * f(config.panorama_height) / 100;
    return std.math.clamp(full_height / ((rest.left_outer + rest.left_fold) / 2) - 1, 0, 0.85);
}

/// The part of the usable area a side workspace is laid out in. It has the
/// resting pane's proportions, so the pane shows its windows unsqueezed. It
/// depends only on the area and settings, never on a fold or turn, so
/// animations send no configures.
fn sideBox(area: wlr.Box, config: *const Config) wlr.Box {
    const width: i32 = @intFromFloat(std.math.clamp(@round(f(area.height) * restingAspect(area, config)), 1, f(area.width)));
    return .{ .x = area.x + @divTrunc(area.width - width, 2), .y = area.y, .width = width, .height = area.height };
}

pub fn sync(self: *Self, server: *Server) void {
    const output = self.output orelse return;
    const area = output.usableBox();
    if (!output.isLogicallyEnabled() or area.width < 32 or area.height < 32) return close(server);
    const out = server.scene_outputs.get(output.wlr_output) orelse return close(server);
    const config = &server.config.compositor;
    const progress = self.progress;
    const x1 = f(area.x);
    const x2 = f(area.x + area.width);
    const shaped = shape(area, config, progress, self.look_value, turnWidening(area, config));
    const side_box = sideBox(area, config);
    const center_span = sampleSpan(config.panorama_zoom, progress);
    const peripheral_span = sampleSpan(config.panorama_peripheral_zoom, progress);
    const accent = @import("ui").theme.shellPalette().accent;
    // The bright band of the move flame occupies about a fifth of its glow reach.
    // Pulse with the fold position so reversing a toggle keeps the same width.
    const border_growth: f32 = if (progress > 0 and progress < 1) blk: {
        const effects = server.config.effects;
        const reach = @import("../effects/border.zig").glowReach(effects.find(effects.window_move.preset) orelse .{}, 1);
        break :blk 0.2 * reach * @as(f32, @floatCast(4 * progress * (1 - progress)));
    } else 0;
    const side_capture = capture(side_box, config.panorama_peripheral_zoom);
    const view: View = .{
        .source = area,
        .panes = .{
            .{ .left = x1, .right = shaped.b, .left_height = shaped.left_outer, .right_height = shaped.left_fold, .sample = side_box, .capture = side_capture },
            .{ .left = shaped.b, .right = shaped.c, .left_height = shaped.left_fold, .right_height = shaped.right_fold, .sample = area, .capture = capture(area, config.panorama_zoom) },
            .{ .left = shaped.c, .right = x2, .left_height = shaped.right_fold, .right_height = shaped.right_outer, .sample = side_box, .capture = side_capture },
        },
        .accent = accent[0..3].*,
        .progress = @floatCast(progress),
        .border_growth = border_growth,
        .sample_span = .{ peripheral_span, center_span, peripheral_span },
    };
    const ids: [3]u8 = if (server.world.workspaces.active) neighbors(&server.world.workspaces, output) else .{
        if (self.stacking_center == 1) 3 else self.stacking_center - 1,
        self.stacking_center,
        if (self.stacking_center == 3) 1 else self.stacking_center + 1,
    };
    const previous = self.ids;
    // Refit windows when they switch panes or their pane changes size or zoom.
    const source_changed = self.view == null or !std.meta.eql(self.view.?.source, area);
    const refit_center = self.center_zoom != config.panorama_zoom or (source_changed and config.panorama_zoom != 100);
    const refit_peripheral = self.peripheral_zoom != config.panorama_peripheral_zoom or
        self.view == null or !std.meta.eql(self.view.?.panes[0].sample, side_box);
    if (self.view == null or !std.meta.eql(self.view.?, view)) {
        const cover_changed = self.view == null or !std.meta.eql(self.view.?.panes[1].capture, view.panes[1].capture);
        self.view = view;
        if (source_changed) {
            self.mat.?.node.setPosition(area.x, area.y);
            self.anchor.?.setSize(area.width, area.height);
        }
        if (cover_changed) self.syncWallpaper(server);
        self.wallpaper.?.buffer.setOpacity(@floatCast(progress));
        out.setPanorama(&view);
        server.world.presented = null;
    }
    self.ids = ids;
    if (!refit_center and !refit_peripheral and std.meta.eql(previous, ids)) return;
    self.center_zoom = config.panorama_zoom;
    self.peripheral_zoom = config.panorama_peripheral_zoom;
    server.world.workspaces.tiler.schedule(server);
    refitCovers(server, output, previous, refit_center, refit_peripheral);
}

/// The center pane's wallpaper covers everything it can show.
pub fn syncWallpaper(self: *Self, server: *const Server) void {
    const wallpaper = self.wallpaper orelse return;
    const view = self.view orelse return;
    const image = server.wallpaper orelse return;
    image.attachCover(wallpaper.buffer, view.panes[1].capture);
}

/// The layout a pane zoomed out to `zoom` percent shows of `box` once fully
/// open: `box` grown around its center. Zoomed in, `box` itself; the pane
/// then crops it (`maximizeBox`).
fn paneReach(box: wlr.Box, zoom: u32) wlr.Box {
    if (zoom >= 100 or box.width <= 0 or box.height <= 0) return box;
    const width: i32 = @intFromFloat(@floor(f(box.width) * 100 / f(zoom)));
    const height: i32 = @intFromFloat(@floor(f(box.height) * 100 / f(zoom)));
    return .{ .x = box.x - @divTrunc(width - box.width, 2), .y = box.y - @divTrunc(height - box.height, 2), .width = width, .height = height };
}

/// What a pane's texture holds: its sample, or a little more than its reach
/// when zoomed out, so rounding never samples past the edge. It stays the same
/// while the panes fold, so the texture is not reallocated each frame.
fn capture(sample: wlr.Box, zoom: u32) wlr.Box {
    if (zoom >= 100) return sample;
    const reach = paneReach(sample, zoom);
    return .{ .x = reach.x - 1, .y = reach.y - 1, .width = reach.width + 2, .height = reach.height + 2 };
}

fn sampleSpan(zoom: u32, progress: f64) f32 {
    return @floatCast(1 / (1 + (f(zoom) / 100 - 1) * progress));
}

fn zoomOn(output: *const Output, pane: Pane) u32 {
    const config = &output.server.config.compositor;
    return if (side(pane)) config.panorama_peripheral_zoom else config.panorama_zoom;
}

fn neighbors(manager: *const workspaces, output: *Output) [3]u8 {
    const center = output.workspace_id;
    var local: [workspaces.count + 1]bool = @splat(false);
    var total: usize = 0;
    for (manager.slots[0..workspaces.count], 1..) |slot, i| {
        if (slot.output != output) continue;
        local[i] = true;
        total += 1;
    }
    for (manager.slots[0..workspaces.count], 1..) |slot, i| {
        if (total >= 3) break;
        if (slot.exists) continue;
        local[i] = true;
        total += 1;
    }
    var result: [3]u8 = .{ 0, center, 0 };
    if (center == 0) return result;
    for (1..workspaces.count) |distance| {
        const left = 1 + (center - 1 + workspaces.count - distance) % workspaces.count;
        const right = 1 + (center - 1 + distance) % workspaces.count;
        if (result[0] == 0 and local[left] and result[2] != left) result[0] = @intCast(left);
        if (result[2] == 0 and local[right] and result[0] != right) result[2] = @intCast(right);
        if (result[0] != 0 and result[2] != 0) break;
    }
    return result;
}

pub fn refresh(self: *Self, server: *Server) void {
    server.world.presented = null;
    workspaces.refresh(&server.world.workspaces, server);
    if (self.output) |output| if (server.scene_outputs.get(output.wlr_output)) |out| out.damageWhole();
    refreshSettings(server);
}

fn refreshSettings(server: *Server) void {
    if (server.input.open_control_center) |cc| if (cc.showingPage(.desktop)) cc.refresh();
}

pub fn membership(top: *const Top) Pane {
    const self = &top.server.world.panorama;
    return paneIn(top, self.output orelse return .none, self.ids);
}

/// The pane `top` shows in when Panorama on `output` shows workspaces `ids`.
fn paneIn(top: *const Top, output: *const Output, ids: [3]u8) Pane {
    const tiled = top.server.world.workspaces.active;
    const owner = if (tiled) top else root(top);
    if (owner.currentOutput() != output) return .none;
    const id = if (tiled) top.workspace_id else owner.panorama_workspace;
    for (ids, [_]Pane{ .left, .center, .right }) |candidate, pane| {
        if (id != 0 and id == candidate) return pane;
    }
    return .none;
}

pub fn side(pane: Pane) bool {
    return pane == .left or pane == .right;
}

pub fn mapStacking(top: *Top) void {
    const self = &top.server.world.panorama;
    if (top.parentWindow() != null or top.panorama_assigned) return;
    if (self.output != null and top.currentOutput() == self.output) top.panorama_workspace = self.stacking_center;
    top.panorama_assigned = true;
}

pub fn rememberFocus(top: *Top) void {
    const self = &top.server.world.panorama;
    if (membership(top) == .none) return;
    self.stacking_focus[root(top).panorama_workspace - 1] = top.id;
}

pub fn activate(server: *Server, pane: Pane) void {
    const self = &server.world.panorama;
    if (!side(pane) or server.locker != null or server.polkit_dialog != null) return;
    const id = self.ids[@backingInt(pane) - 1];
    if (id == 0) return;
    if (server.world.workspaces.active) {
        const slot = &server.world.workspaces.slots[id - 1];
        if (slot.output == null) slot.output = self.output;
        server.world.workspaces.switchTo(server, id);
    } else {
        workspaces.cancelGestures(server);
        self.stacking_center = id;
        self.sync(server);
        self.refresh(server);
        const applying = server.undo.applying;
        server.undo.applying = true;
        defer server.undo.applying = applying;
        if (self.stacking_focus[id - 1]) |focused| {
            if (server.findToplevelById(focused)) |top| if (membership(top) == .center and @import("../window_tabs.zig").visible(top)) {
                server.world.focus(top);
                return;
            };
        }
        var tops = server.world.toplevels.iterator(.forward);
        while (tops.next()) |top| {
            if (membership(top) != .center or !@import("../window_tabs.zig").visible(top)) continue;
            server.world.focus(top);
            return;
        }
        workspaces.clearFocus(server);
    }
}

pub fn paneAt(server: *const Server, x: f64, y: f64) Pane {
    const view = server.world.panorama.view orelse return .none;
    return view.at(x, y);
}

pub fn workspaceAt(server: *const Server, x: f64, y: f64) ?u8 {
    const pane = paneAt(server, x, y);
    if (pane == .none) return null;
    return server.world.panorama.ids[@backingInt(pane) - 1];
}

pub fn overMat(server: *const Server, x: f64, y: f64) bool {
    const view = server.world.panorama.view orelse return false;
    return view.contains(x, y);
}

/// A grab keeps its original pane even outside its edges. The projection
/// continues along the edge tangent there so local coordinates stay finite.
pub fn sourcePoint(server: *const Server, pane: Pane, x: f64, y: f64) Vec {
    if (pane != .none) if (server.world.panorama.view) |view| return view.inverse(pane, x, y);
    return .{ .x = x, .y = y };
}

pub fn displayPoint(server: *const Server, pane: Pane, point: Vec) Vec {
    if (pane != .none) if (server.world.panorama.view) |view| return view.forward(pane, point);
    return point;
}

pub const Bounds = struct { left: f64, top: f64, right: f64, bottom: f64 };

pub fn displayBounds(server: *const Server, pane: Pane, box: Bounds) Bounds {
    if (pane == .none) return box;
    const top_left = displayPoint(server, pane, .{ .x = box.left, .y = box.top });
    const top_right = displayPoint(server, pane, .{ .x = box.right, .y = box.top });
    const bottom_left = displayPoint(server, pane, .{ .x = box.left, .y = box.bottom });
    const bottom_right = displayPoint(server, pane, .{ .x = box.right, .y = box.bottom });
    return .{ .left = top_left.x, .top = @min(top_left.y, top_right.y), .right = top_right.x, .bottom = @max(bottom_left.y, bottom_right.y) };
}

pub fn layoutBoxFor(top: *const Top, box: wlr.Box) wlr.Box {
    if (@import("../hybrid_zones.zig").forWindow(top)) |zone| {
        const top_left = zone.display(f(box.x), f(box.y));
        const bottom_right = zone.display(f(box.x + box.width), f(box.y + box.height));
        const round = @import("../hybrid_zones.zig").round;
        return .{ .x = round(top_left.x), .y = round(top_left.y), .width = round(bottom_right.x) - round(top_left.x), .height = round(bottom_right.y) - round(top_left.y) };
    }
    const bounds = displayBounds(top.server, membership(top), .{ .left = f(box.x), .top = f(box.y), .right = f(box.x) + f(box.width), .bottom = f(box.y) + f(box.height) });
    const x: i32 = @intFromFloat(@round(bounds.left));
    const y: i32 = @intFromFloat(@round(bounds.top));
    return .{ .x = x, .y = y, .width = @as(i32, @intFromFloat(@round(bounds.right))) - x, .height = @as(i32, @intFromFloat(@round(bounds.bottom))) - y };
}

/// Maximize in the part of `box` sampled by a fully opened pane. Keep
/// this size steady while the panes fold or turn to avoid per-frame configures.
/// Zoomed out, callers already pass the pane's reach, which it shows whole.
pub fn maximizeBox(top: *const Top, output: *const Output, box: wlr.Box) wlr.Box {
    if (output.server.world.panorama.output != output) return box;
    return zoomedInBox(box, zoomOn(output, membership(top)));
}

fn zoomedInBox(box: wlr.Box, zoom: u32) wlr.Box {
    if (box.width <= 0 or box.height <= 0 or zoom <= 100) return box;
    const span = 100 / f(zoom);
    const width: i32 = @intFromFloat(@floor(f(box.width) * span));
    const height: i32 = @intFromFloat(@floor(f(box.height) * span));
    return .{ .x = box.x + box.width - width, .y = box.y, .width = width, .height = height };
}

/// The pane Panorama on `output` shows tiled workspace `id` in.
fn paneOf(output: *const Output, id: u8) Pane {
    const self = &output.server.world.panorama;
    if (self.output != output or self.view == null or id == 0 or !output.server.world.workspaces.active) return .none;
    for (self.ids, [_]Pane{ .left, .center, .right }) |candidate, pane| if (id == candidate) return pane;
    return .none;
}

/// The box of the layout `pane` lays its windows out in on `output`: the
/// usable box, or the narrower box of a side pane, grown when zoomed out.
fn paneBox(output: *Output, pane: Pane) wlr.Box {
    const view = output.server.world.panorama.view orelse return output.usableBox();
    if (pane == .none) return output.usableBox();
    const sample = if (side(pane)) view.edges(pane).sample else output.usableBox();
    return paneReach(sample, zoomOn(output, pane));
}

/// The box workspace `id` is laid out in on `output`.
pub fn workspaceBox(output: *Output, id: u8) wlr.Box {
    if (@import("../hybrid_zones.zig").view(output, id)) |zone| return zone.logical;
    return paneBox(output, paneOf(output, id));
}

/// The usable box `top` is maximized in on `output`.
pub fn maximizeFor(zone: *const Top, output: *Output) wlr.Box {
    if (@import("../hybrid_zones.zig").view(output, zone.workspace_id)) |zone_view| return zone_view.logical;
    if (zone.server.world.panorama.output != output) return output.usableBox();
    const pane = membership(zone);
    return zoomedInBox(paneBox(output, pane), zoomOn(output, pane));
}

/// What a fullscreen window covers when its workspace shows in `pane` on
/// `output`: what a side pane shows instead of the whole output, and in a
/// zoomed-out center the output grown like the pane. Elsewhere `box`.
fn coverIn(output: *const Output, pane: Pane, box: wlr.Box) wlr.Box {
    const self = &output.server.world.panorama;
    if (self.output != output) return box;
    const view = self.view orelse return box;
    const zoom = zoomOn(output, pane);
    if (side(pane)) return zoomedInBox(paneReach(view.edges(pane).sample, zoom), zoom);
    return if (pane == .center) paneReach(box, zoom) else box;
}

pub fn fullscreenBox(top: *const Top, output: *const Output, box: wlr.Box) wlr.Box {
    return coverIn(output, membership(top), box);
}

/// The box a fullscreen window on tiled workspace `id` covers on `output`.
pub fn workspaceCover(output: *const Output, id: u8) wlr.Box {
    return coverIn(output, paneOf(output, id), output.cached_box);
}

/// Refits maximized and fullscreen windows whose pane or pane geometry changed.
fn refitCovers(server: *Server, output: *Output, previous: [3]u8, center: bool, peripheral: bool) void {
    if (server.shutting_down or !output.isLogicallyEnabled() or Output.fromWlr(output.wlr_output) != output) return;
    var tops = server.world.toplevels.iterator(.forward);
    while (tops.next()) |top| {
        if ((!top.maximized and !top.fullscreen) or top.currentOutput() != output) continue;
        const now = membership(top);
        const before = paneIn(top, output, previous);
        const moved = now != before and (side(now) or side(before) or zoomOn(output, .center) < 100);
        const changed = if (side(now)) peripheral else center;
        if (!moved and !changed) continue;
        if (top.fullscreen) {
            top.setFullscreenOn(output);
        } else top.setMaximizedOn(output);
    }
}

pub fn worldFor(top: *const Top, x: f64, y: f64) Vec {
    if (@import("../hybrid_zones.zig").forWindow(top)) |zone| return zone.source(x, y);
    const point = sourcePoint(top.server, membership(top), x, y);
    return top.server.world.toWorld(point.x, point.y);
}

fn destination(top: *const Top) Pane {
    const from = membership(top);
    if (from == .none) return .none;
    const server = top.server;
    const to = paneAt(server, server.input.cursor.x, server.input.cursor.y);
    return if (to != from) to else .none;
}

pub fn dropPreview(top: *Top) bool {
    return @import("../hybrid_zones.zig").preview(top) or preview(top.server, destination(top));
}

fn preview(server: *Server, pane: Pane) bool {
    if (pane == .none or server.world.panorama.ids[@backingInt(pane) - 1] == 0) return false;
    const view = server.world.panorama.view.?;
    const quad = view.edges(pane);
    const height = @min(quad.left_height, quad.right_height);
    const rect: wlr.Box = .{
        .x = @intFromFloat(@round(quad.left + 4)),
        .y = @intFromFloat(@round(view.mid() - height / 2 + 4)),
        .width = @intFromFloat(@max(1, @round(quad.right - quad.left - 8))),
        .height = @intFromFloat(@max(1, @round(height - 8))),
    };
    server.input.move_snap.preview.show(server.overlay_tree, rect);
    return true;
}

pub fn drop(top: *Top, offset: ?Vec) bool {
    if (@import("../hybrid_zones.zig").drop(top, offset)) return true;
    const server = top.server;
    const pane = destination(top);
    if (pane == .none or server.locker != null or server.polkit_dialog != null) return false;
    const self = &server.world.panorama;
    const id = self.ids[@backingInt(pane) - 1];
    if (id == 0) return false;
    if (pane == .center) if (offset) |grab| {
        const point = self.view.?.inverse(pane, server.input.cursor.x, server.input.cursor.y);
        const world = server.world.toWorld(point.x, point.y);
        top.setPosition(@intFromFloat(@round(world.x - grab.x)), @intFromFloat(@round(world.y - grab.y)));
        const output = self.output.?;
        _ = top.moveFromUsableToOutput(output.usableBox(), output);
    };
    if (server.world.workspaces.active) {
        @import("../layout_undo.zig").includeDestination(server, id);
        server.world.workspaces.moveBetweenPanes(top, id, side(pane));
    } else {
        setStackingWorkspace(top, id);
        if (side(pane)) top.setMaximizedOn(self.output.?);
        self.refresh(server);
        server.world.focus(top);
    }
    return true;
}

pub fn stackingWorkspace(top: *const Top) ?u8 {
    if (top.server.world.workspaces.active or membership(top) == .none) return null;
    return root(top).panorama_workspace;
}

pub fn setStackingWorkspace(top: *Top, id: u8) void {
    const leader = root(top);
    leader.panorama_workspace = id;
    if (leader.tab_group != 0) {
        var tops = top.server.world.toplevels.iterator(.forward);
        while (tops.next()) |member| if (member.tab_group == leader.tab_group) {
            member.panorama_workspace = id;
        };
    }
}

fn root(top: *const Top) *Top {
    var result = @constCast(top);
    for (0..32) |_| result = result.parentWindow() orelse return result;
    return result;
}

fn f(value: anytype) f64 {
    return @floatFromInt(value);
}
