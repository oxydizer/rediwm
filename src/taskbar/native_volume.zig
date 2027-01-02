//! Native retained host for the production volume mixer. The audio thread
//! remains the only owner of server state; widgets hold an owned snapshot.
const std = @import("std");
const ui = @import("ui");
const c = @import("c_gfx");
const Service = @import("../audio/native_service.zig");
const audio = @import("../volume_snapshot.zig");
const Manager = @import("../audio/pipewire.zig").AudioManager;
const view = @import("../volume_view.zig");
const surface = @import("../shell_surface_geometry.zig");
const icons = @import("../icon_service.zig");
const Box = @import("native.zig").Box;
const placement = @import("native_popup.zig");
const geometry = @import("../popup_geometry.zig");
const Position = @import("config").types.TaskbarPosition;
const Inspection = ui.client_inspection;
const Widget = ui.layout.Widget;
const a = std.heap.c_allocator;
const Popup = @This();
const media_module = @import("media");
const media_presentation = media_module.presentation;
const MediaService = @import("../media/native_service.zig");
const volume_media = @import("../volume_media.zig");
const Media = volume_media.For(Popup, MediaHooks);
const MediaHooks = struct {
    pub fn tree(popup: *Popup) *Tree {
        return popup.tree.?;
    }
    pub fn client(popup: *Popup) ?*media_module.Client {
        return if (popup.media_service) |service| service.client() else null;
    }
    pub fn rebuild(popup: *Popup) void {
        popup.rebuild(null);
    }
    pub fn dirty(popup: *Popup) void {
        popup.media_dirty = true;
    }
    pub fn requestPaint(popup: *Popup) void {
        popup.media_dirty = true;
    }
};
const Tree = view.Tree(Popup, struct {
    pub const media = true;
    pub const MediaAction = media_module.Action;
    pub const MediaPresentation = media_presentation;
    pub const mediaPrevious = Media.mediaPrevious;
    pub const mediaPlayPause = Media.mediaPlayPause;
    pub const mediaNext = Media.mediaNext;
    pub const mediaPlayerChanged = Media.mediaPlayerChanged;
    pub const paintMediaTitle = Media.paintMediaTitle;
    pub const mediaSeekChanged = Media.mediaSeekChanged;
    pub const paintMediaTime = Media.paintMediaTime;
    pub const paintMediaProgress = Media.paintMediaProgress;
    pub const resetRoleInput = volume_media.resetRoleInput;
    pub const updateMediaProgress = Media.updateMediaProgress;
    pub const settings = true;
    pub const openSettings = Popup.openSettings;
    pub const deviceChanged = Popup.deviceChanged;
    pub const volumeChanged = Popup.volumeChanged;
    pub const streamVolumeChanged = Popup.streamVolumeChanged;
    pub const muteDevice = Popup.muteDevice;
    pub const muteStream = Popup.muteStream;
    pub const paintStreamIcon = Popup.paintStreamIcon;
});

open: bool = false,
settings_requested: bool = false,
service: ?*Service = null,
media_service: ?*MediaService = null,
media_view: media_presentation.View = .{},
media_revision: ?u64 = null,
media_progress_refresh: bool = true,
media_choices: [128]volume_media.MediaChoice = undefined,
media_choice_count: usize = 0,
seek_target: ?media_presentation.SeekTarget = null,
seek_fraction: ?f32 = null,
media_dirty: bool = false,
icon_service: ?*icons.IconService = null,
tree: ?*Tree = null,
snapshot: audio.Snapshot = .{},
dispatcher: ui.input.Dispatcher = .{},
box: Box = .{},
factor: f32 = 1,
tail: placement.Tail = .{},
raster_density: f32 = 1,
painted: ?surface.Raster = null,
height: f32 = 0,
pointer: ?[2]f32 = null,
pointer_down: bool = false,
layout_dirty: bool = true,
needs_sync: bool = false,

pub fn show(self: *Popup) void {
    self.dismiss();
    self.settings_requested = false;
    self.tree = a.create(Tree) catch return;
    self.tree.?.* = .{};
    self.open = true;
    self.syncMedia();
    self.rebuild(if (self.service) |service| &service.snapshot else null);
}

