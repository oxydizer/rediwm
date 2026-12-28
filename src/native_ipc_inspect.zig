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

fn rect(box: c.struct_rediwm_snap) p.RectData {
    return .{ .x = box.x, .y = box.y, .width = box.width, .height = box.height };
}

fn f(n: i32) f64 {
    return @floatFromInt(n);
}

fn contains(box: p.RectData, x: f64, y: f64) bool {
    return x >= f(box.x) and y >= f(box.y) and x - f(box.x) < f(box.width) and y - f(box.y) < f(box.height);
}

pub fn hit(host: *Host, scene: *Server, a: A, args: @FieldType(p.Request, "hit_test")) !p.HitTestResult {
    var x = f(args.x);
    var y = f(args.y);
    if (args.output) |name| {
        const head = for (scene.heads[0..scene.head_count]) |*candidate| {
            if (std.mem.eql(u8, name, headName(candidate))) break candidate;
        } else return error.UnknownOutput;
        if (x < 0 or y < 0 or x >= f(head.box.width) or y >= f(head.box.height)) return error.InvalidCoordinates;
        x += f(head.box.x);
        y += f(head.box.y);
    }
    const head = for (scene.heads[0..scene.head_count]) |*candidate| {
        if (contains(rect(candidate.box), x, y)) break candidate;
    } else return error.InvalidCoordinates;
    // Wayland's signed 24.8 coordinates must be representable.
    if (@abs(x) >= 8388607 or @abs(y) >= 8388607) return error.InvalidCoordinates;
    var result: p.HitTestResult = .{ .target_type = "none", .local_x = x - f(head.box.x), .local_y = y - f(head.box.y), .layout_x = x, .layout_y = y, .output = headName(head) };
    var sx: c.wl_fixed_t = 0;
    var sy: c.wl_fixed_t = 0;
    if (@import("native_tree.zig").viewAt(scene, c.wl_fixed_from_double(x), c.wl_fixed_from_double(y), &sx, &sy)) |view| {
        if (view.surface != null) {
            const surface = view.surface;
            const root = if (surface.*.root != null) surface.*.root else surface;
            result.local_x = c.wl_fixed_to_double(sx);
            result.local_y = c.wl_fixed_to_double(sy);
            result.target_type = if (root.*.layer != null) "layer" else if (root.*.map_id != 0) "window" else "surface";
            result.window_id = if (root.*.map_id != 0) root.*.map_id else null;
        } else {
            // Do not report a window through a compositor-owned occluding leaf.
            result.target_type = @import("native_shell.zig").inspectionRole(scene, view);
            if (std.mem.eql(u8, result.target_type, "taskbar")) {
                const Bar = @import("taskbar/native.zig");
                const primary = &scene.heads[0];
                const id = @import("taskbar/native_bar_input.zig").hitId(&host.bar, x - f(primary.box.x), y - f(primary.box.y), true);
                result.widget = switch (id) {
                    0 => null,
                    Bar.start_id => "taskbar/start",
                    Bar.notice_id => "taskbar/notifications",
                    Bar.power_id => "taskbar/power",
                    Bar.clock_id => "taskbar/clock",
                    Bar.volume_id => "taskbar/volume",
                    Bar.battery_id => "taskbar/battery",
                    Bar.wifi_id => "taskbar/wifi",
                    Bar.wired_id => "taskbar/wired",
                    Bar.source_id => "taskbar/input_source",
                    Bar.transfer_id => "taskbar/transfers",
                    Bar.workspace_id => "taskbar/workspaces",
                    Bar.capture_id, Bar.capture_folder_id, Bar.capture_dismiss_id => null,
                    else => try std.fmt.allocPrint(a, "taskbar/window/{d}", .{id}),
                };
            }
            result.local_x = x - f(view.box.x);
            result.local_y = y - f(view.box.y);
        }
    }
    return result;
}

fn widget(a: A, list: *std.ArrayList(p.WidgetNodeData), root: p.RectData, name: []const u8, role: []const u8, box: p.RectData, label: ?[]const u8) !void {
    if (box.width <= 0 or box.height <= 0) return;
    try list.append(a, .{
        .id = list.items.len + 1,
        .role = role,
        .name = name,
        .path = try std.fmt.allocPrint(a, "taskbar/{s}", .{name}),
        .parent_index = 0,
        .semantic_id = if (std.mem.eql(u8, name, "start")) "btn_Start" else name,
        .label = label,
        .global_box = box,
        .box = .{ .x = box.x - root.x, .y = box.y - root.y, .width = box.width, .height = box.height },
    });
}

