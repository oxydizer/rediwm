//! Native retained host for the production volume mixer. The audio thread
//! remains the only owner of server state; widgets hold an owned snapshot.
const std = @import("std");
const ui = @import("ui");
const c = @import("c_gfx");
const Service = @import("../audio/native_service.zig");
const audio = @import("../volume_snapshot.zig");
const Manager = @import("../audio/pipewire.zig").AudioManager;
const view = @import("../volume_view.zig");
const icons = @import("../icon_service.zig");
const Box = @import("native.zig").Box;
const Position = @import("config").types.TaskbarPosition;
const Inspection = ui.client_inspection;
const Widget = ui.layout.Widget;
const a = std.heap.c_allocator;
const Popup = @This();
const Tree = view.Tree(Popup, struct {
    pub const media = false;
    pub const settings = false;
    pub const deviceChanged = Popup.deviceChanged;
    pub const volumeChanged = Popup.volumeChanged;
    pub const streamVolumeChanged = Popup.streamVolumeChanged;
    pub const muteDevice = Popup.muteDevice;
    pub const muteStream = Popup.muteStream;
    pub const paintStreamIcon = Popup.paintStreamIcon;
});

open: bool = false,
service: ?*Service = null,
icon_service: ?*icons.IconService = null,
tree: ?*Tree = null,
snapshot: audio.Snapshot = .{},
dispatcher: ui.input.Dispatcher = .{},
box: Box = .{},
factor: f32 = 1,
height: f32 = 0,
pointer: ?[2]f32 = null,
pointer_down: bool = false,
layout_dirty: bool = true,
needs_sync: bool = false,

pub fn show(self: *Popup) void {
    self.dismiss();
    self.tree = a.create(Tree) catch return;
    self.tree.?.* = .{};
    self.open = true;
    self.rebuild(if (self.service) |service| &service.snapshot else null);
}

pub fn dismiss(self: *Popup) void {
    self.dispatcher.reset();
    if (self.tree) |tree| a.destroy(tree);
    self.tree = null;
    self.open = false;
    self.box = .{};
    self.pointer = null;
    self.pointer_down = false;
    self.snapshot = .{};
    self.needs_sync = false;
}

fn rebuild(self: *Popup, snapshot: ?*const audio.Snapshot) void {
    const tree = self.tree orelse return;
    var saved: ui.widgets.select.Saved = .{};
    ui.widgets.select.capture(&tree.root, &saved, self.dispatcher.focused);
    self.dispatcher.reset();
    if (snapshot) |latest| self.snapshot = latest.*;
    tree.rebuild(self);
    tree.sync(self);
    if (ui.widgets.select.restore(&tree.root, &saved)) |focused| {
        self.dispatcher.bindTree(&tree.root);
        self.dispatcher.setFocused(focused);
    }
    self.layout_dirty = true;
}

fn active(self: *Popup) bool {
    const tree = self.tree orelse return false;
    return self.pointer_down or ui.input.openSelect(&tree.root) != null;
}

fn sameTargets(left: *const audio.Snapshot, right: *const audio.Snapshot) bool {
    return left.sameTopology(right) and
        audio.defaultDevice(left.outputs()) == audio.defaultDevice(right.outputs()) and
        audio.defaultDevice(left.inputs()) == audio.defaultDevice(right.inputs());
}

pub fn tick(self: *Popup, delay: *c_int) bool {
    const tree = self.tree orelse return false;
    var changed = false;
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
    return changed;
}

pub fn layout(self: *Popup, work: Box, anchor: Box, position: Position) void {
    const tree = self.tree orelse return;
    if (work.width <= 0 or work.height <= 0 or anchor.width <= 0) return self.dismiss();
    const old = self.box;
    const prior_factor = self.factor;
    self.height = view.logicalHeight(self.snapshot.stream_count, false, false);
    self.factor = @min(1, @min(@as(f32, @floatFromInt(@max(1, work.width - 24))) / view.width, @as(f32, @floatFromInt(@max(1, work.height - 24))) / self.height));
    const w: i32 = @max(1, @as(i32, @intFromFloat(@round(view.width * self.factor))));
    const h: i32 = @max(1, @as(i32, @intFromFloat(@round(self.height * self.factor))));
    const x = switch (position) {
        .left => work.x + 12,
        .right => work.x + work.width - w - 12,
        else => anchor.x + @divTrunc(anchor.width - w, 2),
    };
    const y = switch (position) {
        .top => work.y + 12,
        .bottom => work.y + work.height - h - 12,
        else => anchor.y + @divTrunc(anchor.height - h, 2),
    };
    self.box = .{ .x = std.math.clamp(x, work.x, work.x + @max(0, work.width - w)), .y = std.math.clamp(y, work.y, work.y + @max(0, work.height - h)), .width = w, .height = h };
    // Geometry changes invalidate any in-flight pointer gesture. A release
    // must never activate a control in a different position.
    if (!std.meta.eql(old, self.box) or prior_factor != self.factor) {
        self.dispatcher.reset();
        self.pointer = null;
        self.pointer_down = false;
        self.layout_dirty = true;
    }
    if (self.layout_dirty) {
        ui.measure.measureAtScale(&tree.root, view.width, self.height, self.factor);
        ui.arrange.arrange(&tree.root, 0, 0, view.width, self.height);
        self.layout_dirty = false;
    }
}

pub fn motion(self: *Popup, x: f64, y: f64, inside: bool) bool {
    const tree = self.tree orelse return false;
    const revision = ui.layout.paint_revision;
    self.pointer = if (inside and self.box.contains(x, y))
        .{ @as(f32, @floatCast(x - @as(f64, @floatFromInt(self.box.x)))) / self.factor, @as(f32, @floatCast(y - @as(f64, @floatFromInt(self.box.y)))) / self.factor }
    else
        null;
    if (self.pointer) |p| {
        self.dispatcher.pointerMotion(&tree.root, p[0], p[1]);
    } else if (self.pointer_down and inside) {
        self.dispatcher.pointerMotion(&tree.root, @as(f32, @floatCast(x - @as(f64, @floatFromInt(self.box.x)))) / self.factor, @as(f32, @floatCast(y - @as(f64, @floatFromInt(self.box.y)))) / self.factor);
    } else self.dispatcher.pointerLeave(&tree.root);
    return revision != ui.layout.paint_revision or self.pointer_down;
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
        self.pointer_down = true;
        self.dispatcher.pointerButtonDown(&tree.root, p[0], p[1]);
        if (self.dispatcher.slider_drag) |target| self.dispatcher.setFocused(target);
        return;
    }
    if (!self.pointer_down) return;
    self.pointer_down = false;
    const p = self.pointer orelse [2]f32{ -1, -1 };
    self.dispatcher.pointerButtonUp(&tree.root, p[0], p[1]);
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
    const tree = self.tree orelse return false;
    if (self.box.width <= 0 or self.box.height <= 0) return false;
    const pixels = ptr[0..@intCast(self.box.width * self.box.height)];
    @memset(pixels, 0);
    var renderer = ui.paint.Renderer.init(pixels, self.box.width, self.box.height, self.factor);
    const palette = ui.theme.shellPalette();
    renderer.palette = palette;
    renderer.fillRect(0, 0, view.width, self.height, .{ .color = palette.popup_bg orelse palette.window_bg, .radius = palette.radius, .border_width = 1, .border_color = palette.border });
    const previous = ui.input.active_dispatcher;
    ui.input.active_dispatcher = &self.dispatcher;
    defer ui.input.active_dispatcher = previous;
    ui.paint.paint(&tree.root, &renderer);
    return true;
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
