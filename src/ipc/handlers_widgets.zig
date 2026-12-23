//! IPC widget trees: walking, hit points, taskbar and window nodes, and widget resolution.

const std = @import("std");
const Server = @import("../Server.zig");
const Toplevel = @import("../Toplevel.zig");
const protocol = @import("protocol.zig");
const Taskbar = @import("../Taskbar.zig");
const chrome = @import("../chrome.zig");
const ui = @import("ui");
const i18n = @import("i18n");
const taskbar_items = @import("config").taskbar_items;
const panel_registry = @import("handlers_panels.zig").panel_registry;
const findToplevelById = @import("handlers_data.zig").findToplevelById;
const findFocusedToplevel = @import("handlers_data.zig").findFocusedToplevel;

pub fn computeTargetPoint(gbox: protocol.RectData, at: protocol.FractionCoord) protocol.PointData {
    const at_x = std.math.clamp(at.x, 0.0, 1.0);
    const at_y = std.math.clamp(at.y, 0.0, 1.0);

    const gx: f64 = @floatFromInt(gbox.x);
    const gy: f64 = @floatFromInt(gbox.y);
    const gw: f64 = @floatFromInt(gbox.width);
    const gh: f64 = @floatFromInt(gbox.height);

    const target_x = @as(i32, @intFromFloat(@round(gx + gw * at_x)));
    const target_y = @as(i32, @intFromFloat(@round(gy + gh * at_y)));

    return .{ .x = target_x, .y = target_y };
}

pub fn findWidgetInNodes(
    nodes: []const protocol.WidgetNodeData,
    target_path: []const u8,
    subpath: []const u8,
) ?protocol.WidgetNodeData {
    // 1. Try matching full path first
    for (nodes) |node| {
        if (node.path) |path| {
            if (std.mem.eql(u8, path, target_path)) return node;
        }
    }
    // 2. Try matching widget name (either target_path or subpath)
    for (nodes) |node| {
        if (node.name) |name| {
            if (std.mem.eql(u8, name, target_path) or std.mem.eql(u8, name, subpath)) return node;
        }
    }
    // 3. Try matching semantic_id (either target_path or subpath)
    for (nodes) |node| {
        if (node.semantic_id) |semantic_id| {
            if (std.mem.eql(u8, semantic_id, target_path) or std.mem.eql(u8, semantic_id, subpath)) return node;
        }
    }
    // 4. Try matching label (either target_path or subpath)
    for (nodes) |node| {
        if (node.label) |label| {
            if (std.mem.eql(u8, label, target_path) or std.mem.eql(u8, label, subpath)) return node;
        }
    }
    return null;
}

pub const ResolveWidgetOutcome = union(enum) {
    ok: protocol.WidgetNodeData,
    panel_not_open,
    not_found,
    not_visible,
    disabled,
};

/// Calendar paints its controls in one buffer. Expose the same logical
/// hit rectangles that drive its pointer handler, at the settled scale.
pub fn buildCalendarWidgetTree(
    cal: *const @import("../calendar.zig").Calendar,
    widgets: *std.ArrayList(protocol.WidgetNodeData),
    allocator: std.mem.Allocator,
) !void {
    const box = cal.panel_box;
    const now = ui.anim.nowMs();
    const settled = if (cal.projector.on()) cal.projector.settled(now) else cal.slide.settled(now);
    const visible = box.width > 0 and box.height > 0 and cal.buffer_node.node.visible() and settled;
    try widgets.append(allocator, .{
        .id = 1,
        .parent_index = null,
        .role = "panel",
        .name = "calendar",
        .path = "calendar",
        .box = .{ .x = 0, .y = 0, .width = box.width, .height = box.height },
        .global_box = .{ .x = box.x, .y = box.y, .width = box.width, .height = box.height },
        .visible = visible,
    });
    for (@import("../calendar_controls.zig").controls, 0..) |control, index| {
        const rect = control.rect();
        const left: i32 = @intFromFloat(@round(rect.x * cal.factor));
        const top: i32 = @intFromFloat(@round(rect.y * cal.factor));
        const right: i32 = @intFromFloat(@round((rect.x + rect.w) * cal.factor));
        const bottom: i32 = @intFromFloat(@round((rect.y + rect.h) * cal.factor));
        const name = @tagName(control);
        try widgets.append(allocator, .{
            .id = index + 2,
            .parent_index = 0,
            .role = "button",
            .name = name,
            .path = try std.fmt.allocPrint(allocator, "calendar/{s}", .{name}),
            .semantic_id = name,
            .box = .{ .x = left, .y = top, .width = right - left, .height = bottom - top },
            .global_box = .{ .x = box.x + left, .y = box.y + top, .width = right - left, .height = bottom - top },
            .visible = visible and right > left and bottom > top,
        });
    }
}

fn isCalendarPath(path: []const u8) bool {
    return std.mem.eql(u8, path, "calendar") or std.mem.startsWith(u8, path, "calendar/");
}

fn calendarNode(cal: *const @import("../calendar.zig").Calendar, path: []const u8, allocator: std.mem.Allocator) !?protocol.WidgetNodeData {
    var widgets = std.ArrayList(protocol.WidgetNodeData).empty;
    defer widgets.deinit(allocator);
    try buildCalendarWidgetTree(cal, &widgets, allocator);
    // The paths are stable and scoped; do not fall back to label or index.
    for (widgets.items) |node| {
        if (std.mem.eql(u8, node.path.?, path)) return node;
    }
    return null;
}

