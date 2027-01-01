//! Modal capture picker using shared geometry and theme; video is exposed
//! only when the managed native recorder is available.
const std = @import("std");
const ui = @import("ui");
const native = @import("c_native");
const i18n = @import("i18n");
const gfx = @import("c_gfx");
const Capture = @import("../native_screenshot_host.zig");
const Toolbar = @import("../screenshot/toolbar.zig");
const Box = @import("native.zig").Box;
const Inspection = ui.client_inspection;
const Picker = @This();

const Point = struct { x: i32, y: i32 };
const Hit = struct { id: u64 = 0, x: i32 = 0, y: i32 = 0, width: i32 = 0, height: i32 = 0 };
open: bool = false,
retiring: bool = false,
box: Box = .{},
output: ?Capture.Output = null,
save_to_disk: bool = true,
save_pending: bool = false,
save_request: ?bool = null,
destination_menu: ?Toolbar.DestinationMenu = null,
destination_press: ?Toolbar.Destination = null,
toolbar: Toolbar = undefined,
window_mode: bool = false,
recording_available: bool = false,
mode: Toolbar.Mode = .screenshot,
pointer: ?Point = null,
anchor: ?Point = null,
press: ?Toolbar.Control = null,
window_press: u64 = 0,
window_hover: Hit = .{},
pending: ?Capture.Target = null,

pub fn show(self: *Picker, output: Capture.Output, save: bool) void {
    self.showMode(output, save, false, .screenshot);
}

pub fn showMode(self: *Picker, output: Capture.Output, save: bool, recording_available: bool, mode: Toolbar.Mode) void {
    self.* = .{ .open = true, .output = output, .save_to_disk = save, .recording_available = recording_available, .mode = if (recording_available) mode else .screenshot };
    self.layout(.{ .width = output.width, .height = output.height });
}

pub fn dismiss(self: *Picker) void {
    self.* = .{};
}

fn labelRoom(label: []const u8) i32 {
    const tokens = ui.theme.shellPalette();
    const size = ui.widgets.button.metrics(.md, tokens).font_size;
    const text = ui.measure.textNaturalAtScale(label, .sans, 600, size, 1);
    return @intFromFloat(@ceil(ui.widgets.button.naturalSize(.{ .label = label, .horizontal_padding = 8 }, tokens, text.w).w));
}

fn hint(self: *const Picker) []const u8 {
    return if (self.window_mode) i18n.tr("Click a window · Esc to cancel") else if (self.mode == .recording) i18n.tr("Drag to record a region · Esc to cancel") else if (self.save_to_disk) i18n.tr("Drag to save and copy · Esc to cancel") else i18n.tr("Drag to copy · Esc to cancel");
}

fn hintRoom() i32 {
    var width: f32 = 0;
    for ([_][]const u8{ i18n.tr("Click a window · Esc to cancel"), i18n.tr("Drag to save and copy · Esc to cancel"), i18n.tr("Drag to copy · Esc to cancel"), i18n.tr("Drag to record a region · Esc to cancel") }) |label|
        width = @max(width, ui.measure.textNaturalAtScale(label, .sans, 400, 13, 1).w);
    return @intFromFloat(@ceil(width));
}

pub fn layout(self: *Picker, output: Box) void {
    if (!self.open) return;
    const chosen = self.output orelse return self.dismiss();
    if (chosen.width != output.width or chosen.height != output.height or output.width < 100 or output.height < 110) return self.dismiss();
    self.box = output;
    const room: Toolbar.Room = .{
        .window = labelRoom(i18n.tr("Window")),
        .monitor = @max(labelRoom(i18n.tr("Full Screen")), labelRoom(i18n.tr("Record Screen"))),
        .hint = hintRoom(),
    };
    self.toolbar = if (self.recording_available) Toolbar.layout(output.width, room) else Toolbar.layoutScreenshot(output.width, room);
}

