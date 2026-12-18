//! Inspection queries: hit tests, the scene, layer and widget trees, panels, config status and runtime info.

const std = @import("std");
const wlr = @import("wlroots");
const Server = @import("../Server.zig");
const Output = @import("../Output.zig");
const Toplevel = @import("../Toplevel.zig");
const protocol = @import("protocol.zig");
const scene_data = @import("../scene_data.zig");
const Client = @import("server.zig").Client;
const handlers_queries = @import("handlers_queries.zig");
const handlers_panels = @import("handlers_panels.zig");
const handlers_widgets = @import("handlers_widgets.zig");
const handlers_data = @import("handlers_data.zig");
const walkSceneTree = handlers_queries.walkSceneTree;
const panel_registry = handlers_panels.panel_registry;
const buildTaskbarWidgetTree = handlers_widgets.buildTaskbarWidgetTree;
const buildWindowWidgetTree = handlers_widgets.buildWindowWidgetTree;
const getBackendName = handlers_data.getBackendName;
const getRendererName = handlers_data.getRendererName;
const findToplevelById = handlers_data.findToplevelById;
const findFocusedToplevel = handlers_data.findFocusedToplevel;
const findOutputByName = handlers_data.findOutputByName;
const handlers = @import("handlers.zig");
const handleRequest = handlers.handleRequest;