pub fn dismiss(self: *Popup) void {
    self.dispatcher.reset();
    if (self.tree) |tree| a.destroy(tree);
    self.tree = null;
    self.open = false;
    self.box = .{};
    self.raster_density = 1;
    self.painted = null;
    self.pointer = null;
    self.pointer_down = false;
    self.snapshot = .{};
    self.needs_sync = false;
    self.media_view = .{};
    self.media_revision = null;
    self.media_progress_refresh = true;
    self.media_choice_count = 0;
    self.seek_target = null;
    self.seek_fraction = null;
    self.media_dirty = false;
}

fn rebuild(self: *Popup, snapshot: ?*const audio.Snapshot) void {
    const tree = self.tree orelse return;
    const media_focus = Media.transportFocus(self);
    var saved: ui.widgets.select.Saved = .{};
    ui.widgets.select.capture(&tree.root, &saved, self.dispatcher.focused);
    self.seek_target = null;
    self.seek_fraction = null;
    self.dispatcher.reset();
    if (snapshot) |latest| self.snapshot = latest.*;
    tree.rebuild(self);
    tree.sync(self);
    if (ui.widgets.select.restore(&tree.root, &saved)) |focused| {
        self.dispatcher.bindTree(&tree.root);
        self.dispatcher.setFocused(focused);
    }
    Media.restoreTransportFocus(self, media_focus);
    self.layout_dirty = true;
}

fn syncMedia(self: *Popup) void {
    const service = self.media_service orelse return;
    const client = service.client();
    const registry = if (client) |current| current.playerRegistry() else null;
    Media.syncRegistry(self, service.serial, registry);
}

fn active(self: *Popup) bool {
    const tree = self.tree orelse return false;
    return self.pointer_down or ui.input.openSelect(&tree.root) != null;
}

fn sameTargets(left: *const audio.Snapshot, right: *const audio.Snapshot) bool {
    return left.sameTargets(right);
}

pub fn tick(self: *Popup, delay: *c_int) bool {
    const tree = self.tree orelse return false;
    var changed = false;
    self.syncMedia();
    if (Media.updateMediaProgress(self) and !ui.anim.clockOverridden()) {
        delay.* = if (delay.* <= 0) 250 else @min(delay.*, 250);
    }
    if (!self.active()) if (self.service) |service| {
        const snapshot = &service.snapshot;
        if (self.needs_sync or snapshot.generation != self.snapshot.generation) {
            self.needs_sync = false;
            if (!sameTargets(&self.snapshot, snapshot)) self.rebuild(snapshot) else {
                self.snapshot = snapshot.*;
                tree.sync(self);
            }
            changed = true;
        }
    };
    const feedback = ui.widgets.scroll_container.stepBars(&tree.root, ui.anim.nowMs());
    if (feedback.pending()) {
        delay.* = if (delay.* <= 0) 16 else @min(delay.*, 16);
        changed = true;
    }
    // A density change during an active gesture retained the displayed
    // logical control geometry. Consume it once that gesture has ended.
    changed = changed or self.media_dirty or (self.layout_dirty and !self.active());
    self.media_dirty = false;
    return changed;
}

pub fn layout(self: *Popup, work: Box, anchor: Box, position: Position) void {
    const tree = self.tree orelse return;
    if (work.width <= 0 or work.height <= 0 or anchor.width <= 0) return self.dismiss();
    const old = self.box;
    const prior_factor = self.factor;
    self.tail = .on(position, view.caret_height);
    self.height = view.logicalHeight(self.snapshot.stream_count, self.media_view.player != null, self.tail.height != 0 and !ui.theme.shellPalette().popup_blur);
    const panel = geometry.volumePanel(work, work, anchor, position, view.width, self.height) orelse return self.dismiss();
    self.factor = panel.factor;
    self.box = panel.box;
    self.tail.tip = panel.tip;
    // Geometry changes invalidate any in-flight pointer gesture. A release
    // must never activate a control in a different position.
    if (!std.meta.eql(old, self.box) or prior_factor != self.factor) {
        self.painted = null;
        self.dispatcher.reset();
        self.pointer = null;
        self.pointer_down = false;
        self.seek_target = null;
        self.seek_fraction = null;
        self.media_progress_refresh = true;
        self.layout_dirty = true;
    }
    if (self.layout_dirty and !self.active()) {
        // Unlike the other panels, this one moves its controls clear of a
        // tail that points up.
        const tail = if (ui.theme.shellPalette().popup_blur) 0 else self.tail.height;
        ui.measure.measureAtScale(&tree.root, view.width, self.height - tail, self.factor * self.raster_density);
        ui.arrange.arrange(&tree.root, 0, if (self.tail.top) tail else 0, view.width, self.height - tail);
        self.layout_dirty = false;
    }
}

