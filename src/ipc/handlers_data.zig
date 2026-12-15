//! IPC payload builders: windows, outputs, camera, shell state and lookups.

const std = @import("std");
const wlr = @import("wlroots");
const Server = @import("../Server.zig");
const Output = @import("../Output.zig");
const Toplevel = @import("../Toplevel.zig");
const output_tearing = @import("../output/tearing.zig");
const output_vrr = @import("../output/vrr.zig");
const output_hdr = @import("../output/hdr.zig");
const stats = @import("stats.zig");
const protocol = @import("protocol.zig");
const ui = @import("ui");
const controlCenterState = @import("handlers_panels.zig").controlCenterState;

pub const cloneRequestId = protocol.RequestId.clone;
pub const freeRequestId = protocol.RequestId.free;
pub const findToplevelById = Server.findToplevelById;
pub const findOutputByName = Server.findOutputByName;

pub fn getBackendName(backend: *wlr.Backend) []const u8 {
    if (backend.isWl()) return "wayland";
    if (backend.isDrm()) return "drm";
    if (backend.isHeadless()) return "headless";
    if (backend.isX11()) return "x11";
    if (backend.isMulti()) return "multi";
    return "unknown";
}

pub const getRendererName = @import("../server/renderer.zig").name;

pub fn startupStats() protocol.StartupStats {
    const startup = @import("../startup.zig");
    const marks = startup.marks;
    return .{
        .build_mode = marks.build_mode,
        .renderer = marks.renderer,
        .scale = marks.scale,
        .output_count = marks.output_count,
        .catalog_entries = marks.catalog_entries,
        .autostart_count = marks.autostart_count,
        .catalog_state = @tagName(marks.catalog_state),
        .wallpaper_state = @tagName(marks.wallpaper_state),
        .catalog_provisional = marks.catalog_provisional,
        .catalog_loading = marks.catalog_loading,
        .catalog_generation = marks.catalog_generation,
        .renderer_ready_ns = startup.offset(marks.renderer_ready_ns),
        .config_ready_ns = startup.offset(marks.config_ready_ns),
        .catalog_cache_read_ns = startup.offset(marks.catalog_cache_read_ns),
        .catalog_scan_ns = startup.offset(marks.catalog_scan_ns),
        .wallpaper_decode_ns = startup.offset(marks.wallpaper_decode_ns),
        .socket_ready_ns = startup.offset(marks.socket_ready_ns),
        .ipc_ready_ns = startup.offset(marks.ipc_ready_ns),
        .session_ready_ns = startup.offset(marks.session_ready_ns),
        .session_clients_started_ns = startup.offset(marks.session_clients_started_ns),
        .xwayland_ready_ns = startup.offset(marks.xwayland_ready_ns),
        .first_presented_ns = startup.offset(marks.first_presented_ns),
        .first_ipc_ns = startup.offset(marks.first_ipc_ns),
        .first_input_ns = startup.offset(marks.first_input_ns),
        .catalog_published_ns = startup.offset(marks.catalog_published_ns),
        .wallpaper_presented_ns = startup.offset(marks.wallpaper_presented_ns),
        .catalog_cache_read_duration_ns = marks.catalog_cache_read_duration_ns,
        .catalog_scan_duration_ns = marks.catalog_scan_duration_ns,
        .wallpaper_decode_duration_ns = marks.wallpaper_decode_duration_ns,
        .backend_start_ns = startup.offset(marks.backend_start_ns),
        .backend_ready_ns = startup.offset(marks.backend_ready_ns),
        .input_ready_ns = startup.offset(marks.input_ready_ns),
        .first_visible_ns = startup.offset(marks.first_visible_ns),
        .services_started_ns = startup.offset(marks.services_started_ns),
        .login_to_compositor_ns = startup.loginOffset(marks.origin_ns),
        .login_to_visible_ns = startup.loginOffset(marks.first_visible_ns),
        .reveal_done_ns = startup.offset(marks.reveal_done_ns),
    };
}

