//! Expose the Wi-Fi popup's painted input targets, not a second layout.
const std = @import("std");
const ui = @import("ui");
const wifi = @import("../network/popup.zig");
const Popup = wifi.Popup;
const types = @import("../network/types.zig");
const protocol = @import("protocol.zig");
const Rect = ui.widgets.field.Rect;

pub const panel = "wifi_popup";

pub fn matches(path: []const u8) bool {
    return std.mem.eql(u8, path, panel) or std.mem.startsWith(u8, path, panel ++ "/");
}

fn overlaps(box: Rect, clip: Rect) bool {
    return clip.w > 0 and clip.h > 0 and box.x < clip.x + clip.w and
        box.x + box.w > clip.x and box.y < clip.y + clip.h and box.y + box.h > clip.y;
}

fn fits(box: Rect, clip: Rect) bool {
    return box.x >= clip.x and box.y >= clip.y and box.x + box.w <= clip.x + clip.w and box.y + box.h <= clip.y + clip.h;
}

const Placement = struct {
    x: i32 = 0,
    y: i32 = 0,
    factor: f32,
    stable: bool = false,

    fn init(popup: *Popup) Placement {
        var self: Placement = .{ .factor = popup.factor };
        const shown = popup.buffer_node.node.coords(&self.x, &self.y);
        // During a projection reveal, the displayed geometry does not yet
        // match the natural hit boxes below. Do not send clicks to them.
        self.stable = shown and popup.buffer_node.node.visible() and
            (!popup.projector.on() or (popup.projector.reveal == null and
                popup.projector.shown[2] == popup.panel_box.width and popup.projector.shown[3] == popup.panel_box.height));
        return self;
    }

    fn local(self: Placement, box: Rect) protocol.RectData {
        const left = pixel(box.x * self.factor);
        const top = pixel(box.y * self.factor);
        return .{ .x = left, .y = top, .width = pixel((box.x + box.w) * self.factor) - left, .height = pixel((box.y + box.h) * self.factor) - top };
    }

    fn global(self: Placement, local_box: protocol.RectData) protocol.RectData {
        var box = local_box;
        box.x += self.x;
        box.y += self.y;
        return box;
    }
};

fn pixel(value: f32) i32 {
    return @intFromFloat(@round(value));
}

fn identity(popup: *Popup, hit: wifi.Hit, allocator: std.mem.Allocator) !?[]const u8 {
    return switch (hit.focus) {
        .row => blk: {
            const manager = popup.manager() orelse return null;
            if (hit.index >= manager.count) return null;
            const net = &manager.networks[hit.index];
            break :blk try types.networkWidgetId(allocator, net.ssid.slice(), net.security);
        },
        .security_option => switch (hit.index) {
            0 => "security_personal",
            1 => "security_sae",
            2 => "security_open",
            else => null,
        },
        else => @tagName(hit.focus),
    };
}

fn nodeForHit(
    popup: *Popup,
    placement: Placement,
    index: usize,
    allocator: std.mem.Allocator,
) !?protocol.WidgetNodeData {
    const hit = popup.hits[index];
    const name = try identity(popup, hit, allocator) orelse return null;
    const box = placement.local(hit.box);
    const in_list = hit.focus != .toggle and hit.focus != .settings;
    const clip = hit.reveal orelse popup.viewportClip();
    const visible = box.width > 0 and box.height > 0 and placement.stable and (!in_list or overlaps(hit.box, clip));
    const backend = popup.manager();
    return .{
        .id = index + 3,
        .parent_index = if (in_list) 1 else 0,
        .role = switch (hit.focus) {
            .row => "row",
            .ssid, .password => "text_input",
            .autojoin => "checkbox",
            .toggle => "toggle",
            else => "button",
        },
        .name = name,
        .path = try std.fmt.allocPrint(allocator, panel ++ "/{s}", .{name}),
        .semantic_id = name,
        .box = box,
        .global_box = placement.global(box),
        .visible = visible,
        .clipped = !visible or (in_list and !fits(hit.box, clip)),
        .is_disabled = switch (hit.focus) {
            .toggle => if (backend) |found| !found.available or !found.hardware or found.busy else true,
            .settings, .cancel => false,
            else => !popup.canUse(),
        },
        .is_focused = popup.focused(hit.focus, hit.index),
        .on = if (hit.focus == .toggle) (if (backend) |found| found.enabled else false) else null,
        .checked = if (hit.focus == .autojoin) popup.autojoin else null,
    };
}

pub fn build(popup: *Popup, nodes: *std.ArrayList(protocol.WidgetNodeData), allocator: std.mem.Allocator) !void {
    const placement = Placement.init(popup);
    const root: protocol.RectData = .{ .x = 0, .y = 0, .width = popup.panel_box.width, .height = popup.panel_box.height };
    try nodes.append(allocator, .{
        .id = 1,
        .name = panel,
        .path = panel,
        .role = "panel",
        .box = root,
        .global_box = placement.global(root),
        .visible = placement.stable,
    });
    const viewport = placement.local(popup.viewportClip());
    try nodes.append(allocator, .{
        .id = 2,
        .parent_index = 0,
        .name = "networks",
        .path = panel ++ "/networks",
        .semantic_id = "networks",
        .role = "scroll_container",
        .box = viewport,
        .global_box = placement.global(viewport),
        .visible = placement.stable and viewport.height > 0,
        .scroll_offset = popup.scroll * popup.factor,
        .content_size = popup.content_height * popup.factor,
    });
    for (0..popup.hit_count) |index| {
        if (try nodeForHit(popup, placement, index, allocator)) |node| try nodes.append(allocator, node);
    }
}

pub fn find(popup: *Popup, path: []const u8, allocator: std.mem.Allocator) !?protocol.WidgetNodeData {
    const placement = Placement.init(popup);
    var found: ?protocol.WidgetNodeData = null;
    for (0..popup.hit_count) |index| {
        var node = try nodeForHit(popup, placement, index, allocator) orelse continue;
        if (!std.mem.eql(u8, node.path.?, path)) continue;
        if (found != null) return null;
        if (node.visible and !node.clipped) {
            // Reject an obscured or overlapping target rather than letting
            // click_widget press the control that happened to cover it.
            const box = node.global_box.?;
            const x = @round(@as(f64, @floatFromInt(box.x)) + @as(f64, @floatFromInt(box.width)) / 2);
            const y = @round(@as(f64, @floatFromInt(box.y)) + @as(f64, @floatFromInt(box.height)) / 2);
            node.clipped = switch (@import("../scene_data.zig").hitTest(popup.output.server, x, y)) {
                .wifi_popup => |pick| pick.popup != popup or popup.hit(@floatCast(pick.sx / popup.factor), @floatCast(pick.sy / popup.factor)) != index,
                else => true,
            };
        }
        found = node;
    }
    return found;
}
