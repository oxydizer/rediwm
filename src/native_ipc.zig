//! Read live mappings, including inactive workspaces and dialogs. The taskbar
//! intentionally collapses those rows and cannot answer desktop IPC queries.
const std = @import("std");
const c = @import("native_scene");
const p = @import("ipc/protocol.zig");
const Host = @import("native_desktop.zig").Host;
const settings = @import("native_settings.zig");
const workspace = @import("native_workspace.zig");
const A = std.mem.Allocator;
const Desktop = @This();

host: *Host,
scene: *c.struct_server,

pub fn query(context: *anyopaque, a: A, request: p.Request) !p.Response {
    const host = Host.from(context);
    const self = Desktop{ .host = host, .scene = @ptrCast(@alignCast(host.server)) };
    if (host.session_locked or self.scene.locker != null) return error.SessionLocked;
    if (request == .get_services) return @import("native_services.zig").query(host, a);
    if (request == .get_idle_state or (request == .action and request.action == .get_idle_state))
        return host.screen_off.query(host, a);
    if (request == .get_night_light or (request == .action and request.action == .get_night_light))
        return .{ .ok = .{ .night_light = try @import("native_night_light.zig").query(host, a) } };
    if (request == .action and request.action == .get_animations)
        return @import("native_ipc_session.zig").animations(host, a);
    if (request == .action and request.action == .get_audio_state) {
        const manager = host.audio.manager orelse return error.Unsupported;
        return .{ .ok = .{ .audio_state = try @import("ipc/audio_state.zig").makeAudioStateData(manager, a) } };
    }
    if (request == .get_config_status) {
        const state = &host.config_reload;
        return .{ .ok = .{ .config_status = .{
            .config_path = if (state.path.len > 0) state.path else null,
            .generation = state.outcome.generation,
            .theme_path = @import("ui").theme.resolvePath(host.env),
            .keybinds_count = if (host.preferences) |*prefs| prefs.keybinds.len else 0,
            .last_reload_result = if (state.outcome.last_error != null) "failed" else "ok",
            .last_reload_error = state.outcome.last_error,
        } } };
    }
    if (request == .get_widget_tree) {
        if (!@import("native_test_motion.zig").fixtureReads(host)) return error.PermissionDenied;
        return @import("native_widget_tree.zig").query(self.scene, &host.bar, a, request.get_widget_tree.panel);
    }
    if (request == .get_theme) {
        // A display commit may temporarily replace preferences without
        // applying its look. Do not combine stale visual tokens with new
        // metadata; the ordinary saved-config replay finishes that handoff.
        if (host.config_reload.look_stale) return error.Unavailable;
        const theme = @import("ui").theme;
        const dark = if (host.preferences) |*prefs| prefs.compositor.dark_mode else (@import("config").loader.CompositorConfig{}).dark_mode;
        return @import("ipc/theme_snapshot.zig").capture(a, &theme.global, theme.resolvePath(host.env), dark);
    }
    if (request == .get_notifications) return @import("native_notification_ipc.zig").query(host, self.scene, a);
    if (request == .get_runtime_info) return self.runtimeInfo();
    if (request == .get_layer_surfaces) return self.layerSurfaces(a);
    if (request == .list_panels) return @import("native_list_panels.zig").query(host, self.scene, a);
    if (request == .hit_test) return self.hitTest(a, request.hit_test);
    const inspect = @import("native_ipc_inspect.zig");
    if (request == .match_window_rules) return @import("ipc/window_rule_snapshot.zig").match(inspect.windowRuleList(host), request.match_window_rules, a);
    if (request == .get_window_rules) return inspect.windowRules(host, self.scene, a, request.get_window_rules.id);
    if (request == .get_capture_state) return .{ .ok = .{ .capture_state = try inspect.captureState(host, self.scene, a) } };
    if (request == .get_text_input) {
        const seat: *c.struct_seat = self.scene.seat orelse return error.Unavailable;
        return .{ .ok = .{ .text_input = try @import("native_text.zig").inspect(seat, a, p.TextInputResult, host.shell_ime.panelName(seat.text.shell_token)) } };
    }
    if (request == .get_input_state) {
        if (!@import("native_options").kms) return error.Unsupported;
        const owner = self.scene.direct_input_owner orelse return error.Unavailable;
        var state = try @import("native_direct_input.zig").inspectInput(owner, a);
        const cursor = @import("native_cursor_theme.zig").shown(host);
        state.cursor_theme = cursor.name;
        state.cursor_size = cursor.size;
        return .{ .ok = .{ .input_state = state } };
    }
    if (request == .get_scene_tree) return .{ .ok = .{ .scene_tree = try inspect.sceneTree(self.scene, a, request.get_scene_tree.max_depth) } };
    if (request == .get_keyboard_layouts) {
        const sources = &host.sources;
        const names = try a.alloc([]const u8, sources.layout_count);
        for (names, 0..) |*name, index| name.* = if (index < sources.list.len) sources.list[index].name else sources.layouts[index].layout;
        return .{ .ok = .{ .keyboard_layouts = .{ .names = names, .current_idx = sources.group } } };
    }
    if (request == .get_input_sources) {
        const sources = &host.sources;
        const entries = try a.alloc(p.InputSourceData, sources.list.len);
        for (entries, sources.list) |*entry, source| entry.* = .{
            .kind = @tagName(source.kind),
            .id = source.id,
            .name = source.name,
            .label = source.label,
        };
        return .{ .ok = .{ .input_sources = .{
            .sources = entries,
            .active = if (sources.activeIndex()) |index| @intCast(index) else null,
            .active_layout = sources.group,
            .fcitx_running = if (sources.client) |client| client.running() else false,
        } } };
    }
    if (request == .get_window_debug) return self.windowDebug(a, request.get_window_debug.id);
    if (request == .get_shell_state) {
        if (self.scene.head_count == 0) return .{ .err = "NoOutput" };
        const primary_name = headName(self.scene, 0).?;
        const selected = if (request.get_shell_state.output) |name| blk: {
            if (!outputExists(host, name)) return .{ .err = try std.fmt.allocPrint(a, "UnknownOutput: {s}", .{name}) };
            break :blk std.mem.eql(u8, name, primary_name);
        } else true;
        const primary_head = self.scene.heads[0].box;
        var detail = try @import("native_shell_state.zig").detailWithTestSearch(&host.bar, .{ .name = primary_name, .x = primary_head.x, .y = primary_head.y }, selected, @import("native_test_motion.zig").isolatedFixture(host), a);
        if (settingsState(self.scene)) |panel| detail.control_center = panel;
        return .{ .ok = .{ .shell_state = detail } };
    }
    if (request == .get_state) {
        const ipc = host.ipc orelse return error.Unsupported;
        const rows = try self.windows(a);
        const focus = for (rows) |win| {
            if (win.is_focused) break win.id;
        } else null;
        return .{
            .ok = .{
                .state = .{
                    .seq = ipc.seq,
                    .session_id = &ipc.session_id,
                    .windows = rows,
                    .focused_window_id = focus,
                    .outputs = try self.outputs(a),
                    .workspaces = try self.workspaces(a),
                    // Camera is distinct from each Scrolling strip's viewport.
                    .camera = @import("native_canvas.zig").data(self.scene),
                    .shell = self.shellSnapshot(),
                },
            },
        };
    }
    return @import("ipc/desktop_queries.zig").answer(self, a, request);
}