pub fn motion(self: *Popup, x: f64, y: f64, inside: bool) bool {
    const tree = self.tree orelse return false;
    const revision = ui.layout.paint_revision;
    self.pointer = if (inside and self.box.contains(x, y))
        .{ surface.SurfaceFrame.widgetCoordinate(@floatCast(x - @as(f64, @floatFromInt(self.box.x))), self.factor), surface.SurfaceFrame.widgetCoordinate(@floatCast(y - @as(f64, @floatFromInt(self.box.y))), self.factor) }
    else
        null;
    if (self.pointer) |p| {
        self.dispatcher.pointerMotion(&tree.root, p[0], p[1]);
    } else if (self.pointer_down and inside) {
        self.dispatcher.pointerMotion(&tree.root, surface.SurfaceFrame.widgetCoordinate(@floatCast(x - @as(f64, @floatFromInt(self.box.x))), self.factor), surface.SurfaceFrame.widgetCoordinate(@floatCast(y - @as(f64, @floatFromInt(self.box.y))), self.factor));
    } else self.dispatcher.pointerLeave(&tree.root);
    // A stationary held button is not new damage. Focus synchronization
    // replays the same pointer position after painting; only report changes.
    return revision != ui.layout.paint_revision;
}

fn closeDropdown(self: *Popup) bool {
    const tree = self.tree orelse return false;
    const menu = ui.input.openSelect(&tree.root) orelse return false;
    ui.widgets.select.close(menu);
    return true;
}

pub fn button(self: *Popup, down: bool) void {
    const tree = self.tree orelse return;
    if (down) {
        const p = self.pointer orelse {
            if (!self.closeDropdown()) self.dismiss();
            return;
        };
        if (self.pointer_down) return;
        self.pointer_down = true;
        self.seek_target = null;
        self.seek_fraction = null;
        if (ui.input.hitTest(&tree.root, p[0], p[1])) |target| {
            if (target == &tree.media_rows[5] and self.media_view.player != null)
                self.seek_target = media_presentation.SeekTarget.capture(&self.media_view.player.?);
        }
        self.dispatcher.pointerButtonDown(&tree.root, p[0], p[1]);
        if (self.dispatcher.slider_drag) |target| self.dispatcher.setFocused(target);
        return;
    }
    if (!self.pointer_down) return;
    const p = self.pointer orelse [2]f32{ -1, -1 };
    self.dispatcher.pointerButtonUp(&tree.root, p[0], p[1]);
    self.pointer_down = false;
    if (self.seek_target) |target| {
        if (self.seek_fraction) |fraction| Media.submitSeek(self, &target, fraction);
    }
    self.seek_target = null;
    self.seek_fraction = null;
    if (!self.active()) {
        self.syncMedia();
        tree.syncMedia(self);
    }
}

fn setLevel(target: *Widget, value: f32) void {
    const control = &target.kind.slider;
    const level = std.math.clamp(@round(value * 100) * 0.01, 0, 1);
    if (control.value == level) return;
    control.value = level;
    control.on_change(control.owner, control.id, level);
}

pub fn key(self: *Popup, sym: u32, shift: bool) void {
    const tree = self.tree orelse return;
    if (sym == c.XKB_KEY_Escape) {
        if (!self.closeDropdown()) self.dismiss();
        return;
    }
    if (self.pointer_down) return;
    const event: ui.input.Key = switch (sym) {
        c.XKB_KEY_Tab, c.XKB_KEY_ISO_Left_Tab => {
            _ = self.closeDropdown();
            _ = self.dispatcher.focusNext(&tree.root, shift or sym == c.XKB_KEY_ISO_Left_Tab);
            return;
        },
        c.XKB_KEY_Left => .left,
        c.XKB_KEY_Right => .right,
        c.XKB_KEY_Up => .up,
        c.XKB_KEY_Down => .down,
        c.XKB_KEY_Home => .home,
        c.XKB_KEY_End => .end,
        c.XKB_KEY_Page_Up => .page_up,
        c.XKB_KEY_Page_Down => .page_down,
        c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => .enter,
        c.XKB_KEY_space => .{ .char = " " },
        else => return,
    };
    const target = self.dispatcher.focused orelse return;
    switch (target.kind) {
        .select => _ = self.dispatcher.keyEvent(a, event, .{ .shift = shift }) catch return,
        .button => if (event == .enter or event == .char) ui.widgets.button.press(target),
        .slider => |level| {
            const step: f32 = if (shift) 0.01 else 0.05;
            setLevel(target, switch (event) {
                .left, .down => level.value - step,
                .right, .up => level.value + step,
                .home => 0,
                .end => 1,
                else => return,
            });
        },
        else => {},
    }
}

