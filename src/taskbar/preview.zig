//! Live window previews over taskbar chips, projected out of the chip they
//! belong to (`effects/laser_scene.zig`). One at a time, owned by the server:
//! hovering another chip moves it, leaving both the chip and the preview
//! starts a short dismissal timer, and a click focuses (or restores) the window.
//!
//! The preview shows the window's own surfaces through switcher thumbnail
//! bindings (`switcher/preview.zig`): nothing is captured, read back or
//! asked of the client, so a minimized window is neither activated nor
//! restored to be shown. With nothing safe to show there is no preview.
const std = @import("std");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const ui = @import("ui");
const anim = ui.anim;
const sn = @import("../node.zig");
const scene = @import("../scene_data.zig");
const glass = @import("../glass.zig");
const Server = @import("../Server.zig");
const Output = @import("../Output.zig");
const Taskbar = @import("../Taskbar.zig");
const Toplevel = @import("../Toplevel.zig");
const PanelBuffer = @import("../panel_buffer.zig").PanelBuffer;
const popup_style = @import("../popup_style.zig");
const laser = @import("../effects/laser.zig");
const laser_scene = @import("../effects/laser_scene.zig");
const binding = @import("../switcher/preview.zig");
const hover = @import("preview_hover.zig");
const monotonicMs = @import("platform").clock.monotonicMs;
const gpa = @import("../main.zig").gpa;

const Preview = @This();

/// Space between the panel's edge and the window inside it, logical px.
const pad: f32 = 8;
const title_height = 24;

server: *Server,
output: *Output,
window_id: u64,
tree: *sn.Tree,
/// The panel behind the window: the surface the projector grows.
frame: *sn.Buffer,
content: binding.Stack = .{},
content_size: [2]f32 = .{ 0, 0 },
glass_effect: ?*glass.Effect = null,
node_data: scene.SceneData = undefined,
projector: laser_scene.Projector = .{},
final: wlr.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
pointer_inside: bool = false,
leaving: bool = false,
closing: bool = false,
timer: ?*wl.EventSource = null,
painted: ?Painted = null,

const Painted = struct { width: i32, height: i32, scale: f32, surface: popup_style.Surface, title_hash: ?u64 };

fn showTitle(self: *const Preview) bool {
    return if (self.output.taskbar) |bar| bar.icons_only else false;
}

fn noInput(_: *sn.Buffer, _: *f64, _: *f64) callconv(.c) bool {
    return false;
}

/// The chip of `window` on `bar`, in layout px.
pub fn chipBox(bar: *Taskbar, window: *const Toplevel) ?wlr.Box {
    const now_ms = Taskbar.nowMs();
    for (bar.chips.items) |*chip| {
        if (chip.toplevel != window) continue;
        if (!bar.chipVisible(chip, now_ms)) return null;
        var area = bar.chipLocalBox(chip, now_ms);
        area.x += bar.box.x;
        area.y += bar.box.y;
        return area;
    }
    return null;
}

fn usable(bar: *const Taskbar) bool {
    return !bar.fullscreen_hidden and !bar.parked;
}

fn eligible(bar: *Taskbar, output: *Output, window: *Toplevel) bool {
    const server = bar.server;
    const input = &server.input;
    return !server.shutting_down and output.taskbar == bar and output.isAvailable() and usable(bar) and
        laser_scene.enabled(server, .preview) and server.locker == null and server.polkit_dialog == null and
        !server.switcher.active() and !server.world.overview.active() and server.screenshot_selector.output == null and
        input.open_start_menu == null and input.window_menu.node == null and input.cursor_mode == .passthrough and
        input.active_buttons == 0 and input.seat.drag == null and input.taskbar_drag == null and
        window.in_world and !window.closing;
}

/// Chip feedback is already updated. Only the preview waits for a cold hover.
pub fn hoverChanged(bar: *Taskbar, target: Taskbar.Target) void {
    const server = bar.server;
    if (server.taskbar_preview) |self| self.pointer_inside = false;
    if (target != .chip) {
        cancelOpening(server);
        if (server.taskbar_preview) |self| self.leave();
        return;
    }
    const output = Output.fromWlr(bar.wlr_output) orelse return closeAll(server);
    if (!eligible(bar, output, target.chip)) return closeAll(server);
    const now = monotonicMs();
    const active = if (server.taskbar_preview) |self| !self.closing else false;
    const had_pending = server.preview_hover.pending != null;
    switch (server.preview_hover.enter(.{ .output_id = output.id, .window_id = target.chip.id }, now, active)) {
        .wait => armOpening(server, now),
        .open => {
            if (had_pending) if (server.preview_open_timer) |timer| timer.timerUpdate(0) catch {};
            show(bar, output, target.chip);
        },
    }
}