const native_ipc_scene = @import("native_ipc_scene.zig");
const layerSurfaces = native_ipc_scene.layerSurfaces;
const hitTest = native_ipc_scene.hitTest;
pub const appliedBox = native_ipc_scene.appliedBox;
pub const barWidget = native_ipc_scene.barWidget;
const rect = native_ipc_scene.rect;
const windowDebug = native_ipc_scene.windowDebug;

// Semantic window commands reuse the actual native scene and seat policy.
// No virtual input, automation flag, or invented acknowledgement is needed.
pub fn windowAction(context: *anyopaque, a: A, action: p.Action) !p.Response {
    const host = Host.from(context);
    const scene: *c.struct_server = @ptrCast(@alignCast(host.server));
    if (host.session_locked or scene.locker != null) return error.SessionLocked;
    if (action == .get_performance_stats or action == .reset_performance_stats) {
        const reset = action == .reset_performance_stats;
        const paints = try @import("native_shell.zig").performancePaints(scene, reset);
        if (reset) {
            scene.performance = std.mem.zeroes(@TypeOf(scene.performance));
            return .{ .ok = .handled };
        }
        const stats = scene.performance;
        const kms = host.managed_seat;
        return .{ .ok = .{ .native_performance_stats = .{
            .repaints = stats.repaints,
            .render_passes = stats.render_passes,
            .damaged_render_passes = stats.damaged_render_passes,
            .damage_extent_pixels = stats.damage_extent_pixels,
            .render_dispatch_ns = stats.render_dispatch_ns,
            .panel_paints = paints.menu.paints,
            .panel_allocated_bytes = paints.menu.allocated_bytes,
            .panel_reused_bytes = paints.menu.reused_bytes,
            .panel_paint_ns = paints.menu.paint_ns,
            .taskbar_paints = paints.taskbar.paints,
            .taskbar_paint_ns = paints.taskbar.paint_ns,
            .taskbar_raster_pixels = paints.taskbar_pixels,
            .output_submissions = if (kms) stats.output_submissions else null,
            .output_commits = if (kms) stats.output_commits else null,
            .output_failed_submissions = if (kms) stats.output_failed_submissions else null,
            .output_skipped_commits = if (kms) stats.output_skipped_commits else null,
            .output_modesets = if (kms) stats.output_modesets else null,
        } } };
    }
    if (action == .get_panel_stats or action == .reset_panel_stats) {
        const stats = try @import("native_shell.zig").panelStats(scene, action == .reset_panel_stats);
        return if (action == .get_panel_stats) .{ .ok = .{ .panel_stats = stats } } else .{ .ok = .handled };
    }
    if (action == .get_camera) {
        const cam = @import("native_canvas.zig").data(scene);
        return .{ .ok = .{ .camera = .{ .x = cam.x, .y = cam.y, .max_x = cam.max_x, .max_y = cam.max_y, .zoom_percent = cam.zoom_percent } } };
    }
    const seat = scene.seat orelse return error.Unavailable;
    const windows_api = @import("native_seat_windows.zig");
    if (!windows_api.ipcReady(seat)) return error.Busy;
    if (scene.head_count == 0 or scene.capture_suspended) return error.Unavailable;
    const canvas = @import("native_canvas.zig");
    if (action == .set_camera or action == .set_zoom or action == .reset_camera) {
        if (canvas.retireNavigation(scene)) c.repaint(scene);
    }
    switch (action) {
        .set_camera => |args| try canvas.pan(scene, @floatFromInt(args.x), @floatFromInt(args.y)),
        .set_zoom => |args| try canvas.zoom(scene, args.percent),
        .reset_camera => try canvas.resetForClient(scene),
        else => {},
    }
    if (action == .set_camera or action == .set_zoom or action == .reset_camera) return .{ .ok = .handled };
    if (action == .switch_layout or action == .switch_input_source) {
        const sources = &host.sources;
        if (action == .switch_layout) {
            if (sources.layout_count == 0) return error.NoKeyboard;
            if (!sources.managed or !sources.can_change) return error.Unavailable;
            const current = sources.group orelse return error.NoKeyboard;
            const index: u32 = switch (action.switch_layout) {
                .next => @intCast((current + 1) % sources.layout_count),
                .prev => @intCast((current + sources.layout_count - 1) % sources.layout_count),
                .index => |value| value,
            };
            if (index >= sources.layout_count) return error.InvalidLayout;
            const port = sources.port orelse return error.Unavailable;
            if (index != current and !port.change_group(port.context, index)) return error.Unavailable;
        } else {
            const changed = switch (action.switch_input_source) {
                .next => sources.cycle(true),
                .prev => sources.cycle(false),
                .index => |index| blk: {
                    if (index >= sources.list.len) return error.InvalidInputSource;
                    if (sources.activeIndex() == index) break :blk true;
                    break :blk sources.select(index);
                },
            };
            if (!changed) return error.Unavailable;
        }
        return .{ .ok = .handled };
    }
    if (action == .set_desktop_mode) {
        const args = action.set_desktop_mode;
        if (args.persist) return error.Unsupported;
        try host.setNativeMode(args.mode);
        host.bar.dirty = true;
        @import("native_repaint_origin.zig").emit(scene, .auto_layout_desktop_layout_workspace_toggle);
        @import("native_state_note.zig").changed(scene);
        return .{ .ok = .handled };
    }
    if (action == .set_window_gap) {
        const args = action.set_window_gap;
        if (args.gap > 512) return error.InvalidGap;
        if (args.persist) return error.Unsupported;
        const prefs = if (host.preferences) |*value| value else return error.Unavailable;
        prefs.compositor.window_gap = args.gap;
        @import("native_repaint_origin.zig").emit(scene, .auto_layout_desktop_layout_workspace_toggle);
        @import("native_state_note.zig").changed(scene);
        return .{ .ok = .handled };
    }
    if (action == .tiling_action and action.tiling_action.action == .toggle_workspace_tiling) {
        if (!scene.automatic_layout) return error.WorkspaceModeRequired;
        if (!c.desktop_layout_workspace_set(scene, workspace.active(scene), scene.automatic_suspended & workspace.bit(workspace.active(scene)) != 0)) return error.Unavailable;
        return .{ .ok = .handled };
    }
    if (action == .set_workspace_layout) {
        const args = action.set_workspace_layout;
        if (args.workspace == 0 or args.workspace > workspace.count) return error.InvalidWorkspace;
        const scrolling = c.desktop_layout_scrolling(scene);
        if ((args.layout == .scrolling and !scrolling) or (args.layout == .split and scrolling)) return error.Unsupported;
        if (!scene.automatic_layout) return error.WorkspaceModeRequired;
        if (!c.desktop_layout_workspace_set(scene, args.workspace, args.layout != .floating)) return error.Unavailable;
        return .{ .ok = .handled };
    }
    if (action == .switch_workspace) {
        const id = action.switch_workspace.workspace;
        if (id == 0 or id > workspace.count) return error.InvalidWorkspace;
        if (!c.desktop_workspace_select(scene, id)) return error.Busy;
        return .{ .ok = .handled };
    }
    return @import("native_ipc_windows.zig").perform(scene, a, action);
}