fn point(self: *const Picker, x: f64, y: f64) Point {
    return .{ .x = @intFromFloat(std.math.clamp(x, 0, @as(f64, @floatFromInt(self.box.width)))), .y = @intFromFloat(std.math.clamp(y, 0, @as(f64, @floatFromInt(self.box.height)))) };
}

fn control(self: *const Picker, p: Point) ?Toolbar.Control {
    return self.toolbar.controlAt(@floatFromInt(p.x), @floatFromInt(p.y));
}

fn inToolbar(self: *const Picker, p: Point) bool {
    return self.toolbar.box.containsPoint(@floatFromInt(p.x), @floatFromInt(p.y));
}

pub fn motion(self: *Picker, x: f64, y: f64, inside: bool, server: ?*anyopaque) bool {
    if (!self.open) return false;
    // The picker consumes clicks on other heads, but they cannot start a
    // selection or choose a window on the selected head.
    const on_output = x >= 0 and y >= 0 and x < f(self.box.width) and y < f(self.box.height);
    const p = if (inside and (on_output or self.anchor != null)) self.point(x, y) else null;
    var hit: Hit = .{};
    if (p) |pos| {
        if (self.window_mode and self.destination_menu == null and !self.inToolbar(pos)) if (server) |s| {
            var raw: native.struct_desktop_capture_window = .{};
            const output = self.output.?;
            if (native.desktop_capture_window_at(s, output.head, output.layout_revision, pos.x, pos.y, &raw))
                hit = .{ .id = raw.id, .x = raw.x, .y = raw.y, .width = raw.width, .height = raw.height };
        };
    }
    const previous_option = if (self.pointer) |pos| self.destinationOption(pos) else null;
    const next_option = if (p) |pos| self.destinationOption(pos) else null;
    const before = if (self.pointer) |pos| self.control(pos) else null;
    const after = if (p) |pos| self.control(pos) else null;
    const changed = previous_option != next_option or before != after or (self.anchor != null and !std.meta.eql(p, self.pointer)) or !std.meta.eql(hit, self.window_hover);
    self.pointer = p;
    self.window_hover = hit;
    if (p == null) {
        self.anchor = null;
        self.press = null;
        self.window_press = 0;
        self.destination_press = null;
    }
    return changed;
}

fn destinationOption(self: *const Picker, pos: Point) ?Toolbar.Destination {
    const menu = self.destination_menu orelse return null;
    return menu.optionAt(@floatFromInt(pos.x), @floatFromInt(pos.y));
}
pub fn takePreference(self: *Picker) ?bool {
    const desired = self.save_request orelse return null;
    self.save_request = null;
    return desired;
}
pub fn preferenceSaved(self: *Picker, enabled: bool, failure: ?anyerror) void {
    self.save_pending = false;
    if (failure == null) self.save_to_disk = enabled;
    self.layout(self.box);
}

fn region(self: *const Picker) ?Capture.Region {
    const first = self.anchor orelse return null;
    const last = self.pointer orelse return null;
    const x = @min(first.x, last.x);
    const y = @min(first.y, last.y);
    return .{ .x = x, .y = y, .width = @max(first.x, last.x) - x, .height = @max(first.y, last.y) - y };
}

fn complete(self: *Picker, target: Capture.Target) void {
    self.open = false;
    self.retiring = true;
    self.box = .{};
    self.pending = target;
}

pub fn take(self: *Picker) ?Capture.Target {
    const target = self.pending orelse return null;
    self.pending = null;
    return target;
}

