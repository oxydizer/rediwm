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
