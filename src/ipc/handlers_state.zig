//! State queries: the full state snapshot, window debug, shell state, text input and input state.

const std = @import("std");
const wlr = @import("wlroots");
const Server = @import("../Server.zig");
const Output = @import("../Output.zig");
const Toplevel = @import("../Toplevel.zig");
const protocol = @import("protocol.zig");
const chrome = @import("../chrome.zig");
const Client = @import("server.zig").Client;
const handlers_panels = @import("handlers_panels.zig");
const handlers_data = @import("handlers_data.zig");
const controlCenterState = handlers_panels.controlCenterState;
const makeWindowData = handlers_data.makeWindowData;
const makeOutputData = handlers_data.makeOutputData;
const makeCameraData = handlers_data.makeCameraData;
const makeShellStateData = handlers_data.makeShellStateData;
const findToplevelById = handlers_data.findToplevelById;
const findFocusedToplevel = handlers_data.findFocusedToplevel;
const findOutputByName = handlers_data.findOutputByName;
const handlers = @import("handlers.zig");
const handleRequest = handlers.handleRequest;

pub fn handleStateRequest(
    server: *Server,
    request_id: ?protocol.RequestId,
    request: protocol.Request,
    allocator: std.mem.Allocator,
    client: ?*Client,
) !protocol.Response {
    _ = request_id;
    switch (request) {
        .get_state => {
            var wins = std.ArrayList(protocol.WindowData).empty;
            var win_it = server.world.toplevels.iterator(.forward);
            while (win_it.next()) |toplevel| {
                try wins.append(allocator, makeWindowData(server, toplevel));
            }

            var outs = std.ArrayList(protocol.OutputData).empty;
            var out_it = server.outputs.iterator(.forward);
            while (out_it.next()) |output| {
                try outs.append(allocator, makeOutputData(server, output));
            }

            const focused_id: ?u64 = if (findFocusedToplevel(server)) |window| window.id else null;

            return .{ .ok = .{ .state = .{
                .seq = if (server.ipc) |ipc| ipc.seq else 0,
                .session_id = if (server.ipc) |ipc| ipc.session_id else "",
                .windows = try wins.toOwnedSlice(allocator),
                .outputs = try outs.toOwnedSlice(allocator),
                .camera = makeCameraData(server),
                .focused_window_id = focused_id,
                .shell = makeShellStateData(server),
                .workspaces = try server.world.workspaces.data(server, allocator),
            } } };
        },
        .get_window_debug => |args| return windowDebug(server, allocator, args.id),
        .get_shell_state => |args| {
            const target_out: *Output = if (args.output) |name|
                findOutputByName(server, name) orelse {
                    const msg = try std.fmt.allocPrint(allocator, "UnknownOutput: {s}", .{name});
                    return .{ .err = msg };
                }
            else
                server.getDefaultOutput() orelse return .{ .err = "NoOutput" };

            const now = @import("ui").anim.nowMs();
            var start_menu_data: ?protocol.PanelStateData = null;
            if (target_out.start_menu) |start_menu| {
                start_menu_data = .{
                    .state = @tagName(start_menu.state),
                    .progress = start_menu.slide.value(now),
                    .is_settled = (start_menu.state == .open and start_menu.slide.settled(now)),
                    .box = .{ .x = start_menu.panel_box.x, .y = start_menu.panel_box.y, .width = start_menu.panel_box.width, .height = start_menu.panel_box.height },
                    .search_text = if (start_menu.model.query.items.len > 0) start_menu.model.query.items else null,
                    .category = @tagName(start_menu.model.category),
                    .selected_index = @intCast(start_menu.model.selected_index),
                    .result_count = start_menu.model.results.len,
                };
            }
            var cc_data: ?protocol.PanelStateData = null;
            if (server.input.open_control_center) |cc| {
                cc_data = controlCenterState(cc, now);
            }
            var pm_data: ?protocol.PanelStateData = null;
            if (target_out.power_menu) |power_menu| {
                pm_data = .{
                    .state = @tagName(power_menu.state),
                    .progress = power_menu.slide.value(now),
                    .is_settled = (power_menu.state == .open and power_menu.slide.settled(now)),
                    .box = .{ .x = power_menu.panel_box.x, .y = power_menu.panel_box.y, .width = power_menu.panel_box.width, .height = power_menu.panel_box.height },
                };
            }

            var taskbars = std.ArrayList(protocol.TaskbarData).empty;
            var it_out = server.outputs.iterator(.forward);
            while (it_out.next()) |out| {
                if (out.taskbar) |taskbar| {
                    var chips = std.ArrayList(protocol.TaskbarChipData).empty;
                    const focused_tl = findFocusedToplevel(server);
                    for (taskbar.chips.items) |*chip| {
                        if (!taskbar.chipVisible(chip, now)) continue;
                        const box = taskbar.chipLocalBox(chip, now);
                        try chips.append(allocator, .{
                            .window_id = chip.toplevel.id,
                            .title = chip.toplevel.title(),
                            .box = .{
                                .x = taskbar.box.x + box.x,
                                .y = taskbar.box.y + box.y,
                                .width = box.width,
                                .height = box.height,
                            },
                            .is_active = (focused_tl == chip.toplevel),
                            .is_urgent = chip.toplevel.needs_attention,
                        });
                    }
                    var right_items = std.ArrayList(protocol.TaskbarItemData).empty;
                    const items = server.config.compositor.taskbar_items;
                    for (items.order) |item| {
                        // Keep the existing status-item IPC contract.
                        if (item == .start or item == .windows or item == .tray) continue;
                        const box = taskbar.itemBox(item);
                        try right_items.append(allocator, .{
                            .name = @tagName(item),
                            .visible = items.resolved(item, taskbar.network_presence),
                            .box = if (box) |bounds| .{ .x = bounds.x, .y = bounds.y, .width = bounds.width, .height = bounds.height } else null,
                        });
                    }
                    var app_tray = std.ArrayList(protocol.TaskbarItemData).empty;
                    if (server.tray) |tray| {
                        for (0..taskbar.appTrayCount()) |i| {
                            const item = tray.visibleItem(i) orelse continue;
                            const bounds = taskbar.appTrayBox(i);
                            try app_tray.append(allocator, .{ .name = item.service, .visible = true, .box = .{ .x = bounds.x, .y = bounds.y, .width = bounds.width, .height = bounds.height } });
                        }
                    }
                    const menu_box = if (server.tray) |tray| (if (tray.menu_node != null) tray.menu_box else null) else null;
                    try taskbars.append(allocator, .{
                        .output = std.mem.span(out.wlr_output.name),
                        .box = .{ .x = taskbar.box.x, .y = taskbar.box.y, .width = taskbar.box.width, .height = taskbar.box.height },
                        .start_button_box = .{
                            .x = taskbar.startButtonBox().x,
                            .y = taskbar.startButtonBox().y,
                            .width = taskbar.startButtonBox().width,
                            .height = taskbar.startButtonBox().height,
                        },
                        .right_items = try right_items.toOwnedSlice(allocator),
                        .app_tray = try app_tray.toOwnedSlice(allocator),
                        .tray_menu = if (menu_box) |bounds| .{ .x = bounds.x, .y = bounds.y, .width = bounds.width, .height = bounds.height } else null,
                        .chips = try chips.toOwnedSlice(allocator),
                    });
                }
            }

            return .{ .ok = .{ .shell_state = .{
                .start_menu = start_menu_data,
                .control_center = cc_data,
                .power_menu = pm_data,
                .polkit_dialog = makeShellStateData(server).polkit_dialog,
                .taskbars = try taskbars.toOwnedSlice(allocator),
            } } };
        },
        .get_text_input => return .{ .ok = .{ .text_input = if (server.text_input) |relay| try relay.inspect(allocator) else .{} } },
        .get_input_state => {
            var mods = protocol.ModifiersData{};
            var kbd_it = server.input.keyboards.iterator(.forward);
            while (kbd_it.next()) |kbd| {
                const modifiers = kbd.device.toKeyboard().getModifiers();
                if (modifiers.ctrl) mods.ctrl = true;
                if (modifiers.alt) mods.alt = true;
                if (modifiers.shift) mods.shift = true;
                if (modifiers.logo) mods.super = true;
                if (modifiers.caps) mods.caps_lock = true;
            }

            var held_b = std.ArrayList(u32).empty;
            var held_k = std.ArrayList(u32).empty;
            if (client) |connected| {
                var b_it = connected.held_buttons.keyIterator();
                while (b_it.next()) |button| try held_b.append(allocator, button.*);
                var k_it = connected.held_keys.keyIterator();
                while (k_it.next()) |k| try held_k.append(allocator, k.*);
            }

            var pointer_focused_id: ?u64 = null;
            if (server.input.seat.pointer_state.focused_surface) |psurf| {
                if (Toplevel.fromSurface(server, psurf)) |toplevel| pointer_focused_id = toplevel.id;
            }

            const keyboard_focused_id = if (findFocusedToplevel(server)) |window| window.id else null;

            return .{ .ok = .{ .input_state = .{
                .pointer_x = server.input.cursor.x,
                .pointer_y = server.input.cursor.y,
                .pointer_focused_window_id = pointer_focused_id,
                .keyboard_focused_window_id = keyboard_focused_id,
                .modifiers = mods,
                .held_buttons = try held_b.toOwnedSlice(allocator),
                .held_keys = try held_k.toOwnedSlice(allocator),
                .cursor_mode = @tagName(server.input.cursor_mode),
                .cursor_source = if (server.input.cursorImageHidden()) "hidden" else @tagName(server.input.cursor_source),
                .cursor_name = if (server.input.cursorImageHidden()) null else if (server.input.cursor_name) |name| std.mem.span(name) else null,
                .cursor_theme = server.input.cursorThemeName(),
                .hyprcursor_theme = server.input.hyprcursorThemeName(),
                .cursor_size = server.input.cursor_theme_size,
                .hyprcursor_failed = server.input.hypr.failed,
                .hyprcursor_visible = server.input.hypr.visible,
                .grabbed_window_id = if (server.input.grabbed_toplevel) |window| window.id else null,
                .resize_edges = if (server.input.cursor_mode == .resize and server.input.resize_session != null)
                    std.mem.span(server.input.resize_session.?.edges.cursorName())
                else
                    null,
                .has_active_sequence = server.virtual_input != null and server.virtual_input.?.active_sequence != null,
            } } };
        },
        else => unreachable,
    }
}

