//! Retained taskbar for the independent compositor. C owns the scene node
//! and window lifetimes. The bar keeps IDs and the layout it actually drew.
const std = @import("std");
const ui = @import("ui");
const native = @import("c_native");
const config = @import("config");
const c = @import("c");
const metrics = @import("metrics.zig");
const shape = @import("shape.zig");
const clock = @import("clock.zig");
const Origin = @import("../native_repaint_origin.zig");
const BatteryDecoration = @import("native_battery_decoration.zig");
const raster = @import("raster.zig");
const types = @import("types.zig");
const chip_text = @import("chip_text.zig");
const chip_button = @import("chip_button.zig");
const classify = @import("classify.zig");
const layout = @import("layout.zig");
const items = config.taskbar_items;
const Color = types.Color;
const Taskbar = @import("../Taskbar.zig");
const Inspection = ui.client_inspection;
const a = std.heap.c_allocator;
const icons = @import("../icon_service.zig");
const applications = @import("../start_menu/applications.zig");
const Bar = @This();
const start_button = @import("start_button.zig");
const start_id = std.math.maxInt(u64);
const capture_id = start_id - 1;
const notice_id = start_id - 2;
const power_id = start_id - 3;
const clock_id = start_id - 4;
const volume_id = start_id - 5;
const capture_folder_id = start_id - 6;
const capture_dismiss_id = start_id - 7;
const battery_id = start_id - 8;
const wifi_id = start_id - 9;
const wired_id = start_id - 10;
const source_id = start_id - 11;
const transfer_id = start_id - 12;
const workspace_id = start_id - 13;
pub const Box = struct {
    x: i32 = 0,
    y: i32 = 0,
    width: i32 = 0,
    height: i32 = 0,

    fn rect(self: Box) Inspection.Rect {
        return .{ .x = @floatFromInt(self.x), .y = @floatFromInt(self.y), .w = @floatFromInt(self.width), .h = @floatFromInt(self.height) };
    }
    pub fn contains(self: Box, x: f64, y: f64) bool {
        return x >= @as(f64, @floatFromInt(self.x)) and y >= @as(f64, @floatFromInt(self.y)) and
            x < @as(f64, @floatFromInt(self.x + self.width)) and y < @as(f64, @floatFromInt(self.y + self.height));
    }
};
const Chip = struct {
    id: u64,
    box: Box,
    active: bool,
    minimized: bool,
    title: []const u8,
    app_id: []const u8,
};

start: @import("native_start.zig") = .{},
start_box: Box = .{},
workspace_available: bool = false,
workspace_box: Box = .{},
workspace_state: native.struct_desktop_workspace_state = .{ .current = 1, .existing = 1 },
workspace_menu: @import("native_workspace_menu.zig") = .{},
workspace_selection: ?u32 = null,
notice_box: Box = .{},
transfer_box: Box = .{},
transfers: @import("native_transfers.zig") = .{},
transfer_model: ?*const @import("../transfers/model.zig").Model = null,
transfer_epoch: u64 = 0,
transfer_intent: ?@import("native_transfers.zig").Intent = null,
power_box: Box = .{},
power_menu: @import("native_power_menu.zig") = .{},
emoji: @import("native_emoji.zig") = .{},
notices: @import("native_notifications.zig") = .{},
capturing: bool = false,
picker: @import("native_capture_picker.zig") = .{},
capture_box: Box = .{},
capture_history: ?*@import("../capture/folder_history.zig").History = null,
recording: ?*@import("../native_recording.zig") = null,
recording_status: @import("../native_recording.zig").Status = .idle,
recording_seconds: u64 = 0,
recording_receipt_generation: u64 = 0,
recording_duration_box: Box = .{},
completion_started: ?i64 = null,
completion_seconds: u64 = 0,
completion_progress: f32 = 1,
capture_completed: bool = false,
capture_folder_box: Box = .{},
capture_dismiss_box: Box = .{},
icon_service: ?*icons.IconService = null,
catalog: []const applications.AppEntry = &.{},
windows: std.ArrayList(native.struct_desktop_window) = .empty,
chips: std.ArrayList(Chip) = .empty,
scratch: std.ArrayList(u32) = .empty,
strings: std.heap.ArenaAllocator = .init(a),
revision: ?u64 = null,
dirty: bool = true,
hover: u64 = 0,
pressed: u64 = 0,
output: Box = .{},
box: Box = .{},
work: Box = .{},
sections: items.Config = .{},
position: config.types.TaskbarPosition = .bottom,
alignment: config.types.TaskbarAlignment = .center,
icons_only: bool = false,
region: config.loader.RegionConfig = .{},
clock_time: [16]u8 = @splat(0),
clock_date: [128]u8 = @splat(0),
clock_locale: c.locale_t = null,
clock_cell: i32 = 0,
clock_box: Box = .{},
calendar: @import("native_calendar.zig") = .{},
volume: @import("native_volume.zig") = .{},
settings: @import("native_settings.zig") = .{},
volume_box: Box = .{},
battery: @import("native_battery.zig") = .{},
battery_box: Box = .{},
battery_shimmer: @import("battery_highlight.zig").Highlight = .{},
battery_decoration: BatteryDecoration.Mode = .static,
battery_diagnostic: ?struct {
    updates: u64 = 0,
    known: u64 = 0,
    plugged: u64 = 0,
    charging: u64 = 0,
    full: u64 = 0,
    dirty: u64 = 0,
    armed: u64 = 0,
} = null,
network: @import("native_network.zig") = .{},
network_presence: items.Presence = .{},
network_offline: bool = false,
wifi_box: Box = .{},
wired_box: Box = .{},
sources: @import("native_input_source.zig") = .{},
tray: @import("native_app_tray.zig") = .{},
source_box: Box = .{},
audio_feedback: bool = false,
next_tick: i64 = 0,
visible: bool = false,
inspection: Inspection = .{},

pub fn init(self: *Bar, io: std.Io, env: std.process.Environ, prefs: ?*const config.loader.Config) void {
    self.start.init(io, env);
    self.workspace_available = true;
    self.calendar.io = io;
    self.calendar.env = env;
    self.start.power_available = true;
    self.start.settings_available = true;
    const loaded = prefs orelse return;
    self.sections = loaded.compositor.taskbar_items;
    self.position = loaded.compositor.taskbar_position;
    self.alignment = loaded.compositor.taskbar_alignment;
    self.icons_only = loaded.compositor.taskbar_icons_only;
    self.calendar.prefs = loaded.region;
    self.region.clock_24h = loaded.region.clock_24h;
    self.region.clock_show_seconds = loaded.region.clock_show_seconds;
    self.region.clock_show_day = loaded.region.clock_show_day;
    self.region.clock_date_position = loaded.region.clock_date_position;
    if (a.dupeSentinel(u8, loaded.region.formats, 0)) |locale| {
        defer a.free(locale);
        self.clock_locale = c.newlocale(c.LC_TIME_MASK, locale, null);
    } else |_| {}
    if (loaded.taskbar_theme) |palette| ui.theme.taskbar_override = ui.theme.taskbarTokens(palette);
}

pub fn attachIcons(self: *Bar, service: *icons.IconService) void {
    self.icon_service = service;
    self.start.icon_service = service;
    self.notices.icon_service = service;
    self.volume.icon_service = service;
}

pub fn updateCatalog(self: *Bar, catalog: []const applications.AppEntry) bool {
    if (self.catalog.ptr == catalog.ptr and self.catalog.len == catalog.len) return false;
    self.catalog = catalog;
    if (self.icon_service) |service| service.refreshInstalled();
    self.dirty = true;
    return true;
}

fn lookup(self: *Bar, name: []const u8, pixels: i32) ?icons.Entry {
    const service = self.icon_service orelse return null;
    return switch (service.request(name, pixels)) {
        .ready => |entry| entry,
        else => null,
    };
}

pub fn deinit(self: *Bar) void {
    if (self.battery_diagnostic) |receipt| std.debug.print("clint-battery-policy mode={s} updates={d} known={d} plugged={d} charging={d} full={d} dirty={d} armed={d}\n", .{
        @tagName(self.battery_decoration), receipt.updates, receipt.known, receipt.plugged, receipt.charging, receipt.full, receipt.dirty, receipt.armed,
    });
    if (self.clock_locale) |locale| c.freelocale(locale);
    self.start.deinit();
    self.emoji.deinit();
    self.calendar.dismiss();
    self.volume.dismiss();
    self.battery.dismiss();
    self.network.dismiss();
    self.sources.dismiss();
    self.tray.dismiss();
    self.settings.dismiss();
    self.windows.deinit(a);
    self.chips.deinit(a);
    self.scratch.deinit(a);
    self.strings.deinit();
    ui.theme.taskbar_override = null;
}

fn refreshWindows(self: *Bar, server: *anyopaque) !void {
    const count = native.desktop_windows(server, null, 0);
    try self.windows.resize(a, count);
    try self.chips.ensureTotalCapacity(a, count);
    _ = native.desktop_windows(server, self.windows.items.ptr, count);
    self.chips.clearRetainingCapacity();
    _ = self.strings.reset(.retain_capacity);
    const mem = self.strings.allocator();
    for (self.windows.items) |window| {
        const id = std.mem.span(window.app_id);
        const title = std.mem.span(window.title);
        self.chips.appendAssumeCapacity(.{
            .id = window.id,
            .box = .{},
            .active = window.active,
            .minimized = window.minimized,
            .app_id = try mem.dupe(u8, id),
            .title = try mem.dupe(u8, if (title.len > 0) title else id),
        });
    }
    self.windows.clearRetainingCapacity();
}

fn tick(self: *Bar, delay: *c_int, origin_probe: bool) bool {
    if (!self.sections.shown(.clock)) return false;
    var changed = false;
    const now = ui.anim.nowMs();
    if (now >= self.next_tick) {
        self.next_tick = now + clock.tickDelay(self.region.clock_show_seconds);
        var time: [16]u8 = @splat(0);
        var date: [128]u8 = @splat(0);
        if (clock.formatClock(self.region, self.clock_locale, &time, &date)) {
            changed = (origin_probe or !self.dirty) and (!std.mem.eql(u8, &time, &self.clock_time) or !std.mem.eql(u8, &date, &self.clock_date));
            self.dirty = self.dirty or changed;
            self.clock_time = time;
            self.clock_date = date;
        }
    }
    delay.* = @intCast(@max(1, self.next_tick - now));
    return changed;
}