fn cancelOpening(server: *Server) void {
    if (server.preview_hover.pending == null) return;
    server.preview_hover.leave();
    if (server.preview_open_timer) |timer| timer.timerUpdate(0) catch {};
}

fn armOpening(server: *Server, now: i64) void {
    server.preview_hover.arm(now, server, updateOpeningTimer);
}

fn updateOpeningTimer(server: *Server, delay_ms: i32) !void {
    const timer = server.preview_open_timer orelse blk: {
        const source = try server.wl_server.getEventLoop().addTimer(*Server, openingExpired, server);
        server.preview_open_timer = source;
        break :blk source;
    };
    try timer.timerUpdate(delay_ms);
}

fn openingExpired(server: *Server) c_int {
    if (server.preview_hover.pending == null) return 0;
    const now = monotonicMs();
    const target = server.preview_hover.expire(now) orelse {
        armOpening(server, now);
        return 0;
    };
    const input = &server.input;
    const hit = scene.hitTest(server, input.cursor.x, input.cursor.y);
    if (hit != .taskbar) return 0;
    const bar = hit.taskbar.bar;
    const output = Output.fromWlr(bar.wlr_output) orelse return 0;
    if (output.taskbar != bar) return 0;
    const window = server.findToplevelById(target.window_id) orelse return 0;
    const chip = bar.hitTest(hit.taskbar.sx, hit.taskbar.sy);
    if (!target.matches(output.id, window.id) or chip != .chip or chip.chip != window or
        bar.hover_target != .chip or bar.hover_target.chip != window) return 0;
    show(bar, output, window);
    return 0;
}

fn show(bar: *Taskbar, output: *Output, window: *Toplevel) void {
    const server = bar.server;
    if (!eligible(bar, output, window)) return invalidate(server);
    if (server.taskbar_preview) |self| {
        if (self.window_id == window.id and self.output == output) {
            self.cancelGrace();
            return;
        }
        self.destroy();
    }
    const self = create(output, window) catch return invalidate(server);
    server.taskbar_preview = self;
}

fn create(output: *Output, window: *Toplevel) !*Preview {
    const server = output.server;
    const bar = output.taskbar orelse return error.NoTaskbar;
    const trigger = chipBox(bar, window) orelse return error.NoChip;
    const self = try gpa.create(Preview);
    errdefer gpa.destroy(self);
    const tree = try server.overlay_tree.createSceneTree();
    errdefer tree.node.destroy();
    const frame = try tree.createSceneBuffer(null);
    frame.setFilterMode(.bilinear);
    self.* = .{ .server = server, .output = output, .window_id = window.id, .tree = tree, .frame = frame };
    errdefer self.content.deinit();
    self.node_data = .{ .role = .{ .taskbar_preview = self } };
    scene.SceneData.attach(&self.node_data, &frame.node);
    // The window's surfaces sit above the panel and take no input: the panel
    // below them is what is clicked.
    _ = try self.content.addNode(tree, noInput);
    self.content_size = binding.followWindow(&self.content, window) orelse return error.NothingToShow;
    if (!self.layout(trigger)) return error.NoRoom;
    if (!self.projector.begin(output, .preview, trigger, anim.nowMs())) return error.Disabled;
    self.projector.active = isFocused(server, window);
    output.wlr_output.scheduleFrame();
    return self;
}

fn isFocused(server: *Server, window: *const Toplevel) bool {
    return @import("../ipc/handlers.zig").findFocusedToplevel(server) == window;
}

