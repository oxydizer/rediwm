//! Read-only inspection of the native scene and the real taskbar layout.
const std = @import("std");
const c = @import("native_scene");
const p = @import("ipc/protocol.zig");
const Host = @import("native_desktop.zig").Host;
const A = std.mem.Allocator;
const Server = c.struct_server;

fn headName(head: *const c.struct_output_head) []const u8 {
    return std.mem.sliceTo(&head.mode.name, 0);
}

// Recheck the actual interactive leaf before and after the pointer warp.
pub fn taskbarTarget(host: *Host, scene: *Server, a: A, x: i32, y: i32) !?[]const u8 {
    if (scene.head_count == 0 or host.bar.activeMenu() != .none) return null;
    const fixed_x = std.math.cast(c.wl_fixed_t, @as(i64, x) * 256) orelse return error.InvalidCoordinates;
    const fixed_y = std.math.cast(c.wl_fixed_t, @as(i64, y) * 256) orelse return error.InvalidCoordinates;
    var sx: c.wl_fixed_t = 0;
    var sy: c.wl_fixed_t = 0;
    const view = c.scene_view_at(scene, fixed_x, fixed_y, &sx, &sy) orelse return null;
    if (c.desktop_scene_hit_kind(scene, view) != c.DESKTOP_HIT_PANEL) return null;
    const Bar = @import("taskbar/native.zig");
    const primary = scene.heads[0].box;
    const id = @import("taskbar/native_bar_input.zig").targetAt(&host.bar, @floatFromInt(@as(i64, x) - primary.x), @floatFromInt(@as(i64, y) - primary.y));
    return switch (id) {
        0 => null,
        Bar.start_id => "taskbar/start",
        Bar.notice_id => "taskbar/notifications",
        Bar.power_id => "taskbar/power",
        Bar.clock_id => "taskbar/clock",
        Bar.volume_id => "taskbar/tray/0",
        Bar.battery_id => "taskbar/battery",
        Bar.wifi_id => "taskbar/tray/1",
        Bar.wired_id => "taskbar/wired",
        Bar.source_id => "taskbar/input_source",
        Bar.transfer_id => "taskbar/transfers",
        Bar.workspace_id => "taskbar/workspaces",
        Bar.capture_id, Bar.capture_folder_id, Bar.capture_dismiss_id => null,
        else => try std.fmt.allocPrint(a, "taskbar/window/{d}", .{id}),
    };
}

const Node = c.struct_rediwm_node;
fn traverse(a: A, rows: *std.ArrayList(p.SceneNodeData), node: *Node, depth: u32, max_depth: u32, total: *usize) !void {
    // A hard bound prevents pathological client-created trees from making
    // compositor IPC recurse or allocate without limit.
    if (depth > 64 or total.* >= 4096) return error.SceneTooLarge;
    total.* += 1;
    const id = total.*;
    var children: usize = 0;
    var bounds: ?p.RectData = null;
    const kind: []const u8 = switch (node.type) {
        c.REDIWM_NODE_TREE => blk: {
            const tree: *c.struct_rediwm_tree = @ptrCast(@alignCast(node));
            var link: *c.struct_wl_list = tree.children.next;
            while (link != &tree.children) : (link = link.next) children += 1;
            break :blk "tree";
        },
        c.REDIWM_NODE_RECT => blk: {
            const r: *c.struct_rediwm_rect = @ptrCast(@alignCast(node));
            bounds = .{ .x = node.x, .y = node.y, .width = r.width, .height = r.height };
            break :blk "rect";
        },
        c.REDIWM_NODE_BUFFER => blk: {
            const b: *c.struct_rediwm_buffer = @ptrCast(@alignCast(node));
            bounds = .{ .x = node.x, .y = node.y, .width = if (b.dst_width > 0) b.dst_width else b.buffer_width, .height = if (b.dst_height > 0) b.dst_height else b.buffer_height };
            break :blk "buffer";
        },
        else => return error.Unsupported,
    };
    if (depth <= max_depth) try rows.append(a, .{ .id = id, .role = if (depth == 0) "root" else "node", .node_type = kind, .enabled = node.enabled, .x = node.x, .y = node.y, .box = bounds, .children_count = children });
    if (node.type == c.REDIWM_NODE_TREE) {
        const tree: *c.struct_rediwm_tree = @ptrCast(@alignCast(node));
        var link: *c.struct_wl_list = tree.children.next;
        while (link != &tree.children) : (link = link.next) {
            const child: *Node = @fieldParentPtr("link", link);
            try traverse(a, rows, child, depth + 1, max_depth, total);
        }
    }
}