pub fn button(self: *Picker, code: u32, down: bool) void {
    if (!self.open) return;
    if (code == 0x111 and down) {
        if (self.destination_menu != null) {
            self.destination_menu = null;
            self.destination_press = null;
            return;
        }
        return self.dismiss();
    }
    if (code != 0x110) return;
    const pos = self.pointer orelse return;
    if (self.destination_menu != null) {
        if (down) {
            self.destination_press = self.destinationOption(pos);
        } else {
            const option = self.destination_press;
            self.destination_press = null;
            const released = self.destinationOption(pos);
            self.destination_menu = null;
            if (option != null and option == released) {
                const desired = option.? == .save_to_disk;
                if (desired != self.save_to_disk) {
                    self.save_pending = true;
                    self.save_request = desired;
                }
            }
        }
        return;
    }
    if (self.save_pending) {
        if (!down and self.control(pos) == .cancel) self.dismiss();
        return;
    }
    if (down) {
        if (self.inToolbar(pos)) self.press = self.control(pos) else if (self.window_mode) {
            self.window_press = self.window_hover.id;
        } else self.anchor = pos;
        return;
    }
    if (self.press) |pressed| {
        self.press = null;
        if (self.control(pos) != pressed) return;
        switch (pressed) {
            .screenshot => {
                self.mode = .screenshot;
                self.window_mode = false;
            },
            .video => if (self.recording_available) {
                self.mode = .recording;
                self.window_mode = false;
            },
            .window => self.window_mode = true,
            .destination => if (self.mode == .screenshot) {
                self.destination_menu = Toolbar.DestinationMenu.layout(self.toolbar, self.box.width, self.box.height);
            },
            .monitor => self.complete(.{ .output = self.output.? }),
            .cancel => self.dismiss(),
        }
        return;
    }
    if (self.window_mode) {
        const id = self.window_press;
        self.window_press = 0;
        if (id != 0 and id == self.window_hover.id and !self.inToolbar(pos)) self.complete(.{ .window = .{ .output = self.output.?, .id = id } });
    } else if (self.region()) |area| {
        self.anchor = null;
        if (area.width >= 2 and area.height >= 2) self.complete(.{ .region = .{ .output = self.output.?, .box = area } });
    }
}

pub fn key(self: *Picker, sym: u32) void {
    if (sym == gfx.XKB_KEY_Escape) {
        if (self.destination_menu != null) {
            self.destination_menu = null;
            self.destination_press = null;
        } else self.dismiss();
    }
}

fn f(value: i32) f32 {
    return @floatFromInt(value);
}
fn rect(box: Toolbar.Box, toolbar: Toolbar.Box) ui.widgets.button.Rect {
    return .{ .x = f(box.x + toolbar.x), .y = f(box.y + toolbar.y), .w = f(box.width), .h = f(box.height) };
}

fn outline(renderer: *ui.paint.Renderer, bounds: Capture.Region, width: i32, height: i32) void {
    const x = std.math.clamp(bounds.x, 0, width);
    const y = std.math.clamp(bounds.y, 0, height);
    const right = std.math.clamp(bounds.x + bounds.width, x, width);
    const bottom = std.math.clamp(bounds.y + bounds.height, y, height);
    const shade = ui.theme.global.screenshot_shade;
    renderer.fillRect(0, 0, f(width), f(y), .{ .color = shade });
    renderer.fillRect(0, f(bottom), f(width), f(height - bottom), .{ .color = shade });
    renderer.fillRect(0, f(y), f(x), f(bottom - y), .{ .color = shade });
    renderer.fillRect(f(right), f(y), f(width - right), f(bottom - y), .{ .color = shade });
    renderer.fillRect(f(x), f(y), f(right - x), f(bottom - y), .{ .color = .{ 0, 0, 0, 0 }, .border_width = 2, .border_color = ui.theme.global.screenshotBorderColor() });
}

fn state(self: *const Picker, item: Toolbar.Control) ui.widgets.button.State {
    if ((self.save_pending and item != .cancel) or (item == .destination and self.mode == .recording)) return .{ .pointer = .disabled };
    const p = self.pointer orelse return .{};
    if (self.control(p) != item) return .{};
    return .{ .pointer = if (self.press == item) .press else .hover };
}

pub fn paint(self: *Picker, ptr: [*c]u32) bool {
    return self.paintAtScale(ptr, self.box.width, self.box.height, 1);
}