/// Where the preview settles for a chip at `trigger`; false when there is no room.
fn layout(self: *Preview, trigger: wlr.Box) bool {
    const output = self.output;
    const preset = self.server.config.compositor.preview_size;
    const rect = laser.previewRect(
        preset,
        self.content_size[0] + 2 * pad,
        self.content_size[1] + 2 * pad + (if (self.showTitle()) @as(f32, title_height) else 0),
        laser_scene.rectOf(trigger),
        laser_scene.edgeFor(self.server),
        laser_scene.rectOf(if (self.server.config.compositor.taskbar_position.vertical()) output.taskbarPopupBounds() else output.usableBox()),
        laser_scene.rectOf(output.cached_box),
    ) orelse return false;
    var box = laser.snap(rect);
    // On the popups' base line, whatever the preset's gap.
    if (output.sideTaskbarPopup(trigger.y + @divTrunc(trigger.height, 2), box[2], box[3], laser.popup_base_gap)) |side| {
        box[0] = side.x;
        box[1] = side.y;
    } else {
        box[1] = output.taskbarPopupY(box[3], laser.popup_base_gap);
    }
    if (box[2] < 2 * @as(i32, @intFromFloat(pad)) + 8 or box[3] < 2 * @as(i32, @intFromFloat(pad)) + 8) return false;
    self.final = .{ .x = box[0], .y = box[1], .width = box[2], .height = box[3] };
    return true;
}

fn surface(self: *const Preview) popup_style.Surface {
    return .{
        .projected = true,
        .alpha = std.math.clamp(self.server.config.compositor.projection_surface_opacity, 0.55, 0.92),
        .blur = laser_scene.blur(self.server),
    };
}

fn paintFrame(self: *Preview, window: *Toplevel) void {
    const scale = self.output.wlr_output.scale;
    const title = if (self.showTitle()) @import("classify.zig").chipTitle(window) else null;
    const wanted: Painted = .{
        .width = self.final.width,
        .height = self.final.height,
        .scale = scale,
        .surface = self.surface(),
        .title_hash = if (title) |label| std.hash.Wyhash.hash(0, label) else null,
    };
    if (self.painted) |painted| if (std.meta.eql(painted, wanted)) return;
    const buf = PanelBuffer.create(self.final.width, self.final.height, scale) catch return;
    defer buf.base.drop();
    var renderer: ui.paint.Renderer = .{ .pixels = buf.pixels, .width = buf.width, .height = buf.height, .scale = scale, .palette = ui.theme.shellPalette() };
    const w: f32 = @floatFromInt(self.final.width);
    const h: f32 = @floatFromInt(self.final.height);
    popup_style.background(&renderer, buf, w, h, 0, 0, false, wanted.surface);
    if (title) |label| {
        const inset: i32 = @intFromFloat(pad);
        const rect: ui.text.Rect = .{ .x = inset, .y = inset, .w = @max(1, self.final.width - 2 * inset), .h = title_height };
        const color = renderer.palette.?.window_fg;
        ui.text.draw(buf.pixels, buf.width, buf.height, rect, label, .{ .r = color[0], .g = color[1], .b = color[2], .a = color[3] }, scale, .manrope, ui.theme.global.taskbar_title_size) catch {};
    }
    self.frame.setBuffer(&buf.base);
    self.frame.setDestSize(self.final.width, self.final.height);
    self.painted = wanted;
}

