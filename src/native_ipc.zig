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

fn layerSurfaces(self: Desktop, a: A) !p.Response {
    var rows: std.ArrayList(p.LayerSurfaceData) = .empty;
    var it = @import("native_resource.zig").Surfaces.init(&self.scene.surfaces);
    while (it.next()) |surface| {
        if (surface.layer == null or surface.tree == null) continue;
        const layer: *c.struct_layer = surface.layer;
        const tree: *c.struct_rediwm_tree = surface.tree;
        // The initial level is part of the role request. After its first
        // commit, never expose pending state as applied geometry or policy.
        const state = layer.current;
        const level = if (state.initialized) state.level else layer.initial_level;
        const name: []const u8 = switch (level) {
            c.ZWLR_LAYER_SHELL_V1_LAYER_BACKGROUND => "background",
            c.ZWLR_LAYER_SHELL_V1_LAYER_BOTTOM => "bottom",
            c.ZWLR_LAYER_SHELL_V1_LAYER_TOP => "top",
            c.ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY => "overlay",
            else => return error.InvalidLayerState,
        };
        const live_head: ?*c.struct_output_head = for (self.scene.heads[0..self.scene.head_count]) |*head| {
            if (layer.head == @as([*c]c.struct_output_head, head)) break head;
        } else null;
        const output: []const u8 = if (live_head) |head| std.mem.sliceTo(&head.mode.name, 0) else "none";
        const buffer = surface.visual.buffer;
        const has_image = buffer != null and buffer.*.image != null;
        var width: i32 = 0;
        var height: i32 = 0;
        if (has_image) c.rediwm_buffer_size(buffer, &width, &height);
        const namespace: []const u8 = if (layer.namespace_len == 0) "" else if (layer.namespace_name != null)
            layer.namespace_name[0..layer.namespace_len]
        else
            return error.InvalidLayerState;
        try rows.append(a, .{
            .namespace = namespace,
            .output = output,
            .layer = name,
            .exclusive_zone = state.request.zone,
            .keyboard_interactive = state.keyboard != c.ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_NONE,
            .mapped = has_image and state.initialized and live_head != null and tree.node.enabled,
            // Configured box is a proposal; only the actual scene position
            // and committed buffer's logical destination describe content.
            .box = .{ .x = tree.node.x, .y = tree.node.y, .width = width, .height = height },
        });
    }
    return .{ .ok = .{ .layer_surfaces = .{ .surfaces = rows.items } } };
}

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