fn arrange(self: *Bar) void {
    const side = self.position.vertical();
    const axis = if (side) Box{ .width = self.output.height, .height = self.output.width } else self.output;
    const thickness: i32 = if (side) @intFromFloat(@round(if (self.icons_only) ui.theme.global.taskbar_icon_width else ui.theme.global.taskbar_width)) else metrics.barHeight();
    const before = self.position == .left or self.position == .top;
    const placed = shape.placeIn(Box, axis, .{
        .height = @min(thickness, @max(1, axis.height - 1)),
        .edge_gap = @min(metrics.edgeGap(), @max(0, axis.height - thickness - 1)),
        .length = ui.theme.global.taskbar_length,
        .alignment = self.alignment,
        .top = before,
    });
    const box = placed.box;
    self.box = if (side) .{ .x = box.y, .y = box.x, .width = box.height, .height = box.width } else box;
    self.work = self.output;
    if (side) {
        self.work.width = @max(1, self.output.width - placed.reserved);
        if (before) self.work.x = placed.reserved;
    } else {
        self.work.height = @max(1, self.output.height - placed.reserved);
        if (before) self.work.y = placed.reserved;
    }
    const band = metrics.barHeight();
    const min_width: f32 = @floatFromInt(metrics.chipSize());
    const preferred = if (self.icons_only) min_width else @max(min_width, ui.theme.global.chip_width);
    const count = self.chips.items.len;
    const gap: f32 = @floatFromInt(metrics.chipGap());
    self.clock_cell = clock.digitWidth(1) catch 0;
    const time = std.mem.sliceTo(&self.clock_time, 0);
    const date = std.mem.sliceTo(&self.clock_date, 0);
    const clock_width = clock.measureColumn(time, date, 1, self.clock_cell, !side and self.region.clock_date_position == .beside) catch 0;
    const length: f32 = @floatFromInt(box.width);
    var widths: [items.count]f32 = @splat(0);
    const sid = @backingInt(items.Item.start);
    const button_size = metrics.buttonSize();
    const workspace_span: i32 = if (self.workspace_available) button_size + 4 else 0;
    widths[sid] = @floatFromInt(button_size + workspace_span);
    const wid = @backingInt(items.Item.windows);
    const cid = @backingInt(items.Item.clock);
    widths[wid] = @as(f32, @floatFromInt(count)) * (if (side) @as(f32, @floatFromInt(layout.rowPitch())) else preferred) +
        (if (side) 0 else @as(f32, @floatFromInt(count -| 1)) * gap);
    const share = @backingInt(items.Item.capture);
    const label_width = ui.text.measureWidth(Taskbar.capture_label, .manrope, chip_text.capture_text_size, 1) catch 0;
    const capture_width = layout.captureWidthFor(label_width, if (side) box.height else null);
    const duration_width = @max(button_size, (ui.text.measureWidth("999:59", .manrope, 12, 1) catch 48) + 12);
    const geometry = @import("../capture/controls_geometry.zig");
    const completion_width = geometry.completionWidth(button_size, duration_width, 4, self.completion_progress);
    const recording_width = geometry.completionWidth(button_size, duration_width, 4, 0);
    if (self.recording_status != .idle) widths[share] = @floatFromInt(if (side) 2 * band else recording_width) else if (self.capturing) widths[share] = @floatFromInt(if (side) band else capture_width) else if (self.capture_completed) widths[share] = @floatFromInt(if (side) 2 * band else completion_width);
    widths[cid] = if (side) @floatFromInt(band) else clock_width;
    const nid = @backingInt(items.Item.notifications);
    const transfer = @backingInt(items.Item.transfers);
    if (self.network_presence.transfers) widths[transfer] = @floatFromInt(button_size);
    self.notices.enabled = self.sections.shown(.notifications);
    if (self.notices.enabled) widths[nid] = @floatFromInt(button_size);
    const bid = @backingInt(items.Item.battery);
    const badge_width = @min(Taskbar.battery_width, box.height);
    if (self.battery.state.percent != null) widths[bid] = @floatFromInt(if (side) band else Taskbar.battery_width);
    const wifi = @backingInt(items.Item.wifi);
    const wired = @backingInt(items.Item.wired);
    if (self.network.manager != null) {
        widths[wifi] = @floatFromInt(button_size);
        widths[wired] = @floatFromInt(button_size);
    }
    const source = @backingInt(items.Item.input_source);
    if (self.sources.model) |model| if (model.activeLabel().len != 0) {
        widths[source] = @floatFromInt(button_size);
    };
    const vid = @backingInt(items.Item.volume);
    widths[vid] = @floatFromInt(button_size);
    const pid = @backingInt(items.Item.power);
    widths[pid] = @floatFromInt(button_size);
    const inset: f32 = @floatFromInt(metrics.startButtonGap());
    const end: f32 = @floatFromInt(Taskbar.edge_pad);
    const effective = self.sections.effective(self.network_presence);
    const tid = @backingInt(items.Item.tray);
    const tray_cell = metrics.trayHit();
    const tray_pitch = tray_cell + Taskbar.tray_gap;
    var occupied: f32 = inset + end + min_width + 2 * Taskbar.clock_gap;
    for (effective.order) |item| {
        if (item == .tray or item == .windows or !effective.shown(item)) continue;
        const size = widths[@backingInt(item)];
        if (size > 0) occupied += size + @max(Taskbar.tray_gap, Taskbar.clock_gap);
    }
    if (effective.shown(.tray)) widths[tid] = @floatFromInt(self.tray.preferred(side, box.height, @intFromFloat(@max(0, length - occupied)), tray_pitch, tray_cell));
    const arranged = items.arrange(effective, inset, @max(inset, length - end), length / 2, widths, Taskbar.tray_gap, Taskbar.clock_gap);
    self.tray.arrange(side, box.height, arranged.x[tid], arranged.widths[tid], tray_pitch, tray_cell);
    self.capture_box = .{};
    self.recording_duration_box = .{};
    if (self.capturing) if (arranged.x[share]) |offset| {
        const pos: i32 = @intFromFloat(@round(offset));
        if (self.recording_status != .idle) {
            const center = @divTrunc(box.height - button_size, 2);
            const vertical_duration = @min(box.height, duration_width);
            self.recording_duration_box = if (side)
                .{ .x = @divTrunc(box.height - vertical_duration, 2), .y = pos, .width = vertical_duration, .height = band }
            else
                .{ .x = pos, .y = center, .width = duration_width, .height = button_size };
            self.capture_box = .{ .x = if (side) center else pos + duration_width + 4, .y = if (side) pos + band else center, .width = button_size, .height = button_size };
        } else self.capture_box = if (side)
            .{ .x = @divTrunc(box.height - capture_width, 2), .y = pos, .width = capture_width, .height = band }
        else
            .{ .x = pos, .width = capture_width, .height = box.height };
    };
    self.capture_folder_box = .{};
    self.capture_dismiss_box = .{};
    if (self.capture_completed and !self.capturing) if (arranged.x[share]) |offset| {
        const pos: i32 = @intFromFloat(@round(offset));
        const center = @divTrunc(box.height - button_size, 2);
        const first = if (side) @min(box.height, completion_width - button_size - 4) else completion_width - button_size - 4;
        self.capture_folder_box = .{ .x = if (side) @divTrunc(box.height - first, 2) else pos, .y = if (side) pos else center, .width = first, .height = button_size };
        self.capture_dismiss_box = .{ .x = if (side) center else pos + first + 4, .y = if (side) pos + band else center, .width = button_size, .height = button_size };
    };
    self.start_box = .{};
    self.workspace_box = .{};
    if (arranged.x[sid]) |offset| {
        const pos: i32 = @intFromFloat(@round(offset));
        const center = @divTrunc(box.height - button_size, 2);
        self.start_box = .{ .x = if (side) center else pos, .y = if (side) pos else center, .width = button_size, .height = button_size };
        if (self.workspace_available and arranged.widths[sid] >= @as(f32, @floatFromInt(button_size + workspace_span))) {
            self.workspace_box = .{ .x = if (side) center else pos + workspace_span, .y = if (side) pos + workspace_span else center, .width = button_size, .height = button_size };
        }
    }
    self.transfer_box = .{};
    if (arranged.x[transfer]) |offset| {
        const pos: i32 = @intFromFloat(@round(offset));
        const center = @divTrunc(box.height - button_size, 2);
        self.transfer_box = .{ .x = if (side) center else pos, .y = if (side) pos else center, .width = button_size, .height = button_size };
    }
    self.notice_box = .{};
    if (arranged.x[nid]) |offset| {
        const pos: i32 = @intFromFloat(@round(offset));
        const center = @divTrunc(box.height - button_size, 2);
        self.notice_box = .{ .x = if (side) center else pos, .y = if (side) pos else center, .width = button_size, .height = button_size };
    }
    self.battery_box = .{};
    if (arranged.x[bid]) |offset| {
        const pos: i32 = @intFromFloat(@round(offset));
        self.battery_box = if (side)
            .{ .x = @divTrunc(box.height - badge_width, 2), .y = pos, .width = badge_width, .height = band }
        else
            .{ .x = pos, .width = Taskbar.battery_width, .height = box.height };
    }
    self.wifi_box = .{};
    self.wired_box = .{};
    for ([_]usize{ wifi, wired }, [_]*Box{ &self.wifi_box, &self.wired_box }) |index, target| {
        if (arranged.x[index]) |offset| {
            const pos: i32 = @intFromFloat(@round(offset));
            const center = @divTrunc(box.height - button_size, 2);
            target.* = .{ .x = if (side) center else pos, .y = if (side) pos else center, .width = button_size, .height = button_size };
        }
    }
    if (self.network.open and (if (self.network.mode == .wifi) self.wifi_box.width <= 0 else self.wired_box.width <= 0)) self.network.dismiss();
    self.source_box = .{};
    if (arranged.x[source]) |offset| {
        const pos: i32 = @intFromFloat(@round(offset));
        const center = @divTrunc(box.height - button_size, 2);
        self.source_box = .{ .x = if (side) center else pos, .y = if (side) pos else center, .width = button_size, .height = button_size };
    }
    if (self.sources.open and self.source_box.width <= 0) self.sources.dismiss();
    self.volume_box = .{};
    if (arranged.x[vid]) |offset| {
        const pos: i32 = @intFromFloat(@round(offset));
        const center = @divTrunc(box.height - button_size, 2);
        self.volume_box = .{ .x = if (side) center else pos, .y = if (side) pos else center, .width = button_size, .height = button_size };
    }
    self.power_box = .{};
    if (arranged.x[pid]) |offset| {
        const pos: i32 = @intFromFloat(@round(offset));
        const center = @divTrunc(box.height - button_size, 2);
        self.power_box = .{ .x = if (side) center else pos, .y = if (side) pos else center, .width = button_size, .height = button_size };
    }
    self.clock_box = .{};
    if (arranged.x[cid]) |offset| {
        const pos: i32 = @intFromFloat(@round(offset));
        self.clock_box = if (side) .{ .y = pos, .width = box.height, .height = band } else .{ .x = pos, .width = @intFromFloat(clock_width), .height = box.height };
    }
    self.layoutMenu();
    const each = layout.fitChipWidth(preferred, count, arranged.widths[wid]);
    for (self.chips.items, 0..) |*chip, index| {
        chip.box = .{};
        const first = arranged.x[wid] orelse continue;
        const pitch = if (side) @as(f32, @floatFromInt(layout.rowPitch())) else each + gap;
        const start = first + @as(f32, @floatFromInt(index)) * pitch;
        const extent = if (side) @as(f32, @floatFromInt(band)) else each;
        if (start + extent > first + arranged.widths[wid] + 0.5) continue;
        const pos: i32 = @intFromFloat(@round(start));
        chip.box = if (side)
            .{ .x = 0, .y = pos, .width = box.height, .height = band }
        else
            .{ .x = pos, .y = 0, .width = @intFromFloat(@round(each)), .height = box.height };
    }
}