pub fn row(self: Desktop, s: *c.struct_surface) ?p.WindowData {
    if (!@import("native_seat_windows.zig").presentAny(s)) return null;
    const box = c.window_bounds(s);
    var pid: c.pid_t = 0;
    // Xwayland's Wayland peer PID identifies the bridge, not the app.
    if (!s.xwayland) c.wl_client_get_credentials(c.wl_resource_get_client(s.base), &pid, null, null);
    return .{
        .id = s.map_id,
        .app_id = if (s.app_id != null) std.mem.span(s.app_id) else null,
        .title = if (s.title != null) std.mem.span(s.title) else null,
        .backend = if (s.xwayland) "xwayland" else "xdg",
        .pid = if (pid > 0) pid else null,
        .is_focused = self.scene.focused_window == s.map_id and workspace.visible(s) and !s.minimized,
        .is_minimized = s.minimized,
        .tab_group_front = if (s.tab_peer == 0) null else if (s.tab_hidden) s.tab_peer else s.map_id,
        .tab_group_index = if (s.tab_peer == 0) null else @intFromBool(s.tab_second),
        .zoom_percent = if (s.window_zoom == 0) 100 else s.window_zoom,
        .is_maximized = s.maximized,
        .workspace_id = if (self.scene.workspace_enabled) workspace.slot(s) else 1,
        .is_modal = s.modal,
        .is_always_on_top = @import("native_window_rules.zig").alwaysOnTop(s),
        .parent_id = if (s.owner != null and s.owner.*.map_id != 0) s.owner.*.map_id else null,
        .placement = if (s.fullscreen) "fullscreen" else if (s.maximized) "maximized" else if (s.tile != 0) "manual" else if (s.automatic_box.width != 0) "automatic" else "floating",
        .floating_override = if (s.automatic_override) s.automatic_floating else null,
        .x = box.x,
        .y = box.y,
        .width = box.width,
        .height = box.height,
    };
}