/// `width` x `height` device pixels: glyphs keep their edges at any scale.
pub fn paintAtScale(self: *Picker, ptr: [*c]u32, width: i32, height: i32, scale: f32) bool {
    if (!self.open or self.box.width <= 0 or self.box.height <= 0) return false;
    if (ptr == null or width <= 0 or height <= 0 or scale <= 0 or !std.math.isFinite(scale)) return false;
    const pixels = ptr[0 .. std.math.mul(usize, @intCast(width), @intCast(height)) catch return false];
    @memset(pixels, 0);
    var renderer = ui.paint.Renderer.init(pixels, width, height, scale);
    const palette = ui.theme.shellPalette();
    renderer.palette = palette;
    const selection = if (self.window_mode and self.window_hover.id != 0) Capture.Region{
        .x = self.window_hover.x,
        .y = self.window_hover.y,
        .width = self.window_hover.width,
        .height = self.window_hover.height,
    } else self.region() orelse Capture.Region{ .x = 0, .y = 0, .width = 0, .height = 0 };
    outline(&renderer, selection, self.box.width, self.box.height);
    const t = self.toolbar;
    renderer.fillRect(f(t.box.x), f(t.box.y), f(t.box.width), Toolbar.bar_height, .{ .color = palette.window_bg, .radius = 9, .border_width = 1, .border_color = palette.border_hover });
    const buttons = ui.widgets.button;
    const variant: buttons.Variant = if (self.mode == .screenshot) .primary else .ghost;
    buttons.paintBackground(&renderer, rect(t.screenshotSplit(), t.box), .{ .variant = variant }, self.state(.screenshot));
    buttons.paintContent(&renderer, rect(t.modes[0], t.box), .{ .variant = variant, .icon = .camera, .label = i18n.tr("Screenshot") }, self.state(.screenshot));
    buttons.paintContent(&renderer, rect(t.destination, t.box), .{ .variant = variant, .icon = .chevron_down, .icon_scale = 0.5, .label = i18n.tr("Screenshot destination") }, self.state(.destination));
    if (self.recording_available) buttons.paint(&renderer, rect(t.modes[1], t.box), .{ .variant = if (self.mode == .recording) .primary else .ghost, .icon = .video_camera, .label = i18n.tr("Video") }, self.state(.video));
    buttons.paint(&renderer, rect(t.window, t.box), .{ .variant = if (self.window_mode) .primary else .secondary, .label = i18n.tr("Window"), .horizontal_padding = 8 }, self.state(.window));
    buttons.paint(&renderer, rect(t.monitor, t.box), .{ .variant = .secondary, .label = if (self.mode == .recording) i18n.tr("Record Screen") else i18n.tr("Full Screen"), .horizontal_padding = 8 }, self.state(.monitor));
    buttons.paint(&renderer, rect(t.cancel, t.box), .{ .variant = .chrome, .icon = .close, .label = i18n.tr("Cancel") }, self.state(.cancel));
    renderer.drawTextCentered(f(t.box.x), f(t.box.y + Toolbar.bar_height + 6), f(t.box.width), 22, .{ .content = self.hint(), .font_size = 13, .color = ui.theme.global.screenshot_fg });
    if (self.destination_menu) |menu| {
        const b = menu.box;
        renderer.fillRect(f(b.x), f(b.y), f(b.width), f(b.height), .{ .color = palette.window_bg, .radius = 8, .border_width = 1, .border_color = palette.border_hover });
        for (Toolbar.destinations) |option| {
            const row = menu.optionBox(option);
            const selected = self.save_to_disk == (option == .save_to_disk);
            const hover = if (self.pointer) |p| self.destinationOption(p) == option else false;
            buttons.paint(&renderer, rect(row, .{ .x = 0, .y = 0, .width = 0, .height = 0 }), .{
                .variant = .ghost,
                .label = if (option == .save_to_disk) i18n.tr("Save to disk") else i18n.tr("Clipboard only"),
                .trailing_icon = if (selected) .checkmark else null,
                .alignment = .left,
                .horizontal_padding = 10,
            }, .{ .selected = selected, .pointer = if (hover) .hover else .idle });
        }
    }
    return true;
}