pub fn scroll(self: *Popup, delta: f64, discrete: i32, shift: bool) bool {
    const tree = self.tree orelse return false;
    const p = self.pointer orelse return false;
    const amount = ui.widgets.scroll_container.axisDeltaPx(delta, discrete);
    if (amount == 0 or self.pointer_down) return false;
    if ((discrete != 0 or shift) and ui.input.openSelect(&tree.root) == null) {
        if (ui.input.hitTest(&tree.root, p[0], p[1])) |target| {
            if (target.kind == .slider) {
                const step: f32 = if (shift) 0.01 else 0.05;
                setLevel(target, target.kind.slider.value + if (amount < 0) step else -step);
                return true;
            }
        }
    }
    const revision = ui.layout.paint_revision;
    _ = self.dispatcher.scrollWheel(&tree.root, p[0], p[1], amount, null);
    return revision != ui.layout.paint_revision;
}

pub fn paint(self: *Popup, ptr: [*c]u32) bool {
    return self.paintAtScale(ptr, self.box.width, self.box.height, 1);
}

pub fn paintAtScale(self: *Popup, ptr: [*c]u32, width: i32, height: i32, density: f32) bool {
    const tree = self.tree orelse return false;
    if (ptr == null or self.box.width <= 0 or self.box.height <= 0) return false;
    self.painted = null;
    const raster = surface.Raster.atDensity(width, height, density) orelse return false;
    const frame = surface.SurfaceFrame.init(raster, self.factor) orelse return false;
    const pixels = ptr[0..(frame.pixelCount() orelse return false)];
    if (self.raster_density != density) {
        // Like Classic, keep the logical control geometry during an
        // active slider/dropdown gesture. The new raster still paints at
        // physical density; re-measure once the gesture ends.
        self.raster_density = density;
        self.layout_dirty = true;
    }
    if (self.layout_dirty and !self.active()) {
        const tail = if (ui.theme.shellPalette().popup_blur) 0 else self.tail.height;
        ui.measure.measureAtScale(&tree.root, view.width, self.height - tail, frame.paintScale());
        ui.arrange.arrange(&tree.root, 0, if (self.tail.top) tail else 0, view.width, self.height - tail);
        self.layout_dirty = false;
    }
    self.paintLayer(pixels, frame, false);
    self.painted = raster;
    return true;
}

// The ordinary pass alone measures the tree and handles density changes.
// Replay that exact layout, including a held slider or open dropdown.
pub fn paintControls(self: *Popup, ptr: [*c]u32, raster: surface.Raster) bool {
    if (!self.open or self.tree == null or ptr == null or
        !std.meta.eql(self.painted orelse return false, raster)) return false;
    const frame = surface.SurfaceFrame.init(raster, self.factor) orelse return false;
    self.paintLayer(ptr[0..(frame.pixelCount() orelse return false)], frame, true);
    return true;
}

fn paintLayer(self: *Popup, pixels: []u32, frame: surface.SurfaceFrame, controls: bool) void {
    const tree = self.tree.?;
    @memset(pixels, 0);
    var renderer = ui.paint.Renderer.init(pixels, frame.raster.width, frame.raster.height, frame.paintScale());
    const palette = ui.theme.shellPalette();
    renderer.palette = palette;
    if (controls) {
        @import("preview_frame.zig").paintEdge(&renderer, view.width, self.height, .{ 0, 0, 0, 0 });
    } else {
        self.tail.paint(&renderer, view.width, self.height);
    }
    const previous = ui.input.active_dispatcher;
    ui.input.active_dispatcher = &self.dispatcher;
    defer ui.input.active_dispatcher = previous;
    ui.paint.paint(&tree.root, &renderer);
}

fn openSettings(value: ?*anyopaque, _: usize) void {
    owner(value).settings_requested = true;
}

fn owner(value: ?*anyopaque) *Popup {
    return @ptrCast(@alignCast(value.?));
}

// Check the live snapshot under the same recursive Pulse lock used by the
// production manager. Never apply a stale dropdown or stream index mapping.
fn lockCurrent(self: *Popup) ?*Manager {
    const service = self.service orelse return null;
    const manager = service.manager orelse return null;
    manager.lock();
    var fresh: audio.Snapshot = .{};
    _ = fresh.refresh(manager);
    if (!fresh.connected or !sameTargets(&self.snapshot, &fresh)) {
        manager.unlock();
        return null;
    }
    return manager;
}