pub fn windows(self: Desktop, a: A) ![]const p.WindowData {
    var result: std.ArrayList(p.WindowData) = .empty;
    var it = @import("native_resource.zig").Surfaces.init(&self.scene.surfaces);
    while (it.next()) |s| try result.append(a, self.row(s) orelse continue);
    return result.items;
}

pub fn focused(self: Desktop) !?p.WindowData {
    if (self.scene.focused_window == 0) return null;
    var it = @import("native_resource.zig").Surfaces.init(&self.scene.surfaces);
    while (it.next()) |s| {
        if (s.map_id != self.scene.focused_window) continue;
        const win = self.row(s) orelse return null;
        return if (win.is_focused) win else null;
    }
    return null;
}

fn primary(self: Desktop, a: A) !?[]const u8 {
    for (try settings.list(self.host, a)) |*info| {
        if (info.enabled and info.head == 0) return settings.nameOf(info);
    }
    return null;
}

pub fn outputs(self: Desktop, a: A) ![]const p.OutputData {
    const main = try self.primary(a);
    const items = try settings.outputs(self.host, a);
    const result = try a.alloc(p.OutputData, items.len);
    for (items, result) |item, *out| {
        const active = if (main) |name| std.mem.eql(u8, name, item.name) else false;
        out.* = .{
            .name = item.name,
            .enabled = item.enabled and !self.scene.displays_dark,
            .x = item.x,
            .y = item.y,
            .logical_width = item.logical_width,
            .logical_height = item.logical_height,
            .bottom_exclusion = if (active and self.host.bar.position == .bottom) self.host.bar.box.height else 0,
            .buffer_width = item.width,
            .buffer_height = item.height,
            .scale = item.scale,
            .transform = @tagName(item.transform),
            .refresh_hz = if (item.refresh_mhz > 0) @as(f32, @floatFromInt(item.refresh_mhz)) / 1000 else 60,
            .is_focused = active,
            .adaptive_sync = @tagName(item.adaptive_sync),
            .hdr = @tagName(item.hdr),
            .hdr_active = item.hdr_active,
            .hdr_supported = item.hdr_supported,
            .hdr_refused = item.hdr_refused,
            .sdr_white = item.sdr_white,
            .scroll_direction = @tagName(item.scroll_direction),
        };
    }
    return result;
}

