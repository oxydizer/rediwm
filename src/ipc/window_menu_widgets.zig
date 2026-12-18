//! Inspect taskbar window actions without changing the menu's input path.
const std = @import("std");
const Menu = @import("../taskbar/window_menu.zig").Menu;
const protocol = @import("protocol.zig");

pub const panel = "taskbar_window_menu";

pub fn matchesPath(path: []const u8) bool {
    return std.mem.startsWith(u8, path, panel ++ "/");
}

pub fn isOpen(menu: *const Menu) bool {
    return menu.node != null and menu.bar != null and menu.target != null;
}

pub fn build(menu: *const Menu, widgets: *std.ArrayList(protocol.WidgetNodeData), allocator: std.mem.Allocator) !void {
    const box = menu.box;
    try widgets.append(allocator, .{
        .id = 1,
        .role = "panel",
        .name = panel,
        .path = panel,
        .global_box = .{ .x = box.x, .y = box.y, .width = box.width, .height = box.height },
        .box = .{ .x = 0, .y = 0, .width = box.width, .height = box.height },
    });
    for (menu.actions()[menu.first_row..][0..menu.visible_rows], menu.first_row..) |action, index| {
        const row = menu.rowBox(index);
        const name = @tagName(action);
        try widgets.append(allocator, .{
            .id = index + 2,
            .parent_index = 0,
            .role = "menu_item",
            .name = name,
            .path = try std.fmt.allocPrint(allocator, panel ++ "/{s}", .{name}),
            .semantic_id = name,
            .global_box = .{ .x = box.x + row.x, .y = box.y + row.y, .width = row.width, .height = row.height },
            .box = .{ .x = row.x, .y = row.y, .width = row.width, .height = row.height },
            .visible = row.width > 0 and row.height > 0,
            .checked = if (action == .always_on_top) @import("../window_stacking.zig").alwaysOnTop(menu.target.?) else null,
            .is_focused = menu.selected == index,
        });
    }
}

pub fn node(menu: *const Menu, path: []const u8, allocator: std.mem.Allocator) !?protocol.WidgetNodeData {
    var widgets: std.ArrayList(protocol.WidgetNodeData) = .empty;
    defer widgets.deinit(allocator);
    try build(menu, &widgets, allocator);
    for (widgets.items) |widget| {
        if (std.mem.eql(u8, widget.path.?, path)) return widget;
    }
    return null;
}
