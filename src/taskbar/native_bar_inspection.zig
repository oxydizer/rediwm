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
        const capture = self.outputBox(self.capture_box);
        controls.append(mem, .{ .id = if (self.recording_status == .idle) "taskbar/capture" else "taskbar/recording_stop", .rect = capture.rect(), .enabled = self.recording_status != .saving }) catch return;
    }
    if (self.visible and self.recording_duration_box.width > 0) {
        const duration = self.outputBox(self.recording_duration_box);
        controls.append(mem, .{ .id = "taskbar/recording_duration", .rect = duration.rect() }) catch return;
    }
    if (self.visible and self.capture_folder_box.width > 0) {
        const folder = self.outputBox(self.capture_folder_box);
        controls.append(mem, .{ .id = "taskbar/capture_folder", .rect = folder.rect() }) catch return;
        const dismiss_box = self.outputBox(self.capture_dismiss_box);
        controls.append(mem, .{ .id = "taskbar/capture_dismiss", .rect = dismiss_box.rect() }) catch return;
    }
    if (self.visible and self.start_box.width > 0) {
        const start = self.outputBox(self.start_box);
        controls.append(mem, .{ .id = "taskbar/start", .rect = start.rect() }) catch return;
    }
    if (self.visible and self.clock_box.width > 0) {
        const b = self.outputBox(self.clock_box);
        controls.append(mem, .{ .id = "taskbar/clock", .rect = b.rect() }) catch return;
    }
    if (self.visible and self.workspace_box.width > 0) {
        const b = self.outputBox(self.workspace_box);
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
        if (self.workspace_state.scroll_available) controls.append(mem, .{ .id = "workspaces/scrolling", .rect = self.workspace_menu.cellGlobal(menu.scrolling_id).rect() }) catch return;
        if (self.workspace_state.canvas_available) controls.append(mem, .{ .id = "workspaces/canvas", .rect = self.workspace_menu.cellGlobal(menu.canvas_id).rect() }) catch return;
    }
    if (self.visible and self.transfer_box.width > 0) {
        const b = self.outputBox(self.transfer_box);
        controls.append(mem, .{ .id = "taskbar/transfers", .rect = b.rect() }) catch return;
    }
    if (self.visible and self.notice_box.width > 0) {
        const b = self.outputBox(self.notice_box);
        controls.append(mem, .{ .id = "taskbar/notifications", .rect = b.rect() }) catch return;
    }
    if (self.visible) for ([_]Box{ self.wifi_box, self.wired_box }, [_][]const u8{ "taskbar/wifi", "taskbar/wired" }) |area, id| {
        if (area.width <= 0) continue;
        const b = self.outputBox(area);
        controls.append(mem, .{ .id = id, .rect = b.rect() }) catch return;
    };
    if (self.visible and self.battery_box.width > 0) {
        const b = self.outputBox(self.battery_box);
        controls.append(mem, .{ .id = "taskbar/battery", .rect = b.rect() }) catch return;
    }
    if (self.visible and self.source_box.width > 0) {
        const b = self.outputBox(self.source_box);
        controls.append(mem, .{ .id = "taskbar/input_source", .rect = b.rect() }) catch return;
    }
    if (self.visible and self.volume_box.width > 0) {
        const b = self.outputBox(self.volume_box);
        controls.append(mem, .{ .id = "taskbar/volume", .rect = b.rect() }) catch return;
    }
    if (self.visible and self.power_box.width > 0) {
        const b = self.outputBox(self.power_box);
        controls.append(mem, .{ .id = "taskbar/power", .rect = b.rect() }) catch return;
    }
    for (self.chips.items) |chip| {
        if (!self.visible) break;
        if (chip.box.width <= 0) continue;
        const box = self.outputBox(chip.box);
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
        .menu = switch (self.activeMenu()) {
            .none => self.notices.snapshot(mem),
            .tray => self.tray.snapshot(mem),
            .volume => self.volume.inspection(mem),
            .battery => self.battery.snapshot(),
            .workspace_menu, .transfers => null,
            inline else => |menu| @field(self, @tagName(menu)).snapshot(mem),
        },
        .breadcrumbs = &.{},
        .sidebar_rows = &.{},
        .viewport = if (self.visible) self.work.rect() else self.output.rect(),
        .entries = &.{},
        .entries_offset = 0,
        .entries_total = 0,
    }, a);
}
