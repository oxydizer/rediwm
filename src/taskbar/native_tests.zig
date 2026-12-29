//! Native taskbar integration and raster tests.

const std = @import("std");
const ui = @import("ui");
const config = @import("config");
const metrics = @import("metrics.zig");
const BatteryDecoration = @import("native_battery_decoration.zig");
const Taskbar = @import("../Taskbar.zig");
const icons = @import("../icon_service.zig");
const start_button = @import("start_button.zig");
const Bar = @import("native.zig");
const capture_folder_id = Bar.capture_folder_id;
const transfer_id = Bar.transfer_id;
const workspace_id = Bar.workspace_id;
const Box = Bar.Box;
const StripPaint = Bar.StripPaint;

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

test "native settings entry opens the Settings app where it is installed" {
    var bar: Bar = .{ .work = .{ .width = 960, .height = 700 } };
    defer bar.deinit();
    const Page = @import("../ipc/protocol_settings.zig").Page;
    var opened: ?Page = null;
    bar.settings_app = .{ .context = &opened, .open = struct {
        fn open(context: *anyopaque, page: Page) void {
            @as(*?Page, @ptrCast(@alignCast(context))).* = page;
        }
    }.open };
    bar.volume.show();
    bar.volume.settings_requested = true;
    bar.runMenuRequests();
    try std.testing.expectEqual(@as(?Page, .audio), opened);
    try std.testing.expect(!bar.settings.open and !bar.menuOpen());
}

test "native network view opens the shared Settings page even without NetworkManager" {
    const t = std.testing;
    const Page = @import("../ipc/protocol_settings.zig").Page;
    const Popup = @import("native_network.zig");
    const keys = @import("c_gfx");
    // A retained network chip requires a manager object even if its service
    // is unavailable. Closing prevents any system bus connection in this fixture.
    const manager = try t.allocator.create(@import("../network/manager.zig").Manager);
    defer t.allocator.destroy(manager);
    manager.* = .{ .port = undefined, .closing = true };
    var bar: Bar = .{ .output = .{ .width = 960, .height = 700 }, .visible = true };
    bar.network.manager = manager;
    defer bar.deinit();
    var app: @import("../desktop/app.zig").App = .{ .worker = undefined };
    const Opened = struct {
        page: ?Page = null,
        count: usize = 0,
        fn open(context: *anyopaque, page: Page) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.page = page;
            self.count += 1;
        }
    };
    var opened: Opened = .{};
    bar.settings_app = .{ .context = &opened, .open = Opened.open };
    bar.network_presence = .{ .wifi = true, .wired = true };
    bar.sections.setVisible(.wifi, true);
    bar.sections.setVisible(.wired, true);
    bar.arrange();
    try t.expect(bar.wifi_box.width > 0 and bar.wired_box.width > 0);
    try t.expect(manager.conn == null and !manager.available);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    for ([_]Popup.Mode{ .wifi, .wired }, 0..) |mode, i| {
        bar.hover = if (mode == .wifi) Bar.wifi_id else Bar.wired_id;
        _ = bar.button(@ptrCast(&bar), 0x110, true, &app);
        _ = bar.button(@ptrCast(&bar), 0x110, false, &app);
        try t.expect(bar.network.open and bar.network.settings_available);
        const state = bar.network.snapshot(arena.allocator()) orelse return error.MissingNetworkPopup;
        const id = if (mode == .wifi) "wifi/settings" else "wired/settings";
        const row = for (state.rows) |row| {
            if (std.mem.eql(u8, row.id, id)) break row;
        } else return error.MissingNetworkSettings;
        try t.expect(row.enabled);
        try t.expect(row.rect.y + row.rect.h <= @as(f64, @floatFromInt(bar.network.box.y + bar.network.box.height)));
        if (mode == .wifi) {
            _ = bar.network.motion(row.rect.x + row.rect.w / 2, row.rect.y + row.rect.h / 2, true);
            _ = bar.button(@ptrCast(&bar), 0x110, true, &app);
            try t.expectEqual(i, opened.count);
            _ = bar.button(@ptrCast(&bar), 0x110, false, &app);
        } else {
            bar.network.key(keys.XKB_KEY_Tab, "", false, false, false);
            bar.network.key(keys.XKB_KEY_Return, "", false, false, false);
            bar.runMenuRequests();
        }
        try t.expectEqual(@as(?Page, .network), opened.page);
        try t.expectEqual(i + 1, opened.count);
        try t.expect(!bar.network.open and !bar.network.settings_requested and !bar.settings.open);
        bar.runMenuRequests();
        try t.expectEqual(i + 1, opened.count);
    }
    // The uninstalled-app fallback has no bogus Network page.
    bar.settings_app = null;
    bar.hover = Bar.wifi_id;
    _ = bar.button(@ptrCast(&bar), 0x110, true, &app);
    _ = bar.button(@ptrCast(&bar), 0x110, false, &app);
    try t.expect(bar.network.open and !bar.network.settings_available);
    const state = bar.network.snapshot(arena.allocator()) orelse return error.MissingNetworkPopup;
    for (state.rows) |row| try t.expect(!std.mem.eql(u8, row.id, "wifi/settings"));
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