pub fn layoutMenu(self: *Bar) void {
    var anchor = self.start_box;
    anchor.x += self.box.x;
    anchor.y += self.box.y;
    self.start.layout(self.work, anchor, self.output);
    var workspace_anchor = self.workspace_box;
    workspace_anchor.x += self.box.x;
    workspace_anchor.y += self.box.y;
    self.workspace_menu.layout(self.work, workspace_anchor, self.workspace_state);
    if (self.notices.manager) |m| m.setPresentation(m.locked, self.menuOpen(), m.game_dnd);
    var notice_anchor = self.notice_box;
    notice_anchor.x += self.box.x;
    notice_anchor.y += self.box.y;
    if (self.workspace_menu.open or self.transfers.open or self.picker.open or self.start.open or self.power_menu.open or self.emoji.open or self.calendar.open or self.volume.open or self.battery.open or self.network.open or self.sources.open or self.tray.open() or self.settings.open) self.notices.box = .{} else self.notices.layout(self.work, notice_anchor);
    var transfer_anchor = self.transfer_box;
    transfer_anchor.x += self.box.x;
    transfer_anchor.y += self.box.y;
    if (self.transfer_model) |model| self.transfers.layout(self.work, transfer_anchor, model, self.transfer_epoch) else self.transfers.dismiss();
    self.power_menu.layout(self.output);
    self.emoji.layout(self.output);
    var clock_anchor = self.clock_box;
    clock_anchor.x += self.box.x;
    clock_anchor.y += self.box.y;
    self.calendar.layout(self.work, clock_anchor, self.position);
    var volume_anchor = self.volume_box;
    volume_anchor.x += self.box.x;
    volume_anchor.y += self.box.y;
    self.volume.layout(self.work, volume_anchor, self.position);
    var battery_anchor = self.battery_box;
    battery_anchor.x += self.box.x;
    battery_anchor.y += self.box.y;
    self.battery.layout(self.work, battery_anchor, self.position);
    var network_anchor = if (self.network.mode == .wifi) self.wifi_box else self.wired_box;
    network_anchor.x += self.box.x;
    network_anchor.y += self.box.y;
    self.network.layout(self.work, network_anchor, self.position);
    var source_anchor = self.source_box;
    source_anchor.x += self.box.x;
    source_anchor.y += self.box.y;
    self.sources.layout(self.work, source_anchor, self.position);
    self.tray.layoutMenu(self.work, self.box, self.position);
    self.settings.layout(self.work);
    // Retained taskbar is primary-output only, but the picker belongs to the
    // selected output and keeps its own dimensions even when they differ.
    if (self.picker.open) if (self.picker.output) |chosen| {
        self.picker.layout(.{ .width = chosen.width, .height = chosen.height });
    };
}

pub fn applyTransfers(self: *Bar, model: ?*const @import("../transfers/model.zig").Model, epoch: u64) void {
    self.transfer_model = model;
    self.transfer_epoch = epoch;
    self.network_presence.transfers = if (model) |m| m.present() else false;
    if (!self.network_presence.transfers) self.transfers.dismiss();
    self.dirty = true;
}

pub fn configureBatteryDiagnostic(self: *Bar, value: ?[]const u8, managed: bool, drag: bool, origin: bool) void {
    if (BatteryDecoration.diagnosticMode(value, managed, drag, origin)) |mode| {
        self.battery_decoration = mode;
        self.battery_diagnostic = .{};
    }
}

pub fn applyBattery(self: *Bar, state: @import("battery.zig").State) bool {
    const prior = self.battery.state;
    if (!self.battery.update(state)) return false;
    if (self.battery_decoration == .legacy) BatteryDecoration.update(self.battery_decoration, &self.battery_shimmer, prior, state, ui.anim.nowMs());
    if (self.battery_diagnostic) |*receipt| {
        receipt.updates +|= 1;
        if (state.valid and state.present and state.percent != null) {
            receipt.known +|= 1;
            if (state.plugged) receipt.plugged +|= 1;
            if (state.charging) receipt.charging +|= 1;
            if (state.full) receipt.full +|= 1;
        }
    }
    self.dirty = true;
    return true;
}

fn stepBatteryDecoration(self: *Bar, now: i64, delay: *c_int) bool {
    const result = BatteryDecoration.step(self.battery_decoration, &self.battery_shimmer, now, ui.anim.quantum_alpha, delay);
    if (self.battery_diagnostic) |*receipt| {
        if (result.dirty) receipt.dirty +|= 1;
        if (result.armed) receipt.armed +|= 1;
    }
    if (result.dirty) self.dirty = true;
    return result.dirty;
}

pub fn dismiss(self: *Bar) void {
    if (!self.menuOpen()) return;
    self.start.dismiss();
    self.notices.dismiss();
    self.transfers.dismiss();
    self.transfer_intent = null;
    self.workspace_menu.dismiss();
    self.workspace_selection = null;
    self.power_menu.dismiss();
    self.emoji.dismiss();
    self.calendar.dismiss();
    self.volume.dismiss();
    self.battery.dismiss();
    self.network.dismiss();
    self.sources.dismiss();
    self.tray.dismiss();
    self.settings.dismiss();
    self.picker.dismiss();
    self.dirty = true;
}

pub fn menuOpen(self: *const Bar) bool {
    return self.workspace_menu.open or self.transfers.open or self.picker.open or self.start.open or self.notices.open or self.power_menu.open or self.emoji.open or self.calendar.open or self.volume.open or self.battery.open or self.network.open or self.sources.open or self.tray.open() or self.settings.open;
}

pub fn captureTooltip(self: *const Bar) ?@import("native_tooltip.zig").Target {
    const i18n = @import("i18n");
    if (self.picker.open) return self.picker.tooltipTarget();
    if (!self.visible or self.picker.retiring or self.menuOpen() or self.pressed != 0) return null;
    if (self.hover == capture_folder_id or self.hover == capture_dismiss_id) {
        const history = self.capture_history orelse return null;
        if (!history.present() or self.capturing) return null;
    }
    const info: struct { label: []const u8, bounds: Box } = switch (self.hover) {
        capture_id => .{ .label = switch (self.recording_status) {
            .idle => i18n.tr("Stop sharing"),
            .starting, .recording => i18n.tr("Stop recording"),
            .saving => i18n.tr("Saving recording"),
        }, .bounds = self.capture_box },
        capture_folder_id => .{ .label = if (self.capture_history) |history| if (history.kind == .recordings) i18n.tr("Open recordings folder") else i18n.tr("Open screenshots folder") else return null, .bounds = self.capture_folder_box },
        capture_dismiss_id => .{ .label = i18n.tr("Close"), .bounds = self.capture_dismiss_box },
        workspace_id => .{ .label = i18n.tr("Workspace"), .bounds = self.workspace_box },
        battery_id => .{ .label = i18n.tr("Battery"), .bounds = self.battery_box },
        wifi_id => .{ .label = i18n.tr("Wi-Fi"), .bounds = self.wifi_box },
        wired_id => .{ .label = i18n.tr("Ethernet"), .bounds = self.wired_box },
        source_id => .{ .label = i18n.tr("Input sources"), .bounds = self.source_box },
        else => return null,
    };
    var anchor = info.bounds;
    if (anchor.width <= 0 or anchor.height <= 0) return null;
    anchor.x += self.box.x;
    anchor.y += self.box.y;
    if (self.position.vertical()) {
        anchor.x = self.box.x;
        anchor.width = self.box.width;
    } else {
        anchor.y = self.box.y;
        anchor.height = self.box.height;
    }
    return .{ .label = info.label, .bounds = self.output, .anchor = anchor, .side = switch (self.position) {
        .top => .bottom,
        .bottom => .top,
        .left => .right,
        .right => .left,
    } };
}

pub fn menuVisible(self: *const Bar) bool {
    if (self.picker.retiring) return false;
    if (self.menuOpen()) return true;
    const m = self.notices.manager orelse return false;
    return !m.locked and m.preview.id != null and self.notices.visible();
}

pub fn menuPaint(self: *Bar, pixels: [*c]u32) bool {
    return if (self.picker.open) self.picker.paint(pixels) else if (self.settings.open) self.settings.paint(pixels) else if (self.emoji.open) self.emoji.paint(pixels) else if (self.power_menu.open) self.power_menu.paint(pixels) else if (self.volume.open) self.volume.paint(pixels) else if (self.battery.open) self.battery.paint(pixels) else if (self.network.open) self.network.paint(pixels) else if (self.tray.open()) self.tray.paintMenu(pixels) else if (self.sources.open) self.sources.paint(pixels) else if (self.calendar.open) self.calendar.paint(pixels) else if (self.start.open) self.start.paint(pixels) else if (self.workspace_menu.open) self.workspace_menu.paint(pixels) else if (self.transfers.open) if (self.transfer_model) |model| self.transfers.paint(model, pixels) else false else self.notices.paint(pixels);
}

fn syncRecording(self: *Bar, now: i64, delay: *c_int) bool {
    const rec = self.recording orelse return false;
    var changed = false;
    const current = rec.status();
    if (self.recording_status != current or self.recording_seconds != rec.elapsed_seconds) {
        self.recording_status = current;
        self.recording_seconds = rec.elapsed_seconds;
        changed = true;
        self.dirty = true;
    }
    if (self.recording_receipt_generation != rec.receipt_generation) {
        self.recording_receipt_generation = rec.receipt_generation;
        self.completion_started = now;
        self.completion_seconds = rec.elapsed_seconds;
        self.completion_progress = 0;
        changed = true;
        self.dirty = true;
    }
    const recording_receipt = if (self.capture_history) |history| history.present() and history.kind == .recordings else false;
    if (current != .idle or !recording_receipt) {
        if (self.completion_started != null) {
            changed = true;
            self.dirty = true;
        }
        self.completion_started = null;
        self.completion_progress = 1;
    }
    if (self.completion_started) |start| {
        const fraction: f32 = @min(1, @as(f32, @floatFromInt(@max(0, now - start))) / 220);
        const progress = 1 - (1 - fraction) * (1 - fraction);
        if (progress != self.completion_progress) {
            changed = true;
            self.dirty = true;
        }
        self.completion_progress = progress;
        if (fraction >= 1) self.completion_started = null else delay.* = if (delay.* <= 0) 16 else @min(delay.*, 16);
    }
    return changed;
}

