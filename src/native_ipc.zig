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
    if (request == .get_config_status) return @import("native_ipc_shell.zig").configStatus(host);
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
    if (request == .get_layer_surfaces) return .{ .ok = .{ .layer_surfaces = try inspect.layers(self.scene, a) } };
    if (request == .get_scene_tree) return .{ .ok = .{ .scene_tree = try inspect.sceneTree(self.scene, a, request.get_scene_tree.max_depth) } };
    if (request == .hit_test) return .{ .ok = .{ .hit_test = try inspect.hit(host, self.scene, a, request.hit_test) } };
    if (request == .get_widget_tree) return .{ .ok = .{ .widget_tree = try inspect.widgets(host, self.scene, a, request.get_widget_tree.panel) } };
    if (request == .list_panels) return .{ .ok = .{ .list_panels = try inspect.panels(host, self.scene, a) } };
    if (request == .get_runtime_info) return self.runtimeInfo();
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
        var detail = try @import("native_shell_state.zig").detail(&host.bar, .{ .name = primary_name, .x = primary_head.x, .y = primary_head.y }, selected, a);
        // Classic reports its external Settings irrespective of selected bar.
        if (detail.control_center == null) detail.control_center = @import("native_ipc_shell.zig").settingsPanel(host);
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

fn runtimeInfo(self: Desktop) p.Response {
    const host = self.host;
    const scene = self.scene;
    const built = @import("native_options").renderer_name;
    const graphics_live = if (@hasDecl(c, "gles_start")) blk: {
        const graphics = @import("native_gles.zig").Graphics.from(scene.graphics) orelse break :blk false;
        break :blk !graphics.disabled;
    } else if (@hasDecl(c, "vulkan_start")) blk: {
        const graphics = @import("native_vulkan.zig").Graphics.from(scene.graphics) orelse break :blk false;
        break :blk !graphics.disabled;
    } else scene.graphics != null;
    const actual = if (!graphics_live) "pixman" else if (@import("native_options").vulkan) "vulkan" else "gles2";
    return .{ .ok = .{ .runtime_info = .{
        .compositor = "rediwm-clint",
        .wlroots_version = "none",
        .backend = if (host.managed_seat) "drm" else if (scene.backend != null and scene.backend.*.single_nested_output) "wayland" else "headless",
        .renderer = actual,
        .renderer_setting = if (std.mem.eql(u8, built, "gles")) "gles2" else built,
        .renderer_fallback = !graphics_live and !std.mem.eql(u8, built, "pixman"),
        .outputs_count = scene.head_count,
        .audio_available = host.audio.manager != null,
        .session_id = if (host.ipc) |ipc| &ipc.session_id else "",
        .xwayland_enabled = scene.xwayland != null,
        .xwayland_scale = scene.x11_scale,
        .nested = !host.managed_seat and scene.backend != null and scene.backend.*.single_nested_output,
    } } };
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
    const id = switch (action) {
        .focus_window => |args| args.id,
        .close_window => |args| args.id orelse if (scene.focused_window != 0) scene.focused_window else return error.NoFocusedWindow,
        .maximize_window => |args| args.id,
        .minimize_window => |args| args.id,
        .restore_window => |args| args.id,
        .fullscreen_window => |args| args.id,
        .move_to_workspace => |args| args.id,
        .move_window_to => |args| args.id,
        .set_window_size => |args| args.id,
        .set_always_on_top => |args| args.id,
        .tiling_action => |args| args.id orelse if (scene.focused_window != 0) scene.focused_window else return error.NoFocusedWindow,
        else => return error.Unsupported,
    };
    var it = @import("native_resource.zig").Surfaces.init(&scene.surfaces);
    const surface = while (it.next()) |s| {
        if (s.map_id == id and windows_api.presentAny(s)) break s;
    } else {
        return .{ .err = if (action == .focus_window or action == .close_window or action == .move_window_to) try std.fmt.allocPrint(a, "UnknownWindow: {d}", .{id}) else "UnknownWindow" };
    };
    switch (action) {
        .focus_window => if (c.seat_focus_window_id(seat, id) != 1) return error.Busy,
        .close_window => c.window_close(surface),
        .maximize_window => if (!surface.maximized and !c.window_toggle_mode(surface, false)) return error.WindowUnavailable,
        .minimize_window => {
            if (scene.desktop_input == null) return error.Unavailable;
            c.window_minimize(surface);
        },
        .restore_window => {
            if (surface.minimized or @as(*const c.struct_surface, workspace.owner(surface)).minimized) {
                if (c.seat_focus_window_id(seat, id) != 1) return error.Busy;
            } else if (surface.maximized) {
                if (!c.window_toggle_mode(surface, false)) return error.WindowUnavailable;
            } else if (surface.fullscreen) {
                if (!c.window_toggle_mode(surface, true)) return error.WindowUnavailable;
            }
        },
        .fullscreen_window => |args| {
            // Classic ignores the optional output. Clint must not claim to
            // implement an explicit monitor selection that it cannot honor.
            if (args.output != null) return error.Unsupported;
            if (!c.window_toggle_mode(surface, true)) return error.WindowUnavailable;
        },
        .move_window_to => |args| return moveFloating(scene, surface, a, args),
        .set_always_on_top => |args| @import("native_window_rules.zig").setPinned(surface, args.enabled),
        .set_window_size => |args| {
            if (args.width <= 0 or args.height <= 0 or args.width > c.MAX_SIDE or args.height > c.MAX_SIDE) return error.InvalidCoordinates;
            if (surface.xwayland or surface.maximized or surface.fullscreen or surface.tile != 0 or surface.automatic_box.width != 0) return error.Unsupported;
            if (!movable(scene, surface)) return error.Busy;
            const limits = surface.window.limits;
            if (args.width < limits.min_width or args.height < limits.min_height or
                (limits.max_width != 0 and args.width > limits.max_width) or (limits.max_height != 0 and args.height > limits.max_height)) return error.InvalidCoordinates;
            var box = c.window_bounds(surface);
            box.width = args.width;
            box.height = args.height;
            c.window_resize(surface, box, 0, false);
        },
        .tiling_action => |args| {
            if (!scene.automatic_layout) return error.WorkspaceModeRequired;
            if (!workspace.visible(surface) or surface.minimized) return error.WindowNotVisible;
            if (args.action == .toggle_floating) {
                if (!c.window_toggle_floating(surface)) return error.WindowUnavailable;
            } else {
                const shortcut: c_int = switch (args.action) {
                    .toggle_split => c.SHORTCUT_LAYOUT_ROTATE,
                    .swap_left => c.SHORTCUT_LAYOUT_SWAP_LEFT,
                    .swap_right => c.SHORTCUT_LAYOUT_SWAP_RIGHT,
                    .swap_up => c.SHORTCUT_LAYOUT_SWAP_UP,
                    .swap_down => c.SHORTCUT_LAYOUT_SWAP_DOWN,
                    .resize_split_left => c.SHORTCUT_LAYOUT_RESIZE_LEFT,
                    .resize_split_right => c.SHORTCUT_LAYOUT_RESIZE_RIGHT,
                    .resize_split_up => c.SHORTCUT_LAYOUT_RESIZE_UP,
                    .resize_split_down => c.SHORTCUT_LAYOUT_RESIZE_DOWN,
                    .consume_left => if (c.desktop_layout_scrolling(scene)) c.SHORTCUT_SCROLL_CONSUME_LEFT else return error.Unsupported,
                    .consume_right => if (c.desktop_layout_scrolling(scene)) c.SHORTCUT_SCROLL_CONSUME_RIGHT else return error.Unsupported,
                    .cycle_column_width => if (c.desktop_layout_scrolling(scene)) c.SHORTCUT_SCROLL_CYCLE_WIDTH else return error.Unsupported,
                    else => return error.Unsupported,
                };
                if (!c.window_layout_action(surface, shortcut)) return error.WindowUnavailable;
            }
        },
        .move_to_workspace => |args| {
            if (args.workspace == 0 or args.workspace > workspace.count) return error.InvalidWorkspace;
            // Classic IPC moves and follows; the native keyboard shortcut
            // keeps its separate no-follow behavior.
            if (workspace.slot(surface) != args.workspace) {
                if (!windows_api.moveWindowTo(seat, surface, args.workspace)) return error.Busy;
                if (c.seat_focus_window_id(seat, id) != 1) return error.Busy;
            }
        },
        else => unreachable,
    }
    return .{ .ok = .handled };
}