pub fn tooltipTarget(self: *const Picker) ?@import("native_tooltip.zig").Target {
    if (!self.open or self.retiring or self.destination_menu != null or self.save_pending or self.press != null or self.anchor != null) return null;
    const pos = self.pointer orelse return null;
    const item = self.control(pos) orelse return null;
    const label = switch (item) {
        .screenshot => i18n.tr("Screenshot"),
        .destination => if (self.mode == .recording) i18n.tr("Save screenshots to disk (unavailable while recording)") else i18n.tr("Screenshot destination"),
        .video => i18n.tr("Video"),
        .cancel => i18n.tr("Cancel"),
        else => return null,
    };
    const r = self.toolbar.controlBox(item);
    return .{ .label = label, .anchor = .{ .x = self.toolbar.box.x + r.x, .y = self.toolbar.box.y + r.y, .width = r.width, .height = r.height }, .bounds = self.box, .side = .bottom, .head = self.output.?.head };
}

pub fn snapshot(self: *const Picker, a: std.mem.Allocator) ?Inspection.MenuState {
    if (!self.open) return null;
    const controls: []const Toolbar.Control = if (self.recording_available) &.{ .screenshot, .destination, .video, .window, .monitor, .cancel } else &.{ .screenshot, .destination, .window, .monitor, .cancel };
    const rows = a.alloc(Inspection.MenuRow, controls.len + @as(usize, if (self.destination_menu != null) 2 else 0)) catch return null;
    for (controls, rows[0..controls.len]) |item, *row| {
        const r = rect(self.toolbar.controlBox(item), self.toolbar.box);
        row.* = .{ .id = std.fmt.allocPrint(a, "capture/{s}", .{@tagName(item)}) catch return null, .enabled = (!self.save_pending or item == .cancel) and !(item == .destination and self.mode == .recording), .rect = .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h } };
    }
    if (self.destination_menu) |menu| {
        for (Toolbar.destinations, rows[controls.len..]) |option, *row| {
            const r = menu.optionBox(option);
            row.* = .{ .id = std.fmt.allocPrint(a, "capture/{s}", .{@tagName(option)}) catch return null, .enabled = true, .rect = .{ .x = f(r.x), .y = f(r.y), .w = f(r.width), .h = f(r.height) } };
        }
    }
    return .{ .kind = "capture", .rows = rows };
}

test "native screenshot picker region clamps, reverses, ignores toolbar and cancels" {
    var picker: Picker = .{};
    picker.show(.{ .width = 800, .height = 600, .layout_revision = 12 }, true);
    _ = picker.motion(500, 400, true, null);
    picker.button(0x110, true);
    _ = picker.motion(50, 150, true, null);
    picker.button(0x110, false);
    const selected = picker.take().?.region;
    try std.testing.expectEqual(Capture.Region{ .x = 50, .y = 150, .width = 450, .height = 250 }, selected.box);
    try std.testing.expect(!picker.open and picker.retiring);
    picker.show(.{ .width = 800, .height = 600 }, false);
    _ = picker.motion(200, 200, true, null);
    picker.button(0x110, true);
    _ = picker.motion(900, 999, true, null);
    picker.button(0x110, false);
    try std.testing.expectEqual(Capture.Region{ .x = 200, .y = 200, .width = 600, .height = 400 }, picker.take().?.region.box);
    picker.show(.{ .width = 800, .height = 600 }, true);
    picker.key(gfx.XKB_KEY_Escape);
    try std.testing.expect(!picker.open and picker.take() == null);
}