const CapturePicker = @import("../screenshot/selector.zig");
const CaptureToolbar = @import("../screenshot/toolbar.zig");

fn isCapturePickerPath(path: []const u8) bool {
    return std.mem.eql(u8, path, "capture_picker") or std.mem.startsWith(u8, path, "capture_picker/");
}

pub fn capturePickerBox(picker: *const CapturePicker) ?protocol.RectData {
    const tree = picker.tree orelse return null;
    if (picker.output == null or !tree.node.visible()) return null;
    const toolbar = picker.toolbar_layout.box;
    return .{ .x = picker.box.x + toolbar.x, .y = picker.box.y + toolbar.y, .width = toolbar.width, .height = toolbar.height };
}

pub fn buildCapturePickerWidgetTree(
    picker: *const CapturePicker,
    box: protocol.RectData,
    widgets: *std.ArrayList(protocol.WidgetNodeData),
    allocator: std.mem.Allocator,
) !void {
    try widgets.append(allocator, .{
        .id = 1,
        .role = "panel",
        .name = "capture_picker",
        .path = "capture_picker",
        .box = .{ .x = 0, .y = 0, .width = box.width, .height = box.height },
        .global_box = box,
        .visible = box.width > 0 and box.height > 0,
    });
    for (CaptureToolbar.controls, 0..) |control, index| {
        const rect = picker.toolbar_layout.controlBox(control);
        const name = @tagName(control);
        try widgets.append(allocator, .{
            .id = index + 2,
            .parent_index = 0,
            .role = "button",
            .name = name,
            .path = try std.fmt.allocPrint(allocator, "capture_picker/{s}", .{name}),
            .semantic_id = name,
            .label = switch (control) {
                .screenshot => i18n.tr("Screenshot"),
                .destination => i18n.tr("Screenshot destination"),
                .video => i18n.tr("Video"),
                .window => i18n.tr("Window"),
                .monitor => if (picker.mode == .recording) i18n.tr("Record Screen") else i18n.tr("Full Screen"),
                .cancel => i18n.tr("Cancel"),
            },
            .box = .{ .x = rect.x, .y = rect.y, .width = rect.width, .height = rect.height },
            .global_box = .{ .x = box.x + rect.x, .y = box.y + rect.y, .width = rect.width, .height = rect.height },
            .visible = rect.width > 0 and rect.height > 0,
            .is_disabled = picker.dragging or (control == .destination and (picker.mode != .screenshot or picker.output.?.server.screenshot_save_pending)),
            .selected = switch (control) {
                .screenshot => picker.mode == .screenshot,
                .video => picker.mode == .recording,
                .window => picker.window_pick,
                .destination => picker.destination_menu != null,
                .monitor, .cancel => null,
            },
        });
    }
    if (picker.destination_menu) |menu| {
        for (CaptureToolbar.destinations) |option| {
            const row = menu.optionBox(option);
            const name = @tagName(option);
            const gx = picker.box.x + row.x;
            const gy = picker.box.y + row.y;
            try widgets.append(allocator, .{
                .id = widgets.items.len + 1,
                .parent_index = 0,
                .role = "button",
                .name = name,
                .path = try std.fmt.allocPrint(allocator, "capture_picker/{s}", .{name}),
                .semantic_id = name,
                .label = CapturePicker.destinationLabel(option),
                .box = .{ .x = gx - box.x, .y = gy - box.y, .width = row.width, .height = row.height },
                .global_box = .{ .x = gx, .y = gy, .width = row.width, .height = row.height },
                .visible = true,
                .selected = picker.output.?.server.config.compositor.screenshot_save_to_disk == (option == .save_to_disk),
            });
        }
    }
    if (picker.tip.box) |tip_box| if (picker.tip_target) |target| {
        try widgets.append(allocator, .{
            .id = widgets.items.len + 1,
            .parent_index = 0,
            .role = "tooltip",
            .name = "tooltip",
            .path = "capture_picker/tooltip",
            .semantic_id = "capture_picker_tooltip",
            .label = picker.tipLabel(target),
            .box = .{ .x = tip_box.x - box.x, .y = tip_box.y - box.y, .width = tip_box.width, .height = tip_box.height },
            .global_box = .{ .x = tip_box.x, .y = tip_box.y, .width = tip_box.width, .height = tip_box.height },
            .visible = true,
        });
    };
}

fn capturePickerNode(picker: *const CapturePicker, box: protocol.RectData, path: []const u8, allocator: std.mem.Allocator) !?protocol.WidgetNodeData {
    var widgets = std.ArrayList(protocol.WidgetNodeData).empty;
    defer widgets.deinit(allocator);
    try buildCapturePickerWidgetTree(picker, box, &widgets, allocator);
    for (widgets.items) |node| {
        if (std.mem.eql(u8, node.path.?, path)) return node;
    }
    return null;
}