fn row(self: Desktop, s: *c.struct_surface) ?p.WindowData {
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

/// Coordinates use the selected output's logical origin, just like Classic.
fn hitTest(self: Desktop, a: A, args: @FieldType(p.Request, "hit_test")) !p.Response {
    const scene = self.scene;
    if (scene.head_count == 0) return .{ .err = "NoOutput" };
    const index: c_uint = if (args.output) |name| blk: {
        for (0..scene.head_count) |i| {
            if (std.mem.eql(u8, name, headName(scene, @intCast(i)).?)) break :blk @intCast(i);
        }
        return .{ .err = try std.fmt.allocPrint(a, "UnknownOutput: {s}", .{name}) };
    } else blk: {
        // Classic chooses the output under the current pointer first.
        if (scene.seat != null and scene.seat.*.inside) {
            const px = c.wl_fixed_to_double(scene.seat.*.x);
            const py = c.wl_fixed_to_double(scene.seat.*.y);
            for (0..scene.head_count) |i| {
                if (c.rediwm_snap_contains(scene.heads[i].box, px, py)) break :blk @intCast(i);
            }
        }
        break :blk 0;
    };
    const head = scene.heads[index].box;
    // Addition happens before conversion so hostile i32 offsets cannot wrap.
    const lx: f64 = @floatFromInt(@as(i64, head.x) + args.x);
    const ly: f64 = @floatFromInt(@as(i64, head.y) + args.y);
    var result: p.HitTestResult = .{
        .target_type = "none",
        .layout_x = lx,
        .layout_y = ly,
        .local_x = 0,
        .local_y = 0,
        .output = headName(scene, index).?,
    };
    if (!c.output_contains(scene, lx, ly)) return .{ .ok = .{ .hit_test = result } };
    const limit = @as(f64, @floatFromInt(std.math.maxInt(c.wl_fixed_t))) / 256;
    if (lx < -limit - 1.0 / 256.0 or ly < -limit - 1.0 / 256.0 or lx > limit or ly > limit) return error.InvalidCoordinates;
    if (scene.seat != null and (scene.seat.*.switcher.count != 0 or scene.seat.*.switcher_pointer_grab)) return error.UnsupportedHitTarget;

    var sx: c.wl_fixed_t = 0;
    var sy: c.wl_fixed_t = 0;
    // The seat and this query share scene_view_at, including exact applied
    // stacking, input regions, workspaces and noninteractive overlays.
    const view: *c.struct_scene_view = c.scene_view_at(scene, c.wl_fixed_from_double(lx), c.wl_fixed_from_double(ly), &sx, &sy) orelse return .{ .ok = .{ .hit_test = result } };
    const bar = &self.host.bar;
    if (view.surface) |surface| {
        const root: *c.struct_surface = surface.*.root orelse return error.Unavailable;
        if (root.lock_role or root.lock_head != null) return error.SessionLocked;
        // Panel input consumes the full desktop during a modal shell menu;
        // do not report the client below it as an interactive hit. The
        // focused input-method popup is the same explicit seat exception.
        if (bar.menuOpen() and bar.menuVisible() and (bar.visible or bar.picker.open or bar.window_menu.xdg) and
            !(root.ime_role and scene.seat != null and scene.seat.*.text.shell_token != 0)) return error.UnsupportedHitTarget;
        result.local_x = c.wl_fixed_to_double(sx);
        result.local_y = c.wl_fixed_to_double(sy);
        if (root.ime_role) {
            result.target_type = "input_popup";
        } else if (root.layer != null) {
            result.target_type = "layer";
        } else if (root.x_unmanaged) {
            result.target_type = "xwayland_unmanaged";
        } else if (@import("native_surface_role.zig").isWindow(root) and root.map_id != 0) {
            result.target_type = "window";
            result.window_id = root.map_id;
        } else return error.UnsupportedHitTarget;
    } else {
        result.local_x = lx - @as(f64, @floatFromInt(view.box.x));
        result.local_y = ly - @as(f64, @floatFromInt(view.box.y));
        switch (c.desktop_scene_hit_kind(scene, view)) {
            c.DESKTOP_HIT_BACKGROUND => {
                if (bar.menuOpen() and bar.menuVisible() and (bar.visible or bar.picker.open or bar.window_menu.xdg)) return error.UnsupportedHitTarget;
                result.target_type = "desktop";
            },
            c.DESKTOP_HIT_PANEL => {
                // The scene and retained model must agree, otherwise the
                // newly arranged control may not be in the applied buffer.
                if (bar.picker.open or (bar.window_menu.open and bar.window_menu.xdg)) return error.UnsupportedHitTarget;
                if (!bar.visible or bar.dirty or !appliedBox(view.box, scene.heads[0].box, bar.box)) return error.Busy;
                result.target_type = "taskbar";
                const x = result.local_x + @as(f64, @floatFromInt(bar.box.x));
                const y = result.local_y + @as(f64, @floatFromInt(bar.box.y));
                result.widget = if (!bar.tray.open() and bar.tray.targetAt(x, y, bar.box) != null)
                    "app_tray"
                else
                    barWidget(@import("taskbar/native_bar_input.zig").targetAt(bar, x, y));
            },
            c.DESKTOP_HIT_MENU => {
                const box = bar.menuBox();
                // In this base ordinary panels are on the primary head.
                // Secondary capture/XDG menus have no Classic inspection
                // counterpart and should not expose stale model geometry.
                if (bar.dirty or !bar.menuVisible() or !appliedBox(view.box, scene.heads[0].box, box)) return error.Busy;
                result.target_type = switch (bar.activeMenu()) {
                    .start => "start_menu",
                    .calendar => "calendar",
                    .power_menu => "power_menu",
                    .volume => "volume_popup",
                    .battery => "battery_popup",
                    .network => if (bar.network.mode == .wired) return error.UnsupportedHitTarget else "wifi_popup",
                    .transfers => "transfers_popup",
                    .notices => "notification_center",
                    .none => "toast",
                    else => return error.UnsupportedHitTarget,
                };
                // Child controls need their own painted identity receipts.
                // Do not guess a widget or notification ID from broad boxes.
            },
            else => return error.UnsupportedHitTarget,
        }
    }
    return .{ .ok = .{ .hit_test = result } };
}

fn appliedBox(view: c.struct_rediwm_snap, head: c.struct_rediwm_snap, box: @import("taskbar/native.zig").Box) bool {
    return view.x == @as(i64, head.x) + box.x and view.y == @as(i64, head.y) + box.y and
        view.width == box.width and view.height == box.height;
}

fn barWidget(id: u64) []const u8 {
    const Bar = @import("taskbar/native.zig");
    return switch (id) {
        0 => "none",
        Bar.start_id => "start_button",
        Bar.clock_id => "clock",
        Bar.battery_id => "battery",
        Bar.capture_id => "capture_indicator",
        Bar.capture_folder_id => "capture_folder",
        Bar.capture_dismiss_id => "capture_dismiss",
        Bar.wifi_id, Bar.wired_id, Bar.power_id, Bar.volume_id, Bar.notice_id, Bar.transfer_id, Bar.source_id => "tray",
        Bar.workspace_id => "workspace",
        else => "chip",
    };
}

fn rect(box: c.struct_rediwm_snap) p.RectData {
    return .{ .x = box.x, .y = box.y, .width = box.width, .height = box.height };
}

fn surfaceColor(surface: *const c.struct_surface, root: bool) p.WindowDebugResult.SurfaceColor {
    const image = surface.visual.buffer.*.image;
    const color = surface.color;
    return .{
        .root = root,
        .buffer_width = if (image != null) c.pixman_image_get_width(image) else 0,
        .buffer_height = if (image != null) c.pixman_image_get_height(image) else 0,
        .transfer = if (!color.tagged) null else switch (color.transfer) {
            c.TRANSFER_SRGB => "srgb",
            c.TRANSFER_PQ => "st2084_pq",
            c.TRANSFER_LINEAR => "ext_linear",
            c.TRANSFER_GAMMA22 => "gamma22",
            else => null,
        },
        .primaries = if (!color.tagged) null else if (color.wide) "bt2020" else "srgb",
    };
}

fn windowDebug(self: Desktop, a: A, id: u64) !p.Response {
    var it = @import("native_resource.zig").Surfaces.init(&self.scene.surfaces);
    while (it.next()) |s| {
        if (s.map_id != id) continue;
        const row_data = self.row(s) orelse break;
        const node = s.visual.buffer;
        const image = node.*.image orelse break;
        const client_box = rect(c.window_bounds(s));
        const crop = node.*.src_box;
        var names: std.ArrayList([]const u8) = .empty;
        for (0..self.scene.head_count) |i| {
            if (s.visual.outputs & (@as(u32, 1) << @intCast(i)) != 0)
                try names.append(a, headName(self.scene, @intCast(i)).?);
        }
        var colors: std.ArrayList(p.WindowDebugResult.SurfaceColor) = .empty;
        try colors.append(a, surfaceColor(s, true));
        var child_it = @import("native_resource.zig").Surfaces.init(&self.scene.surfaces);
        while (child_it.next()) |child| {
            if (child != s and child.root == s and child.subsurface != null and child.visual.buffer != null and child.visual.buffer.*.image != null)
                try colors.append(a, surfaceColor(child, false));
        }
        const seat = self.scene.seat;
        // The native control band is a separate applied scene attachment.
        // Report actual painted geometry, including its entire occupied rim,
        // rather than guessing from the current theme or pending configure.
        const frame = @import("native_band.zig").displayedFrame(s);
        const frame_depth = if (frame) |f| f.depth else 0;
        return .{ .ok = .{ .window_debug = .{
            .id = id,
            .title = row_data.title,
            .app_id = row_data.app_id,
            .pid = row_data.pid,
            .client_box = client_box,
            .chrome_box = if (frame) |f| rect(f.box) else client_box,
            .titlebar_height = frame_depth,
            .footer_height = frame_depth,
            .frame_border = frame_depth,
            .frame_radius = 0,
            .decoration_mode = if (frame != null) "server" else "client",
            .minimized = s.minimized,
            .maximized = s.maximized,
            .fullscreen = s.fullscreen,
            .is_resizing = seat != null and (seat.*.grab.target == s or seat.*.grab.peer == s) and seat.*.grab.edges != 0,
            .zoom_percent = row_data.zoom_percent,
            .source_box = .{ .x = crop.x, .y = crop.y, .width = crop.width, .height = crop.height },
            .buffer_width = c.pixman_image_get_width(image),
            .buffer_height = c.pixman_image_get_height(image),
            .buffer_scale = @floatFromInt(s.committed_buffer_scale),
            .buffer_transform = @tagName(std.enums.fromInt(@import("config").output_transform.Transform, node.*.transform) orelse return error.InvalidTransform),
            .configure_serial = s.debug_configure_serial,
            .ack_serial = s.debug_applied_ack_serial,
            .outputs = names.items,
            .edge_sample = "none",
            .surface_colors = colors.items,
        } } };
    }
    return .{ .err = try std.fmt.allocPrint(a, "UnknownWindow: {d}", .{id}) };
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
            .enabled = item.enabled,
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

fn settingsState(scene: *c.struct_server) ?p.PanelStateData {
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

test "native read IPC scene snapshots follow head removal and fractional scale" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scene = try a.create(c.struct_server);
    scene.* = std.mem.zeroes(c.struct_server);
    c.wl_list_init(&scene.surfaces);
    c.wl_list_init(&scene.transactions);
    const host = try a.create(Host);
    host.* = .{ .io = t.io, .env = .empty, .socket = "fixture", .managed_seat = false, .server = scene };
    scene.head_count = 1;
    const head = &scene.heads[0];
    @memcpy(head.mode.name[0..4], "TEST");
    head.mode.scale = 150;
    head.mode.width = 1500;
    head.mode.height = 900;
    head.mode.refresh_mhz = 59940;
    head.box = .{ .x = -1200, .width = 1200, .height = 720 };
    const items = (try query(host, a, .outputs)).ok.outputs;
    try t.expectEqual(@as(usize, 1), items.len);
    try t.expectEqualStrings("TEST", items[0].name);
    try t.expect(items[0].is_focused and items[0].x == -1200 and items[0].scale == 1.25);
    try t.expect(items[0].buffer_width == 1500 and items[0].logical_width == 1200);
    host.bar.visible = true;
    host.bar.box = .{ .x = 10, .y = 680, .width = 800, .height = 40 };
    const detail = (try query(host, a, .{ .get_shell_state = .{} })).ok.shell_state;
    try t.expect(detail.taskbars.len == 1 and detail.taskbars[0].box.x == -1190);
    try t.expectEqualStrings("TEST", detail.taskbars[0].output);
    try t.expectEqualStrings("UnknownOutput: missing", (try query(host, a, .{ .get_shell_state = .{ .output = "missing" } })).err);
    scene.head_count = 0;
    try t.expectEqualStrings("NoOutput", (try query(host, a, .{ .get_shell_state = .{} })).err);
    try t.expect((try query(host, a, .outputs)).ok.outputs.len == 0);
    try t.expect((try query(host, a, .focused_window)).ok.focused_window == null);
    const slots = (try query(host, a, .workspaces)).ok.workspaces;
    try t.expect(slots.len == 1 and slots[0].output == null and !slots[0].is_visible);

    // A mapped X window on a hidden workspace. The opaque XWM marker
    // identifies the role only. There is no X server or peer PID.
    var resource: c.struct_wl_resource = undefined;
    var tree: c.struct_rediwm_tree = .{};
    var buffer: c.struct_rediwm_buffer = .{};
    const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 8, 8, null, 0) orelse return error.OutOfMemory;
    defer _ = c.pixman_image_unref(image);
    buffer.image = image;
    var identity = "sample.app".*;
    var surface: c.struct_surface = .{
        .base = &resource,
        .xwayland = true,
        .xwindow = @ptrCast(&resource),
        .app_id = &identity,
        .map_id = 10,
        .server = scene,
        .workspace_id = 2,
        .tree = &tree,
    };
    surface.visual.buffer = &buffer;
    surface.window.geometry = .{ .width = 8, .height = 8 };
    tree.node.x = -12;
    buffer.src_box = .{ .x = 2, .y = 1, .width = 4, .height = 6 };
    buffer.dst_width = 8;
    buffer.dst_height = 8;
    buffer.transform = c.WL_OUTPUT_TRANSFORM_90;
    surface.committed_buffer_scale = 2;
    surface.pending_scale = 3;
    surface.pending_transform = c.WL_OUTPUT_TRANSFORM_180;
    surface.debug_configure_serial = 99;
    surface.debug_applied_ack_serial = 98;
    surface.pending_window.ack.serial = 99;
    surface.color = .{ .tagged = true, .transfer = c.TRANSFER_PQ, .wide = true };
    scene.workspace_enabled = true;
    c.wl_list_insert(&scene.surfaces, &surface.link);
    scene.focused_window = surface.map_id;
    const debug = (try query(host, a, .{ .get_window_debug = .{ .id = 10 } })).ok.window_debug;
    try t.expect(debug.client_box.x == -12 and debug.chrome_box.width == 8);
    try t.expect(debug.buffer_width == 8 and debug.buffer_height == 8 and debug.buffer_scale == 2);
    try t.expect(debug.source_box.x == 2 and debug.source_box.height == 6);
    try t.expectEqualStrings("90", debug.buffer_transform);
    try t.expect(debug.configure_serial == 99 and debug.ack_serial == 98 and debug.outputs.len == 0);
    try t.expectEqualStrings("st2084_pq", debug.surface_colors[0].transfer.?);
    try t.expectEqualStrings("bt2020", debug.surface_colors[0].primaries.?);
    try t.expectEqualStrings("UnknownWindow: 404", (try query(host, a, .{ .get_window_debug = .{ .id = 404 } })).err);
    surface.xwayland = false;
    surface.top = &resource;
    const settled: p.WaitCondition = .{ .window_geometry_settled = .{ .id = 10 } };
    try t.expect(!matches(host, settled)); // pending configure/ACK
    surface.pending_window.ack = .{};
    surface.debug_applied_ack_serial = 99;
    try t.expect(matches(host, settled));
    var update: c.struct_update = .{ .owner = &surface, .image = image, .width = 6, .height = 8 };
    update.window.geometry = surface.window.geometry;
    c.wl_list_insert(&scene.transactions, &update.queue);
    try t.expect(!matches(host, settled)); // actual queued size change
    update.width = buffer.dst_width;
    update.height = buffer.dst_height;
    try t.expect(matches(host, settled)); // unchanged-size content queue
    c.wl_list_remove(&update.queue);
    surface.drag_restore.pending = true;
    try t.expect(!matches(host, settled));
    surface.drag_restore.pending = false;
    surface.xwayland = true;
    surface.top = null;

    try t.expect((try query(host, a, .focused_window)).ok.focused_window == null);
    const wins = (try query(host, a, .windows)).ok.windows;
    try t.expectEqual(@as(usize, 1), wins.len);
    try t.expectEqualStrings("sample.app", wins[0].app_id.?);
    try t.expect(wins[0].workspace_id == 2 and wins[0].pid == null and !wins[0].is_focused);
    var seat: c.struct_seat = .{};
    scene.seat = &seat;
    try t.expect(matches(host, .{ .window_focused = .{} }));
    try t.expect(matches(host, .{ .window_mapped = .{ .app_id = "sample.app" } }));
    try t.expect(!matches(host, .{ .window_mapped = .{ .title = "different" } }));
    try t.expect(matches(host, .{ .window_mapped = .{ .id = 10, .title = "different" } }));
    try t.expect(!matches(host, .{ .window_closed = .{ .id = 10 } }));
    surface.root = &surface;
    seat.focus = &surface;
    try t.expect(!matches(host, .{ .window_focused = .{ .id = 10 } }));
    scene.workspace_id = 2;
    try t.expect(matches(host, .{ .window_focused = .{ .id = 10 } }));
    try t.expect((try query(host, a, .focused_window)).ok.focused_window.?.id == surface.map_id);
    // Unmap can precede focus bookkeeping.
    buffer.image = null;
    try t.expectEqualStrings("UnknownWindow: 10", (try query(host, a, .{ .get_window_debug = .{ .id = 10 } })).err);
    try t.expect(matches(host, .{ .window_closed = .{ .id = 10 } }));
    try t.expect(!matches(host, .{ .window_focused = .{ .id = 10 } }));
    try t.expect((try query(host, a, .windows)).ok.windows.len == 0);
    try t.expect((try query(host, a, .focused_window)).ok.focused_window == null);
}

test "native read IPC hit picks applied overlapping surfaces and logical output origin" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scene = try a.create(c.struct_server);
    scene.* = std.mem.zeroes(c.struct_server);
    c.wl_list_init(&scene.stack);
    scene.head_count = 2;
    scene.heads[0].box = .{ .width = 800, .height = 600 };
    @memcpy(scene.heads[0].mode.name[0..1], "A");
    scene.heads[1].box = .{ .x = -900, .y = -100, .width = 800, .height = 600 };
    scene.heads[1].mode.scale = 150;
    @memcpy(scene.heads[1].mode.name[0..1], "B");
    const host = try a.create(Host);
    host.* = .{ .io = t.io, .env = .empty, .socket = "fixture", .managed_seat = false, .server = scene };
    var marker: c.struct_wl_resource = undefined;
    var buffer: c.struct_rediwm_buffer = .{};
    const point: p.Request = .{ .hit_test = .{ .x = 110, .y = 110, .output = "B" } };
    var lower: c.struct_surface = .{ .server = scene, .top = &marker, .map_id = 10, .workspace_id = 1 };
    var upper: c.struct_surface = .{ .server = scene, .top = &marker, .map_id = 20, .workspace_id = 1 };
    const box: c.struct_rediwm_snap = .{ .x = -800, .y = 0, .width = 100, .height = 100 };
    for ([_]*c.struct_surface{ &lower, &upper }) |surface| {
        surface.root = surface;
        surface.visual = .{
            .surface = surface,
            .buffer = &buffer,
            .box = box,
            .outputs = 2,
            .item = .{ .width = 100, .height = 100 },
        };
        c.wl_list_insert(scene.stack.prev, &surface.visual.link);
    }
    var hit = (try query(host, a, point)).ok.hit_test;
    try t.expectEqual(@as(?u64, 20), hit.window_id);
    try t.expectEqualStrings("window", hit.target_type);
    try t.expect(hit.layout_x == -790 and hit.layout_y == 10 and hit.local_x == 10 and hit.local_y == 10);
    try t.expectEqualStrings("B", hit.output.?);
    var seat: c.struct_seat = .{ .inside = true, .x = c.wl_fixed_from_double(-790), .y = c.wl_fixed_from_double(10) };
    scene.seat = &seat;
    try t.expectEqualStrings("B", (try query(host, a, .{ .hit_test = .{ .x = 110, .y = 110 } })).ok.hit_test.output.?);
    // Exactly on the right edge is outside this half-open client box.
    try t.expectEqualStrings("none", (try query(host, a, .{ .hit_test = .{ .x = 200, .y = 110, .output = "B" } })).ok.hit_test.target_type);

    // The production scene picker declines noninteractive OSD leaves.
    var overlay: c.struct_scene_view = .{ .outputs = 2, .box = box };
    c.wl_list_insert(scene.stack.prev, &overlay.link);
    scene.osd_view = &overlay;
    try t.expectEqual(@as(?u64, 20), (try query(host, a, point)).ok.hit_test.window_id);
    // An unknown compositor-owned leaf must not expose the window behind it.
    scene.osd_view = null;
    try t.expectError(error.UnsupportedHitTarget, query(host, a, point));
    c.wl_list_remove(&overlay.link);
    // A hidden workspace no longer receives input, even if its old leaf
    // is present in the retained stack.
    scene.workspace_enabled = true;
    upper.workspace_id = 2;
    try t.expectEqual(@as(?u64, 10), (try query(host, a, point)).ok.hit_test.window_id);
    // The actual per-buffer region predicate declines the upper leaf.
    upper.workspace_id = 1;
    var reject_buffer: c.struct_rediwm_buffer = .{
        .point_accepts_input = struct {
            fn reject(_: [*c]c.struct_rediwm_buffer, _: [*c]f64, _: [*c]f64) callconv(.c) bool {
                return false;
            }
        }.reject,
    };
    upper.visual.buffer = &reject_buffer;
    try t.expectEqual(@as(?u64, 10), (try query(host, a, point)).ok.hit_test.window_id);
    // A genuine layer surface is separate from managed windows.
    upper.visual.buffer = &buffer;
    upper.top = null;
    var layer: c.struct_layer = .{};
    upper.layer = &layer;
    hit = (try query(host, a, point)).ok.hit_test;
    try t.expectEqualStrings("layer", hit.target_type);
    try t.expect(hit.window_id == null);
    const outside = (try query(host, a, .{ .hit_test = .{ .x = std.math.maxInt(i32), .y = 0, .output = "B" } })).ok.hit_test;
    try t.expectEqualStrings("none", outside.target_type);
    try t.expectEqualStrings("UnknownOutput: absent", (try query(host, a, .{ .hit_test = .{ .x = 0, .y = 0, .output = "absent" } })).err);
    var locker: c.struct_lock = .{};
    scene.locker = &locker;
    try t.expectError(error.SessionLocked, query(host, a, point));
}