pub fn sceneTree(scene: *Server, a: A, depth: ?u32) !p.SceneTreeResult {
    const tree = scene.scene orelse return error.Unavailable;
    var rows: std.ArrayList(p.SceneNodeData) = .empty;
    var total: usize = 0;
    try traverse(a, &rows, &tree.*.tree.node, 0, depth orelse 8, &total);
    return .{ .nodes = try rows.toOwnedSlice(a), .total_nodes = total };
}

pub fn windowRuleList(host: *Host) []const @import("config").window_rules.WindowRule {
    return if (host.preferences) |*prefs| prefs.window_rules else &.{};
}

pub fn mappedWindow(scene: *Server, id: u64) ?*c.struct_surface {
    var surfaces = @import("native_resource.zig").Surfaces.init(&scene.surfaces);
    while (surfaces.next()) |surface| {
        if (surface.map_id == id and @import("native_seat_windows.zig").presentAny(surface)) return surface;
    }
    return null;
}

pub fn windowRules(host: *Host, scene: *Server, a: A, id: u64) !p.Response {
    const s = mappedWindow(scene, id) orelse return .{ .err = try std.fmt.allocPrint(a, "UnknownWindow: {d}", .{id}) };
    // The native resolver is currently XDG-only. Do not pretend Xwayland
    // matches were applied or open-only properties were honored.
    if (s.top == null or s.xwayland) return error.Unsupported;
    const rules = @import("config").window_rules;
    const resolved = rules.resolve(windowRuleList(host), .{
        .app_id = if (s.app_id != null) std.mem.span(s.app_id) else "",
        .title = if (s.title != null) std.mem.span(s.title) else "",
        .dialog = s.owner != null,
    });
    var matched: std.ArrayList(u32) = .empty;
    var iter = resolved.matched_rules.iterator(.{});
    while (iter.next()) |idx| try matched.append(a, @intCast(idx + 1));
    const flags = s.window_rules;
    const pin_override = @import("native_window_rules.zig").hasPinOverride(s);
    return .{
        .ok = .{
            .window_rules = .{
                .window_id = id,
                .matched_rules = try matched.toOwnedSlice(a),
                // Clint has no open rule snapshot or open rule application.
                .open = .{},
                .live = .{
                    .floating = if (flags & c.DESKTOP_RULE_FLOAT != 0) true else if (flags & c.DESKTOP_RULE_TILE != 0) false else null,
                    .always_on_top = if (pin_override or resolved.always_on_top != null) @import("native_window_rules.zig").alwaysOnTop(s) else null,
                },
                .resolved_before_app_id = false,
            },
        },
    };
}

pub fn captureState(host: *Host, scene: *Server, a: A) !p.CaptureStateResult {
    const Sessions = @import("native_resource.zig").Iterator(@import("native_capture_session.zig").Session, "link");
    var rows: std.ArrayList(p.CaptureSessionData) = .empty;
    var iter = Sessions.init(&scene.captures);
    while (iter.next()) |session| {
        if (!session.active) continue;
        const view = session.source.locate() orelse continue;
        if (rows.items.len >= 4096) return error.SceneTooLarge;
        try rows.append(a, .{
            .window_id = if (session.source.window != 0) session.source.window else null,
            .output = if (session.source.window == 0 and view.head < scene.head_count) headName(&scene.heads[view.head]) else null,
        });
    }
    var indicator: ?p.CaptureIndicatorData = null;
    if (rows.items.len != 0 and scene.head_count != 0 and host.bar.visible and host.bar.capturing and host.bar.capture_box.width > 0 and host.bar.capture_box.height > 0) {
        const head = &scene.heads[0];
        const box = host.bar.outputBox(host.bar.capture_box);
        indicator = .{ .output = headName(head), .box = .{ .x = head.box.x + box.x, .y = head.box.y + box.y, .width = box.width, .height = box.height } };
    }
    const sessions = try rows.toOwnedSlice(a);
    return .{ .supported = scene.presentation_available and scene.desktop_input != null, .sessions = sessions, .active_sessions = sessions.len, .indicator = indicator };
}
