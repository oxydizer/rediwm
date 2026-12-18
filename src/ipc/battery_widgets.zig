//! Inspect Battery's settled panel and the rectangles used by real pointer input.
const std = @import("std");
const battery = @import("../battery_popup.zig");
const Profile = @import("../power_profiles.zig").Profile;
const Widget = @import("protocol.zig").WidgetNodeData;

pub fn isPath(path: []const u8) bool {
    return std.mem.eql(u8, path, "battery_popup") or std.mem.startsWith(u8, path, "battery_popup/");
}

pub fn build(popup: *const battery.Popup, widgets: *std.ArrayList(Widget), allocator: std.mem.Allocator) !void {
    const box = popup.panel_box;
    const now = @import("ui").anim.nowMs();
    const settled = if (popup.projector.on()) popup.projector.settled(now) else popup.slide.settled(now);
    const visible = box.width > 0 and box.height > 0 and popup.buffer_node.node.visible() and settled;
    try widgets.append(allocator, .{
        .id = 1,
        .role = "panel",
        .name = "battery_popup",
        .path = "battery_popup",
        .box = .{ .x = 0, .y = 0, .width = box.width, .height = box.height },
        .global_box = .{ .x = box.x, .y = box.y, .width = box.width, .height = box.height },
        .visible = visible,
    });
    const manager = popup.output.server.power_profiles orelse return;
    if (!manager.isAvailable()) return;
    for (std.meta.tags(Profile), 0..) |profile, index| {
        const rect = battery.profileRect(index);
        const left: i32 = @intFromFloat(@round(rect.x * popup.factor));
        const top: i32 = @intFromFloat(@round(rect.y * popup.factor));
        const right: i32 = @intFromFloat(@round((rect.x + rect.w) * popup.factor));
        const bottom: i32 = @intFromFloat(@round((rect.y + rect.h) * popup.factor));
        const name = profile.wireName();
        try widgets.append(allocator, .{
            .id = index + 2,
            .parent_index = 0,
            .role = "button",
            .name = name,
            .path = try std.fmt.allocPrint(allocator, "battery_popup/{s}", .{name}),
            .semantic_id = name,
            .box = .{ .x = left, .y = top, .width = right - left, .height = bottom - top },
            .global_box = .{ .x = box.x + left, .y = box.y + top, .width = right - left, .height = bottom - top },
            .visible = visible and right > left and bottom > top,
            .is_disabled = !manager.supports(profile),
            .is_focused = popup.focused == index,
            .checked = manager.active == profile,
        });
    }
}

pub fn find(popup: *const battery.Popup, path: []const u8, allocator: std.mem.Allocator) !?Widget {
    var widgets = std.ArrayList(Widget).empty;
    defer widgets.deinit(allocator);
    try build(popup, &widgets, allocator);
    for (widgets.items) |node| {
        if (std.mem.eql(u8, node.path.?, path)) return node;
    }
    return null;
}