test "native read IPC taskbar target uses actual input geometry without hover update" {
    const t = std.testing;
    const Bar = @import("taskbar/native.zig");
    const bar = try t.allocator.create(Bar);
    defer t.allocator.destroy(bar);
    bar.* = .{};
    bar.box = .{ .x = 20, .y = 500, .width = 700, .height = 40 };
    bar.clock_box = .{ .x = 600, .width = 80, .height = 40 };
    bar.battery_box = .{ .x = 540, .width = 40, .height = 40 };
    bar.hover = Bar.battery_id;
    bar.dirty = false;
    const targetAt = @import("taskbar/native_bar_input.zig").targetAt;
    try t.expectEqualStrings("clock", barWidget(targetAt(bar, 630, 520)));
    try t.expectEqualStrings("battery", barWidget(targetAt(bar, 570, 520)));
    try t.expectEqualStrings("none", barWidget(targetAt(bar, 630, 499)));
    try t.expectEqual(Bar.battery_id, bar.hover);
    try t.expect(!bar.dirty);
}

test "native read IPC Settings waits and shell state track actual mapped toplevel" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scene = try a.create(c.struct_server);
    scene.* = std.mem.zeroes(c.struct_server);
    c.wl_list_init(&scene.surfaces);
    c.wl_list_init(&scene.transactions);
    scene.head_count = 1;
    @memcpy(scene.heads[0].mode.name[0..4], "TEST");
    scene.heads[0].box = .{ .x = -1200, .width = 1200, .height = 720 };
    const host = try a.create(Host);
    host.* = .{ .io = t.io, .env = .empty, .socket = "fixture", .managed_seat = false, .server = scene };
    try t.expect(!matches(host, .control_center_opened));
    try t.expect(matches(host, .control_center_closed));
    try t.expect((try query(host, a, .{ .get_shell_state = .{} })).ok.shell_state.control_center == null);

    var resource: c.struct_wl_resource = undefined;
    var tree: c.struct_rediwm_tree = .{};
    var buffer: c.struct_rediwm_buffer = .{};
    const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 16, 16, null, 0) orelse return error.OutOfMemory;
    defer _ = c.pixman_image_unref(image);
    buffer.image = image;
    var identity = "rediwm-settings".*;
    var surface: c.struct_surface = .{
        .base = &resource,
        .top = &resource,
        .app_id = &identity,
        .map_id = 8,
        .server = scene,
        .tree = &tree,
        .debug_configure_serial = 7,
        .debug_applied_ack_serial = 7,
    };
    surface.visual.buffer = &buffer;
    surface.window.geometry = .{ .width = 960, .height = 672 };
    tree.node.x = -1000;
    tree.node.y = 16;
    c.wl_list_insert(&scene.surfaces, &surface.link);
    defer c.wl_list_remove(&surface.link);

    try t.expect(matches(host, .control_center_opened));
    try t.expect(!matches(host, .control_center_closed));
    // Set the theme input explicitly: a configured titlebar height changes
    // the body in logical pixels, not the outer box.
    const theme = @import("ui").theme;
    const saved_chrome_height = theme.global.chrome_height;
    defer theme.global.chrome_height = saved_chrome_height;
    for ([_]i32{ 32, 46, 64 }) |height| {
        theme.global.chrome_height = @floatFromInt(height);
        const state = (try query(host, a, .{ .get_shell_state = .{} })).ok.shell_state.control_center.?;
        try t.expectEqualStrings("open", state.state);
        try t.expectEqual(p.RectData{ .x = -1000, .y = 16 + height, .width = 960, .height = 672 - height }, state.box);
        try t.expect(state.is_settled);
    }
    surface.pending_window.ack.serial = 9;
    try t.expect(!settingsState(scene).?.is_settled);
    surface.pending_window.ack.serial = 0;
    surface.minimized = true;
    try t.expectEqualStrings("minimized", settingsState(scene).?.state);
    // A committed, mapped window with some other app ID is not Settings.
    var foreign = "not-settings".*;
    surface.app_id = &foreign;
    try t.expect(!matches(host, .control_center_opened));
    try t.expect(matches(host, .control_center_closed));
    surface.app_id = &identity;
    buffer.image = null;
    try t.expect(matches(host, .control_center_closed));
}