// Coordinate moves are deliberately limited to settled, visible floating
// XDG groups. An outstanding size configure can reposition a later commit;
// reject it before touching any member. Xwayland and fixed layout movement
// need their own configure/restore transactions rather than a scene-only move.
fn movable(scene: *c.struct_server, s: *c.struct_surface) bool {
    return !s.xwayland and s.tree != null and c.window_visible(s) and !s.maximized and !s.fullscreen and
        s.tile == 0 and s.automatic_box.width == 0 and geometrySettled(scene, s);
}

fn fitAxis(value: i64, start: i32, length: i32, size: i32) i32 {
    return c.rediwm_node_coordinate(std.math.clamp(value, @as(i64, start), @as(i64, start) + @max(0, @as(i64, length) - size)));
}

fn reachable(x: i64, y: i64, box: c.struct_rediwm_snap, area: c.struct_rediwm_snap) bool {
    const overlap_x = @min(x + box.width, @as(i64, area.x) + area.width) - @max(x, area.x);
    const strip = @min(box.height, 24);
    const overlap_y = @min(y + strip, @as(i64, area.y) + area.height) - @max(y, area.y);
    return overlap_x >= @min(32, box.width) and overlap_y >= @min(12, strip);
}

fn moveFloating(scene: *c.struct_server, surface: *c.struct_surface, a: A, args: p.MoveWindowToParams) !p.Response {
    if (surface.automatic_box.width != 0 and @import("native_auto_layout.zig").desktop_layout_scrolling(scene)) {
        const name = args.output orelse return error.Unsupported;
        if (surface.owner != null or surface.xwayland or !geometrySettled(scene, surface)) return error.Busy;
        const target = for (scene.heads[0..scene.head_count], 0..) |head, index| {
            if (std.mem.eql(u8, name, std.mem.sliceTo(&head.mode.name, 0))) break index;
        } else return .{ .err = try std.fmt.allocPrint(a, "UnknownOutput: {s}", .{name}) };
        if (!@import("native_auto_layout.zig").transfer(scene, surface, target)) return error.Unsupported;
        return .{ .ok = .handled };
    }
    if (surface.owner != null or surface.xwayland or surface.maximized or surface.fullscreen or surface.tile != 0 or surface.automatic_box.width != 0) return error.Unsupported;
    if (!movable(scene, surface)) return error.Busy;
    // Do not detach a dialog or alter half a group if one member is busy.
    var members = @import("native_resource.zig").Surfaces.init(&scene.surfaces);
    while (members.next()) |member| {
        if (member == surface or member.map_id == 0 or workspace.owner(member) != surface) continue;
        if (!movable(scene, member)) return error.Busy;
    }
    const geometry = @import("native_output_geometry.zig");
    const box = c.window_bounds(surface);
    if (box.width <= 0 or box.height <= 0) return error.WindowUnavailable;
    const source = c.output_area(surface, false);
    var x: i64 = args.x;
    var y: i64 = args.y;
    if (args.output) |name| {
        const target = for (scene.heads[0..scene.head_count]) |*head| {
            if (std.mem.eql(u8, name, std.mem.sliceTo(&head.mode.name, 0))) break head;
        } else return .{ .err = try std.fmt.allocPrint(a, "UnknownOutput: {s}", .{name}) };
        const area = geometry.usableArea(scene, target);
        x = fitAxis(@as(i64, box.x) - source.x + area.x, area.x, area.width, box.width);
        y = fitAxis(@as(i64, box.y) - source.y + area.y, area.y, area.height, box.height);
    } else if (@import("native_canvas.zig").worldBox(scene)) |area| {
        x = fitAxis(x, area.x, area.width, box.width);
        y = fitAxis(y, area.y, area.height, box.height);
    } else {
        const visible = for (scene.heads[0..scene.head_count]) |*head| {
            if (reachable(x, y, box, geometry.usableArea(scene, head))) break true;
        } else false;
        if (!visible) {
            x = fitAxis(x, source.x, source.width, box.width);
            y = fitAxis(y, source.y, source.height, box.height);
        }
    }
    const dx = x - box.x;
    const dy = y - box.y;
    members = @import("native_resource.zig").Surfaces.init(&scene.surfaces);
    while (members.next()) |member| {
        if (member.map_id == 0 or workspace.owner(member) != surface) continue;
        const node = &member.tree.*.node;
        c.rediwm_node_set_position(node, c.rediwm_node_coordinate(node.x + dx), c.rediwm_node_coordinate(node.y + dy));
    }
    @import("native_repaint_origin.zig").emit(scene, .seat_grab_move_to);
    c.desktop_windows_changed(scene);
    return .{ .ok = .handled };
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
        // This base has client decoration only. The shared chrome proof must
        // supply its actual applied rim when the stacks reconcile, rather
        // than estimating a border from settings or uncommitted requests.
        return .{ .ok = .{ .window_debug = .{
            .id = id,
            .title = row_data.title,
            .app_id = row_data.app_id,
            .pid = row_data.pid,
            .client_box = client_box,
            .chrome_box = client_box,
            .titlebar_height = 0,
            .footer_height = 0,
            .frame_border = 0,
            .frame_radius = 0,
            .decoration_mode = "client",
            .minimized = s.minimized,
            .maximized = s.maximized,
            .fullscreen = s.fullscreen,
            .is_resizing = seat != null and seat.*.grab.target == s and seat.*.grab.edges != 0,
            .zoom_percent = 100,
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
    var result = @import("native_shell_state.zig").summary(&self.host.bar, .{ .name = headName(self.scene, 0).?, .x = head.x, .y = head.y }, true);
    if (result.control_center == null) result.control_center = @import("native_ipc_shell.zig").settingsPanel(self.host);
    return result;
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

pub fn geometrySettled(scene: *const c.struct_server, s: *c.struct_surface) bool {
    if (scene.seat != null and scene.seat.*.grab.target == s) return false;
    if (s.drag_restore.pending or s.drag_restore.held or c.tree_geometry_pending(s)) return false;
    if (s.xwayland) {
        if (@hasDecl(c, "xwm_geometry_settled")) return c.xwm_geometry_settled(s);
        return false;
    }
    if (s.top == null or s.serials.size != 0 or s.pending_window.ack.serial != 0) return false;
    return s.debug_configure_serial != 0 and s.debug_applied_ack_serial == s.debug_configure_serial;
}

pub fn matches(context: *anyopaque, condition: p.WaitCondition) bool {
    const host = Host.from(context);
    const scene: *c.struct_server = @ptrCast(@alignCast(host.server));
    if (@import("native_ipc_shell.zig").matches(host, condition)) |matched| return matched;
    if (@import("native_ipc_services.zig").matches(host, condition)) |matched| return matched;
    if (condition == .wallpaper_presented) {
        const scope = wallpaperScope(host) orelse return false;
        return host.wallpaper_receipt.ready(scope);
    }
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
    _ = @import("native_frame_receipt.zig");
    _ = @import("native_wallpaper_receipt.zig");
    _ = @import("native_shell_state.zig");
    _ = @import("native_test_motion.zig");
    _ = @import("native_test_screenshot.zig");
}