/// The window's layers inside the panel as it is shown now.
fn placeContent(self: *Preview) void {
    const stack = &self.content;
    const scan = self.projector.opening == .scan_in;
    const shown = if (scan) [4]i32{ self.final.x, self.final.y, self.final.width, self.final.height } else self.projector.shown;
    const visible = self.frame.node.enabled and shown[2] > 0 and shown[3] > 0;
    const shrink = if (self.final.width > 0) @as(f32, @floatFromInt(shown[2])) / @as(f32, @floatFromInt(self.final.width)) else 1;
    const inset = pad * shrink;
    const inner_w = @as(f32, @floatFromInt(shown[2])) - 2 * inset;
    const title: i32 = if (self.showTitle()) @intFromFloat(@round(title_height * shrink)) else 0;
    const inner_h = @as(f32, @floatFromInt(shown[3] - title)) - 2 * inset;
    if (!visible or inner_w < 1 or inner_h < 1 or stack.width <= 0 or stack.height <= 0) {
        for (stack.active()) |layer| layer.node.node.setEnabled(false);
        return;
    }
    const fit = @min(inner_w / @as(f32, @floatFromInt(stack.width)), inner_h / @as(f32, @floatFromInt(stack.height)));
    const pw: i32 = @max(1, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(stack.width)) * fit))));
    const ph: i32 = @max(1, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(stack.height)) * fit))));
    const x = shown[0] + @divTrunc(shown[2] - pw, 2);
    const y = shown[1] + @divTrunc(shown[3] + title - ph, 2);
    for (stack.active()) |layer| {
        const at = binding.placement(stack, layer, pw, ph) orelse {
            layer.node.node.setEnabled(false);
            continue;
        };
        layer.node.setSourceBox(&at.crop);
        layer.node.setDestSize(at.right - at.left, at.bottom - at.top);
        layer.node.node.setPosition(x + at.left, y + at.top);
        if (layer.node.opacity != self.frame.opacity) layer.node.setOpacity(self.frame.opacity);
        const clip: ?wlr.Box = if (self.projector.reveal) |r| .{
            .x = self.final.x + r.x - layer.node.node.x,
            .y = self.final.y + r.y - layer.node.node.y,
            .width = r.width,
            .height = r.height,
        } else null;
        layer.node.node.setEnabled(@import("../projection.zig").setRevealClip(&layer.node.node, clip));
    }
}

/// Per output frame. True while it animates.
pub fn tick(output: *Output, now_ms: i64) bool {
    const self = output.server.taskbar_preview orelse return false;
    if (self.output != output) return false;
    const server = self.server;
    const bar = output.taskbar orelse return self.destroyAnimating();
    if (server.input.open_start_menu != null)
        return self.destroyAnimating();
    const window = server.findToplevelById(self.window_id) orelse return self.destroyAnimating();
    if (!usable(bar) or server.locker != null or !output.isAvailable() or server.switcher.active() or !laser_scene.enabled(server, .preview))
        return self.destroyAnimating();
    // A Wayland window is followed by its nodes, commit by commit; which
    // surfaces it is made of is read again here. A Settings body is shared
    // when it presents (`committed`).
    if (window.backend != .shell) {
        self.content_size = binding.followWindow(&self.content, window) orelse return self.destroyAnimating();
    }
    if (chipBox(bar, window)) |trigger| {
        self.projector.retrigger(trigger);
        if (!self.closing) _ = self.layout(trigger);
    } else return self.destroyAnimating();
    self.projector.active = isFocused(server, window);
    self.paintFrame(window);
    popup_style.configureGlass(&self.glass_effect, server.glass_engine, self.frame, 1, self.surface());
    const moving = self.projector.present(self.frame, self.final, now_ms);
    self.projector.restack(self.frame, null);
    self.placeContent();
    if (self.closing and !moving) {
        self.destroy();
        return false;
    }
    return moving;
}

fn destroyAnimating(self: *Preview) bool {
    invalidateTarget(self.server, self.output.id, self.window_id);
    return false;
}

/// A Settings window presented its body: share it again.
pub fn committed(server: *Server, window: *Toplevel) void {
    const self = server.taskbar_preview orelse return;
    if (self.window_id != window.id or window.backend != .shell) return;
    if (binding.followWindow(&self.content, window)) |size| self.content_size = size;
    self.output.wlr_output.scheduleFrame();
}

/// Frame callbacks for what the preview shows: a minimized or covered window
/// still animates in it.
pub fn frameDone(output: *Output, when: *const std.posix.timespec) void {
    const self = output.server.taskbar_preview orelse return;
    if (self.output != output) return;
    for (self.content.active()) |layer| {
        if (!layer.node.node.visible()) continue;
        if (binding.getSurface(layer.node)) |s| s.sendFrameDone(when);
    }
}

/// The pointer is on the preview: it stays.
pub fn pointerOver(self: *Preview) void {
    cancelOpening(self.server);
    if (self.closing) return;
    self.pointer_inside = true;
    self.cancelGrace();
}

/// The pointer went somewhere that is neither the preview nor a chip.
pub fn pointerAway(server: *Server) void {
    cancelOpening(server);
    const self = server.taskbar_preview orelse return;
    if (!self.pointer_inside) return;
    self.pointer_inside = false;
    self.leave();
}