pub fn handleInspectRequest(
    server: *Server,
    request_id: ?protocol.RequestId,
    request: protocol.Request,
    allocator: std.mem.Allocator,
    client: ?*Client,
) !protocol.Response {
    switch (request) {
        .hit_test => |args| {
            const target_out: *Output = if (args.output) |name|
                findOutputByName(server, name) orelse {
                    const msg = try std.fmt.allocPrint(allocator, "UnknownOutput: {s}", .{name});
                    return .{ .err = msg };
                }
            else
                server.getDefaultOutput() orelse return .{ .err = "NoOutput" };

            var obox: wlr.Box = undefined;
            server.output_layout.getBox(target_out.wlr_output, &obox);
            const lx: f64 = @floatFromInt(obox.x + args.x);
            const ly: f64 = @floatFromInt(obox.y + args.y);

            const hit = scene_data.hitTest(server, lx, ly);
            var result = protocol.HitTestResult{
                .target_type = "none",
                .local_x = 0,
                .local_y = 0,
                .layout_x = lx,
                .layout_y = ly,
                .output = std.mem.span(target_out.wlr_output.name),
            };

            switch (hit) {
                .zone_control => |control| {
                    result.target_type = if (control.resizeCursor() != null) "zone_divider" else "zone_header";
                    result.widget = @tagName(control.part);
                },
                .mini_map => |map| {
                    result.target_type = "mini_map";
                    result.local_x = lx - @as(f64, @floatFromInt(map.box.x));
                    result.local_y = ly - @as(f64, @floatFromInt(map.box.y));
                },
                .none => {},
                .input_popup => |popup_hit| {
                    result.target_type = "input_popup";
                    result.local_x = popup_hit.sx;
                    result.local_y = popup_hit.sy;
                },
                .layer => |layer| {
                    result.target_type = "layer";
                    result.local_x = layer.sx;
                    result.local_y = layer.sy;
                },
                .desktop => |desktop| {
                    result.target_type = "desktop";
                    result.local_x = desktop.x;
                    result.local_y = desktop.y;
                },
                .chrome => |chrome| {
                    result.target_type = "chrome";
                    result.window_id = chrome.toplevel.id;
                    result.local_x = chrome.sx;
                    result.local_y = chrome.sy;
                    result.widget = if (chrome.toplevel.controlAt(chrome.sx, chrome.sy)) |ctrl| @tagName(ctrl) else "titlebar";
                },
                .surface => |surface| {
                    result.target_type = "window";
                    result.window_id = surface.toplevel.id;
                    result.local_x = surface.sx;
                    result.local_y = surface.sy;
                },
                .dock => |dock| {
                    result.target_type = "dock";
                    result.local_x = dock.sx;
                    result.local_y = dock.sy;
                },
                .taskbar => |taskbar| {
                    result.target_type = "taskbar";
                    result.local_x = taskbar.sx;
                    result.local_y = taskbar.sy;
                    const target = taskbar.bar.hitTest(taskbar.sx, taskbar.sy);
                    result.widget = if (taskbar.bar.appTrayAt(taskbar.sx, taskbar.sy) != null) "app_tray" else @tagName(target);
                },
                .wifi_popup => |popup| {
                    result.target_type = "wifi_popup";
                    result.widget = popup.popup.widgetAt(popup.sx, popup.sy);
                    result.local_x = popup.sx;
                    result.local_y = popup.sy;
                },
                .transfers_popup => |popup| {
                    result.target_type = "transfers_popup";
                    result.widget = popup.popup.widgetAt(popup.sx, popup.sy);
                    result.local_x = popup.sx;
                    result.local_y = popup.sy;
                },
                .volume_popup => |popup| {
                    result.target_type = "volume_popup";
                    result.widget = popup.popup.widgetAt(popup.sx, popup.sy);
                    result.local_x = popup.sx;
                    result.local_y = popup.sy;
                },
                .battery_popup => |popup| {
                    result.target_type = "battery_popup";
                    result.local_x = popup.sx;
                    result.local_y = popup.sy;
                },
                .taskbar_preview => |preview| {
                    result.target_type = "taskbar_preview";
                    result.local_x = lx - @as(f64, @floatFromInt(preview.frame.node.x));
                    result.local_y = ly - @as(f64, @floatFromInt(preview.frame.node.y));
                },
                .calendar => |cal| {
                    result.target_type = "calendar";
                    result.local_x = cal.sx;
                    result.local_y = cal.sy;
                },
                .control_center => |cc| {
                    result.target_type = "control_center";
                    result.local_x = cc.sx;
                    result.local_y = cc.sy;
                },
                .start_menu => |start_menu| {
                    result.target_type = "start_menu";
                    result.local_x = start_menu.sx;
                    result.local_y = start_menu.sy;
                },
                .power_menu => |power_menu| {
                    result.target_type = "power_menu";
                    result.local_x = power_menu.sx;
                    result.local_y = power_menu.sy;
                },
                .xwayland_unmanaged => |unmanaged| {
                    result.target_type = "xwayland_unmanaged";
                    result.local_x = unmanaged.sx;
                    result.local_y = unmanaged.sy;
                },
                .toast => |toast| {
                    result.target_type = "toast";
                    result.local_x = toast.sx;
                    result.local_y = toast.sy;
                },
            }

            return .{ .ok = .{ .hit_test = result } };
        },
        .get_scene_tree => |args| {
            var nodes = std.ArrayList(protocol.SceneNodeData).empty;
            var total: usize = 0;
            const max_depth = args.max_depth orelse 16;
            try walkSceneTree(&server.nodes.tree.node, &nodes, allocator, 0, max_depth, &total);
            return .{ .ok = .{ .scene_tree = .{
                .nodes = try nodes.toOwnedSlice(allocator),
                .total_nodes = total,
            } } };
        },
        .get_layer_surfaces => {
            var list = std.ArrayList(protocol.LayerSurfaceData).empty;
            var iterator = server.layer_surfaces.iterator(.forward);
            while (iterator.next()) |layer_surface| {
                const out_name = if (layer_surface.layer.output) |output| std.mem.span(output.name) else "none";
                try list.append(allocator, .{
                    .namespace = std.mem.span(layer_surface.layer.namespace),
                    .output = out_name,
                    .layer = @tagName(layer_surface.layer.current.layer),
                    .exclusive_zone = layer_surface.layer.current.exclusive_zone,
                    .keyboard_interactive = layer_surface.layer.current.keyboard_interactive != .none,
                    .mapped = layer_surface.layer.surface.mapped,
                    .box = .{
                        .x = layer_surface.tree.node.x,
                        .y = layer_surface.tree.node.y,
                        .width = layer_surface.layer.surface.current.width,
                        .height = layer_surface.layer.surface.current.height,
                    },
                });
            }
            return .{ .ok = .{ .layer_surfaces = .{
                .surfaces = try list.toOwnedSlice(allocator),
            } } };
        },
        .get_widget_tree => |args| {
            const window_menu_widgets = @import("window_menu_widgets.zig");
            if (std.mem.eql(u8, args.panel, window_menu_widgets.panel)) {
                const menu = &server.input.window_menu;
                if (!window_menu_widgets.isOpen(menu)) return .{ .err = "PanelNotOpen" };
                var widgets: std.ArrayList(protocol.WidgetNodeData) = .empty;
                try window_menu_widgets.build(menu, &widgets, allocator);
                return .{ .ok = .{ .widget_tree = .{
                    .panel = args.panel,
                    .widgets = try widgets.toOwnedSlice(allocator),
                } } };
            }
            if (std.mem.eql(u8, args.panel, "capture_picker")) {
                const picker = &server.screenshot_selector;
                const box = handlers_widgets.capturePickerBox(picker) orelse return .{ .err = "PanelNotOpen" };
                var widgets = std.ArrayList(protocol.WidgetNodeData).empty;
                try handlers_widgets.buildCapturePickerWidgetTree(picker, box, &widgets, allocator);
                return .{ .ok = .{ .widget_tree = .{
                    .panel = args.panel,
                    .widgets = try widgets.toOwnedSlice(allocator),
                } } };
            }
            if (std.mem.eql(u8, args.panel, "calendar")) {
                const cal = server.input.open_calendar orelse return .{ .err = "PanelNotOpen" };
                var widgets = std.ArrayList(protocol.WidgetNodeData).empty;
                try handlers_widgets.buildCalendarWidgetTree(cal, &widgets, allocator);
                return .{ .ok = .{ .widget_tree = .{
                    .panel = args.panel,
                    .widgets = try widgets.toOwnedSlice(allocator),
                } } };
            }
            const def_out = server.getDefaultOutput() orelse return .{ .err = "NoOutput" };
            for (panel_registry) |entry| {
                if (std.mem.eql(u8, entry.name, args.panel)) {
                    const resolved = entry.resolve(def_out) orelse return .{ .err = "PanelNotOpen" };
                    var widgets = std.ArrayList(protocol.WidgetNodeData).empty;
                    try resolved.walk(&widgets, allocator, args.panel);
                    return .{ .ok = .{ .widget_tree = .{
                        .panel = args.panel,
                        .widgets = try widgets.toOwnedSlice(allocator),
                    } } };
                }
            }
            if (std.mem.eql(u8, args.panel, "taskbar")) {
                const taskbar = def_out.taskbar orelse return .{ .err = "PanelNotOpen" };
                var widgets = std.ArrayList(protocol.WidgetNodeData).empty;
                try buildTaskbarWidgetTree(server, taskbar, &widgets, allocator);
                return .{ .ok = .{ .widget_tree = .{
                    .panel = args.panel,
                    .widgets = try widgets.toOwnedSlice(allocator),
                } } };
            }
            if (std.mem.eql(u8, args.panel, "window") or std.mem.startsWith(u8, args.panel, "window/")) {
                var target_tl: ?*Toplevel = null;
                if (std.mem.startsWith(u8, args.panel, "window/")) {
                    const rest = args.panel["window/".len..];
                    const slash_pos = std.mem.indexOfScalar(u8, rest, '/');
                    const num_str = if (slash_pos) |idx| rest[0..idx] else rest;
                    if (std.fmt.parseInt(u64, num_str, 10)) |id| {
                        target_tl = findToplevelById(server, id);
                    } else |_| return .{ .err = "InvalidRequest: bad window id" };
                } else {
                    target_tl = findFocusedToplevel(server) orelse server.world.toplevels.first();
                }
                const toplevel = target_tl orelse return .{ .err = "NotFound" };
                var widgets = std.ArrayList(protocol.WidgetNodeData).empty;
                try buildWindowWidgetTree(server, toplevel, &widgets, allocator);
                return .{ .ok = .{ .widget_tree = .{
                    .panel = args.panel,
                    .widgets = try widgets.toOwnedSlice(allocator),
                } } };
            }
            return .{ .err = "InvalidPanel: expected start_menu, control_center, power_menu, dock, taskbar, calendar, capture_picker, taskbar_window_menu, or window" };
        },
        .get_client_tree => |args| {
            // Automation-gated (CommandSpec.automation), window-scoped and
            // read-only: the window's application builds the snapshot from
            // its own geometry and this only relays it, bounded.
            return server.shell.client_inspection.submit(
                client,
                request_id,
                args.id,
                args.entry_offset,
                args.entry_count,
                args.timeout_ms,
            );
        },
        .list_panels => {
            const def_out = server.getDefaultOutput();
            var panels = std.ArrayList(protocol.PanelData).empty;
            for (panel_registry) |entry| {
                var is_open = false;
                var box: ?protocol.RectData = null;
                if (def_out) |out| {
                    if (entry.resolve(out)) |res| {
                        is_open = true;
                        box = .{
                            .x = res.box.x,
                            .y = res.box.y,
                            .width = res.box.width,
                            .height = res.box.height,
                        };
                    }
                }
                try panels.append(allocator, .{
                    .name = entry.name,
                    .open = is_open,
                    .box = box,
                });
            }
            const capture_box = handlers_widgets.capturePickerBox(&server.screenshot_selector);
            try panels.append(allocator, .{
                .name = "capture_picker",
                .open = capture_box != null,
                .box = capture_box,
            });
            const calendar_box: ?protocol.RectData = if (server.input.open_calendar) |cal| .{
                .x = cal.panel_box.x,
                .y = cal.panel_box.y,
                .width = cal.panel_box.width,
                .height = cal.panel_box.height,
            } else null;
            try panels.append(allocator, .{
                .name = "calendar",
                .open = calendar_box != null,
                .box = calendar_box,
            });
            if (def_out) |out| {
                if (out.taskbar) |taskbar| {
                    try panels.append(allocator, .{
                        .name = "taskbar",
                        .open = true,
                        .box = .{
                            .x = taskbar.box.x,
                            .y = taskbar.box.y,
                            .width = taskbar.box.width,
                            .height = taskbar.box.height,
                        },
                    });
                }
            }
            return .{ .ok = .{ .list_panels = .{
                .panels = try panels.toOwnedSlice(allocator),
            } } };
        },
        .get_config_status => {
            return .{ .ok = .{ .config_status = .{
                .config_path = if (server.config.path.len > 0) server.config.path else null,
                .generation = server.config_generation,
                .theme_path = server.theme_path,
                .keybinds_count = server.config.keybinds.len,
                .last_reload_result = if (server.config_reload_error != null) "failed" else "ok",
                .last_reload_error = server.config_reload_error,
            } } };
        },
        .get_runtime_info => {
            return .{ .ok = .{ .runtime_info = .{
                .compositor = "rediwm",
                .version = "0.1.0",
                .wlroots_version = "0.20",
                .backend = getBackendName(server.backend),
                .renderer = getRendererName(server.renderer),
                .renderer_setting = @tagName(server.config.compositor.renderer),
                .renderer_fallback = server.renderer_fallback,
                .outputs_count = server.outputs.length(),
                .audio_available = server.audio != null,
                .session_id = if (server.ipc) |ipc| ipc.session_id else "",
                .xwayland_enabled = server.xwayland != null,
                .xwayland_display = if (server.xwayland) |xwayland| xwayland.displayName() else null,
                .xwayland_native_scaling = if (server.xwayland) |xwayland| xwayland.native_scaling else false,
                .xwayland_scale = server.xwaylandScale(),
                .xwayland_scale_pending = server.xwaylandScalePending(),
                .current_desktop = @import("../child_env.zig").desktop_name,
                .nested = @import("../session/activation.zig").isNested(
                    @import("../session/activation.zig").viewFromEnviron(server.environ),
                ),
            } } };
        },
        else => unreachable,
    }
}