fn volumeChanged(value: ?*anyopaque, id: usize, level: f32) void {
    const self = owner(value);
    const tree = self.tree orelse return;
    if (id > view.input_id or !std.math.isFinite(level)) return;
    self.needs_sync = true;
    const manager = self.lockCurrent() orelse return;
    defer manager.unlock();
    tree.updatePercent(&tree.level_rows[id], id);
    if (id == view.output_id) {
        const index = audio.defaultDevice(self.snapshot.outputs()) orelse return;
        const device = &self.snapshot.sinks[index];
        self.service.?.outputAsked();
        manager.setDisplayedOutputVolume(device.index, device.name(), level);
    } else manager.setInputVolume(level);
}

fn muteDevice(value: ?*anyopaque, id: usize) void {
    const self = owner(value);
    if (id > view.input_id) return;
    const manager = self.lockCurrent() orelse return;
    defer manager.unlock();
    const devices = if (id == view.output_id) self.snapshot.outputs() else self.snapshot.inputs();
    const selected = audio.defaultDevice(devices) orelse return;
    const device = &devices[selected];
    if (id == view.output_id) self.service.?.outputAsked();
    manager.toggleDisplayedMute(id == view.input_id, device.index, device.name());
}

fn deviceChanged(value: ?*anyopaque, id: usize, index: usize) void {
    const self = owner(value);
    const tree = self.tree orelse return;
    if (id > view.input_id) return;
    const devices = if (id == view.output_id) self.snapshot.outputs() else self.snapshot.inputs();
    tree.part(if (id == view.output_id) .output_select else .input_select).kind.select.selected = audio.defaultDevice(devices);
    if (index >= devices.len) return;
    const manager = self.lockCurrent() orelse return;
    defer manager.unlock();
    if (id == view.output_id) manager.setDefaultSink(devices[index].name()) else manager.setDefaultSource(devices[index].name());
}

fn streamVolumeChanged(value: ?*anyopaque, id: usize, level: f32) void {
    const self = owner(value);
    const tree = self.tree orelse return;
    if (!std.math.isFinite(level)) return;
    self.needs_sync = true;
    const manager = self.lockCurrent() orelse return;
    defer manager.unlock();
    for (self.snapshot.applications(), 0..) |stream, index| {
        if (stream.index != id) continue;
        tree.updatePercent(&tree.stream_levels[index], index + 2);
        manager.setSinkInputVolume(stream.index, level);
        return;
    }
}

fn muteStream(value: ?*anyopaque, id: usize) void {
    const self = owner(value);
    const manager = self.lockCurrent() orelse return;
    defer manager.unlock();
    for (self.snapshot.applications()) |stream| {
        if (stream.index != id) continue;
        // Toggle the current server value, not the previously drawn state.
        for (manager.sink_inputs.items) |live| if (live.index == stream.index) {
            manager.setSinkInputMute(stream.index, !live.muted);
            return;
        };
    }
}

fn paintStreamIcon(self: *Popup, app_id: []const u8, widget: *const Widget, renderer: *ui.paint.Renderer) void {
    const size: i32 = @max(1, @as(i32, @intFromFloat(@ceil(widget.computed_width * renderer.scale))));
    if (self.icon_service) |service| if (app_id.len != 0) switch (service.request(app_id, size)) {
        .ready => |entry| {
            var image = widget.*;
            image.underlay = null;
            image.kind = .{ .image = .{ .pixels = entry.pixels, .width = entry.size, .height = entry.size } };
            ui.paint.paintTree(&image, renderer);
            return;
        },
        else => {},
    };
    renderer.drawIcon(widget.computed_x, widget.computed_y, widget.computed_width, widget.computed_height, .{ .id = .music, .color = renderer.palette.?.window_dim });
}

