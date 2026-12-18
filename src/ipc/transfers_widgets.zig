//! The Transfers popup's live paint/hit map, scoped by action and job ID.
const std = @import("std");
const transfers = @import("../transfers/popup.zig");
const protocol = @import("protocol.zig");
const Widget = protocol.WidgetNodeData;
const Rect = @import("ui").widgets.field.Rect;

const panel = "transfers_popup";

pub fn isPath(path: []const u8) bool {
    return std.mem.eql(u8, path, panel) or std.mem.startsWith(u8, path, panel ++ "/");
}

fn scaled(rect: Rect, factor: f32) protocol.RectData {
    const left: i32 = @intFromFloat(@round(rect.x * factor));
    const top: i32 = @intFromFloat(@round(rect.y * factor));
    const right: i32 = @intFromFloat(@round((rect.x + rect.w) * factor));
    const bottom: i32 = @intFromFloat(@round((rect.y + rect.h) * factor));
    return .{ .x = left, .y = top, .width = right - left, .height = bottom - top };
}

pub fn build(popup: *transfers.Popup, widgets: *std.ArrayList(Widget), allocator: std.mem.Allocator) !void {
    const bounds = popup.panel_box;
    const now = @import("ui").anim.nowMs();
    const settled = if (popup.projector.on()) popup.projector.settled(now) else popup.slide.settled(now);
    const visible = bounds.width > 0 and bounds.height > 0 and popup.buffer_node.node.visible() and settled;
    try widgets.append(allocator, .{
        .id = 1,
        .role = "panel",
        .name = panel,
        .path = panel,
        .box = .{ .x = 0, .y = 0, .width = bounds.width, .height = bounds.height },
        .global_box = .{ .x = bounds.x, .y = bounds.y, .width = bounds.width, .height = bounds.height },
        .visible = visible,
    });
    const clip = popup.listClip();
    const viewport = scaled(clip, popup.factor);
    try widgets.append(allocator, .{
        .id = 2,
        .parent_index = 0,
        .role = "scroll_container",
        .name = "jobs",
        .path = panel ++ "/jobs",
        .box = viewport,
        .global_box = .{ .x = bounds.x + viewport.x, .y = bounds.y + viewport.y, .width = viewport.width, .height = viewport.height },
        .visible = visible and viewport.width > 0 and viewport.height > 0,
    });
    for (popup.hits[0..popup.hit_count], 0..) |hit, index| {
        const fixed = transfers.Popup.fixed(hit.focus);
        const name = if (fixed) @tagName(hit.focus) else try std.fmt.allocPrint(allocator, "{s}_{d}", .{ @tagName(hit.focus), hit.id });
        const box = scaled(hit.box, popup.factor);
        const intersects = fixed or (hit.box.y < clip.y + clip.h and hit.box.y + hit.box.h > clip.y);
        const clipped = !fixed and (hit.box.y < clip.y or hit.box.y + hit.box.h > clip.y + clip.h);
        try widgets.append(allocator, .{
            .id = index + 3,
            .parent_index = if (fixed) 0 else 1,
            .role = if (hit.focus == .row or hit.focus == .done_row) "row" else "button",
            .name = name,
            .path = try std.fmt.allocPrint(allocator, "{s}/{s}{s}", .{ panel, if (fixed) "" else "jobs/", name }),
            .semantic_id = name,
            .box = box,
            .global_box = .{ .x = bounds.x + box.x, .y = bounds.y + box.y, .width = box.width, .height = box.height },
            .visible = visible and intersects and box.width > 0 and box.height > 0,
            .clipped = clipped,
            .is_focused = popup.focus == hit.focus and popup.focus_id == hit.id,
        });
    }
}

pub fn find(popup: *transfers.Popup, path: []const u8, allocator: std.mem.Allocator) !?Widget {
    var widgets = std.ArrayList(Widget).empty;
    defer widgets.deinit(allocator);
    try build(popup, &widgets, allocator);
    var result: ?Widget = null;
    for (widgets.items) |node| {
        if (!std.mem.eql(u8, node.path.?, path)) continue;
        if (result != null) return null;
        result = node;
    }
    return result;
}