pub fn workspaces(self: Desktop, a: A) ![]const p.WorkspaceData {
    const main = try self.primary(a);
    var now: c.struct_desktop_workspace_state = .{};
    c.desktop_workspace_state(self.scene, &now);
    const result = try a.alloc(p.WorkspaceData, workspace.count);
    var n: usize = 0;
    for (1..workspace.count + 1) |i| {
        const bit = workspace.bit(@intCast(i));
        if (now.existing & bit == 0) continue;
        const split = now.split_mode and now.floating & bit == 0;
        const strip = @import("native_auto_layout.zig").stripOf(self.scene, @intCast(i), 0);
        const columns = if (strip) |value| try stripColumns(a, value) else &.{};
        var strips: std.ArrayList(p.WorkspaceData.OutputStrip) = .empty;
        for (0..self.scene.head_count) |head| {
            const value = @import("native_auto_layout.zig").stripOf(self.scene, @intCast(i), head) orelse continue;
            try strips.append(a, .{ .output = headName(self.scene, @intCast(head)).?, .columns = try stripColumns(a, value), .view = value.view, .direction = @tagName(value.direction) });
        }
        result[n] = .{
            .output_strips = if (strips.items.len > 1) strips.items else null,
            .id = i,
            .name = try std.fmt.allocPrint(a, "{d}", .{i}),
            .output = main,
            .is_visible = main != null and now.current == i,
            .is_focused = main != null and now.current == i,
            .layout = if (split) (if (now.scroll_mode) "scrolling" else "split") else "floating",
            .columns = columns,
            .view = if (strip) |value| value.view else 0,
            .direction = if (strip) |value| @tagName(value.direction) else null,
            .automatic = split,
            .window_gap = if (self.host.preferences) |*prefs| prefs.compositor.windowGap() else if (now.enabled) 8 else 0,
        };
        n += 1;
    }
    return result[0..n];
}