pub fn buildTaskbarWidgetTree(
    server: *Server,
    bar: *Taskbar,
    widgets: *std.ArrayList(protocol.WidgetNodeData),
    allocator: std.mem.Allocator,
) !void {
    // 0: Root taskbar
    try widgets.append(allocator, .{
        .id = 1,
        .parent_index = null,
        .role = "taskbar",
        .name = "taskbar",
        .path = "taskbar",
        .box = .{ .x = 0, .y = 0, .width = bar.box.width, .height = bar.box.height },
        .global_box = .{ .x = bar.box.x, .y = bar.box.y, .width = bar.box.width, .height = bar.box.height },
        .visible = true,
        .is_disabled = false,
    });

    // 1: Start button
    const sbox = bar.startButtonBox();
    try widgets.append(allocator, .{
        .id = 2,
        .parent_index = 0,
        .role = "button",
        .name = "start",
        .path = "taskbar/start",
        .semantic_id = "btn_Start",
        .label = "Start",
        .box = .{ .x = sbox.x - bar.box.x, .y = sbox.y - bar.box.y, .width = sbox.width, .height = sbox.height },
        .global_box = .{ .x = sbox.x, .y = sbox.y, .width = sbox.width, .height = sbox.height },
        .visible = server.config.compositor.taskbar_items.shown(.start),
        .is_disabled = false,
    });

    // 2: Clock (if shown)
    if (bar.itemBox(.clock)) |cbox| {
        try widgets.append(allocator, .{
            .id = widgets.items.len + 1,
            .parent_index = 0,
            .role = "text",
            .name = "clock",
            .path = "taskbar/clock",
            .semantic_id = "clock",
            .label = "Clock",
            .box = .{ .x = cbox.x - bar.box.x, .y = cbox.y - bar.box.y, .width = cbox.width, .height = cbox.height },
            .global_box = .{ .x = cbox.x, .y = cbox.y, .width = cbox.width, .height = cbox.height },
            .visible = true,
            .is_disabled = false,
        });
    }

    if (bar.itemShown(.capture)) {
        if (bar.captureCompletionBoxes()) |controls| {
            inline for (.{
                .{ "capture_folder", "taskbar/capture_folder", @import("../capture/folders.zig").openLabel(bar.server), controls.folder },
                .{ "capture_dismiss", "taskbar/capture_dismiss", i18n.tr("Close"), controls.dismiss },
            }) |item| {
                const box = item[3];
                try widgets.append(allocator, .{
                    .id = widgets.items.len + 1,
                    .parent_index = 0,
                    .role = "button",
                    .name = item[0],
                    .path = item[1],
                    .semantic_id = item[0],
                    .label = item[2],
                    .box = .{ .x = box.x - bar.box.x, .y = box.y - bar.box.y, .width = box.width, .height = box.height },
                    .global_box = .{ .x = box.x, .y = box.y, .width = box.width, .height = box.height },
                    .visible = bar.tree.node.visible(),
                });
            }
        } else if (bar.captureIndicatorBox()) |box| {
            if (bar.recordingBoxes()) |recording| {
                const duration = recording.duration;
                const seconds = bar.server.recording.elapsed_seconds orelse 0;
                try widgets.append(allocator, .{
                    .id = widgets.items.len + 1,
                    .parent_index = 0,
                    .role = "text",
                    .name = "capture_duration",
                    .path = "taskbar/capture_duration",
                    .semantic_id = "capture_duration",
                    .label = try std.fmt.allocPrint(allocator, "{d:0>2}:{d:0>2}", .{ seconds / 60, seconds % 60 }),
                    .box = .{ .x = duration.x - bar.box.x, .y = duration.y - bar.box.y, .width = duration.width, .height = duration.height },
                    .global_box = .{ .x = duration.x, .y = duration.y, .width = duration.width, .height = duration.height },
                    .visible = bar.tree.node.visible(),
                });
            }
            try widgets.append(allocator, .{
                .id = widgets.items.len + 1,
                .parent_index = 0,
                .role = "button",
                .name = "capture",
                .path = "taskbar/capture",
                .semantic_id = "capture_indicator",
                .label = if (bar.server.recording.saving()) i18n.tr("Saving recording") else if (bar.server.recording.elapsed_seconds != null) i18n.tr("Stop recording") else i18n.tr("Stop sharing"),
                .is_disabled = bar.server.recording.saving(),
                .box = .{ .x = box.x - bar.box.x, .y = box.y - bar.box.y, .width = box.width, .height = box.height },
                .global_box = .{ .x = box.x, .y = box.y, .width = box.width, .height = box.height },
                .visible = bar.tree.node.visible() and box.width > 0 and box.height > 0,
            });
        }
    }

    if (bar.capture_tip.box) |tip_box| {
        try widgets.append(allocator, .{
            .id = widgets.items.len + 1,
            .parent_index = 0,
            .role = "tooltip",
            .name = "capture_tooltip",
            .path = "taskbar/capture_tooltip",
            .semantic_id = "capture_tooltip",
            .label = bar.capture_tip_label,
            .box = .{ .x = tip_box.x - bar.box.x, .y = tip_box.y - bar.box.y, .width = tip_box.width, .height = tip_box.height },
            .global_box = .{ .x = tip_box.x, .y = tip_box.y, .width = tip_box.width, .height = tip_box.height },
            .visible = bar.tree.node.visible(),
        });
    }

    // 3: Chips (taskbar/window/<id>)
    const focused_tl = findFocusedToplevel(server);
    const now_ms = Taskbar.nowMs();
    for (bar.chips.items) |*chip| {
        const area = bar.chipLocalBox(chip, now_ms);

        const path_str = try std.fmt.allocPrint(allocator, "taskbar/window/{d}", .{chip.toplevel.id});
        const name_str = try std.fmt.allocPrint(allocator, "window/{d}", .{chip.toplevel.id});
        const sem_str = try std.fmt.allocPrint(allocator, "chip_{d}", .{chip.toplevel.id});
        const title_str = try allocator.dupe(u8, chip.toplevel.title());

        try widgets.append(allocator, .{
            .id = widgets.items.len + 1,
            .parent_index = 0,
            .role = "chip",
            .name = name_str,
            .path = path_str,
            .semantic_id = sem_str,
            .label = title_str,
            .box = .{ .x = area.x, .y = area.y, .width = area.width, .height = area.height },
            .global_box = .{ .x = bar.box.x + area.x, .y = bar.box.y + area.y, .width = area.width, .height = area.height },
            .visible = bar.chipVisible(chip, now_ms),
            .is_disabled = false,
            .is_focused = (focused_tl == chip.toplevel),
        });
    }

    // 4: Tray items (taskbar/tray/<n>)
    if (bar.itemBox(.volume)) |vbox| {
        try widgets.append(allocator, .{
            .id = widgets.items.len + 1,
            .parent_index = 0,
            .role = "button",
            .name = "tray/0",
            .path = "taskbar/tray/0",
            .semantic_id = "tray_volume",
            .label = "Volume",
            .box = .{ .x = vbox.x - bar.box.x, .y = vbox.y - bar.box.y, .width = vbox.width, .height = vbox.height },
            .global_box = .{ .x = vbox.x, .y = vbox.y, .width = vbox.width, .height = vbox.height },
            .visible = true,
            .is_disabled = false,
        });
    }
    if (bar.itemBox(.wifi)) |nbox| {
        try widgets.append(allocator, .{
            .id = widgets.items.len + 1,
            .parent_index = 0,
            .role = "button",
            .name = "tray/1",
            .path = "taskbar/tray/1",
            .semantic_id = "tray_network",
            .label = "Wi-Fi",
            .box = .{ .x = nbox.x - bar.box.x, .y = nbox.y - bar.box.y, .width = nbox.width, .height = nbox.height },
            .global_box = .{ .x = nbox.x, .y = nbox.y, .width = nbox.width, .height = nbox.height },
            .visible = true,
            .is_disabled = false,
        });
    }

    if (bar.itemBox(.wired)) |wbox| {
        try widgets.append(allocator, .{
            .id = widgets.items.len + 1,
            .parent_index = 0,
            .role = "button",
            .name = "wired",
            .path = "taskbar/wired",
            .semantic_id = "tray_wired",
            .label = "Ethernet",
            .box = .{ .x = wbox.x - bar.box.x, .y = wbox.y - bar.box.y, .width = wbox.width, .height = wbox.height },
            .global_box = .{ .x = wbox.x, .y = wbox.y, .width = wbox.width, .height = wbox.height },
            .visible = true,
            .is_disabled = false,
        });
    }

    if (bar.itemBox(.input_source)) |source_box| {
        const label = if (server.input_sources) |sources| sources.activeLabel() else "";
        try widgets.append(allocator, .{
            .id = widgets.items.len + 1,
            .parent_index = 0,
            .role = "button",
            .name = "input_source",
            .path = "taskbar/input_source",
            .semantic_id = "tray_input_source",
            .label = try allocator.dupe(u8, label),
            .box = .{ .x = source_box.x - bar.box.x, .y = source_box.y - bar.box.y, .width = source_box.width, .height = source_box.height },
            .global_box = .{ .x = source_box.x, .y = source_box.y, .width = source_box.width, .height = source_box.height },
            .visible = true,
            .is_disabled = false,
        });
    }

    if (bar.itemBox(.desktop_mode)) |mode_box| {
        try widgets.append(allocator, .{
            .id = widgets.items.len + 1,
            .parent_index = 0,
            .role = "button",
            .name = "desktop_mode",
            .path = "taskbar/desktop_mode",
            .semantic_id = "tray_desktop_mode",
            .label = switch (server.world.workspaces.mode) {
                .classic => "Classic",
                .canvas => "Canvas",
                .tiling => "Tiling",
                .scrolling => "Scrolling",
            },
            .box = .{ .x = mode_box.x - bar.box.x, .y = mode_box.y - bar.box.y, .width = mode_box.width, .height = mode_box.height },
            .global_box = .{ .x = mode_box.x, .y = mode_box.y, .width = mode_box.width, .height = mode_box.height },
            .visible = true,
            .is_disabled = false,
        });
    }

    if (bar.itemBox(.transfers)) |transfers_box| {
        const summary = if (server.transfers) |client| client.model.summary() else @import("../transfers/model.zig").Summary{};
        try widgets.append(allocator, .{
            .id = widgets.items.len + 1,
            .parent_index = 0,
            .role = "button",
            .name = "transfers",
            .path = "taskbar/transfers",
            .semantic_id = "tray_transfers",
            .label = if (summary.active == 0) "Idle" else if (summary.all_paused) "Paused" else "Active",
            .box = .{ .x = transfers_box.x - bar.box.x, .y = transfers_box.y - bar.box.y, .width = transfers_box.width, .height = transfers_box.height },
            .global_box = .{ .x = transfers_box.x, .y = transfers_box.y, .width = transfers_box.width, .height = transfers_box.height },
            .visible = true,
            .is_disabled = false,
        });
    }

    if (bar.itemBox(.notifications)) |nbox| {
        try widgets.append(allocator, .{
            .id = widgets.items.len + 1,
            .parent_index = 0,
            .role = "button",
            .name = "notifications",
            .path = "taskbar/notifications",
            .semantic_id = "tray_notifications",
            .label = "Notifications",
            .box = .{ .x = nbox.x - bar.box.x, .y = nbox.y - bar.box.y, .width = nbox.width, .height = nbox.height },
            .global_box = .{ .x = nbox.x, .y = nbox.y, .width = nbox.width, .height = nbox.height },
            .visible = true,
            .is_disabled = false,
        });
    }

    if (bar.itemBox(.power)) |pbox| {
        try widgets.append(allocator, .{
            .id = widgets.items.len + 1,
            .parent_index = 0,
            .role = "button",
            .name = "power",
            .path = "taskbar/power",
            .semantic_id = "btn_Power",
            .label = "Power",
            .box = .{ .x = pbox.x - bar.box.x, .y = pbox.y - bar.box.y, .width = pbox.width, .height = pbox.height },
            .global_box = .{ .x = pbox.x, .y = pbox.y, .width = pbox.width, .height = pbox.height },
            .visible = true,
            .is_disabled = false,
        });
    }

    // App tray items
    if (server.tray) |_| {
        for (0..bar.appTrayCount()) |i| {
            const abox = bar.appTrayBox(i);
            const path_str = try std.fmt.allocPrint(allocator, "taskbar/tray/{d}", .{2 + i});
            const name_str = try std.fmt.allocPrint(allocator, "tray/{d}", .{2 + i});
            try widgets.append(allocator, .{
                .id = widgets.items.len + 1,
                .parent_index = 0,
                .role = "button",
                .name = name_str,
                .path = path_str,
                .box = .{ .x = abox.x - bar.box.x, .y = abox.y - bar.box.y, .width = abox.width, .height = abox.height },
                .global_box = .{ .x = abox.x, .y = abox.y, .width = abox.width, .height = abox.height },
                .visible = true,
                .is_disabled = false,
            });
        }
    }
}