pub fn widgets(host: *Host, scene: *Server, a: A, name: []const u8) !p.WidgetTreeResult {
    if (!std.mem.eql(u8, name, "taskbar")) return error.Unsupported;
    if (scene.head_count == 0) return error.NoOutput;
    const head = &scene.heads[0];
    const detail = try @import("native_shell_state.zig").detail(&host.bar, .{ .name = headName(head), .x = head.box.x, .y = head.box.y }, true, a);
    if (detail.taskbars.len == 0) return error.PanelClosed;
    const bar = detail.taskbars[0];
    var nodes: std.ArrayList(p.WidgetNodeData) = .empty;
    try nodes.append(a, .{ .id = 1, .role = "taskbar", .name = "taskbar", .path = "taskbar", .box = .{ .x = 0, .y = 0, .width = bar.box.width, .height = bar.box.height }, .global_box = bar.box });
    try widget(a, &nodes, bar.box, "start", "button", bar.start_button_box, "Start");
    const workspace_button = host.bar.outputBox(host.bar.workspace_box);
    try widget(a, &nodes, bar.box, "workspaces", "button", .{
        .x = head.box.x + workspace_button.x,
        .y = head.box.y + workspace_button.y,
        .width = workspace_button.width,
        .height = workspace_button.height,
    }, null);
    const menu = &host.bar.workspace_menu;
    if (menu.open) {
        const ids = @import("taskbar/native_workspace_menu.zig");
        for (1..c.NATIVE_WORKSPACE_COUNT + 1) |number| {
            const bounds = menu.cellGlobal(@intCast(number));
            try widget(a, &nodes, bar.box, try std.fmt.allocPrint(a, "workspaces/{d}", .{number}), "button", .{
                .x = head.box.x + bounds.x,
                .y = head.box.y + bounds.y,
                .width = bounds.width,
                .height = bounds.height,
            }, null);
        }
        for ([_]u32{ ids.classic_id, ids.tiling_id, ids.floating_id, ids.scrolling_id, ids.canvas_id }, [_][]const u8{ "classic", "tiling", "floating", "scrolling", "canvas" }) |id, mode| {
            if (id == ids.floating_id and !menu.state.split_mode or id == ids.scrolling_id and !menu.state.scroll_available or id == ids.canvas_id and !menu.state.canvas_available) continue;
            const bounds = menu.cellGlobal(id);
            try widget(a, &nodes, bar.box, try std.fmt.allocPrint(a, "workspaces/{s}", .{mode}), "button", .{
                .x = head.box.x + bounds.x,
                .y = head.box.y + bounds.y,
                .width = bounds.width,
                .height = bounds.height,
            }, null);
        }
    }
    for (bar.right_items) |item| {
        if (!item.visible or std.mem.eql(u8, item.name, "capture")) continue; // union of several distinct controls
        if (item.box) |box| try widget(a, &nodes, bar.box, item.name, if (std.mem.eql(u8, item.name, "clock")) "text" else "button", box, null);
    }
    for (bar.chips) |chip| {
        const id = try std.fmt.allocPrint(a, "window/{d}", .{chip.window_id});
        const before = nodes.items.len;
        try widget(a, &nodes, bar.box, id, "chip", chip.box, chip.title);
        if (nodes.items.len > before) {
            nodes.items[before].semantic_id = try std.fmt.allocPrint(a, "chip_{d}", .{chip.window_id});
            nodes.items[before].is_focused = chip.is_active;
        }
    }
    return .{ .panel = name, .widgets = try nodes.toOwnedSlice(a) };
}

pub fn panels(host: *Host, scene: *Server, a: A) !p.ListPanelsResult {
    if (scene.head_count == 0) return error.NoOutput;
    const head = &scene.heads[0];
    const detail = try @import("native_shell_state.zig").detail(&host.bar, .{ .name = headName(head), .x = head.box.x, .y = head.box.y }, true, a);
    const rows = try a.alloc(p.PanelData, 4);
    rows[0] = .{ .name = "taskbar", .open = detail.taskbars.len != 0, .box = if (detail.taskbars.len != 0) detail.taskbars[0].box else null };
    rows[1] = .{ .name = "start_menu", .open = detail.start_menu != null, .box = if (detail.start_menu) |d| d.box else null };
    rows[2] = .{ .name = "power_menu", .open = detail.power_menu != null, .box = if (detail.power_menu) |d| d.box else null };
    rows[3] = .{ .name = "control_center", .open = detail.control_center != null, .box = if (detail.control_center) |d| d.box else null };
    return .{ .panels = rows };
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

pub fn layers(scene: *Server, a: A) !p.LayerSurfacesResult {
    var rows: std.ArrayList(p.LayerSurfaceData) = .empty;
    var it = @import("native_resource.zig").Surfaces.init(&scene.surfaces);
    while (it.next()) |surface| {
        const layer = surface.layer orelse continue;
        if (layer.*.head == null or layer.*.namespace_name == null) continue;
        if (rows.items.len >= 4096) return error.SceneTooLarge;
        const mapped = surface.visual.buffer != null and surface.visual.buffer.*.image != null and surface.tree != null and surface.tree.*.node.enabled;
        const current = layer.*.current;
        try rows.append(a, .{
            .namespace = std.mem.span(@as([*:0]const u8, @ptrCast(layer.*.namespace_name))),
            .output = headName(layer.*.head),
            .layer = switch (current.level) {
                c.ZWLR_LAYER_SHELL_V1_LAYER_BACKGROUND => "background",
                c.ZWLR_LAYER_SHELL_V1_LAYER_BOTTOM => "bottom",
                c.ZWLR_LAYER_SHELL_V1_LAYER_TOP => "top",
                c.ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY => "overlay",
                else => return error.Unsupported,
            },
            .exclusive_zone = current.request.zone,
            .keyboard_interactive = current.keyboard != 0,
            .mapped = mapped,
            .box = if (mapped) rect(surface.visual.box) else .{},
        });
    }
    return .{ .surfaces = try rows.toOwnedSlice(a) };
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