/// The ordinary window observations share the seat/lock generation fence
/// but don't require any synthetic input or capture authorization.
pub fn windowEpoch(context: *anyopaque) !u64 {
    const host = Host.from(context);
    const scene: *c.struct_server = @ptrCast(@alignCast(host.server));
    if (host.session_locked or scene.locker != null) return error.SessionLocked;
    if (scene.capture_suspended or scene.head_count == 0 or scene.seat == null or !scene.seat.*.active or scene.publish == null) return error.Unavailable;
    return scene.capture_epoch;
}

pub fn epoch(context: *anyopaque) !u64 {
    const generation = try windowEpoch(context);
    const host = Host.from(context);
    if (host.preferences == null or !host.preferences.?.ipc.automation) return error.AutomationDisabled;
    return generation;
}

pub fn launchEpoch(host: *Host) !u64 {
    if (!@import("native_test_motion.zig").isolatedFixture(host)) return error.PermissionDenied;
    return try epoch(host);
}

pub fn launchToken(context: *anyopaque, caller: u64, id: ?[]const u8) !u64 {
    const host = Host.from(context);
    const current = try launchEpoch(host);
    return host.fixture_launches.lookupToken(caller, current, id);
}

pub fn launchStarted(context: *anyopaque, caller: u64, token: u64) !bool {
    const host = Host.from(context);
    const current = try launchEpoch(host);
    return host.fixture_launches.started(caller, current, token);
}