pub fn buildWindowWidgetTree(
    server: *Server,
    toplevel: *Toplevel,
    widgets: *std.ArrayList(protocol.WidgetNodeData),
    allocator: std.mem.Allocator,
) !void {
    const origin = toplevel.frameWorld(0, 0);
    const ww = @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(toplevel.chrome_width)) * toplevel.worldScale())));
    const wh = @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(toplevel.chrome_height)) * toplevel.worldScale())));
    const is_visible = @import("../window_visibility.zig").visible(toplevel) and toplevel.in_world;
    const is_focused = (findFocusedToplevel(server) == toplevel);

    // 0: Window root
    const win_path = try std.fmt.allocPrint(allocator, "window/{d}", .{toplevel.id});
    const title_str = try allocator.dupe(u8, toplevel.title());
    try widgets.append(allocator, .{
        .id = 1,
        .parent_index = null,
        .role = "window",
        .name = "window",
        .path = win_path,
        .label = title_str,
        .box = .{ .x = 0, .y = 0, .width = toplevel.chrome_width, .height = toplevel.chrome_height },
        .global_box = .{ .x = @as(i32, @intFromFloat(@round(origin.x))), .y = @as(i32, @intFromFloat(@round(origin.y))), .width = ww, .height = wh },
        .visible = is_visible,
        .is_focused = is_focused,
        .is_disabled = false,
    });

    if (!toplevel.hasServerDecorations()) return;

    // 1: Titlebar
    const vertical = toplevel.verticalChrome();
    const band: chrome.Rect = if (vertical) toplevel.railLayout().bounds() else .{ .x = 0, .y = 0, .w = toplevel.chrome_width, .h = toplevel.titlebarHeight() };
    const start = toplevel.frameWorld(@floatFromInt(band.x), 0);
    const tbw: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(band.w)) * toplevel.worldScale()));
    const tbh: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(band.h)) * toplevel.worldScale()));
    const tb_path = try std.fmt.allocPrint(allocator, "window/{d}/titlebar", .{toplevel.id});
    try widgets.append(allocator, .{
        .id = 2,
        .parent_index = 0,
        .role = "titlebar",
        .name = "titlebar",
        .path = tb_path,
        .label = try allocator.dupe(u8, toplevel.title()),
        .box = .{ .x = band.x, .y = 0, .width = band.w, .height = band.h },
        .global_box = .{ .x = @as(i32, @intFromFloat(@round(start.x))), .y = @as(i32, @intFromFloat(@round(start.y))), .width = tbw, .height = tbh },
        .visible = is_visible,
        .is_focused = is_focused,
        .is_disabled = false,
    });

    // 2, 3, 4: Controls (close, maximize, minimize)
    const controls = [_]struct { name: []const u8, kind: chrome.ControlKind }{
        .{ .name = "close", .kind = .close },
        .{ .name = "maximize", .kind = .maximize },
        .{ .name = "minimize", .kind = .minimize },
    };

    if (toplevel.hasRail()) {
        const rail = @import("ui").widgets.title_rail;
        const layout = toplevel.railLayout();
        for (rail.actions) |action| {
            if (!layout.hasAction(action)) continue;
            const name = if (action == .maximize and toplevel.isMaximized()) "restore" else @tagName(action);
            try appendTabWidget(toplevel, widgets, allocator, name, name, rail.rect(layout.control(action)), is_visible, false, false);
        }
    }
    if (!vertical or chrome.border_controls) for (controls) |control| {
        const crect = if (chrome.border_controls) blk: {
            if (control.kind != .close) continue;
            break :blk toplevel.border_close.bounds orelse continue;
        } else chrome.controlRectFor(toplevel.chrome_width - toplevel.controlInsets().right, control.kind, toplevel.chromeMetrics());
        const cpt = toplevel.frameWorld(@floatFromInt(crect.x), @floatFromInt(crect.y));
        const cw = @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(crect.w)) * toplevel.worldScale())));
        const ch = @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(crect.h)) * toplevel.worldScale())));

        const c_path = try std.fmt.allocPrint(allocator, "window/{d}/{s}", .{ toplevel.id, control.name });
        const c_sem = try std.fmt.allocPrint(allocator, "btn_{s}", .{control.name});

        try widgets.append(allocator, .{
            .id = widgets.items.len + 1,
            .parent_index = 0,
            .role = "button",
            .name = control.name,
            .path = c_path,
            .semantic_id = c_sem,
            .label = control.name,
            .box = .{ .x = crect.x, .y = crect.y, .width = crect.w, .height = crect.h },
            .global_box = .{ .x = @as(i32, @intFromFloat(@round(cpt.x))), .y = @as(i32, @intFromFloat(@round(cpt.y))), .width = cw, .height = ch },
            .visible = is_visible,
            .is_disabled = false,
            .is_focused = is_focused,
        });
    };
    var tab_storage: [@import("ui").tab_strip.max_tabs]@import("../chrome_tabs.zig").Tab = undefined;
    const strip = toplevel.tabStrip(&tab_storage);
    if (strip.tabs.len > 0) {
        const geom = @import("../chrome_tabs.zig").geometry(toplevel.chrome_width - toplevel.controlInsets().right, toplevel.chromeDensity(), strip);
        for (strip.tabs[geom.first..][0..geom.count], 0..) |tab, i| {
            try appendTabWidget(toplevel, widgets, allocator, try std.fmt.allocPrint(allocator, "tab/{d}", .{tab.id}), tab.title, geom.tab(i), is_visible, tab.active, false);
            if (!geom.compact or (toplevel.rail.fly_id == tab.id and toplevel.rail.fly_box.w > 0)) {
                const close = if (geom.compact) @import("ui").widgets.title_rail.rect(toplevel.rail.fly_close) else geom.close(i);
                try appendTabWidget(toplevel, widgets, allocator, try std.fmt.allocPrint(allocator, "tab/{d}/close", .{tab.id}), "Close tab", close, is_visible, false, false);
            }
        }
        if (geom.leading) |rect| try appendTabWidget(toplevel, widgets, allocator, "tab_leading", "App menu", rect, is_visible, false, false);
        try appendTabWidget(toplevel, widgets, allocator, "tab_new", "New tab", geom.plus, is_visible, false, false);
        if (geom.previous) |rect| try appendTabWidget(toplevel, widgets, allocator, "tab_previous", "Previous tab", rect, is_visible, false, false);
        if (geom.next) |rect| try appendTabWidget(toplevel, widgets, allocator, "tab_next", "Next tab", rect, is_visible, false, false);
    }
}