pub fn press(self: *Preview) void {
    if (self.closing) return;
    const server = self.server;
    const output = self.output;
    const window = server.findToplevelById(self.window_id) orelse return closeAll(server);
    self.dismiss();
    if (window.minimized) window.restore() else server.world.focus(window);
    server.world.navigateTo(window, output);
}

fn leave(self: *Preview) void {
    if (self.closing or self.pointer_inside or self.leaving) return;
    self.leaving = true;
    const timer = self.timer orelse blk: {
        const source = self.server.wl_server.getEventLoop().addTimer(*Preview, expire, self) catch return self.dismissNaturally();
        self.timer = source;
        break :blk source;
    };
    timer.timerUpdate(hover.close_delay_ms) catch self.dismissNaturally();
}

fn cancelGrace(self: *Preview) void {
    self.leaving = false;
    if (self.timer) |timer| timer.timerUpdate(0) catch {};
    if (self.closing) {
        self.closing = false;
        self.projector.reopen(anim.nowMs());
        self.frame.point_accepts_input = null;
        self.output.wlr_output.scheduleFrame();
    }
}

fn expire(self: *Preview) c_int {
    if (self.leaving) self.dismissNaturally();
    return 0;
}

/// Run back into the chip, then go; takes no more input meanwhile.
fn dismiss(self: *Preview) void {
    invalidate(self.server);
    self.startClosing();
}

fn dismissNaturally(self: *Preview) void {
    self.server.preview_hover.naturallyDismissed(.{ .output_id = self.output.id, .window_id = self.window_id }, monotonicMs());
    self.startClosing();
}

fn startClosing(self: *Preview) void {
    if (self.closing) return;
    self.leaving = false;
    if (self.timer) |timer| timer.timerUpdate(0) catch {};
    if (self.projector.settled(anim.nowMs()) and laser.duration(self.server.config.compositor.projection_duration_ms) == 0) return self.destroy();
    self.closing = true;
    self.pointer_inside = false;
    self.frame.point_accepts_input = noInput;
    self.projector.close(anim.nowMs());
    self.output.wlr_output.scheduleFrame();
}

pub fn destroy(self: *Preview) void {
    if (self.server.taskbar_preview == self) self.server.taskbar_preview = null;
    if (self.timer) |timer| timer.remove();
    self.projector.release();
    glass.Effect.detach(self.glass_effect);
    self.content.clear();
    self.content.deinit();
    self.tree.node.destroy();
    self.output.wlr_output.scheduleFrame();
    gpa.destroy(self);
}

pub fn invalidate(server: *Server) void {
    cancelOpening(server);
    server.preview_hover.reset();
}

/// Invalidate a window, an output, or one chip on a particular output.
pub fn invalidateTarget(server: *Server, output_id: ?usize, window_id: ?u64) void {
    const had_pending = server.preview_hover.pending != null;
    server.preview_hover.invalidateMatching(output_id, window_id);
    if (had_pending and server.preview_hover.pending == null) {
        if (server.preview_open_timer) |timer| timer.timerUpdate(0) catch {};
    }
    if (server.taskbar_preview) |self| {
        const target: hover.Target = .{ .output_id = self.output.id, .window_id = self.window_id };
        if (target.matches(output_id, window_id)) self.destroy();
    }
}

pub fn settingAffectsPreview(comptime key: []const u8) bool {
    return std.mem.eql(u8, key, "taskbar_previews") or std.mem.eql(u8, key, "preview_size") or
        (std.mem.startsWith(u8, key, "projection_") and !std.mem.eql(u8, key, "projection_widget_focus"));
}

const CompositorConfig = @import("config").loader.CompositorConfig;

pub fn configChanged(server: *Server, old: *const CompositorConfig, new: *const CompositorConfig) void {
    @setEvalBranchQuota(2000);
    inline for (@typeInfo(CompositorConfig).@"struct".field_names) |key| {
        if (comptime settingAffectsPreview(key)) {
            if (@field(old, key) != @field(new, key)) return closeAll(server);
        }
    }
}

/// Dismiss both visible and pending previews.
pub fn closeAll(server: *Server) void {
    invalidate(server);
    if (server.taskbar_preview) |self| self.destroy();
}

pub fn shutdown(server: *Server) void {
    closeAll(server);
    if (server.preview_open_timer) |timer| timer.remove();
    server.preview_open_timer = null;
}
