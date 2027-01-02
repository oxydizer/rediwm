//! Retained taskbar for the independent compositor. C owns the scene node
//! and window lifetimes. The bar keeps IDs and the layout it actually drew.
const std = @import("std");
const ui = @import("ui");
const native = @import("c_native");
const config = @import("config");
const c = @import("c");
const clock = @import("clock.zig");
const Origin = @import("../native_repaint_origin.zig");
const BatteryDecoration = @import("native_battery_decoration.zig");
const items = config.taskbar_items;
const Inspection = ui.client_inspection;
const a = std.heap.c_allocator;
const icons = @import("../icon_service.zig");
const applications = @import("../start_menu/applications.zig");
const Bar = @This();
const material = @import("../effects/popup_material.zig");
pub const start_id = std.math.maxInt(u64);
pub const capture_id = start_id - 1;
pub const notice_id = start_id - 2;
pub const power_id = start_id - 3;
pub const clock_id = start_id - 4;
pub const volume_id = start_id - 5;
pub const capture_folder_id = start_id - 6;
pub const capture_dismiss_id = start_id - 7;
pub const battery_id = start_id - 8;
pub const wifi_id = start_id - 9;
pub const wired_id = start_id - 10;
pub const source_id = start_id - 11;
pub const transfer_id = start_id - 12;
pub const workspace_id = start_id - 13;
pub const show_desktop_id = start_id - 14;
pub const Box = struct {
    x: i32 = 0,
    y: i32 = 0,
    width: i32 = 0,
    height: i32 = 0,

    pub fn rect(self: Box) Inspection.Rect {
        return .{ .x = @floatFromInt(self.x), .y = @floatFromInt(self.y), .w = @floatFromInt(self.width), .h = @floatFromInt(self.height) };
    }
    pub fn contains(self: Box, x: f64, y: f64) bool {
        return x >= @as(f64, @floatFromInt(self.x)) and y >= @as(f64, @floatFromInt(self.y)) and
            x < @as(f64, @floatFromInt(self.x + self.width)) and y < @as(f64, @floatFromInt(self.y + self.height));
    }
};
pub const Chip = struct {
    id: u64,
    box: Box,
    active: bool,
    minimized: bool,
    title: []const u8,
    app_id: []const u8,
};

start: @import("native_start.zig") = .{},
start_box: Box = .{},
/// The Show Desktop control: its target, whether windows are hidden by it,
/// and the peek while the pointer rests on it.
lip_box: Box = .{},
showing_desktop: bool = false,
peek: @import("desktop_model").show_desktop.Peek = .{},
peek_gone: ui.anim.Anim = .{ .property = .opacity },
workspace_available: bool = false,
workspace_box: Box = .{},
workspace_state: native.struct_desktop_workspace_state = .{ .current = 1, .existing = 1 },
window_menu: @import("native_window_menu.zig") = .{},
/// The pointer's last place on the output. A chip's menu opens at its `x`.
pointer_x: i32 = 0,
pointer: [2]f64 = .{ 0, 0 },
chip_preview: @import("native_chip_preview.zig") = .{},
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
/// The open menu's slide, or that of the one just closed.
slide: @import("native_menu_slide.zig") = .{},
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
configured_material: ?material.Look = null,
configured_popup: ?material.Look = null,
configured_smoke: ?material.Look = null,
smoke_speed: f32 = 0,
workspace_smoke: ?material.Look = null,
smoke_owner: Menu = .none,
smoke_box: Box = .{},
popup_backdrop: native.struct_native_backdrop = .{},
active_material: ?material.Look = null,
hover: u64 = 0,
pressed: u64 = 0,
/// A held chip. It clicks unless the pointer traveled; then it moves.
chip_drag: ?struct { id: u64, x: f64, y: f64, active: bool = false } = null,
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
/// rediwm-settings, when it is installed. Without it the menu above opens.
settings_app: ?struct {
    context: *anyopaque,
    open: *const fn (*anyopaque, @import("../ipc/protocol_settings.zig").Page) void,
} = null,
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
    if (prefs) |loaded| self.applyPreferences(loaded);
}

