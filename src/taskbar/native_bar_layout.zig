//! Native taskbar and popup placement in logical output coordinates.

const std = @import("std");
const ui = @import("ui");
const config = @import("config");
const metrics = @import("metrics.zig");
const shape = @import("shape.zig");
const clock = @import("clock.zig");
const chip_text = @import("chip_text.zig");
const layout = @import("layout.zig");
const items = config.taskbar_items;
const Taskbar = @import("../Taskbar.zig");
const Bar = @import("native.zig");
const Box = Bar.Box;

const button_gap = 4;

const Buttons = struct {
    side: bool,
    center: i32,
    size: i32,

    fn at(self: Buttons, position: i32) Box {
        return .{
            .x = if (self.side) self.center else position,
            .y = if (self.side) position else self.center,
            .width = self.size,
            .height = self.size,
        };
    }

    fn place(self: Buttons, offset: ?f32) Box {
        return self.at(@intFromFloat(@round(offset orelse return .{})));
    }
};

const Capture = struct {
    thickness: i32,
    band: i32,
    label: i32,
    duration: i32,
    completion: i32,

    fn place(self: Capture, bar: *Bar, buttons: Buttons, offset: ?f32) void {
        bar.capture_box = .{};
        bar.recording_duration_box = .{};
        bar.capture_folder_box = .{};
        bar.capture_dismiss_box = .{};
        const position: i32 = @intFromFloat(@round(offset orelse return));
        if (bar.capturing and bar.recording_status == .idle) {
            bar.capture_box = if (buttons.side)
                .{ .x = @divTrunc(self.thickness - self.label, 2), .y = position, .width = self.label, .height = self.band }
            else
                .{ .x = position, .width = self.label, .height = self.thickness };
            return;
        }
        if (!bar.capturing and !bar.capture_completed) return;

        // The duration becomes the folder button. Its partner remains one
        // square button, stepped along the bar's long axis.
        const span = if (bar.capturing) self.duration else self.completion - buttons.size - button_gap;
        const width = if (buttons.side) @min(self.thickness, span) else span;
        const first: Box = if (buttons.side)
            .{ .x = @divTrunc(self.thickness - width, 2), .y = position, .width = width, .height = if (bar.capturing) self.band else buttons.size }
        else
            .{ .x = position, .y = buttons.center, .width = width, .height = buttons.size };
        const second = buttons.at(position + (if (buttons.side) self.band else width + button_gap));
        if (bar.capturing) {
            bar.recording_duration_box = first;
            bar.capture_box = second;
        } else {
            bar.capture_folder_box = first;
            bar.capture_dismiss_box = second;
        }
    }
};