pub fn step(self: *Bar, server: *anyopaque, width: i32, height: i32, revision: u64, result: *native.struct_panel_box, delay: *c_int, origin_probe: bool) bool {
    var detail: u32 = if (origin_probe and self.dirty) Origin.detailBit(.panel_preexisting) else 0;
    if (self.tick(delay, origin_probe) and origin_probe) detail |= Origin.detailBit(.panel_clock);
    if (self.workspace_available) {
        var state: native.struct_desktop_workspace_state = .{};
        native.desktop_workspace_state(server, &state);
        if (!std.meta.eql(self.workspace_state, state)) {
            self.workspace_state = state;
            if (origin_probe) detail |= Origin.detailBit(.panel_workspace);
            self.dirty = true;
        }
    }
    if (self.syncRecording(ui.anim.nowMs(), delay) and origin_probe) detail |= Origin.detailBit(.panel_recording);
    const capturing = self.recording_status != .idle or native.desktop_capturing(server);
    if (self.capturing != capturing) {
        self.capturing = capturing;
        if (origin_probe) detail |= Origin.detailBit(.panel_capture);
        self.dirty = true;
    }
    const completed = if (self.capture_history) |history| history.present() else false;
    if (self.capture_completed != completed) {
        self.capture_completed = completed;
        if (origin_probe) detail |= Origin.detailBit(.panel_capture);
        self.dirty = true;
    }
    if (self.revision != revision) {
        self.refreshWindows(server) catch return false;
        self.revision = revision;
        if (origin_probe) detail |= Origin.detailBit(.panel_windows);
        self.dirty = true;
    }
    if (self.start.tick(delay)) {
        self.dirty = true;
        if (origin_probe) detail |= Origin.detailBit(.panel_start);
    }
    if (self.notices.tick(delay)) {
        self.dirty = true;
        if (origin_probe) detail |= Origin.detailBit(.panel_notices);
    }
    if (self.power_menu.tick(delay)) {
        self.dirty = true;
        if (origin_probe) detail |= Origin.detailBit(.panel_power);
    }
    if (self.emoji.tick(delay)) {
        self.dirty = true;
        if (origin_probe) detail |= Origin.detailBit(.panel_emoji);
    }
    if (self.calendar.tick(delay)) {
        self.dirty = true;
        if (origin_probe) detail |= Origin.detailBit(.panel_calendar);
    }
    if (self.volume.tick(delay)) {
        self.dirty = true;
        if (origin_probe) detail |= Origin.detailBit(.panel_volume);
    }
    if (self.battery_decoration == .legacy and self.stepBatteryDecoration(ui.anim.nowMs(), delay) and origin_probe) detail |= Origin.detailBit(.panel_battery_shimmer);
    if (self.settings.tick(delay)) {
        self.dirty = true;
        if (origin_probe) detail |= Origin.detailBit(.panel_settings);
    }
    if (self.output.width != width or self.output.height != height) {
        self.output = .{ .width = width, .height = height };
        if (origin_probe) detail |= Origin.detailBit(.panel_geometry);
        self.dirty = true;
    }
    if (self.dirty) self.arrange();
    result.* = .{ .x = self.box.x, .y = self.box.y, .width = self.box.width, .height = self.box.height, .work_x = self.work.x, .work_y = self.work.y, .work_width = self.work.width, .work_height = self.work.height };
    const menu = if (self.picker.open) self.picker.box else if (self.settings.open) self.settings.box else if (self.emoji.open) self.emoji.box else if (self.power_menu.open) self.power_menu.box else if (self.volume.open) self.volume.box else if (self.battery.open) self.battery.box else if (self.network.open) self.network.box else if (self.tray.open()) self.tray.menu_box else if (self.sources.open) self.sources.box else if (self.calendar.open) self.calendar.box else if (self.start.open) self.start.box else if (self.workspace_menu.open) self.workspace_menu.box else if (self.transfers.open) self.transfers.box else self.notices.box;
    result.menu_x = menu.x;
    result.menu_y = menu.y;
    result.menu_width = menu.width;
    result.menu_height = menu.height;
    result.repaint_detail = detail;
    return self.dirty;
}

fn drawChip(self: *Bar, chip: Chip, pixels: []u32) !void {
    const box = chip.box;
    if (box.width < 1 or box.height < 1) return;
    const count: usize = @intCast(box.width * box.height);
    try self.scratch.resize(a, count);
    const active = chip.active and !chip.minimized;
    const kind = classify.classifyText(chip.app_id, chip.title);
    const chip_paint = types.ChipPaint{
        .width = @floatFromInt(box.width),
        .kind = kind,
        .icon = self.lookup(@import("../server/icons.zig").iconNameForEntries(self.catalog, chip.app_id), metrics.tileSize()),
        .x = 0,
        .bar_height = box.height,
        .palette = chip_button.palette(),
        .sample = .{ .active = active, .attention = false, .hover = if (self.hover == chip.id) 1 else 0, .press = if (self.pressed == chip.id) 1 else 0 },
        .icons_only = self.icons_only or box.width < metrics.chipSize(),
    };
    const layer = self.scratch.items;
    raster.paintChip(&chip_paint, layer, box.width, box.height, 0, 0, 1);
    if (chip_paint.icon == null and (kind == .other or kind == .terminal)) {
        var storage: [4]u8 = undefined;
        const label = if (kind == .terminal) ">_" else classify.monogram(chip.app_id, chip.title, &storage);
        chip_text.drawMonogram(layer, box.width, box.height, @intFromFloat(@round(chip_paint.tileX())), @divTrunc(box.height - metrics.tileSize(), 2), label, 1);
    }
    if (!chip_paint.icons_only) if (chip_text.chipTitleRect(0, box.height, chip_paint.width, 0, 0)) |rect| {
        const color = if (chip.minimized) Color.clock_date() else Color.chip_title_idle();
        chip_text.drawChipTitle(layer, box.width, box.height, rect, chip.title, color, 1);
    };
    for (layer, 0..) |pixel, index| {
        const x = box.x + @mod(@as(i32, @intCast(index)), box.width);
        const y = box.y + @divTrunc(@as(i32, @intCast(index)), box.width);
        if (x < 0 or y < 0 or x >= self.box.width or y >= self.box.height or pixel == 0) continue;
        const at: usize = @intCast(y * self.box.width + x);
        pixels[at] = Color.fromPremultiplied(pixel).over(Color.fromPremultiplied(pixels[at])).argb();
    }
}

// Native taskbar strip uses device scale 1. Sample the expensive foreground
// SDFs and icon only where they can contribute (including feather and the
// open indicator). Keep the straight-alpha blend even for transparent
// samples, so the resulting pixel quantization agrees with the full paint.
const StripPaint = struct {
    look: shape.Look,
    start: Box,
    logo: ?icons.Entry,
    sample: start_button.Paint,
    capture: Box,
    capture_hover: f32,
    capture_press: f32,

    fn render(self: StripPaint, pixels: []u32, width: i32, height: i32, comptime clip: bool) void {
        const fill = Color.bar_fill();
        const outline = Color.outline();
        const transparent = Color{ .r = 0, .g = 0, .b = 0, .a = 0 };
        const button_size = metrics.buttonSize();
        const start_x: f32 = @floatFromInt(self.start.x);
        const start_y: f32 = @floatFromInt(self.start.y);
        const start_right = start_x + @as(f32, @floatFromInt(button_size));
        const start_top = start_y + start_button.top(self.start.height, button_size);
        const start_bottom = start_y + start_button.paintBottom(self.start.height, button_size);
        const capture_x: f32 = @floatFromInt(self.capture.x);
        const capture_y: f32 = @floatFromInt(self.capture.y);
        const capture_width: f32 = @floatFromInt(self.capture.width);
        const capture_top = capture_y + @as(f32, @floatFromInt(@divTrunc(self.capture.height - metrics.trayHit(), 2)));
        const capture_bottom = capture_top + @as(f32, @floatFromInt(metrics.trayHit()));
        const stride: usize = @intCast(width);
        for (0..@as(usize, @intCast(height))) |dy| {
            const py = @as(f32, @floatFromInt(dy)) + 0.5;
            const start_row = !clip or (py >= start_top - 1 and py <= start_bottom + 1);
            const capture_row = !clip or (py >= capture_top - 1 and py <= capture_bottom + 1);
            for (pixels[dy * stride ..][0..stride], 0..) |*pixel, dx| {
                const px = @as(f32, @floatFromInt(dx)) + 0.5;
                var color = shape.background(Color, self.look, px, py, 1, fill, outline);
                if (self.start.width > 0) {
                    const foreground = if (start_row and (!clip or (px >= start_x - 1 and px <= start_right + 1)))
                        raster.paintStartPixel(self.start.x, self.logo, self.sample, self.start.height, px, py - start_y, 1, .all)
                    else
                        transparent;
                    color = foreground.over(color);
                }
                if (self.capture.width > 0) {
                    // A pressed capture button shrinks about its center; the
                    // unpressed bounds still contain the full painted button.
                    const foreground = if (capture_row and (!clip or (px >= capture_x - 1 and px <= capture_x + capture_width + 1)))
                        Taskbar.paintCapturePixel(self.capture.height, self.capture_hover, self.capture_press, capture_x, capture_width, px, py - capture_y, 1)
                    else
                        transparent;
                    color = foreground.over(color);
                }
                pixel.* = color.argb();
            }
        }
    }
};

