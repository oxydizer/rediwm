//! The lock's per-output View and its Geometry, and painting the lock and greeter choices.

const i18n = @import("i18n");
const std = @import("std");
const wlr = @import("wlroots");
const sn = @import("../node.zig");
const col = @import("../color.zig");
const Output = @import("../Output.zig");
const Buffer = @import("../panel_buffer.zig").PanelBuffer;
const ui = @import("ui");
const anim = @import("ui").anim;
const greeter_mod = @import("greeter.zig");
const lock_controls = @import("lock_controls.zig");
const field_trace = @import("../field_trace_overlay.zig");
const Trace = field_trace.Trace;
const CaretOverlay = @import("../caret_overlay.zig").CaretOverlay;
const Greeter = greeter_mod.Greeter;
const text_field = ui.widgets.field;
const lock_mod = @import("lock.zig");
const c = lock_mod.c;
const Lock = lock_mod.Lock;

const screen_layout = @import("login_screen_layout.zig");
pub const Geometry = screen_layout.Geometry(text_field.Rect, lock_controls.width);
pub const field_options = screen_layout.fieldOptions(text_field.Options);

pub const View = struct {
    tree: *sn.Tree,
    guard: *sn.Rect,
    wallpaper: *sn.Buffer,
    ui_node: *sn.Buffer,
    /// The password field's caret, above `ui_node`: it blinks and glides
    /// without re-rastering the whole screen.
    caret: CaretOverlay,
    trace: Trace,
    /// The volume/brightness block: its own small raster (`Lock.controls`),
    /// so dragging a slider never re-rasters the screen under it.
    controls_node: *sn.Buffer,
    controls_key: ?ControlsKey = null,
    revision: u64 = 0,
    content_ready: bool = false,
    /// The greeter is leaving: `greeter_leave.apply` owns the opacities.
    leaving: bool = false,
    width: i32 = 0,
    height: i32 = 0,
    scale: f32 = 0,

    pub fn create(parent: *sn.Tree) !View {
        const tree = try parent.createSceneTree();
        errdefer tree.node.destroy();
        const guard = try col.createRect(tree, 0, 0, col.Straight.fromRgba(lockBackground()).premultiply());
        const wallpaper = try tree.createSceneBuffer(null);
        wallpaper.setOpacity(ui.theme.global.lock_wallpaper_opacity);
        wallpaper.setFilterMode(.bilinear);
        const node = try tree.createSceneBuffer(null);
        node.setFilterMode(.bilinear);
        const caret = try CaretOverlay.create(tree);
        const trace = try Trace.create(tree);
        const controls_node = try tree.createSceneBuffer(null);
        controls_node.setFilterMode(.bilinear);
        controls_node.node.setEnabled(false);
        tree.node.setEnabled(false);
        return .{ .tree = tree, .guard = guard, .wallpaper = wallpaper, .ui_node = node, .caret = caret, .trace = trace, .controls_node = controls_node };
    }

    pub fn cover(self: *View, out: *Output) void {
        var box: wlr.Box = undefined;
        out.server.output_layout.getBox(out.wlr_output, &box);
        self.tree.node.setPosition(box.x, box.y);
        self.guard.setSize(box.width, box.height);
        col.setRect(self.guard, col.Straight.fromRgba(lockBackground()).premultiply());
        // The greeter's way out raises the wallpaper (`greeter_leave.apply`).
        if (!self.leaving) self.wallpaper.setOpacity(ui.theme.global.lock_wallpaper_opacity);
        self.tree.node.setEnabled(true);
        out.server.lock_tree.node.raiseToTop();
    }

    pub fn hide(self: *View) void {
        self.tree.node.setEnabled(false);
        self.ui_node.setBuffer(null);
        self.wallpaper.setBuffer(null);
        self.caret.hide();
        self.trace.hide();
        self.hideControls();
        self.revision = 0;
        self.content_ready = false;
        Buffer.drainPool();
    }

    pub fn hideControls(self: *View) void {
        self.controls_node.node.setEnabled(false);
        self.controls_node.setBuffer(null);
        self.controls_key = null;
    }

    /// Rasters the volume/brightness block when it, or the output it sits
    /// on, changed. The greeter and an output without either backend show none.
    pub fn syncControls(self: *View, lock: *Lock, area: wlr.Box, scale: f32) void {
        const block_h = lock.controls.height();
        if (lock.greeter != null or !lock.controls_visible or block_h == 0 or area.width <= 0 or area.height <= 0) return self.hideControls();
        const key = ControlsKey{ .revision = lock.controls.revision, .width = area.width, .height = area.height, .scale = scale };
        if (self.controls_key) |have| if (std.meta.eql(have, key)) return;
        const geo = Geometry.init(@floatFromInt(area.width), @floatFromInt(area.height));
        const box = geo.controlsBox(block_h);
        const buf = Buffer.createUnpooled(box.w, box.h, scale) catch return;
        defer buf.base.drop();
        var renderer = ui.paint.Renderer.init(buf.pixels, buf.width, buf.height, scale);
        var zoomed = renderer.zoomed(geo.s);
        zoomed.palette = ui.theme.shellPalette();
        lock.controls.paint(&zoomed);
        buf.publish(self.controls_node, scale, null);
        self.controls_node.setDestSize(box.w, box.h);
        self.controls_node.node.setPosition(box.x, box.y);
        self.controls_node.node.setEnabled(true);
        self.controls_key = key;
    }

    /// Returns whether the field's caret, or the greeter's way out, still
    /// wants frames.
    pub fn sync(self: *View, out: *Output) bool {
        const animating = self.syncContent(out);
        const lock = out.server.locker orelse return animating;
        if (lock.leave.active and lock.client == null) return @import("greeter_leave.zig").apply(self, out, lock);
        return animating;
    }

    fn syncContent(self: *View, out: *Output) bool {
        const lock = out.server.locker orelse return false;
        self.cover(out);
        // A lock client's surface replaces the built-in screen, which stays
        // ready underneath in case the client dies.
        const covered = if (lock.client) |client| blk: {
            client.syncOutput(out);
            break :blk client.covers(out);
        } else false;
        self.ui_node.node.setEnabled(!covered);
        self.wallpaper.node.setEnabled(!covered);
        if (covered) {
            self.caret.hide();
            self.trace.hide();
            self.hideControls();
            return false;
        }
        const cached = out.cached_box;
        const scale = out.wlr_output.scale;
        const now = anim.nowMs();
        self.syncControls(lock, cached, scale);
        if (cached.width <= 0 or cached.height <= 0) {
            self.trace.hide();
            return false;
        }
        const target: ?Trace.Box = if (lock.client == null and lock.focus == 0 and !lock.busy() and
            out.server.config.compositor.text_field_focus_trace and field_trace.ownsKeys(out.server, .lock))
        blk: {
            const geo = Geometry.init(@floatFromInt(cached.width), @floatFromInt(cached.height));
            const box = geo.field();
            break :blk .{ .x = box.x * geo.s, .y = box.y * geo.s, .w = box.w * geo.s, .h = box.h * geo.s, .radius = text_field.metrics(.lg, ui.theme.shellPalette()).radius * geo.s, .scale = scale };
        } else null;
        if (self.revision == lock.revision and self.width == cached.width and self.height == cached.height and self.scale == scale) {
            const tracing = self.trace.frame(now, out.server.laser.rim, if (self.content_ready) target else null);
            return self.caret.frame(now) or tracing;
        }
        // Drop stale pixels before a failed resize allocation.
        self.content_ready = false;
        out.greeter_presented = false;
        self.ui_node.setBuffer(null);
        // The view tree is already positioned on this output. Match the
        // desktop's centered cover crop in output-local coordinates.
        const wallpaper_box: wlr.Box = .{ .x = 0, .y = 0, .width = cached.width, .height = cached.height };
        if (lock.greeter_wallpaper) |image| {
            const wallpaper: @import("../server/wallpaper.zig").Wallpaper = .{ .buffer = &image.base, .opaque_image = false };
            wallpaper.attachCover(self.wallpaper, wallpaper_box);
        } else if (out.server.wallpaper) |image| {
            image.attachCover(self.wallpaper, wallpaper_box);
        } else self.wallpaper.setBuffer(null);
        const buf = Buffer.create(cached.width, cached.height, scale) catch {
            self.trace.hide();
            return false;
        };
        defer buf.base.drop();
        buf.sensitive = true;
        var renderer = ui.paint.Renderer{ .pixels = buf.pixels, .width = buf.width, .height = buf.height, .scale = scale };
        const painted = paint(&renderer, lock, @floatFromInt(cached.width), @floatFromInt(cached.height), lock.server.config.region.clock_24h);
        self.caret.update(now, if (painted.caret) |place| .{
            .caret = place,
            .origin_x = 0,
            .origin_y = 0,
            .factor = painted.factor,
            .scale = scale,
            .color = ui.theme.shellPalette().caretColor(),
        } else null, lock.caret_edit_ms);
        self.ui_node.setBuffer(&buf.base);
        self.ui_node.setDestSize(cached.width, cached.height);
        self.content_ready = true;
        self.revision = lock.revision;
        self.width = cached.width;
        self.height = cached.height;
        self.scale = scale;
        const tracing = self.trace.frame(now, out.server.laser.rim, target);
        return self.caret.frame(now) or tracing;
    }
};