pub fn appendTabWidget(top: *Toplevel, widgets: *std.ArrayList(protocol.WidgetNodeData), a: std.mem.Allocator, name: []const u8, label: []const u8, rect: @import("ui").widgets.button.Rect, visible: bool, selected: bool, disabled: bool) !void {
    const point = top.frameWorld(rect.x, rect.y);
    try widgets.append(a, .{
        .id = widgets.items.len + 1,
        .parent_index = 1,
        .role = "button",
        .name = name,
        .path = try std.fmt.allocPrint(a, "window/{d}/{s}", .{ top.id, name }),
        .label = try a.dupe(u8, label),
        .box = .{ .x = @intFromFloat(@round(rect.x)), .y = @intFromFloat(@round(rect.y)), .width = @intFromFloat(@round(rect.w)), .height = @intFromFloat(@round(rect.h)) },
        .global_box = .{ .x = @intFromFloat(@round(point.x)), .y = @intFromFloat(@round(point.y)), .width = @intFromFloat(@round(rect.w * top.worldScale())), .height = @intFromFloat(@round(rect.h * top.worldScale())) },
        .visible = visible,
        .is_focused = selected,
        .is_disabled = disabled,
    });
}

pub fn findVirtualWidgetNode(
    server: *Server,
    path: []const u8,
    allocator: std.mem.Allocator,
) !?protocol.WidgetNodeData {
    const is_tb = std.mem.eql(u8, path, "taskbar") or std.mem.startsWith(u8, path, "taskbar/") or
        std.mem.startsWith(u8, path, "tray/") or std.mem.eql(u8, path, "start");
    if (is_tb) {
        var taskbar: ?*Taskbar = if (server.getDefaultOutput()) |out| out.taskbar else null;
        if (taskbar == null) {
            var iterator = server.outputs.iterator(.forward);
            while (iterator.next()) |out| {
                if (out.taskbar) |taskbar_value| {
                    taskbar = taskbar_value;
                    break;
                }
            }
        }
        const bar = taskbar orelse return null;
        var widgets = std.ArrayList(protocol.WidgetNodeData).empty;
        defer widgets.deinit(allocator);
        try buildTaskbarWidgetTree(server, bar, &widgets, allocator);

        if (std.mem.eql(u8, path, "taskbar")) return widgets.items[0];
        const subpath = if (std.mem.startsWith(u8, path, "taskbar/"))
            path["taskbar/".len..]
        else
            path;
        for (widgets.items) |w| {
            if (w.path) |widget_path| {
                if (std.mem.eql(u8, widget_path, path)) return w;
            }
            if (w.name) |widget_name| {
                if (std.mem.eql(u8, widget_name, subpath)) return w;
            }
        }
        // Aliases
        if (std.mem.eql(u8, subpath, "start_button") or std.mem.eql(u8, subpath, "start")) {
            for (widgets.items) |w| {
                if (w.name != null and std.mem.eql(u8, w.name.?, "start")) return w;
            }
        }
        if (std.mem.eql(u8, subpath, "tray/volume") or std.mem.eql(u8, subpath, "tray/0")) {
            for (widgets.items) |w| {
                if (w.name != null and std.mem.eql(u8, w.name.?, "tray/0")) return w;
            }
        }
        if (std.mem.eql(u8, subpath, "tray/network") or std.mem.eql(u8, subpath, "tray/wifi") or std.mem.eql(u8, subpath, "tray/1")) {
            for (widgets.items) |w| {
                if (w.name != null and std.mem.eql(u8, w.name.?, "tray/1")) return w;
            }
        }
        return null;
    }

    if (std.mem.startsWith(u8, path, "window/") or std.mem.eql(u8, path, "window")) {
        var target_tl: ?*Toplevel = null;
        var control_str: ?[]const u8 = null;
        if (std.mem.startsWith(u8, path, "window/")) {
            const rest = path["window/".len..];
            if (std.mem.indexOfScalar(u8, rest, '/')) |slash_idx| {
                const id_str = rest[0..slash_idx];
                control_str = rest[slash_idx + 1 ..];
                if (std.fmt.parseInt(u64, id_str, 10)) |id| {
                    target_tl = findToplevelById(server, id);
                } else |_| return null;
            } else {
                if (std.fmt.parseInt(u64, rest, 10)) |id| {
                    target_tl = findToplevelById(server, id);
                } else |_| {
                    target_tl = findFocusedToplevel(server) orelse server.world.toplevels.first();
                    control_str = rest;
                }
            }
        } else {
            target_tl = findFocusedToplevel(server) orelse server.world.toplevels.first();
        }

        const toplevel = target_tl orelse return null;
        var widgets = std.ArrayList(protocol.WidgetNodeData).empty;
        defer widgets.deinit(allocator);
        try buildWindowWidgetTree(server, toplevel, &widgets, allocator);

        if (control_str) |cname| {
            for (widgets.items) |w| {
                if (w.name) |widget_name| {
                    if (std.mem.eql(u8, widget_name, cname)) return w;
                }
            }
            return null;
        } else {
            return widgets.items[0];
        }
    }

    return null;
}

