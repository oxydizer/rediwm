//! Widget-tree view of the Dock context menu, backed by its live hit rows.
const std = @import("std");
const protocol = @import("protocol.zig");

pub fn matches(path: []const u8) bool {
    return std.mem.eql(u8, path, "dock_menu") or std.mem.startsWith(u8, path, "dock_menu/");
}

const WindowMenu = @import("../taskbar/window_menu.zig").Menu;

pub fn build(menu: *const WindowMenu, nodes: *std.ArrayList(protocol.WidgetNodeData), allocator: std.mem.Allocator) !void {
    try nodes.append(allocator, .{
        .id = 1,
        .role = "menu",
        .name = "dock_menu",
        .path = "dock_menu",
        .box = .{ .x = 0, .y = 0, .width = menu.box.width, .height = menu.box.height },
        .global_box = .{ .x = menu.box.x, .y = menu.box.y, .width = menu.box.width, .height = menu.box.height },
        .visible = true,
    });
    for (0..menu.row_count) |index| {
        const row = menu.dockAction(index);
        try nodes.append(allocator, .{
            .id = index + 2,
            .parent_index = 0,
            .role = "menu_item",
            .name = row.name,
            .path = try std.fmt.allocPrint(allocator, "dock_menu/{s}", .{row.name}),
            .semantic_id = row.name,
            .box = .{ .x = row.box.x - menu.box.x, .y = row.box.y - menu.box.y, .width = row.box.width, .height = row.box.height },
            .global_box = .{ .x = row.box.x, .y = row.box.y, .width = row.box.width, .height = row.box.height },
            .visible = row.visible,
            .clipped = !row.visible,
            .selected = row.selected,
        });
    }
}

pub fn find(menu: *const WindowMenu, path: []const u8, allocator: std.mem.Allocator) !?protocol.WidgetNodeData {
    var nodes: std.ArrayList(protocol.WidgetNodeData) = .empty;
    defer nodes.deinit(allocator);
    try build(menu, &nodes, allocator);
    for (nodes.items[1..]) |node| {
        if (std.mem.eql(u8, node.path.?, path)) return node;
    }
    return null;
}