pub fn makeAudioStateData(mgr: anytype, allocator: std.mem.Allocator) !protocol.AudioStateData {
    mgr.lock();
    defer mgr.unlock();

    var master_volume: f32 = 0;
    var master_muted = false;
    var default_sink: []const u8 = "";
    for (mgr.sinks.items) |sink| {
        if (!sink.is_default) continue;
        master_volume = sink.volume;
        master_muted = sink.muted;
        default_sink = try allocator.dupe(u8, sink.description);
    }

    var streams = std.ArrayList(protocol.SinkInputData).empty;
    for (mgr.sink_inputs.items) |sink_input| {
        try streams.append(allocator, .{
            .index = sink_input.index,
            .name = try allocator.dupe(u8, sink_input.name),
            .app_id = try allocator.dupe(u8, sink_input.app_id),
            .pid = sink_input.pid,
            .volume = sink_input.volume,
            .muted = sink_input.muted,
        });
    }

    return .{
        .master_volume = master_volume,
        .master_muted = master_muted,
        .default_sink = default_sink,
        .streams = try streams.toOwnedSlice(allocator),
    };
}

pub fn makeWindowData(server: *Server, toplevel: *Toplevel) protocol.WindowData {
    const is_focused = findFocusedToplevel(server) == toplevel;

    return .{
        .id = toplevel.id,
        .title = toplevel.titleOrNull(),
        .app_id = toplevel.appIdOrNull(),
        .sandbox = toplevel.sandboxInfo(),
        .pid = toplevel.clientPid(),
        .is_focused = is_focused,
        .is_urgent = toplevel.needs_attention,
        .is_minimized = toplevel.minimized,
        .is_maximized = toplevel.isMaximized(),
        .workspace_order = toplevel.workspace_order,
        .placement = if (toplevel.fullscreen) "fullscreen" else if (toplevel.maximized) "maximized" else if (toplevel.tile != null) "manual" else if (toplevel.auto_target != null) "automatic" else "floating",
        .floating_override = toplevel.auto_float_override,
        .workspace_id = if (server.world.workspaces.active) @import("../hybrid_zones.zig").owner(toplevel.workspace_id) else 1,
        .zone = if (@import("../hybrid_zones.zig").settings(&server.world.workspaces, toplevel.workspace_id) != null) (if (toplevel.workspace_id > @import("../workspaces.zig").count) .first else .second) else null,
        .tag = @import("../extra_protocols.zig").tag(toplevel.surface(), false),
        .description = @import("../extra_protocols.zig").tag(toplevel.surface(), true),
        .content_type = @import("../extra_protocols.zig").content(server, toplevel.surface()),
        .x = toplevel.x + toplevel.rail.dx,
        .y = toplevel.y + toplevel.rail.dy,
        .width = toplevel.logicalWidth(),
        .height = toplevel.logicalHeight(),
        .zoom_percent = if (server.world.workspaces.mode != .canvas) 100 else @import("../camera.zig").zoom_levels[toplevel.zoom_index],
        .backend = toplevel.backendName(),
        .x11_class = toplevel.x11Class(),
        .x11_instance = toplevel.x11Instance(),
        .placeholder = if (toplevel.backend == .placeholder) true else null,
        .parent_id = if (toplevel.owner()) |owner| owner.id else null,
        .is_modal = toplevel.isModal(),
        .is_always_on_top = @import("../window_stacking.zig").alwaysOnTop(toplevel),
        .tab_group_front = if (toplevel.tab_group) |group| group.front.id else null,
        .tab_group_index = if (toplevel.tab_group) |group| group.indexOf(toplevel) else null,
    };
}