pub fn findWidgetNode(
    server: *Server,
    path: []const u8,
    allocator: std.mem.Allocator,
) !?protocol.WidgetNodeData {
    if (isCapturePickerPath(path)) {
        const picker = &server.screenshot_selector;
        const box = capturePickerBox(picker) orelse return null;
        return capturePickerNode(picker, box, path, allocator);
    }
    if (isCalendarPath(path)) {
        const cal = server.input.open_calendar orelse return null;
        return calendarNode(cal, path, allocator);
    }

    if (std.mem.eql(u8, path, "taskbar") or std.mem.startsWith(u8, path, "taskbar/") or
        std.mem.startsWith(u8, path, "tray/") or std.mem.eql(u8, path, "start") or
        std.mem.eql(u8, path, "window") or std.mem.startsWith(u8, path, "window/"))
    {
        return findVirtualWidgetNode(server, path, allocator);
    }

    const def_out = server.getDefaultOutput() orelse return null;

    if (std.mem.indexOfScalar(u8, path, '/')) |slash_idx| {
        const prefix = path[0..slash_idx];
        const subpath = path[slash_idx + 1 ..];

        for (panel_registry) |entry| {
            if (std.mem.eql(u8, entry.name, prefix)) {
                const resolved = entry.resolve(def_out) orelse return null;
                var widgets = std.ArrayList(protocol.WidgetNodeData).empty;
                defer widgets.deinit(allocator);
                try resolved.walk(&widgets, allocator, entry.name);

                return findWidgetInNodes(widgets.items, path, subpath);
            }
        }
        return null;
    } else {
        // Path has no slash. Check if path is a known panel name.
        for (panel_registry) |entry| {
            if (std.mem.eql(u8, entry.name, path)) {
                const resolved = entry.resolve(def_out) orelse return null;
                var widgets = std.ArrayList(protocol.WidgetNodeData).empty;
                defer widgets.deinit(allocator);
                try resolved.walk(&widgets, allocator, entry.name);

                if (findWidgetInNodes(widgets.items, path, path)) |matched| {
                    return matched;
                }
                if (widgets.items.len > 0) {
                    var root_node = widgets.items[0];
                    root_node.path = path;
                    root_node.name = path;
                    return root_node;
                }
                return null;
            }
        }

        // Otherwise search all currently open panels
        for (panel_registry) |entry| {
            if (entry.resolve(def_out)) |resolved| {
                var widgets = std.ArrayList(protocol.WidgetNodeData).empty;
                defer widgets.deinit(allocator);
                try resolved.walk(&widgets, allocator, entry.name);

                if (findWidgetInNodes(widgets.items, path, path)) |matched| {
                    return matched;
                }
            }
        }

        // Also search taskbar virtual widgets
        if (def_out.taskbar) |bar| {
            var widgets = std.ArrayList(protocol.WidgetNodeData).empty;
            defer widgets.deinit(allocator);
            if (buildTaskbarWidgetTree(server, bar, &widgets, allocator)) |_| {
                if (findWidgetInNodes(widgets.items, path, path)) |matched| {
                    return matched;
                }
            } else |_| {}
        }

        return null;
    }
}