test "native screenshot picker stable window token and monitor controls" {
    var picker: Picker = .{};
    picker.show(.{ .width = 800, .height = 600 }, false);
    const button_rect = picker.toolbar.window;
    _ = picker.motion(f(picker.toolbar.box.x + button_rect.x + 5), f(picker.toolbar.box.y + button_rect.y + 5), true, null);
    picker.button(0x110, true);
    picker.button(0x110, false);
    try std.testing.expect(picker.window_mode);
    _ = picker.motion(200, 200, true, null);
    picker.window_hover.id = 5;
    picker.button(0x110, true);
    picker.window_hover.id = 6;
    picker.button(0x110, false);
    try std.testing.expect(picker.take() == null);
    picker.button(0x110, true);
    picker.button(0x110, false);
    try std.testing.expectEqual(@as(u64, 6), picker.take().?.window.id);
    picker.show(.{ .width = 800, .height = 600, .head = 0, .layout_revision = 7 }, false);
    const monitor = picker.toolbar.monitor;
    _ = picker.motion(f(picker.toolbar.box.x + monitor.x + 5), f(picker.toolbar.box.y + monitor.y + 5), true, null);
    picker.button(0x110, true);
    picker.button(0x110, false);
    try std.testing.expectEqual(@as(u64, 7), picker.take().?.output.layout_revision);
}

test "native screenshot picker paints transparent selection and ignores idle pointer motion" {
    var picker: Picker = .{};
    picker.show(.{ .width = 400, .height = 300 }, false);
    try std.testing.expect(!picker.motion(40, 150, true, null));
    try std.testing.expect(!picker.motion(50, 160, true, null));
    picker.button(0x110, true);
    try std.testing.expect(picker.motion(100, 220, true, null));
    const pixels = try std.testing.allocator.alloc(u32, 400 * 300);
    defer std.testing.allocator.free(pixels);
    try std.testing.expect(picker.paint(pixels.ptr));
    try std.testing.expectEqual(@as(u32, 0), pixels[190 * 400 + 75]);
    try std.testing.expect(pixels[190 * 400 + 20] != 0);
    picker.button(0x110, false);
    picker.show(.{ .width = 400, .height = 300 }, true);
    _ = picker.motion(410, 160, true, null);
    picker.button(0x110, true);
    try std.testing.expect(picker.anchor == null);
}

test "native screenshot picker destination remains unchanged until save confirmation" {
    var picker: Picker = .{};
    picker.show(.{ .width = 800, .height = 600 }, true);
    const split = picker.toolbar.destination;
    _ = picker.motion(f(picker.toolbar.box.x + split.x + 3), f(picker.toolbar.box.y + split.y + 3), true, null);
    picker.button(0x110, true);
    picker.button(0x110, false);
    const options = picker.destination_menu.?;
    const row = options.optionBox(.clipboard_only);
    _ = picker.motion(f(row.x + 5), f(row.y + 5), true, null);
    picker.button(0x110, true);
    picker.button(0x110, false);
    try std.testing.expectEqual(@as(?bool, false), picker.takePreference());
    try std.testing.expect(picker.save_to_disk and picker.save_pending);
    picker.preferenceSaved(false, error.AccessDenied);
    try std.testing.expect(picker.save_to_disk and !picker.save_pending);
    picker.preferenceSaved(false, null);
    try std.testing.expect(!picker.save_to_disk);
}

test "native capture tooltip follows picker split segments and never survives retirement" {
    var picker: Picker = .{};
    picker.show(.{ .width = 800, .height = 600, .head = 3 }, true);
    const split = picker.toolbar.destination;
    _ = picker.motion(f(picker.toolbar.box.x + split.x + 2), f(picker.toolbar.box.y + split.y + 2), true, null);
    const target = picker.tooltipTarget().?;
    try std.testing.expectEqual(@as(u32, 3), target.head);
    try std.testing.expectEqualStrings(i18n.tr("Screenshot destination"), target.label);
    picker.button(0x110, true);
    try std.testing.expect(picker.tooltipTarget() == null);
    picker.button(0x110, false);
    try std.testing.expect(picker.tooltipTarget() == null);
    picker.dismiss();
    try std.testing.expect(picker.tooltipTarget() == null);
}