fn appendRows(self: *const Popup, widget: *const Widget, mem: std.mem.Allocator, rows: *std.ArrayList(Inspection.MenuRow), clip: [4]f32) !void {
    const bounds = if (widget.kind == .scroll_container) [4]f32{
        @max(clip[0], widget.computed_x),
        @max(clip[1], widget.computed_y),
        @min(clip[2], widget.computed_x + widget.computed_width),
        @min(clip[3], widget.computed_y + widget.computed_height),
    } else clip;
    const enabled: ?bool = switch (widget.kind) {
        .button => widget.kind.button.state != .disabled,
        .select => !widget.kind.select.disabled,
        .slider => true,
        else => null,
    };
    if (enabled) |yes| if (widget.automation_id orelse widget.name) |name| {
        const x = @max(bounds[0], widget.computed_x);
        const y = @max(bounds[1], widget.computed_y);
        const right = @min(bounds[2], widget.computed_x + widget.computed_width);
        const bottom = @min(bounds[3], widget.computed_y + widget.computed_height);
        if (right > x and bottom > y) try rows.append(mem, .{ .id = try std.fmt.allocPrint(mem, "volume/{s}", .{name}), .enabled = yes, .rect = .{ .x = @as(f64, @floatFromInt(self.box.x)) + x * self.factor, .y = @as(f64, @floatFromInt(self.box.y)) + y * self.factor, .w = (right - x) * self.factor, .h = (bottom - y) * self.factor } });
    };
    for (widget.children) |*child| try self.appendRows(child, mem, rows, bounds);
}

pub fn inspection(self: *const Popup, mem: std.mem.Allocator) ?Inspection.MenuState {
    const tree = self.tree orelse return null;
    var rows: std.ArrayList(Inspection.MenuRow) = .empty;
    self.appendRows(&tree.root, mem, &rows, .{ 0, 0, view.width, self.height }) catch return null;
    return .{ .kind = "volume", .rows = rows.items };
}

test "native volume view opens, paints, expires stale topology and dismisses" {
    var service: Service = .{};
    var popup: Popup = .{ .service = &service };
    defer popup.dismiss();
    popup.show();
    const work = Box{ .width = 800, .height = 600 };
    const anchor = Box{ .x = 700, .y = 600, .width = 36, .height = 40 };
    popup.layout(work, anchor, .bottom);
    const pixels = try std.testing.allocator.alloc(u32, @intCast(popup.box.width * popup.box.height));
    defer std.testing.allocator.free(pixels);
    try std.testing.expect(popup.paint(pixels.ptr));
    try std.testing.expect(popup.tree.?.level_rows[0][0].kind.button.state == .disabled);
    service.snapshot.connected = true;
    service.snapshot.generation = 1;
    service.snapshot.sink_count = 1;
    service.snapshot.sinks[0] = .{ .index = 1, .key = .{}, .description = .{}, .volume = 0.45, .muted = false, .is_default = true };
    var delay: c_int = 0;
    try std.testing.expect(popup.tick(&delay));
    popup.layout(work, anchor, .bottom);
    try std.testing.expect(popup.tree.?.level_rows[0][1].kind == .slider);
    const slider = &popup.tree.?.level_rows[0][1];
    const x = @as(f64, @floatFromInt(popup.box.x)) + (slider.computed_x + slider.computed_width / 2) * popup.factor;
    const y = @as(f64, @floatFromInt(popup.box.y)) + (slider.computed_y + slider.computed_height / 2) * popup.factor;
    _ = popup.motion(x, y, true);
    popup.button(true);
    try std.testing.expect(popup.pointer_down);
    _ = popup.motion(x, y, true);
    try std.testing.expect(!popup.motion(x, y, true));
    popup.button(false);
    popup.pointer_down = true;
    service.snapshot.generation = 2;
    service.snapshot.sinks[0].index = 7;
    try std.testing.expect(!sameTargets(&popup.snapshot, &service.snapshot));
    _ = popup.tick(&delay);
    try std.testing.expectEqual(@as(u32, 1), popup.snapshot.sinks[0].index);
    popup.pointer_down = false;
    try std.testing.expect(popup.tick(&delay));
    try std.testing.expectEqual(@as(u32, 7), popup.snapshot.sinks[0].index);
    popup.key(c.XKB_KEY_Escape, false);
    try std.testing.expect(!popup.open and popup.tree == null);
}

