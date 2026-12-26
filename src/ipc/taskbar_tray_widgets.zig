const DesktopMode = @import("config").loader.DesktopMode;
const std = @import("std");
const Server = @import("../Server.zig");
const protocol = @import("protocol.zig");
const Taskbar = @import("../Taskbar.zig");

pub fn append(
    server: *Server,
    bar: *Taskbar,
    widgets: *std.ArrayList(protocol.WidgetNodeData),
    allocator: std.mem.Allocator,
) !void {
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
        try appendModes(server, bar, widgets, allocator);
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

fn appendModes(
    server: *Server,
    bar: *Taskbar,
    widgets: *std.ArrayList(protocol.WidgetNodeData),
    allocator: std.mem.Allocator,
) !void {
    inline for (@typeInfo(DesktopMode).@"enum".field_names) |name| {
        if (server.input.window_menu.desktopModeBox(bar, @field(DesktopMode, name))) |box| {
            try widgets.append(allocator, .{
                .id = widgets.items.len + 1,
                .parent_index = 0,
                .role = "row",
                .name = "desktop_mode/" ++ name,
                .path = "taskbar/desktop_mode/" ++ name,
                .semantic_id = "desktop_mode_" ++ name,
                .box = .{ .x = box.x - bar.box.x, .y = box.y - bar.box.y, .width = box.width, .height = box.height },
                .global_box = .{ .x = box.x, .y = box.y, .width = box.width, .height = box.height },
                .visible = true,
                .is_disabled = false,
            });
        }
    }
}