pub fn resolveWidget(
    server: *Server,
    path: []const u8,
    allocator: std.mem.Allocator,
) !ResolveWidgetOutcome {
    if (isCapturePickerPath(path)) {
        const picker = &server.screenshot_selector;
        const box = capturePickerBox(picker) orelse return .panel_not_open;
        const node = try capturePickerNode(picker, box, path, allocator) orelse return .not_found;
        if (!node.visible) return .not_visible;
        if (node.is_disabled) return .disabled;
        return .{ .ok = node };
    }
    if (isCalendarPath(path)) {
        const cal = server.input.open_calendar orelse return .panel_not_open;
        const node = try calendarNode(cal, path, allocator) orelse return .not_found;
        if (!node.visible) return .not_visible;
        return .{ .ok = node };
    }

    if (std.mem.eql(u8, path, "taskbar") or std.mem.startsWith(u8, path, "taskbar/") or
        std.mem.startsWith(u8, path, "tray/") or std.mem.eql(u8, path, "start") or
        std.mem.eql(u8, path, "window") or std.mem.startsWith(u8, path, "window/"))
    {
        const def_out = server.getDefaultOutput();
        if (std.mem.startsWith(u8, path, "taskbar") or std.mem.startsWith(u8, path, "tray/") or std.mem.eql(u8, path, "start")) {
            if (def_out == null or def_out.?.taskbar == null) return .panel_not_open;
        }
        const node_opt = try findVirtualWidgetNode(server, path, allocator);
        const node = node_opt orelse return .not_found;
        if (!node.visible) return .not_visible;
        if (node.is_disabled) return .disabled;
        return .{ .ok = node };
    }

    const def_out = server.getDefaultOutput() orelse return .panel_not_open;

    if (std.mem.indexOfScalar(u8, path, '/')) |slash_idx| {
        const prefix = path[0..slash_idx];
        const subpath = path[slash_idx + 1 ..];

        for (panel_registry) |entry| {
            if (std.mem.eql(u8, entry.name, prefix)) {
                const resolved = entry.resolve(def_out) orelse return .panel_not_open;
                var widgets = std.ArrayList(protocol.WidgetNodeData).empty;
                defer widgets.deinit(allocator);
                try resolved.walk(&widgets, allocator, entry.name);

                const matched = findWidgetInNodes(widgets.items, path, subpath) orelse return .not_found;
                if (!matched.visible or (resolved.popup_scale != null and matched.clipped)) return .not_visible;
                if (matched.is_disabled) return .disabled;
                return .{ .ok = matched };
            }
        }
        return .not_found;
    } else {
        // Path has no slash. Check if path is a known panel name.
        for (panel_registry) |entry| {
            if (std.mem.eql(u8, entry.name, path)) {
                const resolved = entry.resolve(def_out) orelse return .panel_not_open;
                var widgets = std.ArrayList(protocol.WidgetNodeData).empty;
                defer widgets.deinit(allocator);
                try resolved.walk(&widgets, allocator, entry.name);

                if (findWidgetInNodes(widgets.items, path, path)) |matched| {
                    if (!matched.visible or (resolved.popup_scale != null and matched.clipped)) return .not_visible;
                    if (matched.is_disabled) return .disabled;
                    return .{ .ok = matched };
                }
                if (widgets.items.len > 0) {
                    var root_node = widgets.items[0];
                    root_node.path = path;
                    root_node.name = path;
                    if (!root_node.visible) return .not_visible;
                    if (root_node.is_disabled) return .disabled;
                    return .{ .ok = root_node };
                }
                return .not_found;
            }
        }

        // Otherwise search all currently open panels
        for (panel_registry) |entry| {
            if (entry.resolve(def_out)) |resolved| {
                var widgets = std.ArrayList(protocol.WidgetNodeData).empty;
                defer widgets.deinit(allocator);
                try resolved.walk(&widgets, allocator, entry.name);

                if (findWidgetInNodes(widgets.items, path, path)) |matched| {
                    if (!matched.visible or (resolved.popup_scale != null and matched.clipped)) return .not_visible;
                    if (matched.is_disabled) return .disabled;
                    return .{ .ok = matched };
                }
            }
        }

        // Also search taskbar virtual widgets
        if (def_out.taskbar) |bar| {
            var widgets = std.ArrayList(protocol.WidgetNodeData).empty;
            defer widgets.deinit(allocator);
            if (buildTaskbarWidgetTree(server, bar, &widgets, allocator)) |_| {
                if (findWidgetInNodes(widgets.items, path, path)) |matched| {
                    if (!matched.visible) return .not_visible;
                    if (matched.is_disabled) return .disabled;
                    return .{ .ok = matched };
                }
            } else |_| {}
        }

        return .not_found;
    }
}