fn stripColumns(a: A, strip: *const @import("scroll_layout.zig").Strip) ![]const @import("config").workspace_layout.Column {
    const types = @import("config").workspace_layout;
    const columns = try a.alloc(types.Column, strip.columns.items.len);
    for (columns, strip.columns.items) |*out, column| {
        const members = try a.alloc(types.ColumnMember, column.cells.items.len);
        for (members, column.cells.items) |*item, cell| item.* = .{ .id = cell.member.key.id, .weight = cell.weight };
        out.* = .{ .width = column.width, .members = members };
    }
    return columns;
}

fn shellSnapshot(self: Desktop) p.ShellStateData {
    if (self.scene.head_count == 0) return .{};
    const head = self.scene.heads[0].box;
    var summary = @import("native_shell_state.zig").summary(&self.host.bar, .{ .name = headName(self.scene, 0).?, .x = head.x, .y = head.y }, true);
    if (settingsState(self.scene)) |panel| summary.control_center = panel;
    return summary;
}

/// A Settings window is an ordinary mapped XDG client, not a bar panel.
/// As on Classic, the app identity is the normal desktop identity, and the
/// welcome instance also counts. Do not consult a launch token or an old
/// inspection socket to claim that it mapped.
pub fn settingsWindow(scene: *c.struct_server) ?*c.struct_surface {
    var newest: ?*c.struct_surface = null;
    var it = @import("native_resource.zig").Surfaces.init(&scene.surfaces);
    while (it.next()) |s| {
        if (s.xwayland or s.top == null or s.owner != null or s.app_id == null or !@import("native_seat_windows.zig").presentAny(s)) continue;
        const id = std.mem.span(s.app_id);
        if (!std.mem.eql(u8, id, "rediwm-settings") and !std.mem.eql(u8, id, "rediwm-welcome")) continue;
        if (scene.focused_window == s.map_id) return s;
        if (newest == null or newest.?.map_id < s.map_id) newest = s;
    }
    return newest;
}

pub fn settingsState(scene: *c.struct_server) ?p.PanelStateData {
    const top = settingsWindow(scene) orelse return null;
    // This base does not advertise xdg-decoration: its installed AppKit
    // Settings always draws the CSD titlebar. The inspection socket describes
    // the body beneath it. Use the same configured AppKit metric, not a scaled guess.
    // Once server-side decorations are negotiated, use the actual mode here.
    const geometry = @import("native_settings_panel_geometry.zig");
    const logical = geometry.bodyBox(rect(c.window_bounds(top)), @import("app_kit").window.csdTitlebarHeight()) orelse return null;
    const body = rect(@import("native_canvas.zig").displayBox(top, .{
        .x = logical.x, .y = logical.y, .width = logical.width, .height = logical.height,
    }));
    return .{
        .state = if (top.minimized) "minimized" else "open",
        .is_settled = geometrySettled(scene, top),
        .box = body,
    };
}