fn retainedPanel(panel: []const u8) bool {
    for ([_][]const u8{ "taskbar", "start_menu", "launcher", "emoji_picker", "power_menu", "volume_popup" }) |name|
        if (std.mem.eql(u8, name, panel)) return true;
    return false;
}

fn startFamily(panel: []const u8) bool {
    return std.mem.eql(u8, panel, "start_menu") or std.mem.eql(u8, panel, "launcher") or std.mem.eql(u8, panel, "emoji_picker");
}

/// Predicate only over the same compositor-owned, painted retained tree as
/// get_widget_tree. No external client's controls, no unqualified cross-panel
/// searches, no retained label copy or request to lay out/paint/present.
pub fn widgetWait(context: *anyopaque, condition: p.WaitCondition) !bool {
    const host = Host.from(context);
    if (!@import("native_test_motion.zig").isolatedFixture(host)) return error.PermissionDenied;
    _ = try epoch(host);
    const scene: *c.struct_server = @ptrCast(@alignCast(host.server));
    const tree = @import("native_widget_tree.zig");
    const shell = @import("native_shell.zig");
    const predicate = @import("ipc/widget_predicate.zig");
    const path = switch (condition) {
        .widget_present => |args| args.path,
        .widget_absent => |args| args.path,
        .widget_state => |args| args.path,
        .panel_settled => |args| args.panel,
        else => return error.Unsupported,
    };
    const slash = std.mem.indexOfScalar(u8, path, '/');
    const prefix = if (slash) |index| path[0..index] else path;
    const panel = if (condition == .panel_settled and std.mem.eql(u8, prefix, "menu")) "start_menu" else prefix;
    if (!retainedPanel(panel)) return error.Unsupported;
    if (condition == .panel_settled) {
        if (slash != null or std.mem.eql(u8, panel, "volume_popup")) return error.Unsupported;
    }
    if (condition == .widget_state and !predicate.supportedField(condition.widget_state.field)) return error.Unsupported;
    if (condition == .panel_settled) {
        tree.settled(scene, &host.bar, panel) catch |err| return switch (err) {
            error.Busy, error.PanelNotOpen => false,
            else => err,
        };
        if (startFamily(panel)) {
            const receipt = @import("native_menu_wait.zig");
            return receipt.opened(receipt.current(&host.bar), host.test_menu_painted, shell.menuViewVisible(scene));
        }
        if (std.mem.eql(u8, panel, "power_menu")) {
            const receipt = @import("native_menu_wait.zig");
            return receipt.powerOpened(receipt.current(&host.bar), host.test_menu_painted, shell.menuViewVisible(scene));
        }
        return true;
    }
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const result = tree.query(scene, &host.bar, arena.allocator(), panel) catch |err| return switch (err) {
        error.Busy => false,
        // A closed model is not absence while its old native view might
        // still be visible. Conservative for a different visible menu.
        error.PanelNotOpen => condition == .widget_absent and
            (if (std.mem.eql(u8, panel, "taskbar")) !shell.panelViewVisible(scene) else !shell.menuViewVisible(scene)),
        else => err,
    };
    if (startFamily(panel)) {
        const receipt = @import("native_menu_wait.zig");
        if (!receipt.opened(receipt.current(&host.bar), host.test_menu_painted, shell.menuViewVisible(scene))) return false;
    }
    if (std.mem.eql(u8, panel, "power_menu")) {
        const receipt = @import("native_menu_wait.zig");
        if (!receipt.powerOpened(receipt.current(&host.bar), host.test_menu_painted, shell.menuViewVisible(scene))) return false;
    }
    const nodes = switch (result) {
        .ok => |value| switch (value) {
            .widget_tree => |widgets| widgets.widgets,
            else => return error.Unsupported,
        },
        else => return error.Unavailable,
    };
    const subpath = if (slash) |index| path[index + 1 ..] else path;
    const node: ?p.WidgetNodeData = if (predicate.findWidgetInNodes(nodes, path, subpath)) |found| found else
        if (slash == null and nodes.len != 0) nodes[0] else null;
    return switch (condition) {
        .widget_present => node != null,
        .widget_absent => node == null,
        .widget_state => |args| if (node) |found| predicate.checkWidgetState(found, args.field, args.equals) else false,
        else => unreachable,
    };
}
pub const geometrySettled = @import("native_window_management.zig").geometrySettled;