pub fn paint(self: *Bar, ptr: [*c]u32) !void {
    const width = self.box.width;
    const height = self.box.height;
    const pixels = ptr[0..@intCast(width * height)];
    const radius = shape.effectiveRadius(ui.theme.global.taskbar_radius, @min(width, height));
    const look = shape.Look{ .width = @floatFromInt(width), .height = @floatFromInt(height), .radius = radius, .outline = ui.theme.global.taskbar_outline_width, .flush = shape.flush(self.output, self.box, radius, false), .top = self.position == .top, .side = if (self.position.vertical()) self.position else null };
    const capture = self.capture_box;
    const start = self.start_box;
    // Only borrow service rasters for this synchronous paint. The service
    // publishes/evicts on the same event loop, never from its worker.
    const custom = ui.theme.global.start_button_icon;
    const logo = if (start.width > 0) self.lookup(if (custom.len > 0) custom else start_button.builtin_logo, metrics.startIconSize()) else null;
    const sample = start_button.Paint{ .hover = if (self.hover == start_id) 1 else 0, .open_amt = if (self.start.open or self.pressed == start_id) 1 else 0 };
    (StripPaint{
        .look = look,
        .start = start,
        .logo = logo,
        .sample = sample,
        .capture = if (self.recording_status == .idle) capture else .{},
        .capture_hover = if (self.hover == capture_id) 1 else 0,
        .capture_press = if (self.pressed == capture_id) Taskbar.press_scale else 1,
    }).render(pixels, width, height, true);
    for (self.chips.items) |chip| try self.drawChip(chip, pixels);
    if (capture.width > 0 and self.recording_status == .idle) chip_text.drawCaptureLabel(pixels, width, height, Taskbar.capture_label, capture.x, capture.width, capture.height, 0, -capture.y, 1);
    if (capture.width > 0 and self.recording_status != .idle) {
        var renderer = ui.paint.Renderer.init(pixels, width, height, 1);
        const palette = ui.theme.shellPalette();
        renderer.palette = palette;
        const duration = self.recording_duration_box;
        var storage: [32]u8 = undefined;
        const label = if (self.recording_status == .starting) "…" else @import("../capture/controls_geometry.zig").durationLabel(self.recording_seconds, &storage);
        renderer.drawTextCentered(@floatFromInt(duration.x), @floatFromInt(duration.y), @floatFromInt(duration.width), @floatFromInt(duration.height), .{ .content = label, .font_size = 12, .color = palette.window_fg });
        ui.widgets.button.paint(&renderer, .{ .x = @floatFromInt(capture.x), .y = @floatFromInt(capture.y), .w = @floatFromInt(capture.width), .h = @floatFromInt(capture.height) }, .{ .variant = .secondary, .size = .sm, .icon = .stop, .destructive = true }, .{ .pointer = if (self.recording_status == .saving) .disabled else if (self.pressed == capture_id and self.hover == capture_id) .press else if (self.hover == capture_id) .hover else .idle });
    }
    if (self.capture_folder_box.width > 0) {
        var renderer = ui.paint.Renderer.init(pixels, width, height, 1);
        renderer.palette = ui.theme.shellPalette();
        const buttons = ui.widgets.button;
        for ([_]Box{ self.capture_folder_box, self.capture_dismiss_box }, [_]u64{ capture_folder_id, capture_dismiss_id }, [_]@FieldType(ui.widgets.button.Options, "icon"){ .folder, .close }) |bounds, id, icon| {
            const progress = self.completion_progress;
            const folder = id == capture_folder_id;
            buttons.paint(&renderer, .{ .x = @floatFromInt(bounds.x), .y = @floatFromInt(bounds.y), .w = @floatFromInt(bounds.width), .h = @floatFromInt(bounds.height) }, .{ .variant = if (folder) .secondary else .chrome, .size = .sm, .icon = if (folder and progress <= 0.4) null else icon, .icon_scale = if (folder) @max(0.01, @min(0.5, (progress - 0.4) / 1.2)) else 1 }, .{ .pointer = if (self.pressed == id and self.hover == id) .press else if (self.hover == id) .hover else .idle });
            if (folder and progress < 0.5) {
                var label_storage: [32]u8 = undefined;
                const label = @import("../capture/controls_geometry.zig").durationLabel(self.completion_seconds, &label_storage);
                var ink = ui.theme.shellPalette().window_fg;
                ink[3] *= 1 - progress * 2;
                renderer.drawTextCentered(@floatFromInt(bounds.x), @floatFromInt(bounds.y), @floatFromInt(bounds.width), @floatFromInt(bounds.height), .{ .content = label, .font_size = 12, .color = ink });
            }
        }
    }
    if (self.workspace_box.width > 0) {
        const area_w = self.workspace_box;
        const palette = ui.theme.shellPalette();
        var r = ui.paint.Renderer.init(pixels, width, height, 1);
        r.palette = palette;
        const x: f32 = @floatFromInt(area_w.x);
        const y: f32 = @floatFromInt(area_w.y);
        const w: f32 = @floatFromInt(area_w.width);
        const h: f32 = @floatFromInt(area_w.height);
        if (self.hover == workspace_id or self.workspace_menu.open) r.fillRect(x, y, w, h, .{ .color = palette.surface_hover, .radius = 8 });
        var label: [3]u8 = undefined;
        const text = std.fmt.bufPrint(&label, "{d}", .{@max(1, self.workspace_state.current)}) catch "";
        r.drawTextCentered(x, y, w, h, .{ .content = text, .font_size = 14, .weight = 600, .color = palette.window_fg });
    }
    const area = self.clock_box;
    if (area.width > 0) {
        if (self.hover == clock_id or self.calendar.open) {
            var r = ui.paint.Renderer.init(pixels, width, height, 1);
            r.fillRect(@floatFromInt(area.x), @floatFromInt(area.y), @floatFromInt(area.width), @floatFromInt(area.height), .{ .color = ui.theme.shellPalette().surface_hover, .radius = 8 });
        }
        const time = std.mem.trimStart(u8, std.mem.sliceTo(&self.clock_time, 0), " ");
        const date = std.mem.sliceTo(&self.clock_date, 0);
        chip_text.drawClock(pixels, width, height, 1, date, clock.makeLine(time, 1, self.clock_cell) catch null, area.x, area.width, area.height, 0, -area.y, !self.position.vertical() and self.region.clock_date_position == .beside);
    }
    if (self.transfer_box.width > 0) if (self.transfer_model) |model| {
        var r = ui.paint.Renderer.init(pixels, width, height, 1);
        const palette = ui.theme.shellPalette();
        r.palette = palette;
        const area_t = self.transfer_box;
        const x: f32 = @floatFromInt(area_t.x);
        const y: f32 = @floatFromInt(area_t.y);
        const w: f32 = @floatFromInt(area_t.width);
        const h: f32 = @floatFromInt(area_t.height);
        if (self.hover == transfer_id or self.transfers.open) r.fillRect(x, y, w, h, .{ .color = palette.surface_hover, .radius = 8 });
        const size = @min(w, h) * 0.68;
        @import("../transfers/icon.zig").paintSummary(&r, model.summary(), x + (w - size) / 2, y + (h - size) / 2, size, palette.window_fg);
    };
    if (self.notice_box.width > 0) {
        const area_n = self.notice_box;
        const palette = ui.theme.shellPalette();
        var r = ui.paint.Renderer.init(pixels, width, height, 1);
        r.palette = palette;
        const x: f32 = @floatFromInt(area_n.x);
        const y: f32 = @floatFromInt(area_n.y);
        const w: f32 = @floatFromInt(area_n.width);
        const h: f32 = @floatFromInt(area_n.height);
        const m = self.notices.manager;
        const dnd = if (m) |mgr| mgr.dnd else false;
        const unread = if (m) |mgr| mgr.unreadCount() else 0;
        if (self.hover == notice_id or self.notices.open) r.fillRect(x, y, w, h, .{ .color = palette.surface_hover, .radius = 8 });
        r.drawIcon(x + (w - 22) / 2, y + (h - 22) / 2, 22, 22, .{ .id = .notification, .color = if (dnd) palette.window_dim else palette.window_fg });
        if (unread > 0) {
            var buf: [8]u8 = undefined;
            const count_label = std.fmt.bufPrint(&buf, "{d}", .{unread}) catch "";
            r.fillRect(x + w - 17, y + 1, 16, 16, .{ .color = palette.accent, .radius = 8 });
            r.drawTextCentered(x + w - 17, y + 1, 16, 16, .{ .content = count_label, .font_size = 9, .color = palette.window_fg, .weight = 700 });
        }
    }
    if (self.battery_box.width > 0) if (self.battery.state.percent) |percent| {
        const b = self.battery_box;
        const badge = ui.widgets.battery;
        const scale = @min(1, @min(@as(f32, @floatFromInt(b.width)) / badge.width, @as(f32, @floatFromInt(b.height)) / badge.default_height));
        const x = @as(f32, @floatFromInt(b.x));
        const y = @as(f32, @floatFromInt(b.y));
        const bh = @as(f32, @floatFromInt(b.height));
        var r = ui.paint.Renderer.init(pixels, width, height, 1);
        if (self.hover == battery_id or self.battery.open) r.fillRect(x, y, @floatFromInt(b.width), bh, .{ .color = ui.theme.taskbar(.surface_hover), .radius = 8 });
        r.scale = scale;
        r.palette = ui.theme.taskbar_override orelse ui.theme.global;
        badge.paint(&r, x / scale, (y + (bh - badge.default_height * scale) / 2) / scale, .{
            .percent = percent,
            .plugged = self.battery.state.plugged,
            .shimmer = BatteryDecoration.value(self.battery_decoration, &self.battery_shimmer, if (self.battery_decoration == .legacy) ui.anim.nowMs() else 0),
        });
    };
    for ([_]Box{ self.wifi_box, self.wired_box }, [_]u64{ wifi_id, wired_id }, [_]ui.layout.IconId{ .wifi, .ethernet }) |b, id, icon| {
        if (b.width <= 0) continue;
        const palette = ui.theme.shellPalette();
        var r = ui.paint.Renderer.init(pixels, width, height, 1);
        r.palette = palette;
        const x: f32 = @floatFromInt(b.x);
        const y: f32 = @floatFromInt(b.y);
        const w: f32 = @floatFromInt(b.width);
        const h: f32 = @floatFromInt(b.height);
        const available = if (self.network.manager) |m| m.available else false;
        if (self.hover == id or (self.network.open and (id == wifi_id) == (self.network.mode == .wifi)))
            r.fillRect(x, y, w, h, .{ .color = palette.surface_hover, .radius = 8 });
        r.drawIcon(x + (w - 22) / 2, y + (h - 22) / 2, 22, 22, .{ .id = icon, .color = if (!available) palette.window_dim else if (self.network_offline) palette.danger else palette.window_fg });
    }
    if (self.source_box.width > 0) if (self.sources.model) |model| {
        const source_box = self.source_box;
        const palette = ui.theme.shellPalette();
        var r = ui.paint.Renderer.init(pixels, width, height, 1);
        r.palette = palette;
        const x: f32 = @floatFromInt(source_box.x);
        const y: f32 = @floatFromInt(source_box.y);
        const w: f32 = @floatFromInt(source_box.width);
        const h: f32 = @floatFromInt(source_box.height);
        if (self.hover == source_id or self.sources.open) r.fillRect(x, y, w, h, .{ .color = palette.surface_hover, .radius = 8 });
        const label = model.activeLabel();
        var size: f32 = 13;
        const measured: f32 = @floatFromInt(ui.text.measureWidth(label, .manrope_heavy, size, 1) catch 0);
        if (measured > w - 4) size = @max(6, size * (w - 4) / measured);
        r.drawTextCentered(x, y, w, h, .{ .content = label, .font_size = size, .weight = 700, .color = palette.window_fg });
    };
    if (self.volume_box.width > 0) {
        const v = self.volume_box;
        const palette = ui.theme.shellPalette();
        var r = ui.paint.Renderer.init(pixels, width, height, 1);
        r.palette = palette;
        const x: f32 = @floatFromInt(v.x);
        const y: f32 = @floatFromInt(v.y);
        const w: f32 = @floatFromInt(v.width);
        const h: f32 = @floatFromInt(v.height);
        const audio = @import("../volume_snapshot.zig");
        const device: ?audio.Device = if (self.volume.service) |service| blk: {
            const index = audio.defaultDevice(service.snapshot.outputs()) orelse break :blk null;
            break :blk service.snapshot.sinks[index];
        } else null;
        if (self.hover == volume_id or self.volume.open) r.fillRect(x, y, w, h, .{ .color = palette.surface_hover, .radius = 8 });
        r.drawIcon(x + (w - 22) / 2, y + (h - 22) / 2, 22, 22, .{ .id = if (device) |d| ui.layout.volumeIcon(d.volume, d.muted) else .volume_muted, .color = if (device != null) palette.window_fg else palette.window_dim });
    }
    if (self.power_box.width > 0) {
        const p = self.power_box;
        const palette = ui.theme.shellPalette();
        var r = ui.paint.Renderer.init(pixels, width, height, 1);
        r.palette = palette;
        const x: f32 = @floatFromInt(p.x);
        const y: f32 = @floatFromInt(p.y);
        const w: f32 = @floatFromInt(p.width);
        const h: f32 = @floatFromInt(p.height);
        if (self.hover == power_id or self.power_menu.open) r.fillRect(x, y, w, h, .{ .color = palette.surface_hover, .radius = 8 });
        r.drawIcon(x + (w - 22) / 2, y + (h - 22) / 2, 22, 22, .{ .id = .power, .color = palette.window_fg });
    }
    var tray_renderer = ui.paint.Renderer.init(pixels, width, height, 1);
    self.tray.paintIcons(&tray_renderer, self.icon_service);
    self.dirty = false;
}

pub fn motion(self: *Bar, server: *anyopaque, x: f64, y: f64, inside: bool, changed: *bool) bool {
    if (self.picker.open) {
        changed.* = self.picker.motion(x, y, inside, server);
        self.dirty = self.dirty or changed.*;
        return inside;
    }
    const hit = inside and self.box.contains(x, y);
    const local_x = x - @as(f64, @floatFromInt(self.box.x));
    const local_y = y - @as(f64, @floatFromInt(self.box.y));
    var id: u64 = 0;
    if (hit) for (self.chips.items) |chip| {
        if (chip.box.contains(local_x, local_y)) {
            id = chip.id;
            break;
        }
    };
    if (hit and self.start_box.width > 0 and start_button.hitTest(local_x, local_y - @as(f64, @floatFromInt(self.start_box.y)), self.start_box.height, self.start_box.x, self.start_box.width)) id = start_id;
    if (hit and self.capture_box.contains(local_x, local_y)) id = capture_id;
    if (hit and self.capture_folder_box.contains(local_x, local_y)) id = capture_folder_id;
    if (hit and self.capture_dismiss_box.contains(local_x, local_y)) id = capture_dismiss_id;
    if (hit and self.notice_box.contains(local_x, local_y)) id = notice_id;
    if (hit and self.transfer_box.contains(local_x, local_y)) id = transfer_id;
    if (hit and self.workspace_box.contains(local_x, local_y)) id = workspace_id;
    const workspace_changed = self.workspace_menu.motion(x, y, inside);
    const transfer_changed = self.transfers.motion(x, y, inside);
    if (hit and self.power_box.contains(local_x, local_y)) id = power_id;
    if (hit and self.clock_box.contains(local_x, local_y)) id = clock_id;
    if (hit and self.volume_box.contains(local_x, local_y)) id = volume_id;
    if (hit and self.battery_box.contains(local_x, local_y)) id = battery_id;
    const battery_changed = self.battery.motion(x, y, inside);
    if (hit and self.wifi_box.contains(local_x, local_y)) id = wifi_id;
    if (hit and self.wired_box.contains(local_x, local_y)) id = wired_id;
    const network_changed = self.network.motion(x, y, inside);
    if (hit and self.source_box.contains(local_x, local_y)) id = source_id;
    const source_changed = self.sources.motion(x, y, inside);
    const tray_changed = self.tray.motion(x, y, self.box, inside and (!self.menuOpen() or self.tray.open()));
    const center_changed = self.notices.motion(x, y, inside and !self.workspace_menu.open and !self.transfers.open and !self.start.open and !self.power_menu.open and !self.emoji.open and !self.calendar.open and !self.volume.open and !self.battery.open and !self.network.open and !self.sources.open and !self.tray.open() and !self.settings.open);
    const power_changed = self.power_menu.motion(x, y, inside);
    const emoji_changed = self.emoji.motion(x, y, inside);
    const calendar_changed = self.calendar.motion(x, y, inside);
    const volume_changed = self.volume.motion(x, y, inside);
    const settings_changed = self.settings.motion(x, y, inside);
    changed.* = self.start.motion(x, y, inside) or workspace_changed or transfer_changed or center_changed or power_changed or emoji_changed or calendar_changed or volume_changed or network_changed or battery_changed or source_changed or tray_changed or settings_changed or id != self.hover or (!inside and self.pressed != 0);
    if (!inside) self.pressed = 0;
    self.hover = id;
    self.dirty = self.dirty or changed.*;
    return hit or (inside and (self.menuOpen() or self.notices.pointer != null));
}

