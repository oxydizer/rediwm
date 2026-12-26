//! Publish live native taskbar controls to the enclosing desktop.

const std = @import("std");
const ui = @import("ui");
const native = @import("c_native");
const Inspection = ui.client_inspection;
const a = std.heap.c_allocator;
const Bar = @import("native.zig");
const Box = Bar.Box;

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