test "native workspace selector respects desktop mode visibility and placement and opens actual numbered cells" {
    const t = std.testing;
    var bar: Bar = .{ .workspace_available = true, .workspace_state = .{ .enabled = true, .current = 4, .existing = 9, .occupied = 8 } };
    defer bar.deinit();
    var app: @import("../desktop/app.zig").App = .{ .worker = undefined };
    defer app.deinit();
    for (std.enums.values(config.types.TaskbarPosition)) |position| {
        bar.output = .{ .width = 1600, .height = 1300 };
        bar.position = position;
        bar.sections.setVisible(.desktop_mode, false);
        bar.arrange();
        try t.expectEqual(@as(i32, 0), bar.workspace_box.width);
        bar.sections.setVisible(.desktop_mode, true);
        bar.sections.setSection(.desktop_mode, .center);
        bar.arrange();
        const offset = if (position.vertical()) bar.workspace_box.y * 2 + bar.workspace_box.height - bar.box.height else bar.workspace_box.x * 2 + bar.workspace_box.width - bar.box.width;
        try t.expect(@abs(offset) <= 1);
        bar.output = .{ .width = 900, .height = 700 };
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

test "native workspace selector and Transfers own key repeat independently of the desktop" {
    const input = @import("../native_desktop_keyboard.zig");
    const xkb = @import("c_gfx");
    var bar: Bar = .{};
    defer bar.deinit();
    var app: @import("../desktop/app.zig").App = .{ .worker = undefined };
    defer app.deinit();
    var keys: input.KeyTarget = .{ .model = &app, .bar = &bar, .host = undefined };
    try std.testing.expect(keys.keyRepeats(xkb.XKB_KEY_Left, ""));
    bar.transfers.open = true;
    try std.testing.expectEqual(Bar.Menu.transfers, bar.activeMenu());
    try std.testing.expect(!keys.keyRepeats(xkb.XKB_KEY_Left, ""));
    try std.testing.expect(keys.keyRepeats(xkb.XKB_KEY_Down, ""));
    var keyboard: input.Keys = .{ .app = &keys, .locale = "C" };
    try std.testing.expect(keyboard.syncMenu());
    const down_key = 108;
    keyboard.key_repeat.press(down_key, true, true, 0);
    try std.testing.expect(!keyboard.syncMenu());
    try std.testing.expectEqual(down_key, keyboard.key_repeat.key.?);
    // A lost transfer subscription can dismiss the panel without a key-up.
    bar.applyTransfers(null, 0);
    try std.testing.expect(keyboard.syncMenu());
    try std.testing.expect(keyboard.key_repeat.key == null);
    bar.workspace_menu.show(bar.workspace_state);
    try std.testing.expectEqual(Bar.Menu.workspace_menu, bar.activeMenu());
    try std.testing.expect(keys.keyRepeats(xkb.XKB_KEY_Left, ""));
    try std.testing.expect(!keys.keyRepeats(xkb.XKB_KEY_Return, "\r"));
    keys.ctrl = true;
    try std.testing.expect(!keys.keyRepeats(xkb.XKB_KEY_Left, ""));
    bar.dismiss();
    try std.testing.expectEqual(Bar.Menu.none, bar.activeMenu());
}

test "native taskbar raster unread badge uses the taskbar danger override" {
    const t = std.testing;
    const saved = ui.theme.taskbar_override;
    defer ui.theme.taskbar_override = saved;
    ui.theme.taskbar_override = .{ .danger = .{ 1, 0, 1, 1 } };
    var m: @import("../notifications/native_manager.zig").Manager = .{ .allocator = t.allocator };
    defer m.deinit();
    var bar: Bar = .{ .output = .{ .width = 900, .height = 650 } };
    defer bar.deinit();
    bar.notices.manager = &m;
    bar.arrange();
    const b = bar.notice_box;
    try t.expect(b.width > 0);
    const pixels = try t.allocator.alloc(u32, @intCast(bar.box.width * bar.box.height));
    defer t.allocator.free(pixels);
    try bar.paint(pixels.ptr);
    try t.expect(std.mem.indexOfScalar(u32, pixels, 0xffff00ff) == null);
    _ = try m.postNotification("Files", 0, "", "Unread", "Message", &.{}, 1, false, false, 20000, "files", null);
    try bar.paint(pixels.ptr);
    const at = std.mem.indexOfScalar(u32, pixels, 0xffff00ff) orelse return error.MissingDangerBadge;
    const stride: usize = @intCast(bar.box.width);
    try t.expect(b.contains(@floatFromInt(at % stride), @floatFromInt(at / stride)));
}

test "native menu slide places every taskbar menu and its tail by Classic's rules" {
    const t = std.testing;
    const geometry = @import("../popup_geometry.zig");
    var bar: Bar = .{ .output = .{ .width = 1280, .height = 800 } };
    defer bar.deinit();
    for (std.enums.values(@import("config").types.TaskbarPosition)) |position| {
        bar.position = position;
        const work: Box = switch (position) {
            .top => .{ .y = 48, .width = 1280, .height = 752 },
            .bottom => .{ .width = 1280, .height = 752 },
            .left => .{ .x = 48, .width = 1232, .height = 800 },
            .right => .{ .width = 1232, .height = 800 },
        };
        // The last button before each end of the bar, and one in the middle.
        for ([_]i32{ 4, 600, 1240 }) |along| {
            const anchor: Box = switch (position) {
                .top => .{ .x = along, .y = 6, .width = 36, .height = 36 },
                .bottom => .{ .x = along, .y = 758, .width = 36, .height = 36 },
                .left => .{ .x = 6, .y = @min(along, 760), .width = 36, .height = 36 },
                .right => .{ .x = 1238, .y = @min(along, 760), .width = 36, .height = 36 },
            };
            const center = anchor.x + 18;

            bar.calendar.open = true;
            bar.calendar.year = 2026;
            bar.calendar.month = 12;
            bar.calendar.layout(work, anchor, position);
            var box = bar.calendar.box;
            if (geometry.sideTaskbarPopup(work, position, anchor.y + 18, box.width, box.height, 12)) |side| {
                try t.expectEqual(side, box);
                try t.expectEqual(@as(f32, 0), bar.calendar.tail.height);
            } else {
                try t.expectEqual(std.math.clamp(anchor.x + @divTrunc(36 - box.width, 2), 12, 1280 - box.width - 12), box.x);
                try t.expectEqual(if (position == .top) 60 else 740 - box.height, box.y);
                try t.expectEqual(std.math.clamp(@as(f32, @floatFromInt(center - box.x)), 24, 344), bar.calendar.tail.tip);
            }

            bar.volume.show();
            bar.volume.layout(work, anchor, position);
            box = bar.volume.box;
            const panel = geometry.volumePanel(work, work, anchor, position, @import("../volume_view.zig").width, bar.volume.height).?;
            try t.expectEqual(panel.box, box);
            // 8 px from the taskbar, 12 px from the display's other edges.
            switch (position) {
                .top => try t.expectEqual(@as(i32, 56), box.y),
                .bottom => try t.expectEqual(@as(i32, 744), box.y + box.height),
                .left => try t.expectEqual(@as(i32, 56), box.x),
                .right => try t.expectEqual(@as(i32, 1224), box.x + box.width),
            }
            if (!position.vertical()) try t.expect(box.x >= 12 and box.x + box.width <= 1268);
            bar.volume.dismiss();
        }
    }
}

test "native window menu lets the blurred scene through its body, and is solid without one" {
    const t = std.testing;
    var menu: @import("native_window_menu.zig") = .{ .open = true, .rows = .init(.{ .tiling = null }), .box = .{ .width = 200, .height = 90 } };
    var pixels: [200 * 90]u32 = undefined;
    // Below the last row, inside the border.
    const bare = 87 * 200 + 100;
    try t.expectEqual(0, menu.backdrop().sigma);
    try t.expect(menu.paintAtScale(&pixels, 200, 90, 1));
    try t.expectEqual(255, pixels[bare] >> 24);
    menu.frosted = true;
    const backdrop = menu.backdrop();
    try t.expectEqual(24, backdrop.sigma);
    try t.expectEqual(ui.theme.global.popup_radius, backdrop.radius);
    try t.expect(menu.paintAtScale(&pixels, 200, 90, 1));
    try t.expectEqual(158, pixels[bare] >> 24); // 0.62
    // The edge adds to the tint instead of replacing it.
    try t.expect(pixels[89 * 200 + 100] >> 24 > 158);
}

test "native menu slide paints the tail under the panel, over the button" {
    const t = std.testing;
    const saved = ui.theme.global;
    defer ui.theme.global = saved;
    ui.theme.global.popup_blur = false;
    ui.theme.global.popup_bg = .{ 0.1, 0.1, 0.1, 1 };
    var popup: @import("native_battery.zig") = .{ .open = true, .state = .{ .percent = 50 } };
    const work: Box = .{ .width = 1280, .height = 752 };
    const anchor: Box = .{ .x = 900, .y = 752, .width = 36, .height = 48 };
    for ([_]@import("config").types.TaskbarPosition{ .bottom, .top, .left }) |position| {
        popup.layout(work, anchor, position);
        const w: usize = @intCast(popup.box.width);
        const h: usize = @intCast(popup.box.height);
        const pixels = try t.allocator.alloc(u32, w * h);
        defer t.allocator.free(pixels);
        try t.expect(popup.paint(pixels.ptr));
        const row = if (position == .top) 3 else h - 4;
        const tip: usize = @intFromFloat(popup.tail.tip);
        if (position == .left) {
            try t.expect(pixels[row * w + 60] != 0);
        } else {
            try t.expectEqual(@as(i32, 918), popup.box.x + @as(i32, @intCast(tip)));
            try t.expect(pixels[row * w + tip] >> 24 == 255);
            try t.expectEqual(@as(u32, 0), pixels[row * w + 60]);
        }
    }
}

test "native taskbar raster paints chip glyphs at device density while keeping hit boxes logical" {
    const t = std.testing;
    const mem = t.allocator;
    var bar: Bar = .{ .output = .{ .width = 400, .height = 300 }, .box = .{ .x = 7, .y = 245, .width = 386, .height = 54 } };
    defer bar.deinit();
    const chip: Bar.Chip = .{ .id = 99, .box = .{ .x = 13, .width = 180, .height = 54 }, .active = true, .minimized = false, .title = "Sample glyph fi 123", .app_id = "firefox" };
    try bar.chips.append(std.heap.c_allocator, chip);
    const logical = bar.box;
    const count: usize = @intCast(logical.width * logical.height);
    const baseline = try mem.alloc(u32, count);
    defer mem.free(baseline);
    const blank = try mem.alloc(u32, count);
    defer mem.free(blank);
    try bar.paint(baseline.ptr);
    bar.chips.items[0].title = "";
    try bar.paint(blank.ptr);
    bar.chips.items[0].title = chip.title;
    var stub: u8 = 0;
    for ([_]f32{ 1.25, 1.5, 1 }) |scale| {
        const width: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(logical.width)) * scale));
        const height: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(logical.height)) * scale));
        const size: usize = @intCast(width * height);
        const pixels = try mem.alloc(u32, size + 1);
        defer mem.free(pixels);
        const without = try mem.alloc(u32, size);
        defer mem.free(without);
        pixels[size] = 0x12345678;
        try bar.paintAtScale(pixels.ptr, width, height, scale);
        try t.expectEqual(@as(u32, 0x12345678), pixels[size]);
        bar.chips.items[0].title = "";
        try bar.paintAtScale(without.ptr, width, height, scale);
        bar.chips.items[0].title = chip.title;
        var ink: usize = 0;
        var mismatch: usize = 0;
        for (0..@as(usize, @intCast(height))) |y| for (0..@as(usize, @intCast(width))) |x| {
            const at = y * @as(usize, @intCast(width)) + x;
            const old_x = @min(@as(usize, @intCast(logical.width - 1)), @as(usize, @intFromFloat((@as(f32, @floatFromInt(x)) + 0.5) / scale)));
            const old_y = @min(@as(usize, @intCast(logical.height - 1)), @as(usize, @intFromFloat((@as(f32, @floatFromInt(y)) + 0.5) / scale)));
            const old = old_y * @as(usize, @intCast(logical.width)) + old_x;
            const actual_ink = pixels[at] != without[at];
            const old_ink = baseline[old] != blank[old];
            ink += @intFromBool(actual_ink);
            mismatch += @intFromBool(actual_ink != old_ink);
        };
        try t.expect(ink > 0);
        if (scale == 1) {
            try t.expectEqualSlices(u32, baseline, pixels[0..size]);
        } else try t.expect(mismatch > 0);
        try t.expectEqual(logical, bar.box);
        try t.expectEqual(chip.box, bar.chips.items[0].box);
        try t.expect(!bar.dirty);
        const target = bar.outputBox(bar.chips.items[0].box);
        var changed = false;
        try t.expect(bar.motion(&stub, @floatFromInt(target.x + @divTrunc(target.width, 2)), @floatFromInt(target.y + @divTrunc(target.height, 2)), true, &changed));
        try t.expectEqual(chip.id, bar.hover);
        _ = bar.motion(&stub, 0, 0, false, &changed);
    }
}