pub fn matches(context: *anyopaque, condition: p.WaitCondition) bool {
    const host = Host.from(context);
    const scene: *c.struct_server = @ptrCast(@alignCast(host.server));
    if (!@import("native_test_motion.zig").isolatedFixture(host)) if (@import("native_ipc_shell.zig").matches(host, condition)) |matched| return matched;
    if (@import("native_ipc_services.zig").matches(host, condition)) |matched| return matched;
    if (condition == .wallpaper_presented) {
        const scope = wallpaperScope(host) orelse return false;
        return host.wallpaper_receipt.ready(scope);
    }
    if (condition == .catalog_published or condition == .menu_opened or condition == .menu_closed) {
        if (!@import("native_test_motion.zig").isolatedFixture(host)) return false;
        const app = if (host.app) |*value| value else return false;
        if (condition == .catalog_published) return app.catalog_published;
        const menu = @import("native_menu_wait.zig");
        const model = menu.current(&host.bar);
        const visible = @import("native_shell.zig").menuViewVisible(scene);
        return if (condition == .menu_opened) menu.opened(model, host.test_menu_painted, visible) else menu.closed(model, host.test_menu_painted, visible);
    }
    if (condition == .power_menu_opened or condition == .power_menu_closed) {
        if (!@import("native_test_motion.zig").isolatedFixture(host)) return false;
        const menu = @import("native_menu_wait.zig");
        const model = menu.current(&host.bar);
        const shell = @import("native_shell.zig");
        if (condition == .power_menu_closed)
            return menu.powerClosed(model, host.test_menu_painted, shell.menuViewVisible(scene));
        if (host.bar.dirty or scene.head_count == 0) return false;
        const box = shell.menuViewBox(scene) orelse return false;
        return appliedBox(box, scene.heads[0].box, host.bar.power_menu.box) and menu.powerOpened(model, host.test_menu_painted, true);
    }
    if (condition == .control_center_opened) return settingsWindow(scene) != null;
    if (condition == .control_center_closed) return settingsWindow(scene) == null;
    if (condition == .window_focused and condition.window_focused.id == null)
        return scene.seat != null and scene.seat.*.focus == null;
    var it = @import("native_resource.zig").Surfaces.init(&scene.surfaces);
    while (it.next()) |s| {
        if (!@import("native_seat_windows.zig").presentAny(s)) continue;
        switch (condition) {
            .window_mapped => |args| {
                // Classic gives an explicit ID precedence over text filters.
                if (args.id) |id| {
                    if (s.map_id == id) return true;
                    continue;
                }
                if (args.app_id) |app| if (!std.mem.eql(u8, app, if (s.app_id != null) std.mem.span(s.app_id) else "")) continue;
                if (args.title) |title| if (!std.mem.eql(u8, title, if (s.title != null) std.mem.span(s.title) else "")) continue;
                return true;
            },
            .window_closed => |args| if (args.id == s.map_id) return false,
            .window_geometry_settled => |args| if (args.id == s.map_id) return geometrySettled(scene, s),
            .window_focused => |args| {
                if (s.map_id != args.id or scene.seat == null) continue;
                const focus = scene.seat.*.focus;
                return focus != null and focus.*.root == s and workspace.visible(s) and !s.minimized;
            },
            else => return false,
        }
    }
    return condition == .window_closed;
}