pub fn button(self: *Bar, server: *anyopaque, code: u32, pressed: bool, app: *@import("../desktop/app.zig").App) u64 {
    if (self.picker.open) {
        if (self.picker.pointer) |p| _ = self.picker.motion(@floatFromInt(p.x), @floatFromInt(p.y), true, server);
        self.picker.button(code, pressed);
        self.layoutMenu();
        self.dirty = true;
        return 0;
    }
    if (self.emoji.open) {
        self.emoji.button(code, pressed);
        self.layoutMenu();
        self.dirty = true;
        return 0;
    }
    if ((self.tray.open() or !self.menuOpen()) and self.tray.button(code, pressed)) {
        self.pressed = 0;
        self.layoutMenu();
        self.dirty = true;
        return 0;
    }
    const primary = 0x110;
    if (code == 0x112 and self.hover == volume_id and (!self.menuOpen() or self.volume.open)) {
        if (pressed) if (self.volume.service) |service| {
            self.audio_feedback = service.hardware(.volume_mute);
        };
        self.dirty = true;
        return 0;
    }
    if (code != primary) return 0;
    if (self.workspace_menu.open) {
        self.workspace_selection = self.workspace_menu.button(pressed);
        self.layoutMenu();
        self.dirty = true;
        return 0;
    }
    if (self.transfers.open) {
        if (pressed and self.transfers.pointer == null) self.transfers.dismiss() else if (self.transfer_model) |model| self.transfer_intent = self.transfers.button(model, pressed);
        self.layoutMenu();
        self.dirty = true;
        return 0;
    }
    if (self.settings.open) {
        self.settings.button(pressed);
        self.layoutMenu();
        self.dirty = true;
        return 0;
    }
    if (self.volume.open) {
        self.volume.button(pressed);
        self.runMenuRequests();
        self.layoutMenu();
        self.dirty = true;
        return 0;
    }
    if (self.sources.open) {
        self.sources.button(pressed);
        self.layoutMenu();
        self.dirty = true;
        return 0;
    }
    if (self.network.open) {
        self.network.button(pressed);
        self.layoutMenu();
        self.dirty = true;
        return 0;
    }
    if (self.battery.open) {
        self.battery.button(pressed);
        self.layoutMenu();
        self.dirty = true;
        return 0;
    }
    if (self.calendar.open) {
        self.calendar.button(pressed);
        self.layoutMenu();
        self.dirty = true;
        return 0;
    }
    if (self.power_menu.open) {
        self.power_menu.button(pressed);
        self.layoutMenu();
        self.dirty = true;
        return 0;
    }
    if (self.start.open) {
        self.start.button(app, pressed);
        self.runMenuRequests();
        self.layoutMenu();
        self.dirty = true;
        return 0;
    }
    if (self.notices.open or self.notices.pointer != null or self.notices.pressed != null) {
        if (self.notices.click(pressed)) {
            self.pressed = 0;
            self.layoutMenu();
            self.dirty = true;
            return 0;
        }
    }
    const last = self.pressed;
    self.pressed = if (pressed) self.hover else 0;
    self.dirty = true;
    if (pressed or last != self.hover) return 0;
    if (last == capture_folder_id) {
        if (self.capture_history) |history| if (history.path()) |path| {
            _ = app.worker.revealCapture(path);
        };
        return 0;
    }
    if (last == capture_dismiss_id) {
        if (self.capture_history) |history| {
            _ = history.dismiss();
        }
        return 0;
    }
    if (last == capture_id) {
        if (self.recording_status != .idle) {
            if (self.recording) |rec| rec.stop();
        } else native.desktop_stop_capture(server);
        return 0;
    }
    if (last == workspace_id) {
        self.workspace_menu.show(self.workspace_state);
        self.layoutMenu();
        return 0;
    }
    if (last == transfer_id) {
        if (self.transfer_model) |model| self.transfers.show(model, self.transfer_epoch);
        self.layoutMenu();
        return 0;
    }
    if (last == volume_id) {
        self.volume.show();
        self.layoutMenu();
        return 0;
    }
    if (last == source_id) {
        self.sources.show();
        self.layoutMenu();
        return 0;
    }
    if (last == wifi_id or last == wired_id) {
        self.network.show(if (last == wifi_id) .wifi else .wired);
        self.layoutMenu();
        return 0;
    }
    if (last == battery_id) {
        self.battery.show();
        self.layoutMenu();
        return 0;
    }
    if (last == clock_id) {
        self.calendar.show();
        self.layoutMenu();
        return 0;
    }
    if (last == power_id) {
        self.openPower();
        return 0;
    }
    if (last == notice_id) {
        self.notices.show();
        self.layoutMenu();
        return 0;
    }
    if (last != start_id) return last;
    self.start.show(app);
    self.layoutMenu();
    return 0;
}

pub fn runMenuRequests(self: *Bar) void {
    if (self.start.settings_requested) {
        self.start.settings_requested = false;
        self.openSettings(.general);
    } else if (self.volume.settings_requested) {
        self.volume.settings_requested = false;
        self.openSettings(.audio);
    } else if (self.start.power_requested) {
        self.start.power_requested = false;
        self.openPower();
    }
}

fn openSettings(self: *Bar, page: @import("native_settings.zig").Page) void {
    self.dismiss();
    self.settings.show(page);
    self.layoutMenu();
    self.dirty = true;
}

pub fn openPower(self: *Bar) void {
    self.start.dismiss();
    self.notices.dismiss();
    self.calendar.dismiss();
    self.volume.dismiss();
    self.battery.dismiss();
    self.network.dismiss();
    self.sources.dismiss();
    self.tray.dismiss();
    self.settings.dismiss();
    self.power_menu.show();
    self.layoutMenu();
    self.dirty = true;
}

pub fn snapshot(ptr: *anyopaque, serial: u32, _: u32, _: u32) void {
    const self: *Bar = @ptrCast(@alignCast(ptr));
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const mem = arena.allocator();
    var controls: std.ArrayList(Inspection.Control) = .empty;
    const empty = Inspection.Rect{ .x = 0, .y = 0, .w = 0, .h = 0 };
    if (self.visible and self.capture_box.width > 0) {
        var capture = self.capture_box;
        capture.x += self.box.x;
        capture.y += self.box.y;
        controls.append(mem, .{ .id = if (self.recording_status == .idle) "taskbar/capture" else "taskbar/recording_stop", .rect = capture.rect(), .enabled = self.recording_status != .saving }) catch return;
    }
    if (self.visible and self.recording_duration_box.width > 0) {
        var duration = self.recording_duration_box;
        duration.x += self.box.x;
        duration.y += self.box.y;
        controls.append(mem, .{ .id = "taskbar/recording_duration", .rect = duration.rect() }) catch return;
    }
    if (self.visible and self.capture_folder_box.width > 0) {
        var folder = self.capture_folder_box;
        folder.x += self.box.x;
        folder.y += self.box.y;
        controls.append(mem, .{ .id = "taskbar/capture_folder", .rect = folder.rect() }) catch return;
        var dismiss_box = self.capture_dismiss_box;
        dismiss_box.x += self.box.x;
        dismiss_box.y += self.box.y;
        controls.append(mem, .{ .id = "taskbar/capture_dismiss", .rect = dismiss_box.rect() }) catch return;
    }
    if (self.visible and self.start_box.width > 0) {
        var start = self.start_box;
        start.x += self.box.x;
        start.y += self.box.y;
        controls.append(mem, .{ .id = "taskbar/start", .rect = start.rect() }) catch return;
    }
    if (self.visible and self.clock_box.width > 0) {
        var b = self.clock_box;
        b.x += self.box.x;
        b.y += self.box.y;
        controls.append(mem, .{ .id = "taskbar/clock", .rect = b.rect() }) catch return;
    }
    if (self.visible and self.workspace_box.width > 0) {
        var b = self.workspace_box;
        b.x += self.box.x;
        b.y += self.box.y;
        controls.append(mem, .{ .id = "taskbar/workspaces", .rect = b.rect() }) catch return;
    }
    if (self.workspace_menu.open) {
        for (1..native.NATIVE_WORKSPACE_COUNT + 1) |number| {
            const id = std.fmt.allocPrint(mem, "workspaces/{d}", .{number}) catch return;
            controls.append(mem, .{ .id = id, .rect = self.workspace_menu.cellGlobal(@intCast(number)).rect() }) catch return;
        }
        const menu = @import("native_workspace_menu.zig");
        controls.append(mem, .{ .id = "workspaces/classic", .rect = self.workspace_menu.cellGlobal(menu.classic_id).rect() }) catch return;
        controls.append(mem, .{ .id = "workspaces/tiling", .rect = self.workspace_menu.cellGlobal(menu.tiling_id).rect() }) catch return;
        if (self.workspace_state.split_mode) controls.append(mem, .{ .id = "workspaces/floating", .rect = self.workspace_menu.cellGlobal(menu.floating_id).rect() }) catch return;
    }
    if (self.visible and self.transfer_box.width > 0) {
        var b = self.transfer_box;
        b.x += self.box.x;
        b.y += self.box.y;
        controls.append(mem, .{ .id = "taskbar/transfers", .rect = b.rect() }) catch return;
    }
    if (self.visible and self.notice_box.width > 0) {
        var b = self.notice_box;
        b.x += self.box.x;
        b.y += self.box.y;
        controls.append(mem, .{ .id = "taskbar/notifications", .rect = b.rect() }) catch return;
    }
    if (self.visible) for ([_]Box{ self.wifi_box, self.wired_box }, [_][]const u8{ "taskbar/wifi", "taskbar/wired" }) |area, id| {
        if (area.width <= 0) continue;
        var b = area;
        b.x += self.box.x;
        b.y += self.box.y;
        controls.append(mem, .{ .id = id, .rect = b.rect() }) catch return;
    };
    if (self.visible and self.battery_box.width > 0) {
        var b = self.battery_box;
        b.x += self.box.x;
        b.y += self.box.y;
        controls.append(mem, .{ .id = "taskbar/battery", .rect = b.rect() }) catch return;
    }
    if (self.visible and self.source_box.width > 0) {
        var b = self.source_box;
        b.x += self.box.x;
        b.y += self.box.y;
        controls.append(mem, .{ .id = "taskbar/input_source", .rect = b.rect() }) catch return;
    }
    if (self.visible and self.volume_box.width > 0) {
        var b = self.volume_box;
        b.x += self.box.x;
        b.y += self.box.y;
        controls.append(mem, .{ .id = "taskbar/volume", .rect = b.rect() }) catch return;
    }
    if (self.visible and self.power_box.width > 0) {
        var b = self.power_box;
        b.x += self.box.x;
        b.y += self.box.y;
        controls.append(mem, .{ .id = "taskbar/power", .rect = b.rect() }) catch return;
    }
    for (self.chips.items) |chip| {
        if (!self.visible) break;
        if (chip.box.width <= 0) continue;
        var box = chip.box;
        box.x += self.box.x;
        box.y += self.box.y;
        const id = std.fmt.allocPrint(mem, "taskbar/window/{d}", .{chip.id}) catch return;
        controls.append(mem, .{ .id = id, .rect = box.rect() }) catch return;
    }
    if (self.visible) self.tray.appendControls(mem, &controls, self.box) catch return;
    self.start.appendFooterControls(mem, &controls) catch return;
    _ = self.inspection.answer(serial, &.{
        .width = self.output.width,
        .height = self.output.height,
        .scale = 1,
        .folder = "",
        .list_view = false,
        .location_field = empty,
        .toolbar = controls.items,
        .menu = if (self.picker.open) self.picker.snapshot(mem) else if (self.settings.open) self.settings.snapshot(mem) else if (self.emoji.open) self.emoji.snapshot(mem) else if (self.power_menu.open) self.power_menu.snapshot(mem) else if (self.volume.open) self.volume.inspection(mem) else if (self.battery.open) self.battery.snapshot() else if (self.network.open) self.network.snapshot(mem) else if (self.tray.open()) self.tray.snapshot(mem) else if (self.sources.open) self.sources.snapshot(mem) else if (self.calendar.open) self.calendar.snapshot(mem) else if (self.start.open) self.start.snapshot(mem) else self.notices.snapshot(mem),
        .breadcrumbs = &.{},
        .sidebar_rows = &.{},
        .viewport = if (self.visible) self.work.rect() else self.output.rect(),
        .entries = &.{},
        .entries_offset = 0,
        .entries_total = 0,
    }, a);
}