/// The taskbar's part of the config, at the start and after each save.
pub fn applyPreferences(self: *Bar, loaded: *const config.loader.Config) void {
    ui.anim.applySettings(loaded.animations);
    self.configureMaterial(loaded.compositor);
    self.sections = loaded.compositor.taskbar_items;
    self.position = loaded.compositor.taskbar_position;
    self.alignment = loaded.compositor.taskbar_alignment;
    self.icons_only = loaded.compositor.taskbar_icons_only;
    self.chip_preview.configure(&loaded.compositor);
    self.calendar.prefs = loaded.region;
    self.region.clock_24h = loaded.region.clock_24h;
    self.region.clock_show_seconds = loaded.region.clock_show_seconds;
    self.region.clock_show_day = loaded.region.clock_show_day;
    self.region.clock_date_position = loaded.region.clock_date_position;
    if (a.dupeSentinel(u8, loaded.region.formats, 0)) |locale| {
        defer a.free(locale);
        if (self.clock_locale) |old| c.freelocale(old);
        self.clock_locale = c.newlocale(c.LC_TIME_MASK, locale, null);
    } else |_| {}
    self.next_tick = 0;
    ui.theme.taskbar_override = if (loaded.taskbar_theme) |palette| ui.theme.taskbarTokens(palette) else null;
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

pub fn lookup(self: *Bar, name: []const u8, pixels: i32) ?icons.Entry {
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

/// Whether a chip or button of the bar is held.
pub fn held(self: *const Bar) bool {
    return self.pressed != 0 or self.chip_drag != null;
}

pub fn refreshWindows(self: *Bar, server: *anyopaque) !void {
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
    if (self.chip_drag) |drag| {
        for (self.chips.items) |chip| {
            if (chip.id == drag.id) break;
        } else self.chip_drag = null;
    }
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

const bar_layout = @import("native_bar_layout.zig");
pub const arrange = bar_layout.arrange;
pub const layoutMenu = bar_layout.layoutMenu;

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

pub fn stepBatteryDecoration(self: *Bar, now: i64, delay: *c_int) bool {
    const result = BatteryDecoration.step(self.battery_decoration, &self.battery_shimmer, now, ui.anim.quantum_alpha, delay);
    if (self.battery_diagnostic) |*receipt| {
        if (result.dirty) receipt.dirty +|= 1;
        if (result.armed) receipt.armed +|= 1;
    }
    if (result.dirty) self.dirty = true;
    return result.dirty;
}

/// How far the windows are gone. They fade out and are back at once, so nobody
/// clicks a window that is not to be seen.
fn stepPeek(self: *Bar, server: *anyopaque, now: i64, delay: *c_int) f32 {
    if (native.desktop_peek_interrupted(server)) _ = self.peek.end();
    const over = self.hover == show_desktop_id and self.visible and !self.menuOpen() and !self.held() and native.desktop_peek_allowed(server);
    _ = self.peek.update(over, now);
    if (self.peek.on) {
        if (self.peek_gone.to != 1) self.peek_gone.retargetTo(now, 1, ui.anim.curveFor(.window_peek));
    } else self.peek_gone.cancel(0);
    const wait: ?i64 = if (!self.peek_gone.settled(now)) 1 else self.peek.wait(now);
    if (wait) |ms| {
        const next: c_int = @intCast(ms);
        delay.* = if (delay.* <= 0) next else @min(delay.*, next);
    }
    return std.math.clamp(self.peek_gone.value(now), 0, 1);
}

/// Field names in front-to-back order. A passive notification preview
/// can be painted with no menu open and never takes keyboard focus.
pub const Menu = enum {
    picker,
    settings,
    emoji,
    power_menu,
    volume,
    battery,
    network,
    tray,
    sources,
    calendar,
    start,
    window_menu,
    workspace_menu,
    transfers,
    notices,
    none,

    pub fn allowsNotices(self: Menu) bool {
        return self == .none or self == .notices;
    }
};

/// Read the live models. Menus can close outside input dispatch when a
/// service disappears, so a separate active field could become stale.
pub fn activeMenu(self: *const Bar) Menu {
    inline for (std.enums.values(Menu)) |menu| {
        const open = switch (menu) {
            .none => false,
            .tray => self.tray.open(),
            else => @field(self, @tagName(menu)).open,
        };
        if (open) return menu;
    }
    return .none;
}

pub fn dismiss(self: *Bar) void {
    if (!self.menuOpen()) return;
    inline for (std.enums.values(Menu)) |menu| {
        if (menu != .none) @field(self, @tagName(menu)).dismiss();
    }
    self.transfer_intent = null;
    self.workspace_selection = null;
    self.dirty = true;
}

pub fn menuOpen(self: *const Bar) bool {
    return self.activeMenu() != .none;
}

pub fn menuBox(self: *const Bar) Box {
    return switch (self.activeMenu()) {
        .none => self.notices.box,
        .tray => self.tray.menu_box,
        inline else => |menu| @field(self, @tagName(menu)).box,
    };
}

pub fn outputBox(self: *const Bar, local: Box) Box {
    var box = local;
    box.x += self.box.x;
    box.y += self.box.y;
    return box;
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
        show_desktop_id => .{ .label = if (self.showing_desktop) i18n.tr("Show windows") else i18n.tr("Show desktop"), .bounds = self.lip_box },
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
    if (self.menuOpen() or self.slide.leaving) return true;
    const m = self.notices.manager orelse return false;
    return !m.locked and m.preview.id != null and self.notices.visible();
}

pub fn menuPhysicalRaster(self: *const Bar) bool {
    return switch (self.activeMenu()) {
        .start, .notices, .emoji, .volume, .window_menu, .picker => true,
        .calendar => self.smoke_owner == .calendar,
        .transfers => self.smoke_owner == .transfers,
        .none => self.notices.visible(),
        else => false,
    };
}

pub fn menuPaintPhysical(self: *Bar, pixels: [*c]u32, width: i32, height: i32, scale: f32) bool {
    return switch (self.activeMenu()) {
        .start => self.start.paintAtScale(pixels, width, height, scale),
        .emoji => self.emoji.paintAtScale(pixels, width, height, scale),
        .volume => self.volume.paintAtScale(pixels, width, height, scale),
        .calendar => self.calendar.paintAtScale(pixels, width, height, scale),
        .transfers => self.transfers.paintAtScale(self.transfer_model orelse return false, pixels, width, height, scale),
        .window_menu => self.window_menu.paintAtScale(pixels, width, height, scale),
        .picker => self.picker.paintAtScale(pixels, width, height, scale),
        .notices, .none => self.notices.paintAtScale(pixels, width, height, scale),
        else => false,
    };
}

pub fn menuPaint(self: *Bar, pixels: [*c]u32) bool {
    return switch (self.activeMenu()) {
        .none => self.notices.paint(pixels),
        .tray => self.tray.paintMenu(pixels),
        .transfers => self.transfers.paint(self.transfer_model orelse return false, pixels),
        inline else => |menu| @field(self, @tagName(menu)).paint(pixels),
    };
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
    if (self.window_menu.open and !self.window_menu.valid(server)) self.dismiss();
    self.syncMaterial(result.panel_material);
    if (self.window_menu.open and self.window_menu.frosted != result.backdrops) {
        self.window_menu.frosted = result.backdrops;
        self.dirty = true;
    }
    if (self.revision != revision) {
        self.refreshWindows(server) catch return false;
        self.revision = revision;
        if (origin_probe) detail |= Origin.detailBit(.panel_windows);
        self.dirty = true;
    }
    const showing = native.desktop_showing_desktop(server);
    if (self.showing_desktop != showing) {
        self.showing_desktop = showing;
        self.dirty = true;
    }
    result.desktop_gone = self.stepPeek(server, ui.anim.nowMs(), delay);
    const gone = result.desktop_gone;
    if (self.start.syncWindows(server, revision)) {
        self.dirty = true;
        if (origin_probe) detail |= Origin.detailBit(.panel_start);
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
    // Without a detail bit of its own, the fade reports no origin.
    if (self.network.tick(delay)) self.dirty = true;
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
    self.syncPopup(result.panel_material);
    self.syncSmoke(switch (self.activeMenu()) {
        .calendar, .transfers, .emoji => result.single_head_smoke,
        else => result.workspace_smoke,
    });
    result.* = .{ .x = self.box.x, .y = self.box.y, .width = self.box.width, .height = self.box.height, .work_x = self.work.x, .work_y = self.work.y, .work_width = self.work.width, .work_height = self.work.height, .desktop_gone = gone };
    const tip = if (self.activeMenu() == .start) self.start.tip else Box{};
    const frame = self.slide.step(self.activeMenu(), self.menuBox(), tip, self.menuBox().width > 0, self.position, ui.anim.nowMs(), delay);
    const menu = frame.box;
    if (self.workspace_smoke != null and !frame.retained) {
        if (ui.anim.enabled() and !ui.anim.reducedMotion() and !ui.anim.clockOverridden())
            result.smoke_speed = self.smoke_speed;
        result.smoke_context = self;
        result.paint_smoke = paintSmokeRaster;
    }
    result.menu_dx = frame.offset[0];
    result.menu_dy = frame.offset[1];
    result.menu_fade = frame.fade;
    result.menu_retained = frame.retained;
    result.tip_x = frame.tip.x;
    result.tip_y = frame.tip.y;
    result.tip_width = frame.tip.width;
    result.tip_height = frame.tip.height;
    result.menu_x = menu.x;
    result.menu_y = menu.y;
    result.menu_width = menu.width;
    result.menu_height = menu.height;
    result.menu_physical_raster = self.menuPhysicalRaster();
    result.menu_backdrop = if (self.activeMenu() == .window_menu) self.window_menu.backdrop() else self.popup_backdrop;
    result.panel_backdrop = self.panelBackdrop();
    result.repaint_detail = detail;
    return self.dirty;
}

fn configureMaterial(self: *Bar, prefs: config.loader.CompositorConfig) void {
    self.configured_material = material.resolveTaskbar(prefs, true);
    self.configured_smoke = if (prefs.popup_material == .smoke) material.resolve(prefs, true, true) else null;
    self.smoke_speed = if (self.configured_smoke != null and self.configured_smoke.?.moving)
        std.math.clamp(prefs.projection_drift_speed, 0.2, 2)
    else
        0;
    self.configured_popup = if (prefs.popup_material == .smoke) null else material.resolve(prefs, true, false);
}

// Only single rounded bodies. Tails, retained slides, the fixed window menu,
// picker and notification previews have separate background ownership.
fn syncPopup(self: *Bar, available: bool) void {
    const menu = self.activeMenu();
    const look = if (available and !self.capturing and !self.picker.retiring) self.configured_popup else null;
    const tint = if (look) |style| style.tint else null;
    var next: native.struct_native_backdrop = .{};
    inline for (.{ Menu.workspace_menu, Menu.sources, Menu.notices }) |kind| {
        const popup = &@field(self, @tagName(kind));
        const selected = menu == kind and popup.box.width > 0 and popup.box.height > 0;
        const wanted = if (selected) tint else null;
        if (popup.material_tint != wanted) {
            popup.material_tint = wanted;
            self.dirty = true;
        }
        if (selected) {
            if (look) |style| {
                if (style.blur > 0) {
                    const palette = ui.theme.shellPalette();
                    const radius = if (kind == .sources) palette.calendar_radius else palette.popup_radius;
                    next = .{ .sigma = style.blur, .saturation = material.blur_saturation, .radius = radius * popup.factor };
                }
            }
        }
    }
    if (!std.meta.eql(next, self.popup_backdrop)) {
        self.popup_backdrop = next;
        self.dirty = true;
    }
}

fn syncSmoke(self: *Bar, available: bool) void {
    const menu = self.activeMenu();
    const wanted = if (available and !self.capturing and !self.picker.retiring and
        (menu == .workspace_menu or menu == .battery or menu == .volume or
        (menu == .calendar and self.calendar.supportsSmoke()) or
        (menu == .emoji and self.emoji.supportsSmoke()) or
        (menu == .transfers and self.transfer_model != null and self.transfers.supportsSmoke(self.transfer_model.?, self.transfer_epoch)))) self.configured_smoke else null;
    const owner = if (wanted != null) menu else Menu.none;
    const box = if (wanted != null) self.menuBox() else Box{};
    if (self.smoke_owner == owner and std.meta.eql(self.smoke_box, box) and
        std.meta.eql(self.workspace_smoke, wanted)) return;
    self.smoke_owner = owner;
    self.smoke_box = box;
    self.workspace_smoke = wanted;
    self.dirty = true;
}

// The ordinary menu stays intact for capture, CPU and renderer fallback.
// Only the extra controls image omits the body. Both are immutable uploads.
fn paintSmoke(self: *Bar, pixels: [*c]u32, raw: ?*anyopaque) bool {
    return paintSmokeRaster(self, pixels, raw, self.smoke_box.width, self.smoke_box.height, 1);
}

fn paintSmokeRaster(context: ?*anyopaque, pixels: [*c]u32, raw: ?*anyopaque, width: c_int, height: c_int, density: f32) callconv(.c) bool {
    const self: *Bar = @ptrCast(@alignCast(context orelse return false));
    const mesh: *@import("../effects/ribbon.zig").Mesh = @ptrCast(@alignCast(raw orelse return false));
    const look = self.workspace_smoke orelse return false;
    const kind = self.activeMenu();
    if (kind != self.smoke_owner or self.capturing or self.picker.retiring or
        !std.meta.eql(self.menuBox(), self.smoke_box)) return false;
    if (kind != .volume and kind != .calendar and kind != .transfers and kind != .emoji and (width != self.smoke_box.width or height != self.smoke_box.height or density != 1)) return false;
    const raster = @import("../shell_surface_geometry.zig").Raster.atDensity(width, height, density) orelse return false;
    const factor = switch (kind) {
        .volume => self.volume.factor * density,
        .calendar => self.calendar.factor * density,
        .transfers => self.transfers.factor * density,
        .emoji => if (self.emoji.supportsSmoke()) density else return false,
        .workspace_menu => self.workspace_menu.factor,
        .battery => self.battery.factor,
        else => return false,
    };
    const palette = ui.theme.shellPalette();
    const fill = if (kind == .emoji) self.emoji.root.?.kind.rect.color else palette.popup_bg orelse palette.window_bg;
    const radius = if (kind == .emoji) self.emoji.root.?.kind.rect.radius else palette.popup_radius;
    const smoke = @import("../effects/laser.zig").coreColor(palette.accent[0..3].*);
    const w: f32 = @floatFromInt(width);
    const h: f32 = @floatFromInt(height);
    const g = material.geometry(.{ .x = 0, .y = 0, .w = w, .h = h }, radius * factor, look, fill[0..3].*, smoke, 0, 1) orelse return false;
    mesh.* = g.mesh;
    // Geometry.enclose adds a one-pixel fringe. Map back to the body before
    // applying the head's actual (independently rounded) physical extent.
    for (mesh.vertices[0..mesh.count]) |*v| {
        v[0] = std.math.clamp((v[0] * @as(f32, @floatFromInt(g.width)) + @as(f32, @floatFromInt(g.x))) / w, 0, 1);
        v[1] = std.math.clamp((v[1] * @as(f32, @floatFromInt(g.height)) + @as(f32, @floatFromInt(g.y))) / h, 0, 1);
    }
    if (kind == .emoji) return self.emoji.paintControls(pixels, raster);
    if (kind == .volume) return self.volume.paintControls(pixels, raster);
    if (kind == .calendar) return self.calendar.paintControls(pixels, raster);
    if (kind == .transfers) return self.transfers.paintControls(self.transfer_model orelse return false, self.transfer_epoch, pixels, raster);
    if (kind == .battery) return self.battery.paintControls(pixels);
    const menu = &self.workspace_menu;
    const old = menu.material_tint;
    defer menu.material_tint = old;
    menu.material_tint = 0;
    return menu.paint(pixels);
}

fn syncMaterial(self: *Bar, available: bool) void {
    const wanted = if (available) self.configured_material else null;
    if (std.meta.eql(wanted, self.active_material)) return;
    self.active_material = wanted;
    self.dirty = true;
}

fn panelBackdrop(self: *const Bar) native.struct_native_backdrop {
    const look = self.active_material orelse return .{};
    if (look.blur <= 0) return .{};
    return .{
        .sigma = look.blur,
        .saturation = material.blur_saturation,
        .radius = @import("shape.zig").effectiveRadius(ui.theme.global.taskbar_radius, @min(self.box.width, self.box.height)),
    };
}

const bar_paint = @import("native_bar_paint.zig");
pub const drawChip = bar_paint.drawChip;
pub const StripPaint = bar_paint.StripPaint;
pub const paint = bar_paint.paint;
pub const paintAtScale = bar_paint.paintAtScale;

const bar_input = @import("native_bar_input.zig");
pub const motion = bar_input.motion;
pub const button = bar_input.button;
pub const runMenuRequests = bar_input.runMenuRequests;
pub const openSettings = bar_input.openSettings;
pub const openPower = bar_input.openPower;

const bar_inspection = @import("native_bar_inspection.zig");
pub const snapshot = bar_inspection.snapshot;

test {
    _ = @import("native_tests.zig");
    _ = @import("../native_workspace_drift.zig");
}

test "native taskbar raster frost follows Classic and retires on capability loss" {
    var bar: Bar = .{ .box = .{ .width = 64, .height = 24 }, .dirty = false };
    var prefs: config.loader.CompositorConfig = .{};
    bar.configureMaterial(prefs);
    bar.syncMaterial(true);
    try std.testing.expect(!bar.dirty and bar.active_material == null);
    prefs.taskbar_material_enabled = true;
    prefs.taskbar_material = .frosted;
    prefs.taskbar_material_intensity = 0.5;
    bar.configureMaterial(prefs);
    bar.syncMaterial(false);
    try std.testing.expect(!bar.dirty and bar.panelBackdrop().sigma == 0);
    bar.syncMaterial(true);
    const look = material.resolveTaskbar(prefs, true).?;
    try std.testing.expect(bar.dirty and bar.panelBackdrop().sigma == look.blur);
    try std.testing.expectEqual(material.blur_saturation, bar.panelBackdrop().saturation);
    var strip: StripPaint = .{
        .look = .{ .width = 64, .height = 24, .radius = 4, .outline = 1, .flush = false, .top = false },
        .start = .{}, .logo = null, .sample = .{ .hover = 0, .open_amt = 0 },
        .capture = .{}, .capture_hover = 0, .capture_press = 1,
        .tint = bar.active_material.?.tint,
    };
    var pixels: [64 * 24]u32 = undefined;
    strip.render(&pixels, 64, 24, true);
    var expected = @import("types.zig").Color.bar_fill();
    expected.a = look.tint;
    try std.testing.expectEqual(expected.argb(), pixels[12 * 64 + 32]);
    try std.testing.expectEqual(@as(u32, 0), pixels[0]);
    bar.dirty = false;
    bar.syncMaterial(true);
    try std.testing.expect(!bar.dirty);
    bar.syncMaterial(false);
    try std.testing.expect(bar.dirty and bar.active_material == null and bar.panelBackdrop().sigma == 0);
    strip.tint = null;
    strip.render(&pixels, 64, 24, true);
    try std.testing.expectEqual(@import("types.zig").Color.bar_fill().argb(), pixels[12 * 64 + 32]);

    // Reload clear without changing layout. Keep the foreground and outline,
    // omit the strip fill entirely and never schedule a blur for clear.
    prefs.taskbar_material = .clear;
    bar.configureMaterial(prefs);
    bar.dirty = false;
    bar.syncMaterial(true);
    try std.testing.expect(bar.dirty and bar.active_material.?.tint == 0);
    try std.testing.expectEqualDeep(native.struct_native_backdrop{}, bar.panelBackdrop());
    strip.tint = bar.active_material.?.tint;
    strip.look.flush = true;
    strip.look.radius = 0;
    strip.render(&pixels, 64, 24, true);
    try std.testing.expectEqual(@as(u32, 0), pixels[12 * 64 + 32]);
    try std.testing.expectEqual(@import("types.zig").Color.outline().argb(), pixels[32]);
    bar.syncMaterial(false);
    try std.testing.expect(bar.active_material == null);
}

test "native taskbar raster follows the linked GPU backdrop capability" {
    const scene = @import("native_scene");
    const backdrop = @import("../native_backdrop.zig");
    var server: scene.struct_server = .{};
    try std.testing.expect(!backdrop.backdrop_supported(&server));
    try std.testing.expectEqual(!std.mem.eql(u8, @import("native_options").renderer_name, "pixman"), @hasDecl(scene, "gpu_backdrops"));
    if (comptime @hasDecl(scene, "gpu_backdrops")) {
        // Only the real adapter's capability flags are consulted here.
        const Adapter = if (@import("native_options").vulkan) @import("../native_vulkan.zig") else @import("../native_gles.zig");
        var graphics: Adapter.Graphics = .{};
        server.graphics = @ptrCast(&graphics);
        const head = &server.heads[0];
        head.box.width = 800;
        head.pixels.width = 1000;
        var bar: Bar = .{ .box = .{ .width = 800, .height = 48 } };
        bar.configureMaterial(.{ .taskbar_material_enabled = true, .taskbar_material = .frosted, .taskbar_material_intensity = 0.5 });
        bar.syncMaterial(backdrop.backdrop_supported(&server));
        const panel = bar.panelBackdrop();
        // The shell and scene bindings are separate C translations.
        const logical: backdrop.Backdrop = .{ .sigma = panel.sigma, .saturation = panel.saturation, .radius = panel.radius };
        try std.testing.expectEqual(@as(f32, 20), backdrop.physical(&server, logical, head).sigma);
        graphics.blur_failed = true;
        try std.testing.expectEqual(@as(f32, 0), backdrop.physical(&server, logical, head).sigma);
        bar.dirty = false;
        bar.syncMaterial(backdrop.backdrop_supported(&server));
        try std.testing.expect(bar.dirty and bar.active_material == null);
        graphics.blur_failed = false;
        graphics.disabled = true;
        try std.testing.expect(!backdrop.backdrop_supported(&server));
    }
}

test "native taskbar raster popup material reload, exclusion and unchanged frame" {
    const t = std.testing;
    var bar: Bar = .{};
    bar.workspace_menu.show(.{ .enabled = true, .current = 1, .existing = 1 });
    bar.workspace_menu.layout(.{ .width = 600, .height = 450 }, .{ .x = 32, .y = 450, .width = 28, .height = 32 }, .{ .enabled = true, .current = 1, .existing = 1 });
    const box = bar.workspace_menu.box;
    const pixels = try t.allocator.alloc(u32, @intCast(box.width * box.height));
    defer t.allocator.free(pixels);
    const margin = pixels.len / 2 + 4;
    var prefs: config.loader.CompositorConfig = .{ .popup_material_enabled = true, .popup_material = .frosted, .popup_material_intensity = 0.5 };
    bar.configureMaterial(prefs);
    bar.syncPopup(false);
    try t.expect(bar.menuPaint(pixels.ptr));
    const original = pixels[margin];
    try t.expect(bar.popup_backdrop.sigma == 0 and bar.workspace_menu.material_tint == null);
    bar.dirty = false;
    bar.syncPopup(true);
    const style = material.resolve(prefs, true, false).?;
    try t.expect(bar.dirty and bar.popup_backdrop.sigma == style.blur);
    try t.expectEqual(ui.theme.shellPalette().popup_radius * bar.workspace_menu.factor, bar.popup_backdrop.radius);
    try t.expect(bar.menuPaint(pixels.ptr));
    const alpha: f32 = @floatFromInt(pixels[margin] >> 24);
    try t.expect(@abs(alpha - 255 * style.tint) <= 1);
    bar.dirty = false;
    bar.syncPopup(true);
    try t.expect(!bar.dirty);
    bar.syncPopup(false);
    try t.expect(bar.dirty and bar.popup_backdrop.sigma == 0 and bar.menuPaint(pixels.ptr));
    try t.expectEqual(original, pixels[margin]);
    prefs.popup_material = .clear;
    bar.configureMaterial(prefs);
    bar.syncPopup(true);
    try t.expect(bar.popup_backdrop.sigma == 0 and bar.menuPaint(pixels.ptr));
    try t.expectEqual(@as(u32, 0), pixels[margin]);
    bar.capturing = true;
    bar.syncPopup(true);
    try t.expect(bar.workspace_menu.material_tint == null);
    bar.capturing = false;
    bar.window_menu.open = true;
    bar.syncPopup(true);
    try t.expect(bar.workspace_menu.material_tint == null);
    bar.window_menu.open = false;
    prefs.popup_material = .smoke;
    bar.configureMaterial(prefs);
    bar.syncPopup(true);
    try t.expect(bar.popup_backdrop.sigma == 0 and bar.menuPaint(pixels.ptr));
    try t.expectEqual(original, pixels[margin]);
    bar.syncSmoke(true);
    var mesh: @import("../effects/ribbon.zig").Mesh = .{};
    try t.expect(paintSmoke(&bar, pixels.ptr, &mesh));
    try t.expect(mesh.count >= 4 and mesh.edge == 5 and mesh.fade[1] == 0);
    try t.expect(pixels[margin] == 0 and bar.workspace_menu.material_tint == null);
    bar.dirty = false;
    bar.syncSmoke(true);
    try t.expect(!bar.dirty);
    bar.capturing = true;
    bar.syncSmoke(true);
    try t.expect(bar.dirty and !paintSmoke(&bar, pixels.ptr, &mesh));
}

test "native taskbar raster battery smoke owns one cleared edge and retires on popup changes" {
    const t = std.testing;
    var bar: Bar = .{};
    bar.configureMaterial(.{ .popup_material_enabled = true, .popup_material = .smoke, .popup_material_intensity = 0.5 });
    bar.battery.state = .{ .valid = true, .percent = 60 };
    bar.battery.show();
    const work: Box = .{ .width = 900, .height = 650 };
    const anchor: Box = .{ .x = 300, .y = 650, .width = 48, .height = 32 };
    const ordinary = try t.allocator.alloc(u32, 368 * 372);
    defer t.allocator.free(ordinary);
    const controls = try t.allocator.alloc(u32, ordinary.len);
    defer t.allocator.free(controls);
    var mesh: @import("../effects/ribbon.zig").Mesh = .{};
    for ([_]config.types.TaskbarPosition{ .bottom, .top, .left }) |position| {
        bar.battery.layout(work, anchor, position);
        const box = bar.menuBox();
        try t.expect(!bar.menuPhysicalRaster() and box.width == 368);
        try t.expect(box.height == (if (position.vertical()) @as(i32, 356) else 372));
        bar.syncSmoke(true);
        try t.expect(bar.menuPaint(ordinary.ptr));
        try t.expect(paintSmoke(&bar, controls.ptr, &mesh));
        try t.expect(mesh.edge == 5 and mesh.count >= 4);
        const margin = 140 * 368 + 6;
        try t.expect(ordinary[margin] != 0 and controls[margin] == 0);
        // The border runs across the entire material, including the
        // reserved tail row. The battery separator is still painted.
        const bottom: usize = @intCast((box.height - 1) * box.width + 184);
        try t.expect(controls[184] != 0 and controls[bottom] != 0 and controls[66 * 368 + 64] != 0);
        bar.dirty = false;
        bar.syncSmoke(true);
        try t.expect(!bar.dirty);
    }
    bar.syncSmoke(false);
    try t.expect(bar.dirty and !paintSmoke(&bar, controls.ptr, &mesh));
    try t.expect(bar.menuPaint(controls.ptr));
    try t.expectEqualSlices(u32, ordinary[0 .. 368 * 356], controls[0 .. 368 * 356]);
    bar.syncSmoke(true);
    bar.battery.layout(work, anchor, .bottom);
    try t.expect(!paintSmoke(&bar, controls.ptr, &mesh));
    bar.syncSmoke(true);
    try t.expect(paintSmoke(&bar, controls.ptr, &mesh));
    bar.battery.dismiss();
    bar.workspace_menu.show(.{ .enabled = true, .current = 1, .existing = 1 });
    bar.workspace_menu.layout(work, anchor, .{ .enabled = true, .current = 1, .existing = 1 });
    try t.expect(!paintSmoke(&bar, controls.ptr, &mesh));
    bar.dirty = false;
    bar.syncSmoke(true);
    try t.expect(bar.dirty and paintSmoke(&bar, controls.ptr, &mesh));
    bar.capturing = true;
    bar.syncSmoke(true);
    try t.expect(!paintSmoke(&bar, controls.ptr, &mesh));
}

test "native taskbar raster calendar smoke matches physical layout and rejects stale ink" {
    const t = std.testing;
    var bar: Bar = .{};
    const popup = &bar.calendar;
    defer popup.dismiss();
    bar.configureMaterial(.{ .popup_material_enabled = true, .popup_material = .smoke, .popup_material_intensity = 0.5 });
    popup.show();
    popup.year = 2026;
    popup.month = 12;
    const work = Box{ .width = 800, .height = 640 };
    const anchor = Box{ .x = 0, .y = 240, .width = 40, .height = 40 };
    popup.layout(work, anchor, .left);
    bar.syncSmoke(true);
    try t.expect(bar.menuPhysicalRaster());
    const logical = popup.box;
    const width = @divExact(logical.width * 5, 4);
    const height = @divTrunc(logical.height * 5 + 2, 4);
    const raster = @import("../shell_surface_geometry.zig").Raster.forMenu(logical, Box{ .width = width, .height = height }).?;
    try t.expectEqual(@as(f32, 1.25), raster.scale);
    const size: usize = @intCast(width * height);
    const pixels = try t.allocator.alloc(u32, size + 1);
    defer t.allocator.free(pixels);
    pixels[size] = 0x12345678;
    var mesh: @import("../effects/ribbon.zig").Mesh = .{};
    try t.expect(bar.menuPaintPhysical(pixels.ptr, width, height, raster.scale));
    try t.expect(!paintSmokeRaster(&bar, pixels.ptr, &mesh, width - 1, height, raster.scale));
    const nav = @import("../calendar_controls.zig").Control.next_month.rect();
    _ = popup.motion(@as(f64, @floatFromInt(logical.x)) + (nav.x + 10) * popup.factor,
        @as(f64, @floatFromInt(logical.y)) + (nav.y + 10) * popup.factor, true);
    popup.button(true);
    try t.expect(bar.menuPaintPhysical(pixels.ptr, width, height, raster.scale));
    try t.expect(paintSmokeRaster(&bar, pixels.ptr, &mesh, width, height, raster.scale));
    try t.expect(mesh.edge == 5 and mesh.count >= 4 and pixels[size] == 0x12345678);
    try t.expect(pixels[200 * 460 + 6] == 0);
    try t.expectEqualDeep(logical, popup.box);
    bar.smoke_owner = .volume;
    try t.expect(!paintSmokeRaster(&bar, pixels.ptr, &mesh, width, height, raster.scale));
    bar.smoke_owner = .calendar;
    popup.button(false);
    try t.expect(popup.month == 1 and popup.year == 2027);
    try t.expect(!paintSmokeRaster(&bar, pixels.ptr, &mesh, width, height, raster.scale));
    popup.layout(work, anchor, .left);
    bar.syncSmoke(false);
    try t.expect(!bar.menuPhysicalRaster() and bar.menuPaint(pixels.ptr));
    try t.expect(!paintSmokeRaster(&bar, pixels.ptr, &mesh, width, height, raster.scale));
}

test "native taskbar raster transfers smoke keeps logical hits and requires current physical ink" {
    const t = std.testing;
    var bar: Bar = .{};
    const popup = &bar.transfers;
    const model = try t.allocator.create(@import("../transfers/model.zig").Model);
    defer t.allocator.destroy(model);
    model.* = .{};
    try t.expect(try model.applyLine(t.allocator, "{\"version\":1,\"event\":\"snapshot\",\"sequence\":1,\"jobs\":[{\"id\":17,\"kind\":\"copy\",\"state\":\"running\",\"label\":\"a.iso\",\"destination\":\"/tmp\",\"completed_bytes\":20,\"total_bytes\":100}]}"));
    bar.applyTransfers(model, 9);
    bar.configureMaterial(.{ .popup_material_enabled = true, .popup_material = .smoke, .popup_material_intensity = 0.5 });
    popup.show(model, 9);
    popup.layout(.{ .width = 960, .height = 640 }, .{ .width = 40, .height = 40 }, .left, model, 9);
    bar.syncSmoke(true);
    try t.expect(bar.menuPhysicalRaster() and popup.box.width == 400);
    const height = @divTrunc(popup.box.height * 5 + 3, 4);
    const size: usize = @intCast(500 * height);
    const pixels = try t.allocator.alloc(u32, size + 1);
    defer t.allocator.free(pixels);
    pixels[size] = 0x12345678;
    try t.expect(bar.menuPaint(pixels.ptr) and popup.hit_count > 0);
    const first = popup.hits[0];
    const hits = popup.hit_count;
    try t.expect(bar.menuPaintPhysical(pixels.ptr, 500, height, 1.25));
    var mesh: @import("../effects/ribbon.zig").Mesh = .{};
    try t.expect(!paintSmokeRaster(&bar, pixels.ptr, &mesh, 499, height, 1.25));
    try t.expect(paintSmokeRaster(&bar, pixels.ptr, &mesh, 500, height, 1.25));
    try t.expect(mesh.edge == 5 and mesh.count >= 4 and pixels[size] == 0x12345678);
    try t.expectEqual(hits, popup.hit_count);
    try t.expectEqualDeep(first, popup.hits[0]);
    popup.box.x += 1;
    try t.expect(!paintSmokeRaster(&bar, pixels.ptr, &mesh, 500, height, 1.25));
    popup.box.x -= 1;
    model.revision += 1;
    try t.expect(!paintSmokeRaster(&bar, pixels.ptr, &mesh, 500, height, 1.25));
    try t.expect(bar.menuPaintPhysical(pixels.ptr, 500, height, 1.25));
    bar.applyTransfers(model, 10);
    try t.expect(!paintSmokeRaster(&bar, pixels.ptr, &mesh, 500, height, 1.25));
    bar.syncSmoke(true);
    try t.expect(!bar.menuPhysicalRaster() and bar.menuPaint(pixels.ptr));
}

test "native taskbar raster emoji smoke preserves search at 125 percent and rejects stale ink" {
    const t = std.testing;
    ui.anim.setNowMs(1000);
    defer ui.anim.setNowMs(null);
    var bar: Bar = .{};
    defer bar.deinit();
    bar.configureMaterial(.{ .popup_material_enabled = true, .popup_material = .smoke, .popup_material_intensity = 0.5 });
    const popup = &bar.emoji;
    const output = Box{ .x = 17, .y = 25, .width = 820, .height = 640 };
    popup.show();
    popup.layout(output);
    popup.key(@import("c_gfx").XKB_KEY_g, "grinning face", false, false);
    popup.layout(output);
    try t.expect(popup.dispatch.setPreedit("x", 1));
    bar.syncSmoke(true);
    try t.expect(bar.smoke_owner == .emoji);
    const size = 650 * 688;
    const pixels = try t.allocator.alloc(u32, size + 1);
    defer t.allocator.free(pixels);
    pixels[size] = 0x12345678;
    try t.expect(bar.menuPaintPhysical(pixels.ptr, 650, 688, 1.25));
    const focus = popup.dispatch.focused orelse return error.TestUnexpectedResult;
    const epoch = popup.ime_epoch;
    const caret = popup.dispatch.caret.place;
    const selected = popup.emoji_picker.selected;
    var mesh: @import("../effects/ribbon.zig").Mesh = .{};
    try t.expect(!paintSmokeRaster(&bar, pixels.ptr, &mesh, 650, 687, 1.25));
    try t.expect(paintSmokeRaster(&bar, pixels.ptr, &mesh, 650, 688, 1.25));
    try t.expect(mesh.edge == 5 and mesh.count >= 4 and pixels[size] == 0x12345678);
    var clear: usize = 0;
    for (pixels[0..size]) |pixel| {
        if (pixel == 0) clear += 1;
    }
    try t.expect(clear > size / 20 and clear < size);
    try t.expectEqual(@as(f32, 1.25), popup.root.?.measured_scale);
    try t.expect(popup.dispatch.focused == focus and popup.ime_epoch == epoch);
    try t.expectEqualDeep(caret, popup.dispatch.caret.place);
    try t.expectEqualStrings("x", popup.dispatch.preedit.text());
    try t.expectEqualStrings("grinning face", popup.emoji_picker.text());
    try t.expectEqual(selected, popup.emoji_picker.selected);
    popup.box.x += 1;
    try t.expect(!paintSmokeRaster(&bar, pixels.ptr, &mesh, 650, 688, 1.25));
    popup.box.x -= 1;
    bar.capturing = true;
    try t.expect(!paintSmokeRaster(&bar, pixels.ptr, &mesh, 650, 688, 1.25));
    bar.capturing = false;
    popup.dismiss();
    popup.show();
    popup.layout(output);
    try t.expect(!paintSmokeRaster(&bar, pixels.ptr, &mesh, 650, 688, 1.25));
    popup.layout(.{ .width = 400, .height = 480 });
    bar.syncSmoke(true);
    try t.expect(bar.smoke_owner == .none and bar.menuPhysicalRaster());
}