pub const ControlsKey = struct { revision: u64, width: i32, height: i32, scale: f32 };

const screen_paint = @import("login_screen_paint.zig");
pub const lockBackground = screen_paint.lockBackground;
pub const label = screen_paint.label;
pub const Painted = screen_paint.Painted;

fn choicesOf(greeter: *const Greeter) screen_paint.Choices {
    const session = greeter.selectedSession();
    return .{
        .users = greeter.users.len,
        .sessions = greeter.sessions.len,
        .idle = greeter.phase == .idle,
        .session_name = if (session) |s| s.name else null,
    };
}

pub fn paint(renderer: *ui.paint.Renderer, lock: *Lock, w: f32, h: f32, clock_24h: bool) Painted {
    var raw = c.time(null);
    var local_time: c.struct_tm = undefined;
    var time_buf: [32]u8 = @splat(0);
    var date_buf: [96]u8 = @splat(0);
    var period: [16]u8 = @splat(0);
    var pattern: [256]u8 = undefined;
    if (c.localtime_r(&raw, &local_time) != null) {
        _ = c.strftime(&time_buf, time_buf.len, if (clock_24h) "%H:%M" else "%l:%M", &local_time);
        if (!clock_24h) _ = c.strftime(&period, period.len, "%p", &local_time);
        const date_pattern = @import("../date_names.zig").datePattern(&pattern, i18n.trc("date", "%A, %B %-d"), @intCast(local_time.tm_wday), @intCast(local_time.tm_mon)) catch "%A, %B %-d";
        _ = c.strftime(&date_buf, date_buf.len, date_pattern, &local_time);
    }
    const time_str = std.mem.trim(u8, std.mem.sliceTo(&time_buf, 0), " ");
    const period_str = std.mem.sliceTo(&period, 0);
    const screen: screen_paint.Screen = .{
        .time = time_str,
        .period = period_str,
        .date = std.mem.sliceTo(&date_buf, 0),
        .name = std.mem.sliceTo(&lock.name, 0),
        .user = std.mem.sliceTo(&lock.user, 0),
        .avatar_image = if (lock.avatar) |image| .{ .pixels = image.pixels, .width = image.width, .height = image.height } else null,
        .focus = lock.focus,
        .busy = lock.busy(),
        .prompting = lock.prompting(),
        .reveal = lock.reveal,
        .status = if (lock.caps and std.mem.eql(u8, lock.status, lock.idleStatus())) i18n.tr("Caps Lock is on") else lock.status,
        .layout_label = lock.layout_label[0..lock.layout_label_len],
        .choices = if (lock.greeter) |greeter| choicesOf(greeter) else null,
    };
    return screen_paint.paint(renderer, screen, lock.field(), Geometry.init(w, h));
}

/// See `Lock.refreshLayoutLabel`.
pub fn layoutButtonShown(lock: *const Lock) bool {
    return lock.layout_label_len > 0;
}

pub fn paintChoices(renderer: *ui.paint.Renderer, lock: *const Lock, greeter: *const Greeter, geo: Geometry, h: f32) void {
    screen_paint.paintChoices(renderer, lock.focus, choicesOf(greeter), geo, h);
}