/// A test request takes the same real focus and worker launch path as the
/// desktop, not synthetic IPC state. The existing private fixture authority
/// and active-seat epoch are rechecked on each request.
pub fn settingsPanel(context: *anyopaque, action: p.Action) !void {
    if (!@import("native_options").kms or !@import("native_options").test_input) return error.Unsupported;
    const host = Host.from(context);
    if (!@import("native_test_motion.zig").fixture(host)) return error.PermissionDenied;
    if (action == .open_appearance and !@import("native_test_motion.zig").isolatedFixture(host)) return error.PermissionDenied;
    const normalized: p.Action = if (action == .open_appearance) .{ .open_control_center = .{ .page = .appearance } } else action;
    _ = try epoch(host);
    const scene: *c.struct_server = @ptrCast(@alignCast(host.server));
    const seat = scene.seat orelse return error.Unavailable;
    if (seat.*.buttons != 0 or seat.*.transfer != null or seat.*.grab.target != null or
        c.popup_grab(scene) != null or seat.*.switcher.count != 0 or seat.*.switcher_pointer_grab or
        seat.*.xdg_menu_target != 0 or seat.*.xdg_menu_opener_grab or
        (seat.*.focus != null and seat.*.focus.*.root != null and seat.*.focus.*.root.*.layer != null)) return error.Busy;
    const existing = settingsWindow(scene);
    switch (normalized) {
        .open_control_center => |args| {
            if (!settings.installed() or host.app == null) return error.Unavailable;
            if (existing) |top| {
                if (c.seat_focus_window_id(seat, top.map_id) != 1) return error.Busy;
            }
            // Close only actual shell UI, and coalesce the normal dispatch.
            // Do not make wait predicates request rendering.
            if (host.bar.menuOpen()) {
                host.bar.dismiss();
                c.desktop_changed(scene);
            }
            try settings.requestExternal(host, args.page, existing != null);
        },
        .close_panel => |args| {
            if (!std.mem.eql(u8, args.panel, "control_center")) return error.Unsupported;
            if (existing) |top| c.window_close(top);
        },
        else => return error.Unsupported,
    }
}
/// Only a verified private fixture caller can retain a single shell-owned
/// unmodified key over a Start close/reopen. No client or physical chord,
/// pointer/scroll lease, or unrelated menu may cross that lifetime boundary.
pub fn ownedStartKey(host: *Host, caller: ?u64) bool {
    if (!@import("native_options").kms or !@import("native_options").test_input) return false;
    if (!@import("native_test_motion.zig").isolatedFixture(host)) return false;
    _ = epoch(host) catch return false;
    const owner = caller orelse return false;
    const scene: *c.struct_server = @ptrCast(@alignCast(host.server));
    const seat = @import("native_seat.zig").shellMenuSeat(scene) orelse return false;
    if (scene.cancel_test_keys == null or scene.cancel_test_buttons != null or scene.cancel_test_scroll != null or
        seat.focus != null or seat.selected != null or seat.depressed != 0 or seat.latched != 0) return false;
    const input: *c.struct_direct_input = @ptrCast(scene.direct_input_owner orelse return false);
    var keys: [1]u32 = undefined;
    var button: u32 = 0;
    return c.direct_input_test_held(input, owner, &keys, keys.len, &button) == 1 and button == 0;
}

/// Private shell menu actions use the ordinary seat ownership guard and
/// actual model/keyboard path. Opening the power menu never selects an action.
pub fn shellPanel(context: *anyopaque, caller: u64, action: p.Action) !void {
    if (!@import("native_options").kms or !@import("native_options").test_input) return error.Unsupported;
    const host = Host.from(context);
    if (!@import("native_test_motion.zig").isolatedFixture(host)) return error.PermissionDenied;
    _ = try epoch(host);
    const scene: *c.struct_server = @ptrCast(@alignCast(host.server));
    const seat = @import("native_seat.zig").shellMenuSeat(scene) orelse return error.Busy;
    if (scene.cancel_test_buttons != null or scene.cancel_test_scroll != null) return error.Busy;
    if (scene.cancel_test_keys != null) {
        const closing_start = action == .close_panel and std.mem.eql(u8, action.close_panel.panel, "start_menu") and host.bar.activeMenu() == .start;
        if (!closing_start or !ownedStartKey(host, caller)) return error.Busy;
    }
    const app = if (host.app) |*value| value else return error.Unavailable;
    switch (action) {
        .open_power_menu => {
            if (!host.bar.visible or host.bar.work.width <= 0 or host.bar.work.height <= 0) return error.Unavailable;
            if (host.bar.power_menu.open) return;
            host.shell_ime.retire(&host.bar, app);
            // Reuse the actual shortcut's menu opening path, never an
            // action inside the menu. Unlike a shortcut, repeated open is
            // idempotent (checked above).
            _ = @import("native_desktop_keyboard.zig").shellShortcut(context, c.SHORTCUT_POWER);
            @import("native_seat_focus.zig").sync(seat);
            c.desktop_changed(scene);
            if (!host.bar.power_menu.open or host.bar.power_menu.box.width <= 0 or host.bar.power_menu.box.height <= 0)
                return error.Unavailable;
        },
        .close_panel => |args| {
            const active = host.bar.activeMenu();
            const open = if (std.mem.eql(u8, args.panel, "start_menu"))
                active == .start or active == .emoji
            else if (std.mem.eql(u8, args.panel, "power_menu"))
                active == .power_menu
            else
                return error.Unsupported;
            if (!open) return;
            host.text_paste.cancel();
            host.shell_ime.retire(&host.bar, app);
            host.bar.dismiss();
            host.bar.layoutMenu();
            host.bar.dirty = true;
            host.keys.reset();
            @import("native_seat_focus.zig").sync(seat);
            c.desktop_changed(scene);
        },
        else => return error.Unsupported,
    }
}