pub fn makeOutputData(server: *Server, output: *Output) protocol.OutputData {
    const name = std.mem.span(output.wlr_output.name);
    const make = if (output.wlr_output.make) |make_value| std.mem.span(make_value) else null;
    const model = if (output.wlr_output.model) |model_value| std.mem.span(model_value) else null;

    const default_out = server.getDefaultOutput();
    const is_focused = if (default_out) |default| default == output else false;

    var box: wlr.Box = undefined;
    server.output_layout.getBox(output.wlr_output, &box);

    const refresh_hz: f32 = if (output.wlr_output.refresh > 0)
        @as(f32, @floatFromInt(output.wlr_output.refresh)) / 1000.0
    else
        60.0;

    const transform_str = switch (output.wlr_output.transform) {
        .normal => "normal",
        .@"90" => "90",
        .@"180" => "180",
        .@"270" => "270",
        .flipped => "flipped",
        .flipped_90 => "flipped_90",
        .flipped_180 => "flipped_180",
        .flipped_270 => "flipped_270",
        else => "normal",
    };

    return .{
        .name = name,
        .make = make,
        .model = model,
        .enabled = output.wlr_output.enabled,
        .x = box.x,
        .y = box.y,
        .logical_width = box.width,
        .logical_height = box.height,
        .bottom_exclusion = if (server.config.compositor.taskbar_position == .bottom) (if (output.taskbar) |taskbar| taskbar.box.height else 0) else 0,
        .buffer_width = output.wlr_output.width,
        .buffer_height = output.wlr_output.height,
        .transform = transform_str,
        .scale = output.wlr_output.scale,
        .refresh_hz = refresh_hz,
        .is_focused = is_focused,
        .tearing_allowed = output_tearing.wanted(output),
        .tearing_active = output.tearing.active,
        .tearing_paused = output_tearing.paused(output),
        .adaptive_sync = @tagName(output_vrr.mode(output)),
        .adaptive_sync_supported = output_vrr.supported(output),
        .adaptive_sync_wanted = output_vrr.wanted(output),
        .adaptive_sync_active = output_vrr.active(output),
        .adaptive_sync_needs_modeset = output.vrr.needs_modeset,
        .scroll_direction = @tagName(@import("../scroll_tiling.zig").setting(output)),
        .scroll_direction_resolved = @tagName(@import("../scroll_tiling.zig").outputDirection(output)),
        .hdr = @tagName(output_hdr.mode(output)),
        .hdr_supported = output_hdr.supported(output),
        .hdr_active = output_hdr.active(output),
        .hdr_linear = output_hdr.linear(output),
        .hdr_refused = output_hdr.refused(output),
        .sdr_white = output_hdr.sdrWhite(output),
        .direct_scanout = if (server.scene_outputs.get(output.wlr_output)) |scene_output| scene_output.directScanout() else false,
    };
}

pub fn makeCameraData(server: *Server) protocol.CameraData {
    const now = @import("ui").anim.nowMs();
    const cam = server.world.sampledCamera(now);
    const offset = @import("../camera.zig").appliedOffset(cam);
    const max_xi: i32 = @intFromFloat(@round(server.world.bounds.max_x));
    const max_yi: i32 = @intFromFloat(@round(server.world.bounds.max_y));
    return .{
        .x = offset.x,
        .y = offset.y,
        .max_x = max_xi,
        .max_y = max_yi,
        .zoom_percent = server.world.camera.targetPercent(),
    };
}

pub fn makeShellStateData(server: *Server) protocol.ShellStateData {
    var shell = protocol.ShellStateData{};
    const now = @import("ui").anim.nowMs();
    if (server.getDefaultOutput()) |out| {
        if (out.start_menu) |start_menu| {
            shell.start_menu = .{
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
        if (server.input.open_control_center) |cc| {
            shell.control_center = controlCenterState(cc, now);
        }
        if (out.power_menu) |power_menu| {
            shell.power_menu = .{
                .state = @tagName(power_menu.state),
                .progress = power_menu.slide.value(now),
                .is_settled = (power_menu.state == .open and power_menu.slide.settled(now)),
                .box = .{ .x = power_menu.panel_box.x, .y = power_menu.panel_box.y, .width = power_menu.panel_box.width, .height = power_menu.panel_box.height },
            };
        }
    }
    var tb_count: usize = 0;
    var iterator = server.outputs.iterator(.forward);
    while (iterator.next()) |output| {
        if (output.taskbar != null) tb_count += 1;
    }
    if (server.polkit_dialog) |dialog| shell.polkit_dialog = .{
        .state = if (dialog.ended) "failed" else if (dialog.waiting) "waiting" else "prompt",
        .box = .{ .x = dialog.panel_box.x, .y = dialog.panel_box.y, .width = dialog.panel_box.width, .height = dialog.panel_box.height },
    };
    shell.taskbar_count = tb_count;
    return shell;
}

pub fn findFocusedToplevel(server: *Server) ?*Toplevel {
    if (server.input.seat.keyboard_state.focused_surface) |surface| {
        const top = Toplevel.fromSurface(server, surface) orelse return null;
        return if (@import("../workspaces.zig").visible(top)) top else null;
    }
    // The settings window is focused without a wl_surface.
    if (server.input.open_control_center) |cc| if (cc.hasKeyboardFocus()) return cc.toplevel;
    return null;
}