pub fn arrange(self: *Bar) void {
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
    const start_index = @backingInt(items.Item.start);
    const button_size = metrics.buttonSize();
    widths[start_index] = @floatFromInt(button_size);
    const workspace_index = @backingInt(items.Item.desktop_mode);
    if (self.workspace_available) widths[workspace_index] = @floatFromInt(button_size);
    const windows_index = @backingInt(items.Item.windows);
    const clock_index = @backingInt(items.Item.clock);
    widths[windows_index] = @as(f32, @floatFromInt(count)) * (if (side) @as(f32, @floatFromInt(layout.rowPitch())) else preferred) +
        (if (side) 0 else @as(f32, @floatFromInt(count -| 1)) * gap);
    const share = @backingInt(items.Item.capture);
    const label_width = ui.text.measureWidth(Taskbar.capture_label, .manrope, chip_text.capture_text_size, 1) catch 0;
    const capture_width = layout.captureWidthFor(label_width, if (side) box.height else null);
    const duration_width = @max(button_size, (ui.text.measureWidth("999:59", .manrope, 12, 1) catch 48) + 12);
    const geometry = @import("../capture/controls_geometry.zig");
    const completion_width = geometry.completionWidth(button_size, duration_width, button_gap, self.completion_progress);
    const recording_width = geometry.completionWidth(button_size, duration_width, button_gap, 0);
    if (self.recording_status != .idle) widths[share] = @floatFromInt(if (side) 2 * band else recording_width) else if (self.capturing) widths[share] = @floatFromInt(if (side) band else capture_width) else if (self.capture_completed) widths[share] = @floatFromInt(if (side) 2 * band else completion_width);
    widths[clock_index] = if (side) @floatFromInt(band) else clock_width;
    const notices_index = @backingInt(items.Item.notifications);
    const transfer = @backingInt(items.Item.transfers);
    if (self.network_presence.transfers) widths[transfer] = @floatFromInt(button_size);
    self.notices.enabled = self.sections.shown(.notifications);
    if (self.notices.enabled) widths[notices_index] = @floatFromInt(button_size);
    const battery_index = @backingInt(items.Item.battery);
    const badge_width = @min(Taskbar.battery_width, box.height);
    if (self.battery.state.percent != null) widths[battery_index] = @floatFromInt(if (side) band else Taskbar.battery_width);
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
    const volume_index = @backingInt(items.Item.volume);
    widths[volume_index] = @floatFromInt(button_size);
    const power_index = @backingInt(items.Item.power);
    widths[power_index] = @floatFromInt(button_size);
    const inset: f32 = @floatFromInt(metrics.startButtonGap());
    const end: f32 = @floatFromInt(Taskbar.edge_pad);
    const effective = self.sections.effective(self.network_presence);
    const tray_index = @backingInt(items.Item.tray);
    const tray_cell = metrics.trayHit();
    const tray_pitch = tray_cell + Taskbar.tray_gap;
    var occupied: f32 = inset + end + min_width + 2 * Taskbar.clock_gap;
    for (effective.order) |item| {
        if (item == .tray or item == .windows or !effective.shown(item)) continue;
        const size = widths[@backingInt(item)];
        if (size > 0) occupied += size + @max(Taskbar.tray_gap, Taskbar.clock_gap);
    }
    if (effective.shown(.tray)) widths[tray_index] = @floatFromInt(self.tray.preferred(side, box.height, @intFromFloat(@max(0, length - occupied)), tray_pitch, tray_cell));
    const arranged = items.arrange(effective, inset, @max(inset, length - end), length / 2, widths, Taskbar.tray_gap, Taskbar.clock_gap);
    self.tray.arrange(side, box.height, arranged.x[tray_index], arranged.widths[tray_index], tray_pitch, tray_cell);
    self.lip_box = @import("show_desktop_lip.zig").target(Box, self.box.width, self.box.height, Taskbar.edge_pad, side);
    const buttons: Buttons = .{ .size = button_size, .side = side, .center = @divTrunc(box.height - button_size, 2) };
    const capture: Capture = .{
        .thickness = box.height,
        .band = band,
        .label = capture_width,
        .duration = duration_width,
        .completion = completion_width,
    };
    capture.place(self, buttons, arranged.x[share]);
    self.start_box = buttons.place(arranged.x[start_index]);
    self.workspace_box = buttons.place(arranged.x[workspace_index]);
    if (self.workspace_box.width == 0 and self.workspace_menu.open) self.workspace_menu.dismiss();
    self.transfer_box = buttons.place(arranged.x[transfer]);
    self.notice_box = buttons.place(arranged.x[notices_index]);
    self.wifi_box = buttons.place(arranged.x[wifi]);
    self.wired_box = buttons.place(arranged.x[wired]);
    self.source_box = buttons.place(arranged.x[source]);
    self.volume_box = buttons.place(arranged.x[volume_index]);
    self.power_box = buttons.place(arranged.x[power_index]);
    if (self.network.open and (if (self.network.mode == .wifi) self.wifi_box.width <= 0 else self.wired_box.width <= 0)) self.network.dismiss();
    if (self.sources.open and self.source_box.width <= 0) self.sources.dismiss();
    self.battery_box = .{};
    if (arranged.x[battery_index]) |offset| {
        const pos: i32 = @intFromFloat(@round(offset));
        self.battery_box = if (side)
            .{ .x = @divTrunc(box.height - badge_width, 2), .y = pos, .width = badge_width, .height = band }
        else
            .{ .x = pos, .width = Taskbar.battery_width, .height = box.height };
    }
    self.clock_box = .{};
    if (arranged.x[clock_index]) |offset| {
        const pos: i32 = @intFromFloat(@round(offset));
        self.clock_box = if (side) .{ .y = pos, .width = box.height, .height = band } else .{ .x = pos, .width = @intFromFloat(clock_width), .height = box.height };
    }
    self.layoutMenu();
    const each = layout.fitChipWidth(preferred, count, arranged.widths[windows_index]);
    for (self.chips.items, 0..) |*chip, index| {
        chip.box = .{};
        const first = arranged.x[windows_index] orelse continue;
        const pitch = if (side) @as(f32, @floatFromInt(layout.rowPitch())) else each + gap;
        const start = first + @as(f32, @floatFromInt(index)) * pitch;
        const extent = if (side) @as(f32, @floatFromInt(band)) else each;
        if (start + extent > first + arranged.widths[windows_index] + 0.5) continue;
        const pos: i32 = @intFromFloat(@round(start));
        chip.box = if (side)
            .{ .x = 0, .y = pos, .width = box.height, .height = band }
        else
            .{ .x = pos, .y = 0, .width = @intFromFloat(@round(each)), .height = box.height };
    }
}

pub fn layoutMenu(self: *Bar) void {
    const anchor = self.outputBox(self.start_box);
    self.start.position = self.position;
    self.start.layout(self.work, anchor, self.output);
    const workspace_anchor = self.outputBox(self.workspace_box);
    self.window_menu.layout(self.work);
    self.workspace_menu.layout(self.work, workspace_anchor, self.workspace_state);
    if (self.notices.manager) |m| m.setPresentation(m.locked, self.menuOpen(), m.game_dnd);
    const notice_anchor = self.outputBox(self.notice_box);
    if (self.activeMenu().allowsNotices()) {
        self.notices.layout(self.work, notice_anchor);
    } else self.notices.box = .{};
    const transfer_anchor = self.outputBox(self.transfer_box);
    if (self.transfer_model) |model| self.transfers.layout(self.work, transfer_anchor, self.position, model, self.transfer_epoch) else self.transfers.dismiss();
    self.power_menu.layout(self.output);
    self.emoji.layout(self.output);
    const clock_anchor = self.outputBox(self.clock_box);
    self.calendar.layout(self.work, clock_anchor, self.position);
    const volume_anchor = self.outputBox(self.volume_box);
    self.volume.layout(self.work, volume_anchor, self.position);
    const battery_anchor = self.outputBox(self.battery_box);
    self.battery.layout(self.work, battery_anchor, self.position);
    const network_anchor = self.outputBox(if (self.network.mode == .wifi) self.wifi_box else self.wired_box);
    self.network.layout(self.work, network_anchor, self.position);
    const source_anchor = self.outputBox(self.source_box);
    self.sources.layout(self.work, source_anchor, self.position);
    self.tray.layoutMenu(self.work, self.box, self.position);
    self.settings.layout(self.work);
    // Retained taskbar is primary-output only, but the picker belongs to the
    // selected output and keeps its own dimensions even when they differ.
    if (self.picker.open) if (self.picker.output) |chosen| {
        self.picker.layout(.{ .width = chosen.width, .height = chosen.height });
    };
}
