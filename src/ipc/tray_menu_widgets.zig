//! The open StatusNotifier menu: inspect the page used by painting and input.
const std = @import("std");
const Tray = @import("../tray.zig").Tray;
const Widget = @import("protocol.zig").WidgetNodeData;
const Rect = @import("protocol.zig").RectData;

pub fn isPath(path: []const u8) bool {
    return std.mem.eql(u8, path, "tray_menu") or std.mem.startsWith(u8, path, "tray_menu/");
}

pub fn build(tray: *const Tray, widgets: *std.ArrayList(Widget), allocator: std.mem.Allocator) !void {
    const bounds = tray.menu_box;
    const visible = tray.menu_node != null and bounds.width > 0 and bounds.height > 0;
    try widgets.append(allocator, .{
        .id = 1,
        .role = "menu",
        .name = "tray_menu",
        .path = "tray_menu",
        .box = .{ .x = 0, .y = 0, .width = bounds.width, .height = bounds.height },
        .global_box = .{ .x = bounds.x, .y = bounds.y, .width = bounds.width, .height = bounds.height },
        .visible = visible,
    });
    // The current page is the same snapshot used for pointer hit-testing.
    const page = &tray.page;
    for (tray.rows.items[page.first..page.end()], 0..) |row, index| {
        const box = page.rowBox(index, bounds.width);
        const local: Rect = .{
            .x = @intFromFloat(box.x),
            .y = @intFromFloat(box.y),
            .width = @intFromFloat(box.w),
            .height = @intFromFloat(box.h),
        };
        const name = if (row.id == -1) "back" else try std.fmt.allocPrint(allocator, "item_{d}", .{row.id});
        try widgets.append(allocator, .{
            .id = index + 2,
            .parent_index = 0,
            .role = "menu_item",
            .name = name,
            .path = try std.fmt.allocPrint(allocator, "tray_menu/{s}", .{name}),
            .semantic_id = name,
            .global_box = .{
                .x = bounds.x + local.x,
                .y = bounds.y + local.y,
                .width = local.width,
                .height = local.height,
            },
            .box = local,
            .visible = visible and local.width > 0 and local.height > 0,
            .is_disabled = !row.enabled,
            .is_focused = tray.selected == page.first + index,
            .checked = if (row.toggle) row.checked else null,
        });
    }
}

pub fn find(tray: *const Tray, path: []const u8, allocator: std.mem.Allocator) !?Widget {
    var widgets = std.ArrayList(Widget).empty;
    defer widgets.deinit(allocator);
    try build(tray, &widgets, allocator);
    var result: ?Widget = null;
    for (widgets.items) |node| {
        if (!std.mem.eql(u8, node.path.?, path)) continue;
        if (result != null) return null;
        result = node;
    }
    return result;
}