// Frame waits are observational: a parent that cannot report actual
// presentation must fail closed, not manufacture a frame on demand.
pub fn frameLayout(context: *anyopaque) !u64 {
    _ = try epoch(context);
    const host = Host.from(context);
    const scene: *c.struct_server = @ptrCast(@alignCast(host.server));
    if (!scene.presentation_available) return error.Unsupported;
    return scene.capture_layout_revision;
}

// The renderer build choice and actual initialized graphics context are
// independent from the saved setting (Clint uses a build-selected renderer).
fn runtimeRenderer(compiled: []const u8, ready: bool) struct { active: []const u8, fallback: bool } {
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

test "runtime renderer distinguishes actual graphics readiness from saved settings" {
    const t = std.testing;
    const gpu = runtimeRenderer("vulkan", true);
    try t.expectEqualStrings("vulkan", gpu.active);
    try t.expect(!gpu.fallback);
    const failed = runtimeRenderer("gles2", false);
    try t.expectEqualStrings("pixman", failed.active);
    try t.expect(failed.fallback);
    const software = runtimeRenderer("pixman", false);
    try t.expectEqualStrings("pixman", software.active);
    try t.expect(!software.fallback);
}

fn headName(scene: *const c.struct_server, head: c_uint) ?[]const u8 {
    if (head >= scene.head_count) return null;
    return std.mem.sliceTo(&scene.heads[head].mode.name, 0);
}

pub fn outputExists(context: *anyopaque, name: []const u8) bool {
    const host = Host.from(context);
    const scene: *c.struct_server = @ptrCast(@alignCast(host.server));
    for (0..scene.head_count) |head| {
        if (std.mem.eql(u8, name, headName(scene, @intCast(head)).?)) return true;
    }
    return false;
}

fn wallpaperScope(host: *Host) ?@import("native_wallpaper_receipt.zig").Scope {
    const scene: *c.struct_server = @ptrCast(@alignCast(host.server));
    const app = if (host.app) |*value| value else return null;
    if (host.session_locked or scene.locker != null or scene.capture_suspended or scene.head_count == 0 or !scene.presentation_available or scene.failed != 0) return null;
    if (app.wallpaper == null or app.separate_wallpaper) return null;
    return .{ .revision = app.wallpaper_revision, .epoch = scene.capture_epoch, .layout = scene.capture_layout_revision };
}

pub fn wallpaperModeset(context: ?*anyopaque, head: c_uint) callconv(.c) void {
    const host = Host.from(context);
    const ipc = host.ipc orelse return;
    if (ipc.port.observer == null) return;
    const scene: *c.struct_server = @ptrCast(@alignCast(host.server));
    _ = headName(scene, head) orelse return;
    const scope = wallpaperScope(host) orelse return;
    if (host.wallpaper_receipt.modeset(scope)) ipc.windowsChanged();
}

pub fn frameSubmitted(context: ?*anyopaque, head: c_uint) callconv(.c) u64 {
    const host = Host.from(context);
    const ipc = host.ipc orelse return 0;
    if (ipc.port.observer == null) return 0;
    const scene: *c.struct_server = @ptrCast(@alignCast(host.server));
    _ = headName(scene, head) orelse return 0;
    const scope = wallpaperScope(host);
    const observe_wallpaper = if (scope) |value| host.wallpaper_receipt.needs(value) else false;
    const observe_frame = ipc.frame_pending != 0 and (frameLayout(host) catch null) != null;
    if (!observe_wallpaper and !observe_frame) return 0;
    const ticket = ipc.observationTicket(observe_wallpaper);
    if (observe_wallpaper) host.wallpaper_receipt.submitted(ticket, head, scope.?);
    return ticket;
}

pub fn framePresented(context: ?*anyopaque, ticket: u64, head: c_uint) callconv(.c) void {
    const host = Host.from(context);
    const ipc = host.ipc orelse return;
    const scene: *c.struct_server = @ptrCast(@alignCast(host.server));
    const name = headName(scene, head) orelse return;
    if (wallpaperScope(host)) |scope| {
        if (host.wallpaper_receipt.present(ticket, head, scope)) ipc.windowsChanged();
    }
    _ = frameLayout(host) catch return;
    ipc.framePresented(ticket, name);
}

test {
    _ = @import("native_title_text.zig");
    _ = @import("native_frame_receipt.zig");
    _ = @import("native_wallpaper_receipt.zig");
    _ = @import("native_shell_state.zig");
    _ = @import("native_test_motion.zig");
    _ = @import("native_test_screenshot.zig");
}

test "native read IPC theme reports the current applied tokens and refuses a partial look handoff" {
    const t = std.testing;
    const theme = @import("ui").theme;
    const previous = theme.global;
    defer theme.global = previous;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scene = try a.create(c.struct_server);
    scene.* = std.mem.zeroes(c.struct_server);
    const host = try a.create(Host);
    host.* = .{ .io = t.io, .env = .empty, .socket = "fixture", .managed_seat = false, .server = scene };
    host.preferences = .{ .arena = .init(a), .compositor = .{ .dark_mode = true } };
    defer host.preferences.?.deinit();
    // The native compositor actually renders these tokens; never substitute
    // a raw saved theme or undo the application's currently applied palette.
    theme.global.radius_lg = 7.25;
    theme.global.accent = .{ 0.2, 0.3, 0.4, 0.5 };
    const result = (try query(host, a, .get_theme)).ok.theme;
    try t.expect(result.dark_mode and result.path == null);
    for (result.tokens.entries) |entry| {
        if (std.mem.eql(u8, entry.name, "radius_lg")) try t.expectEqual(@as(?f32, 7.25), entry.number);
        if (std.mem.eql(u8, entry.name, "accent")) try t.expectEqual(theme.global.accent, entry.color.?);
    }
    host.config_reload.look_stale = true;
    try t.expectError(error.Unavailable, query(host, a, .get_theme));
    scene.locker = &scene.guard;
    try t.expectError(error.SessionLocked, query(host, a, .get_theme));
}

test "native read IPC layers report committed logical bounds, namespace and lifecycle" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scene = try a.create(c.struct_server);
    scene.* = std.mem.zeroes(c.struct_server);
    c.wl_list_init(&scene.surfaces);
    scene.head_count = 1;
    @memcpy(scene.heads[0].mode.name[0..5], "eDP-1");
    const host = try a.create(Host);
    host.* = .{ .io = t.io, .env = .empty, .socket = "fixture", .managed_seat = false, .server = scene };
    var namespace = "test-layer".*;
    var layer: c.struct_layer = .{
        .head = &scene.heads[0],
        .namespace_name = &namespace,
        .namespace_len = namespace.len,
        .initial_level = c.ZWLR_LAYER_SHELL_V1_LAYER_BOTTOM,
        .pending = .{
            .level = c.ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY,
            .keyboard = c.ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_EXCLUSIVE,
            .request = .{ .zone = 99 },
        },
        .configured = .{ .x = 50, .y = 60, .width = 999, .height = 999 },
    };
    var tree: c.struct_rediwm_tree = .{};
    tree.node.x = -10;
    tree.node.y = 20;
    var buffer: c.struct_rediwm_buffer = .{ .dst_width = 60, .dst_height = 40 };
    var surface: c.struct_surface = .{ .server = scene, .tree = &tree, .layer = &layer };
    surface.visual.buffer = &buffer;
    c.wl_list_insert(&scene.surfaces, &surface.link);
    var rows = (try query(host, a, .get_layer_surfaces)).ok.layer_surfaces.surfaces;
    try t.expectEqual(@as(usize, 1), rows.len);
    try t.expectEqualStrings("test-layer", rows[0].namespace);
    try t.expectEqualStrings("bottom", rows[0].layer);
    try t.expect(!rows[0].mapped and rows[0].box.width == 0 and rows[0].exclusive_zone == 0);
    try t.expect(!rows[0].keyboard_interactive);

    // A committed scaled buffer, with a different still-pending request.
    const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 120, 80, null, 0) orelse return error.OutOfMemory;
    defer _ = c.pixman_image_unref(image);
    buffer.image = image;
    tree.node.enabled = true;
    layer.current = .{ .initialized = true, .level = c.ZWLR_LAYER_SHELL_V1_LAYER_TOP, .request = .{ .zone = 40 } };
    rows = (try query(host, a, .get_layer_surfaces)).ok.layer_surfaces.surfaces;
    try t.expectEqualStrings("top", rows[0].layer);
    try t.expectEqualStrings("eDP-1", rows[0].output);
    try t.expect(rows[0].mapped and !rows[0].keyboard_interactive and rows[0].exclusive_zone == 40);
    try t.expectEqual(@as(i32, -10), rows[0].box.x);
    try t.expectEqual(@as(i32, 20), rows[0].box.y);
    try t.expectEqual(@as(i32, 60), rows[0].box.width);
    try t.expectEqual(@as(i32, 40), rows[0].box.height);
    layer.head = null;
    tree.node.enabled = false;
    rows = (try query(host, a, .get_layer_surfaces)).ok.layer_surfaces.surfaces;
    try t.expectEqualStrings("none", rows[0].output);
    try t.expect(!rows[0].mapped);
    scene.locker = &scene.guard;
    try t.expectError(error.SessionLocked, query(host, a, .get_layer_surfaces));
    scene.locker = null;
    c.wl_list_remove(&surface.link);
    try t.expectEqual(@as(usize, 0), (try query(host, a, .get_layer_surfaces)).ok.layer_surfaces.surfaces.len);
}
