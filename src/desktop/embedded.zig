//! The desktop drawn by the compositor itself, enabled by `[desktop] enabled`
//! (plan-fold-desktop-into-compositor.md, Phase 2).
//!
//! `App` paints into one retained canvas. The canvas is published as fixed
//! tiles in `world_desktop_tree`: a change swaps and uploads only the tiles it
//! touches, and hands projection its exact damage. A single output-sized
//! buffer would re-upload the whole output on GLES2 for every hover frame and,
//! without damage, repaint the whole output as well.
//!
//! The canvas exists only while the desktop paints: it is allocated zeroed on
//! demand (untouched pages cost nothing), knows which tiles it holds, and is
//! freed `canvas_idle_ms` after the last paint; a tile it no longer holds is
//! repainted whole the next time damage reaches it. A tile with no visible
//! pixel is transparent, so it is neither uploaded nor drawn (2026-11-25: a
//! drag over the desktop drew 27 such tiles a frame, +27% instructions, and
//! the canvas kept 16 MB at 2560x1600).
//!
//! The filesystem worker stays a thread. The compositor thread only paints,
//! and wakes for worker results, deadlines and animation frames; an idle
//! desktop arms no timer.
const std = @import("std");
const platform = @import("platform");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const sn = @import("../node.zig");
const pixman = @import("pixman");

const c = @import("c_gfx");
const app_mod = @import("app.zig");
const host_mod = @import("host.zig");
const Worker = @import("watcher.zig").Worker;
const grid = @import("grid.zig");
const Server = @import("../Server.zig");
const Output = @import("../Output.zig");
const geometry = @import("../geometry.zig");
const SceneData = @import("../scene_data.zig").SceneData;
const clipboard = @import("../clipboard.zig");
const DropTarget = @import("../desktop_drop.zig").Target;
const dnd = @import("dnd.zig");
const embedded_drag = @import("embedded_drag.zig");
const app_scope = @import("../session/app_scope.zig");
const embedded_tiles = @import("embedded_tiles.zig");

const log = std.log.scoped(.desktop);
const a = std.heap.c_allocator;

/// Logical tile edge. 240 × any scale in 1/120 steps (wp_fractional_scale's
/// unit) is a whole number of device pixels, so tiles meet without seams.
pub const tile_logical: i32 = 240;