test "native taskbar raster clips transparent foreground without changing pixels" {
    const allocator = std.testing.allocator;
    const width = 1920;
    const height = 52;
    const output = try allocator.alloc(u32, width * height);
    defer allocator.free(output);
    const reference = try allocator.alloc(u32, width * height);
    defer allocator.free(reference);
    const logo_pixels = [_]u32{ 0xffff0000, 0x80008000, 0x40000040, 0 };
    const logo: icons.Entry = .{ .id = 1, .pixels = &logo_pixels, .size = 2 };
    const button_extent = metrics.buttonSize();
    const nowNs = @import("platform").clock.monotonicNs;
    var full_ns: u64 = 0;
    var clipped_ns: u64 = 0;
    for ([_]bool{ false, true }) |vertical| {
        const w: i32 = if (vertical) height else width;
        const h: i32 = if (vertical) width else height;
        for ([_]bool{ false, true }) |flush| {
            for ([_]start_button.Paint{
                .{ .hover = 0, .open_amt = 0 },
                .{ .hover = 1, .open_amt = 0 },
                .{ .hover = 0.4, .open_amt = 1 },
            }, 0..) |sample, index| {
                const painter: StripPaint = .{
                    .look = .{ .width = @floatFromInt(w), .height = @floatFromInt(h), .radius = 12, .outline = 1, .flush = flush, .top = false, .side = if (vertical) .left else null },
                    .start = .{ .x = 4, .y = 4, .width = button_extent, .height = button_extent },
                    .logo = if (index == 0) null else logo,
                    .sample = sample,
                    .capture = .{ .x = if (vertical) 2 else 260, .y = if (vertical) 240 else 0, .width = if (vertical) height - 4 else 118, .height = if (vertical) button_extent else height },
                    .capture_hover = sample.hover,
                    .capture_press = if (index == 2) Taskbar.press_scale else 1,
                };
                var started = nowNs();
                painter.render(reference, w, h, false);
                full_ns += nowNs() - started;
                started = nowNs();
                painter.render(output, w, h, true);
                clipped_ns += nowNs() - started;
                try std.testing.expectEqualSlices(u32, reference, output);
            }
        }
    }
    std.debug.print("\nnative taskbar strip: full {d} us, clipped {d} us (12 paints each)\n", .{ full_ns / 1000, clipped_ns / 1000 });
}

test "native settings entry requests switch retained hosts after dispatch" {
    var bar: Bar = .{ .work = .{ .width = 960, .height = 700 } };
    defer bar.deinit();
    bar.start.settings_requested = true;
    bar.runMenuRequests();
    try std.testing.expect(bar.settings.open and bar.menuOpen());
    try std.testing.expectEqual(@import("native_settings.zig").Page.general, bar.settings.page);
    bar.dismiss();
    try std.testing.expect(!bar.menuOpen());
    bar.volume.show();
    try std.testing.expect(bar.volume.open);
    bar.volume.settings_requested = true;
    bar.runMenuRequests();
    try std.testing.expect(!bar.volume.open and bar.settings.open);
    try std.testing.expectEqual(@import("native_settings.zig").Page.audio, bar.settings.page);
    bar.dismiss();
    try std.testing.expect(!bar.menuOpen());
}

test "native capture receipt fits each bar edge and does not replace active capture control" {
    var bar: Bar = .{ .output = .{ .width = 1000, .height = 800 }, .capture_completed = true };
    defer bar.deinit();
    for (std.enums.values(config.types.TaskbarPosition)) |position| {
        bar.position = position;
        bar.arrange();
        const folder = bar.capture_folder_box;
        const dismiss_box = bar.capture_dismiss_box;
        try std.testing.expect(folder.width > 0 and dismiss_box.width > 0);
        try std.testing.expect(folder.x >= 0 and folder.y >= 0 and folder.x + folder.width <= bar.box.width and folder.y + folder.height <= bar.box.height);
        try std.testing.expect(dismiss_box.x >= 0 and dismiss_box.y >= 0 and dismiss_box.x + dismiss_box.width <= bar.box.width and dismiss_box.y + dismiss_box.height <= bar.box.height);
        if (position.vertical()) try std.testing.expect(folder.y + folder.height <= dismiss_box.y) else try std.testing.expect(folder.x + folder.width <= dismiss_box.x);
        try std.testing.expectEqual(@as(i32, 0), bar.capture_box.width);
    }
    bar.capturing = true;
    bar.arrange();
    try std.testing.expect(bar.capture_box.width > 0);
    try std.testing.expectEqual(@as(i32, 0), bar.capture_folder_box.width);
    bar.capturing = false;
    bar.capture_completed = false;
    bar.arrange();
    try std.testing.expectEqual(@as(i32, 0), bar.capture_folder_box.width);
    try std.testing.expectEqual(@as(i32, 0), bar.capture_dismiss_box.width);
}

test "native capture tooltip follows actual symbolic controls and dismisses with the receipt" {
    var history: @import("../capture/folder_history.zig").History = .{};
    try std.testing.expect(history.remember(.screenshots, "/tmp/capture.png"));
    var bar: Bar = .{
        .output = .{ .width = 1000, .height = 800 },
        .capture_history = &history,
        .capture_completed = true,
        .visible = true,
    };
    defer bar.deinit();
    for (std.enums.values(config.types.TaskbarPosition)) |position| {
        bar.position = position;
        bar.arrange();
        bar.hover = capture_folder_id;
        const target = bar.captureTooltip().?;
        try std.testing.expectEqualStrings(@import("i18n").tr("Open screenshots folder"), target.label);
        try std.testing.expect(target.anchor.contains(@floatFromInt(bar.box.x + bar.capture_folder_box.x + 1), @floatFromInt(bar.box.y + bar.capture_folder_box.y + 1)));
        bar.pressed = capture_folder_id;
        try std.testing.expect(bar.captureTooltip() == null);
        bar.pressed = 0;
    }
    try std.testing.expect(history.dismiss());
    try std.testing.expect(bar.captureTooltip() == null);
}

test "native capture multihead picker stays sized to the selected secondary output" {
    var bar: Bar = .{ .output = .{ .width = 1000, .height = 600 } };
    defer bar.deinit();
    bar.picker.show(.{ .head = 1, .x = -800, .y = -120, .width = 800, .height = 900, .layout_revision = 32 }, true);
    bar.arrange();
    try std.testing.expect(bar.picker.open);
    try std.testing.expectEqual(@as(i32, 800), bar.picker.box.width);
    try std.testing.expectEqual(@as(i32, 900), bar.picker.box.height);
    try std.testing.expectEqual(@as(u32, 1), bar.picker.output.?.head);
    try std.testing.expectEqual(@as(i32, 1000), bar.output.width);
    _ = bar.picker.motion(100, 200, true, null);
    bar.picker.button(0x110, true);
    _ = bar.picker.motion(900, 920, true, null);
    bar.picker.button(0x110, false);
    const request = bar.picker.take().?.region;
    try std.testing.expectEqual(@as(u32, 1), request.output.head);
    try std.testing.expectEqual(@as(i32, -800), request.output.x);
    try std.testing.expectEqual(@as(i32, 700), request.box.width);
    try std.testing.expectEqual(@as(i32, 700), request.box.height);
}

test "native recording controls keep duration and stop separate, then collapse receipt" {
    var bar: Bar = .{ .output = .{ .width = 1000, .height = 800 }, .capturing = true, .recording_status = .recording };
    defer bar.deinit();
    for (std.enums.values(config.types.TaskbarPosition)) |position| {
        bar.position = position;
        bar.arrange();
        try std.testing.expect(bar.recording_duration_box.width > 0 and bar.capture_box.width > 0);
        if (position.vertical()) try std.testing.expect(bar.recording_duration_box.y + bar.recording_duration_box.height <= bar.capture_box.y) else try std.testing.expect(bar.recording_duration_box.x + bar.recording_duration_box.width <= bar.capture_box.x);
    }
    bar.position = .bottom;
    bar.capturing = false;
    bar.recording_status = .idle;
    bar.capture_completed = true;
    bar.completion_progress = 0;
    bar.arrange();
    const large = bar.capture_folder_box.width;
    bar.completion_progress = 1;
    bar.arrange();
    try std.testing.expect(bar.capture_folder_box.width < large);
    try std.testing.expect(bar.capture_folder_box.x + bar.capture_folder_box.width <= bar.capture_dismiss_box.x);
}