fn windowDebug(server: *Server, allocator: std.mem.Allocator, id: u64) !protocol.Response {
    const toplevel = findToplevelById(server, id) orelse {
        const msg = try std.fmt.allocPrint(allocator, "UnknownWindow: {d}", .{id});
        return .{ .err = msg };
    };
    const surface = toplevel.surface() orelse return .{ .err = "WindowNotVisible" };
    var colors = SurfaceColors{ .root = surface, .allocator = allocator };
    surface.forEachSurface(*SurfaceColors, SurfaceColors.visit, &colors);
    if (colors.failed) return error.OutOfMemory;
    var src_box: wlr.FBox = undefined;
    surface.getBufferSourceBox(&src_box);

    const geometry_box = toplevel.clientGeometry();
    const decorated = toplevel.hasServerDecorations();
    const radius: f32 = toplevel.cornerRadius();
    const footer = chrome.frameBorder();

    const client_box: protocol.RectData = .{
        .x = toplevel.x + toplevel.clientLeft(),
        .y = toplevel.y + toplevel.titlebarHeight(),
        .width = geometry_box.width,
        .height = geometry_box.height,
    };
    const chrome_box: protocol.RectData = .{
        .x = toplevel.x + toplevel.rail.dx,
        .y = toplevel.y + toplevel.rail.dy,
        .width = toplevel.chrome_width,
        .height = toplevel.chrome_height,
    };

    var out_names = std.ArrayList([]const u8).empty;
    const home = @import("../workspaces.zig").outputFor(toplevel);
    var out_it = server.outputs.iterator(.forward);
    while (out_it.next()) |out| {
        if (home != null and out != home) continue;
        var obox: wlr.Box = undefined;
        server.output_layout.getBox(out.wlr_output, &obox);
        if (obox.x < toplevel.x + toplevel.chrome_width and
            obox.x + obox.width > toplevel.x and
            obox.y < toplevel.y + toplevel.chrome_height and
            obox.y + obox.height > toplevel.y)
        {
            try out_names.append(allocator, std.mem.span(out.wlr_output.name));
        }
    }

    return .{
        .ok = .{
            .window_debug = .{
                .surface_colors = colors.items.items,
                .id = toplevel.id,
                .title = toplevel.titleOrNull(),
                .app_id = toplevel.appIdOrNull(),
                .pid = toplevel.clientPid(),
                .client_box = client_box,
                .chrome_box = chrome_box,
                .titlebar_height = toplevel.titlebarHeight(),
                .footer_height = if (decorated) footer else 0,
                .frame_border = if (decorated) chrome.frameBorder() else 0,
                .frame_radius = if (decorated) radius else 0,
                .decoration_mode = if (decorated) "server" else "client",
                .minimized = toplevel.minimized,
                .maximized = toplevel.isMaximized(),
                .fullscreen = toplevel.isFullscreen(),
                .is_resizing = toplevel.isResizing(),
                .zoom_percent = if (server.world.workspaces.mode != .canvas) 100 else @import("../camera.zig").zoom_levels[toplevel.zoom_index],
                .effective_zoom = toplevel.zoom(),
                .zoom_boosted = toplevel.zoom_boost.to != 0,
                .source_box = .{ .x = src_box.x, .y = src_box.y, .width = src_box.width, .height = src_box.height },
                // Surface width/height are logical (after scale/viewport).
                // Report actual submitted pixels for density diagnostics.
                .buffer_width = surface.current.buffer_width,
                .buffer_height = surface.current.buffer_height,
                .buffer_scale = @floatFromInt(surface.current.scale),
                .buffer_transform = @tagName(surface.current.transform),
                .configure_serial = toplevel.scheduledSerial(),
                .ack_serial = toplevel.ackSerial(),
                .outputs = try out_names.toOwnedSlice(allocator),
                // Kept for the wire format: frames have had no skirt to
                // sample since the window shapes (stage 4e).
                .skirt_fill = null,
                .edge_sample = "none",
            },
        },
    };
}

// Wine may present the swapchain on a subsurface of the xdg toplevel.
const SurfaceColors = struct {
    root: *wlr.Surface,
    allocator: std.mem.Allocator,
    items: std.ArrayList(protocol.WindowDebugResult.SurfaceColor) = .empty,
    failed: bool = false,

    fn visit(surface: *wlr.Surface, _: c_int, _: c_int, self: *SurfaceColors) void {
        if (self.failed) return;
        const desc = wlr.color.surfaceDescription(surface);
        self.items.append(self.allocator, .{
            .root = self.root == surface,
            .buffer_width = surface.current.buffer_width,
            .buffer_height = surface.current.buffer_height,
            .transfer = if (desc) |description| @tagName(description.transfer) else null,
            .primaries = if (desc) |description| @tagName(description.primaries) else null,
        }) catch {
            self.failed = true;
        };
    }
};