test {
    _ = @import("native_ipc_tests.zig");
}

const native_ipc_waits = @import("native_ipc_waits.zig");
pub const windowEpoch = native_ipc_waits.windowEpoch;
pub const epoch = native_ipc_waits.epoch;
pub const launchEpoch = native_ipc_waits.launchEpoch;
pub const launchToken = native_ipc_waits.launchToken;
pub const launchStarted = native_ipc_waits.launchStarted;
pub const widgetWait = native_ipc_waits.widgetWait;
pub const geometrySettled = native_ipc_waits.geometrySettled;
pub const matches = native_ipc_waits.matches;
pub const frameLayout = native_ipc_waits.frameLayout;
pub const outputExists = native_ipc_waits.outputExists;
pub const wallpaperModeset = native_ipc_waits.wallpaperModeset;
pub const frameSubmitted = native_ipc_waits.frameSubmitted;
pub const framePresented = native_ipc_waits.framePresented;

// The renderer build choice and actual initialized graphics context are
// independent from the saved setting (Clint uses a build-selected renderer).
pub fn runtimeRenderer(compiled: []const u8, ready: bool) struct { active: []const u8, fallback: bool } {
    if (std.mem.eql(u8, compiled, "pixman")) return .{ .active = "pixman", .fallback = false };
    return if (ready) .{ .active = compiled, .fallback = false } else .{ .active = "pixman", .fallback = true };
}

fn runtimeInfo(self: Desktop) !p.Response {
    const ipc = self.host.ipc orelse return error.Unsupported;
    const scene = self.scene;
    // Match the actual renderer selection in native_render.zig.
    const compiled: []const u8 = if (@hasDecl(c, "gles_start")) "gles2" else if (@hasDecl(c, "vulkan_start")) "vulkan" else "pixman";
    const actual = runtimeRenderer(compiled, scene.graphics != null);
    const nested = scene.backend != null and scene.backend.*.single_nested_output;
    const enabled = scene.xwayland != null and scene.xwm != null and !scene.awaiting_x11;
    const prefs = if (self.host.preferences) |*value| value else null;
    return .{ .ok = .{ .runtime_info = .{
        .compositor = "rediwm-clint",
        .wlroots_version = "none",
        .backend = if (scene.backend == null) "headless" else if (nested) "wayland" else "drm",
        .renderer = actual.active,
        .renderer_fallback = actual.fallback,
        .renderer_setting = if (prefs) |value| @tagName(value.compositor.renderer) else "auto",
        .outputs_count = scene.head_count,
        .audio_available = self.host.audio.manager != null,
        .session_id = &ipc.session_id,
        .xwayland_enabled = enabled,
        // Never report the parent session's DISPLAY or Xauthority.
        .xwayland_display = if (enabled) self.host.xserver.displayName() else null,
        .xwayland_native_scaling = enabled and self.host.xserver.native_scaling,
        .xwayland_scale = if (enabled) scene.x11_scale else 1,
        .current_desktop = @import("child_env.zig").desktop_name,
        .nested = nested,
    } } };
}

pub fn headName(scene: *const c.struct_server, head: c_uint) ?[]const u8 {
    if (head >= scene.head_count) return null;
    return std.mem.sliceTo(&scene.heads[head].mode.name, 0);
}

test {
    _ = @import("native_title_text.zig");
    _ = @import("native_frame_receipt.zig");
    _ = @import("native_wallpaper_receipt.zig");
    _ = @import("native_shell_state.zig");
    _ = @import("native_test_motion.zig");
    _ = @import("native_test_screenshot.zig");
}