test "native battery badge follows hardware presence and paints the shared details at all edges" {
    var bar: Bar = .{ .output = .{ .width = 900, .height = 650 } };
    defer bar.deinit();
    bar.arrange();
    try std.testing.expectEqual(@as(i32, 0), bar.battery_box.width);
    const state: @import("battery.zig").State = .{ .valid = true, .present = true, .percent = 42, .discharging = true, .health = 90, .full_wh = 49.2, .cycles = 30, .remaining_minutes = 75 };
    try std.testing.expect(bar.applyBattery(state));
    try std.testing.expect(!bar.applyBattery(state));
    for (std.enums.values(config.types.TaskbarPosition)) |position| {
        bar.position = position;
        bar.arrange();
        const badge = bar.battery_box;
        try std.testing.expect(badge.width > 0 and badge.height > 0);
        try std.testing.expect(badge.x >= 0 and badge.y >= 0 and badge.x + badge.width <= bar.box.width and badge.y + badge.height <= bar.box.height);
        const pixels = try std.testing.allocator.alloc(u32, @intCast(bar.box.width * bar.box.height));
        defer std.testing.allocator.free(pixels);
        try bar.paint(pixels.ptr);
        try std.testing.expect(pixels[@intCast((badge.y + @divTrunc(badge.height, 2)) * bar.box.width + badge.x + @divTrunc(badge.width, 2))] != 0);
        bar.battery.show();
        bar.layoutMenu();
        try std.testing.expect(bar.menuOpen());
        const popup = bar.battery.box;
        try std.testing.expect(popup.width > 0 and popup.height > 0);
        try std.testing.expect(popup.x >= bar.work.x and popup.y >= bar.work.y and popup.x + popup.width <= bar.work.x + bar.work.width and popup.y + popup.height <= bar.work.y + bar.work.height);
        const menu_pixels = try std.testing.allocator.alloc(u32, @intCast(popup.width * popup.height));
        defer std.testing.allocator.free(menu_pixels);
        try std.testing.expect(bar.menuPaint(menu_pixels.ptr));
        try std.testing.expect(menu_pixels[menu_pixels.len / 2 + @as(usize, @intCast(@divTrunc(popup.width, 2)))] != 0);
        _ = bar.battery.motion(-1, -1, false);
        bar.battery.button(true);
        try std.testing.expect(!bar.menuOpen());
    }
    bar.battery.show();
    try std.testing.expect(bar.applyBattery(.{ .valid = true }));
    try std.testing.expect(!bar.menuOpen());
    bar.arrange();
    try std.testing.expectEqual(@as(i32, 0), bar.battery_box.width);
    _ = bar.applyBattery(state);
    bar.sections.setVisible(.battery, false);
    bar.arrange();
    try std.testing.expectEqual(@as(i32, 0), bar.battery_box.width);
}

test "native network view automatic tray presence and removal close the correct anchor" {
    const t = std.testing;
    const network_module = @import("../network/manager.zig");
    const manager = try t.allocator.create(network_module.Manager);
    defer t.allocator.destroy(manager);
    manager.* = .{ .port = undefined, .available = true };
    var bar: Bar = .{ .output = .{ .width = 900, .height = 650 } };
    defer bar.deinit();
    bar.arrange();
    try t.expectEqual(@as(i32, 0), bar.wifi_box.width);
    bar.network.manager = manager;
    bar.network_presence = .{ .wifi = true, .wired = true };
    for (std.enums.values(config.types.TaskbarPosition)) |position| {
        bar.position = position;
        bar.arrange();
        for ([_]Box{ bar.wifi_box, bar.wired_box }) |bounds| {
            try t.expect(bounds.width > 0 and bounds.height > 0);
            try t.expect(bounds.x >= 0 and bounds.y >= 0 and bounds.x + bounds.width <= bar.box.width and bounds.y + bounds.height <= bar.box.height);
        }
    }
    bar.network.open = true;
    bar.network.mode = .wired;
    bar.arrange();
    try t.expect(bar.network.open and bar.network.box.width > 0);
    bar.network_presence.wired = false;
    bar.arrange();
    try t.expect(!bar.network.open);
    try t.expectEqual(@as(i32, 0), bar.wired_box.width);
    try t.expect(bar.wifi_box.width > 0);
}

test "native input source model tray is automatic and its selector fits all taskbar edges" {
    const t = std.testing;
    const Model = @import("../input_sources/native.zig");
    const Source = @import("../input_sources/model.zig").Source;
    const source_list = [_]Source{
        .{ .kind = .xkb, .id = "us", .name = "English (US)", .label = "EN", .group = 0 },
        .{ .kind = .xkb, .id = "de", .name = "German", .label = "DE", .group = 1 },
    };
    var model: Model = .{ .list = &source_list, .layout_count = 2, .group = 0, .managed = true, .can_change = true };
    defer model.deinit();
    var bar: Bar = .{ .output = .{ .width = 900, .height = 650 } };
    defer bar.deinit();
    bar.sources.model = &model;
    bar.network_presence.input_sources = true;
    for (std.enums.values(config.types.TaskbarPosition)) |position| {
        bar.position = position;
        bar.arrange();
        try t.expect(bar.source_box.width > 0);
        bar.sources.show();
        bar.arrange();
        const popup = bar.sources.box;
        try t.expect(popup.width > 0 and popup.height > 0);
        try t.expect(popup.x >= bar.work.x and popup.y >= bar.work.y and popup.x + popup.width <= bar.work.x + bar.work.width and popup.y + popup.height <= bar.work.y + bar.work.height);
        bar.dismiss();
    }
    bar.network_presence.input_sources = false;
    bar.arrange();
    try t.expectEqual(@as(i32, 0), bar.source_box.width);
}

test "native transfer panel tray follows real model on all taskbar edges and opens the shared view" {
    const t = std.testing;
    var bar: Bar = .{};
    defer bar.deinit();
    var app: @import("../desktop/app.zig").App = .{ .worker = undefined };
    defer app.deinit();
    var model: @import("../transfers/model.zig").Model = .{};
    bar.output = .{ .width = 900, .height = 700 };
    bar.arrange();
    try t.expect(bar.transfer_box.width == 0);
    try t.expect(try model.applyLine(t.allocator, "{\"version\":1,\"event\":\"snapshot\",\"sequence\":1,\"jobs\":[{\"id\":5,\"kind\":\"copy\",\"state\":\"running\",\"label\":\"file\"}]}"));
    bar.applyTransfers(&model, 17);
    for (std.enums.values(config.types.TaskbarPosition)) |position| {
        bar.position = position;
        bar.arrange();
        try t.expect(bar.transfer_box.width > 0 and bar.transfer_box.height > 0);
        try t.expect(bar.transfer_box.x >= 0 and bar.transfer_box.x + bar.transfer_box.width <= bar.box.width);
        try t.expect(bar.transfer_box.y >= 0 and bar.transfer_box.y + bar.transfer_box.height <= bar.box.height);
    }
    bar.hover = transfer_id;
    _ = bar.button(@ptrCast(&bar), 0x110, true, &app);
    _ = bar.button(@ptrCast(&bar), 0x110, false, &app);
    try t.expect(bar.transfers.open and bar.menuOpen() and bar.transfers.box.width > 0);
    const pixels = try t.allocator.alloc(u32, @intCast(bar.transfers.box.width * bar.transfers.box.height));
    defer t.allocator.free(pixels);
    try t.expect(bar.menuPaint(pixels.ptr));
    model.disconnected();
    bar.applyTransfers(&model, 18);
    bar.arrange();
    try t.expect(!bar.transfers.open and bar.transfer_box.width == 0);
}

test "native workspace selector follows Start section and opens actual numbered cells" {
    const t = std.testing;
    var bar: Bar = .{ .workspace_available = true, .workspace_state = .{ .enabled = true, .current = 4, .existing = 9, .occupied = 8 } };
    defer bar.deinit();
    var app: @import("../desktop/app.zig").App = .{ .worker = undefined };
    defer app.deinit();
    bar.output = .{ .width = 900, .height = 700 };
    for (std.enums.values(config.types.TaskbarPosition)) |position| {
        bar.position = position;
        bar.arrange();
        try t.expect(bar.workspace_box.width > 0 and bar.workspace_box.height > 0);
        try t.expect(bar.workspace_box.x >= 0 and bar.workspace_box.x + bar.workspace_box.width <= bar.box.width);
        try t.expect(bar.workspace_box.y >= 0 and bar.workspace_box.y + bar.workspace_box.height <= bar.box.height);
    }
    bar.hover = workspace_id;
    _ = bar.button(@ptrCast(&bar), 0x110, true, &app);
    _ = bar.button(@ptrCast(&bar), 0x110, false, &app);
    try t.expect(bar.workspace_menu.open and bar.menuOpen() and bar.workspace_menu.box.width > 0);
    const pixels = try t.allocator.alloc(u32, @intCast(bar.workspace_menu.box.width * bar.workspace_menu.box.height));
    defer t.allocator.free(pixels);
    try t.expect(bar.menuPaint(pixels.ptr));
    const selected = bar.workspace_menu.cellGlobal(12);
    _ = bar.workspace_menu.motion(@floatFromInt(selected.x + 4), @floatFromInt(selected.y + 4), true);
    _ = bar.button(@ptrCast(&bar), 0x110, true, &app);
    _ = bar.button(@ptrCast(&bar), 0x110, false, &app);
    try t.expectEqual(@as(?u32, 12), bar.workspace_selection);
}

test "native battery real retained taskbar does not request decoration-only frames" {
    ui.anim.setNowMs(100);
    defer ui.anim.setNowMs(null);
    const state: @import("battery.zig").State = .{ .valid = true, .present = true, .percent = 42, .discharging = true };
    var bar: Bar = .{};
    defer bar.deinit();
    try std.testing.expect(bar.applyBattery(state));
    try std.testing.expect(bar.dirty);
    bar.dirty = false;
    var plugged = state;
    plugged.plugged = true;
    plugged.discharging = false;
    plugged.charging = true;
    try std.testing.expect(bar.applyBattery(plugged));
    try std.testing.expect(bar.dirty and bar.battery.state.plugged and bar.battery.state.charging);
    bar.dirty = false;
    var delay: c_int = 60_000;
    for (0..80) |index| {
        const now = 100 + @as(i64, @intCast(index)) * 16;
        try std.testing.expect(!bar.stepBatteryDecoration(now, &delay));
        try std.testing.expect(!bar.dirty);
        try std.testing.expectEqual(@as(c_int, 60_000), delay);
        try std.testing.expectEqual(@as(f32, 1), BatteryDecoration.value(bar.battery_decoration, &bar.battery_shimmer, now));
    }
    try std.testing.expect(!bar.applyBattery(plugged));
    try std.testing.expect(!bar.dirty);
    plugged.percent = 43;
    try std.testing.expect(bar.applyBattery(plugged));
    try std.testing.expect(bar.dirty and bar.battery.state.percent == 43);
    bar.dirty = false;
    try std.testing.expect(bar.applyBattery(state));
    try std.testing.expect(bar.dirty and !bar.battery.state.plugged);
    bar.dirty = false;
    try std.testing.expect(bar.applyBattery(.{}));
    try std.testing.expect(bar.dirty and bar.battery.state.percent == null);
}

test "native battery private legacy control still starts the real connection sweep" {
    ui.anim.setNowMs(100);
    defer ui.anim.setNowMs(null);
    const prior_reduced = ui.anim.reducedMotion();
    ui.anim.setReducedMotion(false);
    defer ui.anim.setReducedMotion(prior_reduced);
    var bar: Bar = .{};
    defer bar.deinit();
    bar.configureBatteryDiagnostic("legacy", true, true, true);
    try std.testing.expect(bar.applyBattery(.{ .valid = true, .present = true, .percent = 42, .plugged = true, .charging = true }));
    bar.dirty = false;
    var delay: c_int = 60_000;
    // A real animation is active before its first sampling tick.
    try std.testing.expect(!bar.battery_shimmer.sweep.settled(500));
    _ = bar.stepBatteryDecoration(500, &delay);
    try std.testing.expectEqual(@as(c_int, 16), delay);
    try std.testing.expect(bar.battery_diagnostic.?.armed == 1);
    try std.testing.expect(BatteryDecoration.value(bar.battery_decoration, &bar.battery_shimmer, 500) < 1);
}