pub const Desktop = struct {
    server: *Server,
    worker: *Worker,
    app: app_mod.App,
    tree: *sn.Tree,
    wallpaper_tree: *sn.Tree,
    overlay: *sn.Buffer,
    overlay_rect: ?grid.Rect = null,
    output: ?*Output = null,
    /// Layout box and scale the canvas and tiles were built for.
    box: wlr.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    scale: f32 = 0,
    /// Zeroed by calloc, empty while the desktop is idle (see the file comment).
    canvas: []u32 = &.{},
    surface: ?*c.cairo_surface_t = null,
    canvas_width: i32 = 0,
    canvas_height: i32 = 0,
    /// When an idle canvas is freed; null without a canvas.
    canvas_release_at: ?i64 = null,
    /// The timer is armed for `canvas_release_at` alone, not for the App.
    timer_for_canvas: bool = false,
    tiles: std.ArrayList(Tile) = .empty,
    /// One background per output, beneath zone wallpapers and desktop icons.
    wallpaper_views: std.ArrayList(WallpaperView) = .empty,
    wake: ?*wl.EventSource = null,
    timer: ?*wl.EventSource = null,
    notification_timer: ?*wl.EventSource = null,
    notification_children: [8]platform.child.Pid = undefined,
    notification_count: usize = 0,
    properties_executor: ?*@import("properties_executor.zig").Executor = null,
    properties_sizes: ?*@import("../files/dirsize.zig").Pool = null,
    properties_wake: ?*wl.EventSource = null,
    /// Something happened since the last tick: a worker result, a deadline,
    /// input, or a layout change. Otherwise only animation needs frames.
    pending: bool = true,
    animating: bool = false,
    /// Keys go to the desktop, as shell UI: compositor bindings still win,
    /// and no client (or input method) holds keyboard focus meanwhile.
    keyboard_focused: bool = false,
    focus_change: wl.Listener(*wlr.Seat.event.KeyboardFocusChange) = .init(focusChanged),
    cursor: host_mod.Cursor = .normal,
    /// The pointer is over the desktop, so its cursor is the desktop's.
    hovered: bool = false,
    drop_target: DropTarget = .{},
    /// The worker is reading a drop or paste; one runs at a time.
    transfer: enum { none, drop, paste } = .none,
    /// Hit-test role shared by every tile.
    scene_data: SceneData = undefined,
    /// The seat-client stand-in for drags that leave the desktop
    /// (`embedded_drag.zig`): zeroed, naming only the seat.
    stand_in: embedded_drag.StandIn align(@alignOf(wlr.Seat.Client)) = @splat(0),
    own_drag_destroy: wl.Listener(*wlr.Drag) = .init(embedded_drag.ownDragDestroyed),
    /// The picture following a drag this desktop handed over.
    own_icon: ?*sn.Tree = null,
    own_copy_badge: ?*sn.Buffer = null,

    pub fn dragModifiers(self: *Desktop, ctrl: bool) void {
        if (self.app.dragging and self.app.ctrl != ctrl) {
            self.app.ctrl = ctrl;
            self.app.damageDrag();
            self.schedule();
        }
        if (self.own_copy_badge) |badge| badge.node.setEnabled(ctrl);
    }

    pub const handOver = embedded_drag.handOver;
    pub const dropOwn = embedded_drag.dropOwn;

    const DropAt = struct {
        destination: dnd.Destination,
        path: ?[]const u8 = null,
        volume: ?@import("mounted_volumes.zig").Target = null,
    };

    const WallpaperView = struct {
        output: *Output,
        node: *sn.Buffer,
        box: wlr.Box,
        scale: f32,
        /// The App wallpaper revision this view shows; null repaints it.
        revision: ?u64 = null,
    };

    pub const Tile = struct {
        node: *sn.Buffer,
        /// Device-pixel rectangle within the canvas.
        x: i32,
        y: i32,
        w: i32,
        h: i32,
        /// Logical rectangle, for damage.
        logical: grid.Rect,
        /// The canvas holds this tile's current pixels.
        valid: bool = false,
        /// The tile has a visible pixel. An empty tile's node is transparent:
        /// never drawn, still the desktop for input, its texture kept.
        shown: bool = false,
        /// The node has a texture.
        textured: bool = false,
    };

    pub const canvas_idle_ms = 3000;

    pub fn create(server: *Server) !*Desktop {
        var child_env = try server.environ.createMap(a);
        const worker = blk: {
            errdefer child_env.deinit();
            try server.applyChildEnv(&child_env);
            break :blk try Worker.init(server.io, server.environ, child_env);
        };
        errdefer worker.deinit();
        const tree = try server.world_desktop_tree.createSceneTree();
        errdefer tree.node.destroy();
        const wallpaper_tree = try server.world_desktop_tree.createSceneTree();
        errdefer wallpaper_tree.node.destroy();
        wallpaper_tree.node.lowerToBottom();
        const overlay = try server.overlay_tree.createSceneBuffer(null);
        errdefer overlay.node.destroy();
        if (!@import("../projection.zig").setTreePane(&overlay.node, .desktop)) return error.OutOfMemory;
        overlay.node.setEnabled(false);
        overlay.point_accepts_input = overlayAcceptsInput;
        overlay.setFilterMode(.bilinear);
        const self = try a.create(Desktop);
        errdefer a.destroy(self);
        self.* = .{ .server = server, .worker = worker, .app = .{ .worker = worker, .separate_overlays = true, .separate_wallpaper = true }, .tree = tree, .wallpaper_tree = wallpaper_tree, .overlay = overlay };
        self.app.host = .{ .ctx = self, .vtable = &vtable };
        self.scene_data = .{ .role = .{ .desktop = self } };
        self.scene_data.attach(&overlay.node);
        server.input.seat.keyboard_state.events.focus_change.add(&self.focus_change);
        errdefer self.focus_change.link.remove();
        const loop = server.wl_server.getEventLoop();
        self.wake = try loop.addFd(*Desktop, worker.wake_main, .{ .readable = true }, workerWake, self);
        errdefer self.wake.?.remove();
        self.timer = try loop.addTimer(*Desktop, deadline, self);
        errdefer self.timer.?.remove();
        self.notification_timer = try loop.addTimer(*Desktop, notificationDeadline, self);
        errdefer self.notification_timer.?.remove();
        // Explicit headless-test hook until the Properties menu submits requests.
        // Use the real event-loop registration and retirement paths. "paused"
        // leaves a queued metadata read for Desktop.destroy to cancel.
        if (server.environ.getPosix("REDIWM_TEST_DESKTOP_PROPERTIES_LIFECYCLE")) |mode| {
            if (std.mem.eql(u8, mode, "active") or std.mem.eql(u8, mode, "paused")) {
                const executor = try self.ensurePropertiesExecutor();
                errdefer self.retireProperties();
                if (std.mem.eql(u8, mode, "paused")) {
                    _ = c.pthread_mutex_lock(&executor.mutex);
                    executor.paused = true;
                    _ = c.pthread_mutex_unlock(&executor.mutex);
                }
                const fixture = server.environ.getPosix("REDIWM_TEST_DESKTOP_PROPERTIES_FIXTURE") orelse "/";
                try self.app.properties_dialog.open(executor, &.{fixture}, null);
            }
        }
        self.syncLayout();
        return self;
    }

    pub fn destroy(self: *Desktop) void {
        if (self.server.storage_owner) |owner| owner.detachDesktop();
        self.retireProperties();
        if (self.notification_timer) |source| source.remove();
        self.reapNotifications();
        if (self.notification_count != 0) log.warn("desktop notification shutdown: {d} pending children", .{self.notification_count});
        for (self.notification_children[0..self.notification_count]) |pid| platform.child.killAndReap(pid);
        embedded_drag.cancelOwn(self);
        if (self.wake) |source| source.remove();
        if (self.timer) |source| source.remove();
        self.focus_change.link.remove();
        if (self.drop_target.active) self.drop_target.finish(false);
        // Tile buffers still locked by the scene return to the pool when
        // wlroots releases them; none of them points back at this desktop.
        self.tree.node.destroy();
        self.wallpaper_tree.node.destroy();
        self.overlay.node.destroy();
        self.freeCanvas();
        self.tiles.deinit(a);
        self.wallpaper_views.deinit(a);
        self.app.deinit();
        self.worker.stopAndJoin();
        self.takeChildren();
        self.worker.deinit();
        a.destroy(self);
    }

    /// Follows the primary output's box and scale. A change rebuilds the
    /// canvas and tiles and repaints everything.
    pub fn syncLayout(self: *Desktop) void {
        @import("ui").value_format.time_format = self.server.config.region.timeFormat();
        self.syncPrimary();
        self.syncWallpaperViews();
    }

    fn syncPrimary(self: *Desktop) void {
        const output = self.server.effectivePrimaryOutput();
        self.output = output;
        const out = output orelse {
            self.tree.node.setEnabled(false);
            self.overlay.node.setEnabled(false);
            return;
        };
        var box: wlr.Box = undefined;
        self.server.output_layout.getBox(out.wlr_output, &box);
        if (box.width <= 0 or box.height <= 0) return;
        const scale = out.wlr_output.scale;
        self.tree.node.setEnabled(true);
        self.tree.node.setPosition(box.x, box.y);
        // The taskbar may have changed height without a box/scale change.
        self.app.geometry.top = out.usableBox().y - box.y;
        self.app.refreshBottom();
        if (box.width == self.box.width and box.height == self.box.height and scale == self.scale) {
            self.box = box;
            self.app.invalidate();
            self.schedule();
            return;
        }
        self.box = box;
        self.scale = scale;
        self.app.picker_scale = scale;
        self.rebuild() catch |err| {
            log.err("desktop canvas {d}x{d}@{d}: {}", .{ box.width, box.height, scale, err });
            self.freeCanvas();
            self.clearTiles();
            return;
        };
        self.app.resize(box.width, box.height);
        // Icon rasters are loaded for the output's pixel density.
        const icon_size: i32 = @intFromFloat(@ceil(56 * scale));
        if (self.worker.icon_size.swap(icon_size, .acq_rel) != icon_size) self.worker.requestRefresh();
        self.schedule();
    }

    /// Forgets a dying output before it is freed; `syncLayout` follows.
    pub fn outputRemoved(self: *Desktop, output: *Output) void {
        if (self.output == output) self.output = null;
        var i: usize = 0;
        while (i < self.wallpaper_views.items.len) {
            if (self.wallpaper_views.items[i].output == output) {
                self.wallpaper_views.items[i].node.node.destroy();
                _ = self.wallpaper_views.swapRemove(i);
            } else i += 1;
        }
    }

    fn syncWallpaperViews(self: *Desktop) void {
        var i: usize = 0;
        while (i < self.wallpaper_views.items.len) {
            const view = &self.wallpaper_views.items[i];
            if (!view.output.isAvailable()) {
                view.node.node.destroy();
                _ = self.wallpaper_views.swapRemove(i);
            } else i += 1;
        }
        var iterator = self.server.outputs.iterator(.forward);
        while (iterator.next()) |output| {
            if (!output.isAvailable()) continue;
            var box: wlr.Box = undefined;
            self.server.output_layout.getBox(output.wlr_output, &box);
            if (box.width <= 0 or box.height <= 0) continue;
            const view = for (self.wallpaper_views.items) |*view| {
                if (view.output == output) break view;
            } else blk: {
                const node = self.wallpaper_tree.createSceneBuffer(null) catch continue;
                self.wallpaper_views.append(a, .{ .output = output, .node = node, .box = box, .scale = 0 }) catch {
                    node.node.destroy();
                    continue;
                };
                break :blk &self.wallpaper_views.items[self.wallpaper_views.items.len - 1];
            };
            const scale = output.wlr_output.scale;
            if (view.box.width != box.width or view.box.height != box.height or view.scale != scale) view.revision = null;
            view.box = box;
            view.scale = scale;
            view.node.node.setPosition(box.x, box.y);
            view.node.setDestSize(box.width, box.height);
        }
        self.paintWallpapers();
    }

    /// Redraws a wallpaper view when its wallpaper or geometry changed.
    fn paintWallpapers(self: *Desktop) void {
        const projection = self.server.world.projection;
        for (self.wallpaper_views.items) |*view| {
            if (view.revision == self.app.wallpaper_revision) continue;
            view.revision = self.app.wallpaper_revision;
            const image = self.app.wallpaper orelse {
                // No desktop wallpaper: the compositor's own shows through.
                view.node.setBuffer(null);
                projection.damageBuffer(view.node, null);
                continue;
            };
            const width = geometry.devicePixels(view.box.width, view.scale);
            const height = geometry.devicePixels(view.box.height, view.scale);
            if (width > 16384 or height > 16384) continue;
            // A static image the size of an output would only bloat the tile pool.
            const buffer = TileBuffer.create(width, height, false) catch |err| {
                log.warn("desktop wallpaper {d}x{d}: {}", .{ width, height, err });
                continue;
            };
            @memset(buffer.pixels, 0);
            const surface = c.cairo_image_surface_create_for_data(@ptrCast(buffer.pixels.ptr), c.CAIRO_FORMAT_ARGB32, width, height, width * 4);
            if (surface) |image_surface| {
                defer c.cairo_surface_destroy(image_surface);
                if (c.cairo_create(image_surface)) |cr| {
                    c.cairo_scale(cr, view.scale, view.scale);
                    @import("wallpaper.zig").render(image, cr, view.box.width, view.box.height);
                    c.cairo_destroy(cr);
                }
                c.cairo_surface_flush(image_surface);
            }
            _ = projection.presentOwned(view.node, self.server.renderer, &buffer.base, null);
            buffer.base.drop();
        }
    }

    const rebuild = embedded_tiles.rebuild;
    pub const ensureCanvas = embedded_tiles.ensureCanvas;
    pub const freeCanvas = embedded_tiles.freeCanvas;
    pub const clearTiles = embedded_tiles.clearTiles;
    pub const paint = embedded_tiles.paint;
    pub const publish = embedded_tiles.publish;
    pub const tileEmpty = embedded_tiles.tileEmpty;
    pub const deviceRect = embedded_tiles.deviceRect;
    pub const touches = embedded_tiles.touches;

    /// Asks the desktop's output for a frame, where `frame` does the work.
    pub fn schedule(self: *Desktop) void {
        self.pending = true;
        if (self.output) |output| output.wlr_output.scheduleFrame();
    }

    pub fn themeChanged(self: *Desktop) void {
        self.app.themeChanged();
        self.schedule();
    }

    /// Runs from the output's frame handler, before projection is synced.
    /// Returns whether the desktop is still animating.
    pub fn frame(self: *Desktop, output: *Output) bool {
        if (self.output != output or (!self.pending and !self.animating)) return false;
        self.pending = false;
        if (self.transfer != .none and self.worker.drop_done.load(.acquire)) {
            if (self.transfer == .drop) self.drop_target.finish(self.worker.drop_success.load(.acquire));
            self.transfer = .none;
        }
        self.app.sync();
        self.paintWallpapers();
        self.animating = self.app.tick();
        if (self.app.properties_dialog.state) |*state| {
            if (state.pollSizes()) self.app.invalidate();
        }
        if (self.app.dirty) self.paint();
        self.armDeadline();
        return self.animating;
    }

    fn armDeadline(self: *Desktop) void {
        const timer = self.timer orelse return;
        const now = app_mod.nowMs();
        var next = self.app.nextDeadline(now);
        if (self.app.properties_dialog.state) |*state| {
            if (state.sizesRunning() or (state.sizes != null and !state.sizes_shown)) {
                const at = now + 100;
                if (next == null or at < next.?) next = at;
            }
        }
        self.timer_for_canvas = false;
        if (self.canvas_release_at) |at| if (next == null or at < next.?) {
            next = at;
            self.timer_for_canvas = true;
        };
        const delay: c_int = if (self.app.folder_dwell.progress != null) @import("ui").folder_dwell.frame_ms else if (self.animating) 0 else if (next) |at| @intCast(std.math.clamp(at - now, 1, 60_000)) else 0;
        timer.timerUpdate(delay) catch {};
    }

    pub fn paintOverlay(self: *Desktop) !void {
        const rect = self.app.overlayRect() orelse {
            self.overlay_rect = null;
            self.overlay.node.setEnabled(false);
            self.overlay.setBuffer(null);
            return;
        };
        const buffer = try @import("../panel_buffer.zig").PanelBuffer.create(rect.w, rect.h, self.scale);
        defer buffer.base.drop();
        const surface = c.cairo_image_surface_create_for_data(@ptrCast(buffer.pixels.ptr), c.CAIRO_FORMAT_ARGB32, buffer.width, buffer.height, buffer.width * 4) orelse return error.CairoFailed;
        defer c.cairo_surface_destroy(surface);
        if (c.cairo_surface_status(surface) != c.CAIRO_STATUS_SUCCESS) return error.CairoFailed;
        const cr = c.cairo_create(surface) orelse return error.CairoFailed;
        defer c.cairo_destroy(cr);
        if (c.cairo_status(cr) != c.CAIRO_STATUS_SUCCESS) return error.CairoFailed;
        c.cairo_scale(cr, self.scale, self.scale);
        c.cairo_translate(cr, -@as(f64, @floatFromInt(rect.x)), -@as(f64, @floatFromInt(rect.y)));
        self.app.picker_theme = self.server.icon_theme_cfg;
        self.app.paintOverlay(cr, app_mod.nowMs());
        c.cairo_surface_flush(surface);
        const opening = self.overlay_rect == null;
        self.overlay_rect = rect;
        self.overlay.setBuffer(&buffer.base);
        if (opening) self.overlay.node.raiseToTop();
        self.syncOverlayPosition();
    }

    /// Follow the desktop's camera transform without rerasterizing its prompt.
    pub fn syncOverlayPosition(self: *Desktop) void {
        const rect = self.overlay_rect orelse return;
        if (self.output == null) return;
        const fixed = self.server.config.compositor.desktop_icons_fixed;
        const zoom = if (fixed) 1 else self.server.world.camera.zoom();
        const x: f64 = @floatFromInt(self.box.x + rect.x);
        const y: f64 = @floatFromInt(self.box.y + rect.y);
        const origin = if (fixed) geometry.Vec2{ .x = x, .y = y } else blk: {
            const point = self.server.world.toLayout(x, y);
            break :blk geometry.Vec2{ .x = point.x, .y = point.y };
        };
        const x0: i32 = @intFromFloat(@round(origin.x));
        const y0: i32 = @intFromFloat(@round(origin.y));
        self.overlay.node.setPosition(x0, y0);
        self.overlay.setDestSize(@max(1, @as(i32, @intFromFloat(@round(origin.x + @as(f64, @floatFromInt(rect.w)) * zoom))) - x0), @max(1, @as(i32, @intFromFloat(@round(origin.y + @as(f64, @floatFromInt(rect.h)) * zoom))) - y0));
        self.overlay.node.setEnabled(true);
    }

    fn overlayAcceptsInput(node: *sn.Buffer, sx: *f64, sy: *f64) callconv(.c) bool {
        const data = SceneData.fromNode(&node.node) orelse return false;
        const self = data.role.desktop;
        const rect = self.overlay_rect orelse return false;
        const prompt = self.app.promptRect() orelse return false;
        // Scene input coordinates use the destination size, not the raster.
        return prompt.contains(@as(f64, @floatFromInt(rect.x)) + sx.* * @as(f64, @floatFromInt(rect.w)) / @as(f64, @floatFromInt(node.dst_width)), @as(f64, @floatFromInt(rect.y)) + sy.* * @as(f64, @floatFromInt(rect.h)) / @as(f64, @floatFromInt(node.dst_height)));
    }

    /// Desktop-local logical coordinates for a layout point.
    pub fn localPoint(self: *const Desktop, lx: f64, ly: f64) struct { x: f64, y: f64 } {
        const panorama = @import("../world/panorama.zig");
        const point = if (panorama.overMat(self.server, lx, ly))
            panorama.sourcePoint(self.server, .center, lx, ly)
        else
            @import("../camera.zig").Vec{ .x = lx, .y = ly };
        const world = if (self.server.config.compositor.desktop_icons_fixed)
            point
        else
            self.server.world.toWorld(point.x, point.y);
        return .{ .x = world.x - @as(f64, @floatFromInt(self.box.x)), .y = world.y - @as(f64, @floatFromInt(self.box.y)) };
    }

    /// With `icon_only_input`, empty desktop stays empty world unless a
    /// menu, dialog or edit is open.
    pub fn accepts(self: *Desktop, x: f64, y: f64) bool {
        if (!self.app.icon_only or self.app.menu or self.app.edit != .none or self.app.dragging) return true;
        return self.app.hit(x, y) != null;
    }

    pub fn pointerMotion(self: *Desktop, x: f64, y: f64) void {
        self.syncModifiers();
        if (!self.hovered) {
            self.hovered = true;
            self.applyCursor();
        }
        self.app.motion(x, y);
        const index = self.springTarget();
        const path = if (index) |i| self.app.icons.items[i].item.path else null;
        if (self.app.folder_dwell.target(a, path, app_mod.nowMs())) self.app.invalidate();
        if (self.app.dirty) self.schedule();
    }

    fn springTarget(self: *Desktop) ?usize {
        if (!self.hovered or self.server.locker != null or self.server.polkit_dialog != null or
            self.app.menu or self.app.edit != .none or self.transfer != .none) return null;
        const seat = self.server.input.seat;
        if (!self.app.dragging and !self.drop_target.fileDrag(seat)) return null;
        const i = self.app.hit(self.app.x, self.app.y) orelse return null;
        const item = self.app.icons.items[i].item;
        if (!item.folder or item.builtin != .none or item.volume != null or
            (self.app.dragging and self.app.dragMember(i))) return null;
        return i;
    }

    fn stepFolderDwell(self: *Desktop) void {
        const dwell = &self.app.folder_dwell;
        if (dwell.progress == null) return;
        const index = self.springTarget() orelse return self.cancelFolderDwell();
        if (!dwell.matches(self.app.icons.items[index].item.path)) return self.cancelFolderDwell();
        const ready = dwell.advance(app_mod.nowMs());
        self.app.damageIcon(index);
        if (!ready) return;
        const input = &self.server.input;
        const hit = @import("../scene_data.zig").hitTest(self.server, input.cursor.x, input.cursor.y);
        if (hit != .desktop or hit.desktop.desktop != self or self.app.hit(hit.desktop.x, hit.desktop.y) != index) return;
        if (self.app.dragging) {
            if (!self.handOver()) return;
            input.desktop_grab = false;
        }
        self.worker.enqueue(.{ .kind = .launch, .path = dwell.path.?, .folder = true });
    }

    fn cancelFolderDwell(self: *Desktop) void {
        if (self.app.folder_dwell.target(a, null, app_mod.nowMs())) {
            self.app.invalidate();
            self.schedule();
        }
    }

    pub fn pointerLeave(self: *Desktop) void {
        self.cancelFolderDwell();
        if (!self.hovered) return;
        self.hovered = false;
        self.app.leave();
        if (self.app.dirty) self.schedule();
    }

    pub fn pointerButton(self: *Desktop, button: u32, pressed: bool) void {
        self.cancelFolderDwell();
        self.syncModifiers();
        if (pressed and self.app.pressed == null and !self.app.dragging) {
            self.app.drag_hand = @import("../input/cursor.zig").dragPreviewHand(&self.server.input);
        }
        self.app.button(button, pressed);
        self.schedule();
    }

    pub fn scroll(self: *Desktop, delta: f64) void {
        if (self.app.edit == .properties) {
            if (self.app.properties_dialog.state) |*card| {
                card.wheel(delta, self.app.geometry.w, self.app.geometry.h - self.app.geometry.bottom);
                self.app.invalidate();
                self.schedule();
            }
            return;
        }
        if (self.app.edit != .add_app and self.app.edit != .open_with) return;
        if (self.app.applications) |*picker| {
            picker.wheel(delta, self.app.geometry.w, self.app.geometry.h - self.app.geometry.bottom);
            self.app.invalidate();
            self.schedule();
        }
    }

    /// Whether `Keyboard` repeats a held key into the desktop.
    pub fn keyRepeats(self: *Desktop, sym: u32, utf8: []const u8) bool {
        self.syncModifiers();
        return self.app.keyRepeats(sym, utf8);
    }

    /// A key press while the desktop has keyboard focus.
    pub fn key(self: *Desktop, sym: u32, utf8: []const u8) void {
        self.syncModifiers();
        self.app.key(sym, utf8);
        self.schedule();
    }

    /// Ctrl-click selection and Shift-click in rename read these; the seat's
    /// keyboard holds them whether or not the desktop has keyboard focus.
    fn syncModifiers(self: *Desktop) void {
        const keyboard = self.server.input.seat.getKeyboard() orelse return;
        const mods = keyboard.getModifiers();
        self.app.ctrl = mods.ctrl;
        self.app.shift = mods.shift;
    }

    fn setKeyboardFocus(self: *Desktop, wanted: bool) void {
        if (wanted == self.keyboard_focused) return;
        self.keyboard_focused = wanted;
        if (!wanted) return;
        const seat = self.server.input.seat;
        if (seat.keyboard_state.focused_surface) |previous| {
            if (@import("../Toplevel.zig").fromSurface(self.server, previous)) |toplevel| toplevel.setActivated(false);
        }
        // A compositor-drawn window holds the keyboard without a surface.
        if (self.server.world.toplevels.first()) |toplevel| {
            if (toplevel.backend == .shell) toplevel.setActivated(false);
        }
        // Clients see a leave, and the text-input relay deactivates any IME.
        seat.keyboardClearFocus();
    }

    /// A window without a wl_surface (settings) took the keyboard; seat
    /// focus changes cover every other case (`focusChanged`).
    pub fn yieldKeyboard(self: *Desktop) void {
        if (!self.keyboard_focused) return;
        self.keyboard_focused = false;
        self.app.keyboardLeft(false);
        self.schedule();
    }

    fn focusChanged(listener: *wl.Listener(*wlr.Seat.event.KeyboardFocusChange), event: *wlr.Seat.event.KeyboardFocusChange) void {
        const self: *Desktop = @fieldParentPtr("focus_change", listener);
        if (event.new_surface == null or !self.keyboard_focused) return;
        // A surface took the keyboard: menus, dialogs and edits close, as
        // they did when the desktop client's layer surface lost focus.
        self.keyboard_focused = false;
        self.app.keyboardLeft(false);
        self.schedule();
    }

    /// The desktop item under the pointer, classified independently of its folder flag.
    fn dropAt(self: *Desktop) DropAt {
        const index = self.app.hit(self.app.x, self.app.y) orelse return .{ .destination = .link };
        const item = self.app.icons.items[index].item;
        return .{
            .destination = dnd.destination(item.builtin == .trash, item.folder, item.volume != null),
            .path = item.path,
            .volume = if (item.volume) |volume| volume.target else null,
        };
    }

    /// A client drag moved over the desktop. Trash and folders require move;
    /// only Trash forbids negotiation fallback to another action.
    pub fn dragHover(self: *Desktop) void {
        const target = self.dropAt();
        const seat = self.server.input.seat;
        if (target.destination == .blocked) return self.drop_target.refuse(seat);
        const ctrl = if (seat.getKeyboard()) |keyboard| keyboard.getModifiers().ctrl else false;
        const preferred = self.drop_target.preferredAction(seat, target.destination == .trash, ctrl);
        if (target.destination == .trash and !self.drop_target.nativeSource(seat)) return self.drop_target.refuse(seat);
        self.drop_target.hover(self.server.input.seat, preferred, preferred == .move and target.destination != .trash);
    }

    /// Receives a client drag released over the desktop. False leaves the
    /// drag to wlroots, which cancels it.
    pub fn drop(self: *Desktop, button: u32) bool {
        self.cancelFolderDwell();
        // A drag this desktop handed over ends as its own drop.
        if (self.dropOwn(button)) return true;
        if (self.transfer != .none) return false;
        const target = self.dropAt();
        if (target.destination == .blocked) return false;
        const is_trash = target.destination == .trash;
        const is_folder = target.destination == .folder;
        const seat = self.server.input.seat;
        const ctrl = if (seat.getKeyboard()) |keyboard| keyboard.getModifiers().ctrl else false;
        const preferred = self.drop_target.preferredAction(seat, target.destination == .trash, ctrl);
        if (is_trash and !self.drop_target.nativeSource(seat)) return false;
        const taken = self.drop_target.take(self.server.input.seat, button, preferred, preferred == .move and !is_trash) orelse return false;
        self.worker.drop_done.store(false, .release);
        self.worker.enqueue(.{
            .kind = .drop,
            .path = if (is_folder) target.path.? else self.worker.dir,
            .volume = target.volume,
            .drop_operation = if (is_trash) .trash else if (taken.action == .move) .move else .copy,
            .fd = taken.fd,
        });
        self.transfer = .drop;
        self.app.leave();
        self.schedule();
        return true;
    }

    fn paste(self: *Desktop, dir: []const u8) host_mod.Paste {
        const source = self.server.input.seat.selection_source orelse return .local;
        if (clipboard.isOwnFileList(source)) return .local;
        const mime: [*:0]const u8 = if (clipboard.offers(source, "x-special/gnome-copied-files")) "x-special/gnome-copied-files" else if (clipboard.offers(source, "text/uri-list")) "text/uri-list" else return .ignored;
        if (self.transfer != .none) return .ignored;
        var fds: [2]std.posix.fd_t = undefined;
        if (std.c.pipe2(&fds, .{ .CLOEXEC = true }) != 0) return .ignored;
        // wlr_data_source_send closes the write end itself.
        source.send(mime, fds[1]);
        self.worker.drop_done.store(false, .release);
        self.worker.enqueue(.{ .kind = .drop, .path = dir, .value = "paste", .fd = fds[0], .file_cell = self.app.geometry.snap(self.app.x, self.app.y) });
        self.transfer = .paste;
        return .transfer;
    }

    fn applyCursor(self: *Desktop) void {
        if (!self.hovered) return;
        const input = &self.server.input;
        switch (self.cursor) {
            .normal => input.setDefaultCursor(),
            .busy => input.setNamedCursor("progress"),
            .text => input.setNamedCursor("text"),
            .grabbing => input.setNamedCursor("grabbing"),
        }
    }

    fn takeChildren(self: *Desktop) void {
        var started: [8]@import("watcher.zig").Launched = undefined;
        for (self.worker.takeStarted(&started)) |*launch| {
            app_scope.place(self.server, launch.pid, launch.app());
            _ = @import("../session/child.zig").watch(a, self.server.wl_server.getEventLoop(), launch.pid, null, null) catch {
                platform.child.killAndReap(launch.pid);
            };
        }
    }

    /// Lazy initialization: no Properties threads until the first request.
    pub fn ensurePropertiesExecutor(self: *Desktop) !*@import("properties_executor.zig").Executor {
        if (self.properties_executor) |executor| return executor;
        const reaper = self.server.desktop_properties_reaper orelse blk: {
            const owner = try a.create(@import("../files/reaper.zig").Reaper);
            errdefer a.destroy(owner);
            try owner.start();
            self.server.desktop_properties_reaper = owner;
            if (self.server.environ.getPosix("REDIWM_TEST_DESKTOP_PROPERTIES_LIFECYCLE") != null) {
                log.info("properties lifecycle: reaper created", .{});
            }
            break :blk owner;
        };
        const executor = try @import("properties_executor.zig").Executor.start(self.server.io, reaper);
        errdefer executor.retire();
        self.properties_wake = try self.server.wl_server.getEventLoop().addFd(*Desktop, executor.wake, .{ .readable = true }, propertiesWake, self);
        self.properties_executor = executor;
        if (self.server.environ.getPosix("REDIWM_TEST_DESKTOP_PROPERTIES_LIFECYCLE") != null) {
            log.info("properties lifecycle: event source registered", .{});
        }
        return executor;
    }

    fn retireProperties(self: *Desktop) void {
        const had_executor = self.properties_executor != null;
        if (self.properties_wake) |source| source.remove();
        self.properties_wake = null;
        self.app.properties_dialog.close();
        if (self.properties_sizes) |pool| {
            pool.requestStop();
            self.server.desktop_properties_reaper.?.handReserved(@import("../files/reaper.zig").Item.of(pool, @import("../files/dirsize.zig").Pool.deinit));
            self.properties_sizes = null;
        }
        if (self.properties_executor) |executor| executor.retire();
        self.properties_executor = null;
        if (had_executor and self.server.environ.getPosix("REDIWM_TEST_DESKTOP_PROPERTIES_LIFECYCLE") != null) {
            log.info("properties lifecycle: event source removed and executor retired", .{});
        }
    }

    fn startPropertiesSizes(self: *Desktop) void {
        const state = if (self.app.properties_dialog.state) |*state| state else return;
        if (state.selection.len == 0 and !state.isDirectory()) return;
        const pool = self.properties_sizes orelse blk: {
            const reaper = self.server.desktop_properties_reaper orelse return;
            reaper.reserve() catch return;
            const pool = @import("../files/dirsize.zig").Pool.init(a) catch {
                reaper.releaseReservation();
                return;
            };
            if (self.server.environ.getPosix("REDIWM_TEST_DESKTOP_PROPERTIES_LIFECYCLE") != null and self.server.environ.getPosix("REDIWM_TEST_DESKTOP_PROPERTIES_FIXTURE") != null) {
                pool.holdWorkerForLifecycleTest();
            }
            self.properties_sizes = pool;
            break :blk pool;
        };
        state.startSizes(pool);
    }

    fn propertiesWake(fd: c_int, _: wl.EventMask, self: *Desktop) c_int {
        Worker.drain(fd);
        const executor = self.properties_executor orelse return 0;
        while (executor.take()) |completion| {
            defer completion.deinit();
            const outcome = self.app.properties_dialog.accept(completion);
            if (outcome == .ready and self.server.environ.getPosix("REDIWM_TEST_DESKTOP_PROPERTIES_LIFECYCLE") != null) {
                log.info("properties lifecycle: metadata ready", .{});
            }
            switch (outcome) {
                .stale => {},
                .permission_updated => self.app.invalidate(),
                .ready => {
                    const test_scan = self.server.environ.getPosix("REDIWM_TEST_DESKTOP_PROPERTIES_FIXTURE") != null and self.server.environ.getPosix("REDIWM_TEST_DESKTOP_PROPERTIES_LIFECYCLE") != null;
                    if (self.app.edit == .properties or test_scan) self.startPropertiesSizes();
                    if (test_scan and self.app.properties_dialog.state.?.sizes != null) {
                        log.info("properties lifecycle: scanner started", .{});
                    }
                    self.app.invalidate();
                },
                .failed => {
                    self.app.properties_dialog.close();
                    if (self.app.edit == .properties) self.app.edit = .none;
                    self.app.notify("{s}", .{@import("i18n").tr("Could not read file properties")});
                },
            }
        }
        self.schedule();
        return 0;
    }

    fn workerWake(fd: c_int, _: wl.EventMask, self: *Desktop) c_int {
        Worker.drain(fd);
        if (self.worker.takeEjectRequest()) |request| @import("../storage/session_owner.zig").submitDesktop(self.server, request);
        self.takeChildren();
        self.schedule();
        return 0;
    }

    fn deadline(self: *Desktop) c_int {
        self.stepFolderDwell();
        // Freeing the idle canvas needs no frame; every App deadline does.
        if (!self.timer_for_canvas or self.animating or self.app.dirty) {
            self.schedule();
            return 0;
        }
        if (self.canvas_release_at) |at| if (at <= app_mod.nowMs()) self.freeCanvas();
        self.armDeadline();
        return 0;
    }

    fn bottomExclusion(self: *Desktop) ?i32 {
        const output = self.output orelse return null;
        var full: wlr.Box = undefined;
        self.server.output_layout.getBox(output.wlr_output, &full);
        return @max(0, full.y + full.height - (output.usableBox().y + output.usableBox().height));
    }

    fn from(ctx: ?*anyopaque) *Desktop {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn reapNotifications(self: *Desktop) void {
        var kept: usize = 0;
        for (self.notification_children[0..self.notification_count]) |pid| {
            if (platform.child.reap(pid)) |status| {
                if (status != 0) log.warn("desktop notification child failed: wait status {d}", .{status});
                continue;
            }
            self.notification_children[kept] = pid;
            kept += 1;
        }
        self.notification_count = kept;
    }

    fn notificationDeadline(self: *Desktop) c_int {
        self.reapNotifications();
        if (self.notification_count != 0) self.armNotificationTimer();
        return 0;
    }

    fn armNotificationTimer(self: *Desktop) void {
        if (self.notification_timer) |timer| timer.timerUpdate(100) catch |err| {
            log.warn("desktop notification timer failed: {}", .{err});
        };
    }

    fn notifyExternal(self: *Desktop, message: []const u8) !void {
        self.reapNotifications();
        if (self.notification_count == self.notification_children.len) return error.NotificationCapacity;
        var env = try self.server.environ.createMap(a);
        defer env.deinit();
        try self.server.applyChildEnv(&env);
        var child = try std.process.spawn(self.server.io, .{
            .argv = &.{ "notify-send", "--app-name=Desktop", "--", @import("i18n").tr("Desktop"), message },
            .environ_map = &env,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        self.notification_children[self.notification_count] = child.id.?;
        child.id = null;
        self.notification_count += 1;
        self.armNotificationTimer();
    }

    const vtable: host_mod.Host.VTable = .{
        .notify = struct {
            fn f(ctx: ?*anyopaque, message: []const u8) void {
                const self = from(ctx);
                if (self.server.config.notifications.daemon.len != 0) {
                    self.notifyExternal(message) catch |err| log.warn("desktop external notification failed: {}: {s}", .{ err, message });
                    return;
                }
                const manager = self.server.notifications orelse {
                    log.warn("desktop notification unavailable: {s}", .{message});
                    return;
                };
                _ = manager.postNotification("Desktop", 0, "", @import("i18n").tr("Desktop"), message, &.{}, 1, false, false, 0, "", null) catch |err| {
                    log.warn("desktop notification failed: {}: {s}", .{ err, message });
                };
            }
        }.f,
        .propertiesExecutor = struct {
            fn f(ctx: ?*anyopaque) anyerror!*@import("properties_executor.zig").Executor {
                return from(ctx).ensurePropertiesExecutor();
            }
        }.f,
        .keyboard = struct {
            fn f(ctx: ?*anyopaque, wanted: bool) void {
                from(ctx).setKeyboardFocus(wanted);
            }
        }.f,
        .cursor = struct {
            fn f(ctx: ?*anyopaque, cursor: host_mod.Cursor) void {
                const self = from(ctx);
                self.cursor = cursor;
                self.applyCursor();
            }
        }.f,
        .publishSelection = struct {
            fn f(ctx: ?*anyopaque, paths: []const []const u8, cut: bool) void {
                const uris = @import("dnd.zig").uriList(a, paths) catch |err| {
                    log.warn("desktop clipboard: {}", .{err});
                    return;
                };
                defer a.free(uris);
                clipboard.copyFiles(from(ctx).server, uris, cut) catch |err| log.warn("desktop clipboard: {}", .{err});
            }
        }.f,
        .paste = struct {
            fn f(ctx: ?*anyopaque, dir: []const u8) host_mod.Paste {
                return from(ctx).paste(dir);
            }
        }.f,
        .bottomExclusion = struct {
            fn f(ctx: ?*anyopaque) ?i32 {
                return from(ctx).bottomExclusion();
            }
        }.f,
        .newestWindow = struct {
            fn f(ctx: ?*anyopaque) u64 {
                var newest: u64 = 0;
                var iterator = from(ctx).server.world.toplevels.iterator(.forward);
                while (iterator.next()) |toplevel| newest = @max(newest, toplevel.id);
                return newest;
            }
        }.f,
        .windowAppeared = struct {
            fn f(ctx: ?*anyopaque, pid: i32, app_id: []const u8, after_id: u64) bool {
                var iterator = from(ctx).server.world.toplevels.iterator(.forward);
                while (iterator.next()) |toplevel| {
                    if (toplevel.id <= after_id) continue;
                    if (pid != 0 and toplevel.clientPid() == pid) return true;
                    if (app_id.len > 0 and std.ascii.eqlIgnoreCase(toplevel.appId(), app_id)) return true;
                }
                return false;
            }
        }.f,
        .openDesktopSettings = struct {
            fn f(ctx: ?*anyopaque) anyerror!void {
                const server = from(ctx).server;
                const output = server.getDefaultOutput() orelse return;
                output.toggleControlCenter();
                if (server.input.open_control_center) |cc| cc.selectPage(.desktop);
            }
        }.f,
        .openAppearance = struct {
            fn f(ctx: ?*anyopaque) anyerror!void {
                from(ctx).server.openAppearance();
            }
        }.f,
    };
};

/// One tile's pixels, owned by wlroots once published. Released buffers
/// return to a small pool of mostly equal-sized tiles.
const TileBuffer = @import("TileBuffer.zig");