test "native recording picker uses the shared video mode and disables screenshot destination" {
    var picker: Picker = .{};
    picker.showMode(.{ .width = 800, .height = 600 }, true, true, .recording);
    try std.testing.expectEqual(Toolbar.Mode.recording, picker.mode);
    const split = picker.toolbar.destination;
    _ = picker.motion(f(picker.toolbar.box.x + split.x + 2), f(picker.toolbar.box.y + split.y + 2), true, null);
    picker.button(0x110, true);
    picker.button(0x110, false);
    try std.testing.expect(picker.destination_menu == null and picker.takePreference() == null);
    const monitor = picker.toolbar.monitor;
    _ = picker.motion(f(picker.toolbar.box.x + monitor.x + 2), f(picker.toolbar.box.y + monitor.y + 2), true, null);
    picker.button(0x110, true);
    picker.button(0x110, false);
    try std.testing.expect(picker.take().? == .output);
    try std.testing.expectEqual(Toolbar.Mode.recording, picker.mode);
    picker.showMode(.{ .width = 800, .height = 600 }, true, false, .recording);
    try std.testing.expectEqual(Toolbar.Mode.screenshot, picker.mode);
    try std.testing.expectEqual(@as(i32, 0), picker.toolbar.modes[1].width);
}

test "native screenshot outline paints shell accent and explicit override while preserving selection geometry" {
    const t = std.testing;
    const saved = ui.theme.global;
    defer ui.theme.global = saved;
    ui.theme.global = .{ .shell_accent = .{ 0, 1, 0, 1 } };
    var pixels: [64 * 64]u32 = undefined;
    for ([_]u32{ 0xff00ff00, 0xff0000ff }, 0..) |expected, i| {
        if (i == 1) ui.theme.global.screenshot_border = .{ 0, 0, 1, 1 };
        @memset(&pixels, 0);
        var r = ui.paint.Renderer.init(&pixels, 64, 64, 1);
        outline(&r, .{ .x = 10, .y = 10, .width = 20, .height = 20 }, 64, 64);
        try t.expectEqual(expected, pixels[10 * 64 + 20]);
        try t.expectEqual(@as(u32, 0), pixels[20 * 64 + 20]);
        try t.expect(pixels[0] != 0);
    }
}

test "native screenshot picker is drawn for the display, with the close button's own cross" {
    const t = std.testing;
    var bar: @import("native.zig") = .{};
    bar.picker.show(.{ .width = 800, .height = 200 }, false);
    try t.expect(bar.menuPhysicalRaster());
    const width = 1000;
    const height = 250;
    const seen = try t.allocator.alloc(u32, width * height);
    defer t.allocator.free(seen);
    try t.expect(bar.menuPaintPhysical(seen.ptr, width, height, 1.25));
    // The button alone on the toolbar's ground, at the display's density.
    const want = try t.allocator.alloc(u32, width * height);
    defer t.allocator.free(want);
    @memset(want, 0);
    var renderer = ui.paint.Renderer.init(want, width, height, 1.25);
    const palette = ui.theme.shellPalette();
    renderer.palette = palette;
    renderer.fillRect(0, 0, 800, 200, .{ .color = ui.theme.global.screenshot_shade });
    const toolbar = bar.picker.toolbar;
    renderer.fillRect(f(toolbar.box.x), f(toolbar.box.y), f(toolbar.box.width), Toolbar.bar_height, .{ .color = palette.window_bg });
    const cancel = rect(toolbar.cancel, toolbar.box);
    ui.widgets.button.paint(&renderer, cancel, .{ .variant = .chrome, .icon = .close }, .{});
    const left: usize = @intFromFloat(@ceil(cancel.x * 1.25));
    const top: usize = @intFromFloat(@ceil(cancel.y * 1.25));
    const side: usize = @intFromFloat(@floor(cancel.w * 1.25) - 1);
    const ground = want[top * width + left];
    var inked: usize = 0;
    for (top..top + side) |y| for (left..left + side) |x| {
        try t.expectEqual(want[y * width + x], seen[y * width + x]);
        inked += @intFromBool(want[y * width + x] != ground);
    };
    try t.expect(inked > 40);
}