test "native volume view media owns player choices and retires stale seeks" {
    const registry = try std.testing.allocator.create(media_module.Registry);
    defer std.testing.allocator.destroy(registry);
    registry.* = .{};
    const first = (try registry.observe("org.mpris.MediaPlayer2.first", ":1.12")).?;
    const second = (try registry.observe("org.mpris.MediaPlayer2.second", ":1.13")).?;
    const live = registry.find(first).?;
    live.state.playback = .playing;
    live.state.can_control = true;
    live.state.can_pause = true;
    live.state.can_next = true;
    live.snapshot.can_seek = true;
    live.snapshot.position_us = 15_000_000;
    live.snapshot.metadata.duration_us = 60_000_000;
    try std.testing.expect(live.snapshot.metadata.track_id.set("/track/first"));
    try std.testing.expect(live.snapshot.metadata.title.set("A long UTF-8 title — 音楽"));
    try std.testing.expect(live.identity.set("Player"));
    registry.find(second).?.state.playback = .paused;
    registry.find(second).?.state.can_control = true;
    registry.find(second).?.state.can_play = true;
    try std.testing.expect(registry.find(second).?.identity.set("Player"));

    var popup: Popup = .{};
    defer popup.dismiss();
    popup.show();
    const work: Box = .{ .width = 800, .height = 800 };
    const anchor: Box = .{ .x = 700, .y = 800, .width = 36, .height = 40 };
    Media.syncRegistry(&popup, 1, registry);
    popup.layout(work, anchor, .bottom);
    const tree = popup.tree.?;
    try std.testing.expectEqual(first, popup.media_view.player.?.token);
    try std.testing.expectEqual(@as(usize, 2), tree.media_rows[1].kind.select.labels.len);
    try std.testing.expect(tree.media_rows[5].kind == .slider);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), tree.media_progress, 0.0001);
    try std.testing.expectEqualStrings("Pause", tree.media_buttons[1].kind.button.label);
    try std.testing.expectEqual(ui.layout.ButtonState.disabled, tree.media_buttons[0].kind.button.state);

    const pixels = try std.testing.allocator.alloc(u32, @intCast(popup.box.width * popup.box.height));
    defer std.testing.allocator.free(pixels);
    try std.testing.expect(popup.paint(pixels.ptr));
    try std.testing.expect(pixels[0] != 0 or pixels[pixels.len / 2] != 0);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const state = popup.inspection(arena.allocator()).?;
    var found_seek = false;
    for (state.rows) |row| if (std.mem.eql(u8, row.id, "volume/media_seek")) {
        found_seek = row.enabled;
    };
    try std.testing.expect(found_seek);

    // A real pointer gesture captures the displayed identity. Changing the
    // registry during the gesture freezes the presentation, not the transport.
    const seek = &tree.media_rows[5];
    _ = popup.motion(@as(f64, @floatFromInt(popup.box.x)) + @as(f64, seek.computed_x + seek.computed_width * 0.75) * popup.factor, @as(f64, @floatFromInt(popup.box.y)) + @as(f64, seek.computed_y + seek.computed_height * 0.5) * popup.factor, true);
    popup.button(true);
    const target = popup.seek_target orelse return error.SeekTargetNotCaptured;
    try std.testing.expectEqual(first, target.token);
    try std.testing.expect(live.snapshot.metadata.track_id.set("/track/replacement"));
    Media.syncRegistry(&popup, 2, registry);
    try std.testing.expectEqualStrings("/track/first", popup.media_view.player.?.track_id.slice());
    popup.button(false);
    Media.syncRegistry(&popup, 2, registry);
    try std.testing.expectEqualStrings("/track/replacement", popup.media_view.player.?.track_id.slice());
    try std.testing.expect(target.position(&popup.media_view.player.?, 0.75) == null);

    // Identical player labels cannot preserve a focus/selection against a
    // replaced unique owner, even when the well-known name is the same.
    popup.dispatcher.focus(&tree.root, &tree.media_rows[1]);
    const replacement = (try registry.observe("org.mpris.MediaPlayer2.first", ":1.14")).?;
    registry.find(replacement).?.state.playback = .stopped;
    registry.find(replacement).?.state.can_control = true;
    try std.testing.expect(registry.find(replacement).?.identity.set("Player"));
    Media.syncRegistry(&popup, 3, registry);
    try std.testing.expectEqual(second, popup.media_view.player.?.token);
    try std.testing.expect(popup.dispatcher.focused != &tree.media_rows[1]);
    try std.testing.expect(tree.media_rows[5].kind == .container);
    try std.testing.expect(!Media.updateMediaProgress(&popup));

    registry.clear();
    Media.syncRegistry(&popup, 4, registry);
    popup.layout(work, anchor, .bottom);
    try std.testing.expect(popup.media_view.player == null);
    try std.testing.expectEqual(view.logicalHeight(0, false, true), popup.height);
}

test "native volume view physical dispatcher uses same logical mixer controls" {
    const t = std.testing;
    const Bar = @import("native.zig");
    var service: Service = .{};
    service.snapshot.connected = true;
    service.snapshot.generation = 1;
    service.snapshot.sink_count = 1;
    service.snapshot.sinks[0] = .{ .index = 1, .key = .{}, .description = .{}, .volume = 0.45, .muted = false, .is_default = true };
    var bar: Bar = .{};
    defer bar.deinit();
    const popup = &bar.volume;
    popup.service = &service;
    popup.show();
    const work = Box{ .x = -30, .y = 10, .width = 500, .height = 300 };
    const anchor = Box{ .x = -18, .y = 310, .width = 36, .height = 40 };
    popup.layout(work, anchor, .bottom);
    const logical = popup.box;
    const factor = popup.factor;
    try t.expect(factor < 1);
    try t.expect(logical.x < 0);
    try t.expectEqual(Bar.Menu.volume, bar.activeMenu());
    try t.expect(bar.menuPhysicalRaster());
    var previous_slider: ?[4]f32 = null;
    for ([_]f32{ 1, 1.25, 1.5, 2, 1 }, 0..) |density, index| {
        const width: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(logical.width)) * density));
        const height: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(logical.height)) * density));
        const raster = surface.Raster.forMenu(logical, Box{ .width = width, .height = height }).?;
        const size: usize = @intCast(width * height);
        const pixels = try t.allocator.alloc(u32, size + 1);
        defer t.allocator.free(pixels);
        pixels[size] = 0x12345678;
        try t.expect(bar.menuPaintPhysical(pixels.ptr, width, height, raster.scale));
        try t.expectEqual(@as(u32, 0x12345678), pixels[size]);
        try t.expectEqual(logical, popup.box);
        try t.expectEqual(factor, popup.factor);
        try t.expectEqual(raster.scale, popup.raster_density);
        try t.expectEqual(index != 0, popup.pointer_down);
        try t.expectEqual(index != 0, popup.layout_dirty);
        if (density == 1.25) {
            // The existing physical pass has just painted during an
            // active slider drag. Smoke must not measure or release it.
            const ink = try t.allocator.alloc(u32, size + 1);
            defer t.allocator.free(ink);
            ink[size] = 0xabcdef01;
            var wrong = raster;
            wrong.width -= 1;
            try t.expect(!popup.paintControls(ink.ptr, wrong));
            try t.expect(popup.paintControls(ink.ptr, raster));
            try t.expectEqual(@as(u32, 0xabcdef01), ink[size]);
            try t.expect(popup.layout_dirty and popup.pointer_down);
            const margin: usize = @intCast(@divTrunc(height, 2) * width + 5);
            try t.expect(ink[margin] == 0 and pixels[margin] != 0);
            try t.expectEqual(logical, popup.box);
            try t.expectEqual(factor, popup.factor);
        }
        if (index != 0) {
            const held = &popup.tree.?.level_rows[0][1];
            try t.expectEqual(previous_slider.?, [4]f32{ held.computed_x, held.computed_y, held.computed_width, held.computed_height });
            popup.button(false);
            var delay: c_int = 0;
            try t.expect(popup.tick(&delay));
            popup.layout(work, anchor, .bottom);
            try t.expect(!popup.layout_dirty);
            // Real dispatch publishes the newly measured geometry before
            // input tests sample it again.
            try t.expect(bar.menuPaintPhysical(pixels.ptr, width, height, raster.scale));
            try t.expectEqual(@as(u32, 0x12345678), pixels[size]);
        }
        var nonzero: usize = 0;
        for (pixels[0..size]) |pixel| nonzero += @intFromBool(pixel != 0);
        try t.expect(nonzero > size / 2);
        const slider = &popup.tree.?.level_rows[0][1];
        const x = @as(f64, @floatFromInt(logical.x)) + (slider.computed_x + slider.computed_width / 2) * factor;
        const y = @as(f64, @floatFromInt(logical.y)) + (slider.computed_y + slider.computed_height / 2) * factor;
        _ = popup.motion(x, y, true);
        try t.expectEqual(slider, ui.input.hitTest(&popup.tree.?.root, popup.pointer.?[0], popup.pointer.?[1]).?);
        popup.button(true);
        try t.expect(popup.pointer_down);
        previous_slider = .{ slider.computed_x, slider.computed_y, slider.computed_width, slider.computed_height };
        // The next density publication retains this active gesture and
        // defers re-measure until the physical button release.
    }
    popup.button(false);
}
