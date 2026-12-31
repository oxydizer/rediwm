//! Per-connection IPC dispatch, stream setup and output queues.

const std = @import("std");
const wl = @import("wayland").server.wl;
const protocol = @import("protocol.zig");
const streams = @import("native_events.zig");
const socket = @import("socket.zig");
const c = std.posix.system;
const a = std.heap.c_allocator;
const Server = @import("native_server.zig");
const max_request = Server.max_request;
const max_backlog = Server.max_backlog;
const Drag = Server.Drag;
const Wait = Server.Wait;

pub const Client = struct {
    server: *Server,
    id: u64,
    fd: std.posix.fd_t,
    sandbox: ?socket.SandboxCaller,
    source: *wl.EventSource,
    input: std.ArrayList(u8) = .empty,
    output: std.ArrayList(u8) = .empty,
    subscribed: bool = false,
    config_subscribed: bool = false,
    stream: ?streams.Stream = null,
    snapshot: bool = false,
    revoked: bool = false,
    closing: bool = false,
    waits: [16]?*Wait = @splat(null),
    drag: ?*Drag = null,
    wait_epoch: ?u64 = null,
    wait_layout: ?u64 = null,
    hit_epoch: ?u64 = null,
    hit_layout: ?u64 = null,
    process_job: ?*@import("native_processes.zig").Job = null,

    pub fn validReply(self: *Client) bool {
        const port = &self.server.port;
        if (self.hit_epoch) |hit_epoch| {
            const observer = port.observer orelse return false;
            const layout = observer.frame_layout orelse return false;
            if (port.locked(port.context) or (observer.epoch(port.context) catch return false) != hit_epoch or
                (layout(port.context) catch return false) != self.hit_layout.?) return false;
        }
        const expected = self.wait_epoch orelse return true;
        const observer = port.observer orelse return false;
        if (port.locked(port.context) or (observer.epoch(port.context) catch return false) != expected) return false;
        if (self.wait_layout) |layout| {
            const current = observer.frame_layout orelse return false;
            if ((current(port.context) catch return false) != layout) return false;
        }
        return true;
    }

    fn cancelWaits(self: *Client) void {
        for (self.waits) |slot| if (slot) |wait| wait.cancel();
    }

    pub fn closePrivateActions(self: *Client) void {
        if (self.drag) |drag| drag.cancel();
        if (self.server.inspection) |manager| manager.cancel(self.id);
        if (self.server.port.test_gestures) |gestures| gestures.close(self.server.port.context, self.id);
        if (self.server.port.test_capture_close) |close| close(self.server.port.context, self.id);
        if (self.server.port.test_button_close) |close| close(self.server.port.context, self.id);
        if (self.server.port.test_key_close) |close| close(self.server.port.context, self.id);
    }

    pub fn destroy(self: *Client) void {
        const server = self.server;
        self.closePrivateActions();
        for (server.clients.items, 0..) |item, i| if (item == self) {
            _ = server.clients.orderedRemove(i);
            break;
        };
        self.cancelWaits();
        if (self.process_job) |job| job.cancel();
        self.process_job = null;
        if (self.stream) |*stream| stream.deinit(a);
        self.source.remove();
        socket.closeFd(self.fd);
        self.input.deinit(a);
        self.output.deinit(a);
        if (self.sandbox) |found| if (found.app_id) |id| a.free(id);
        const id = self.id;
        a.destroy(self);
        server.port.gone(server.port.context, id);
    }

    /// Recheck admission before delivering an asynchronous job result.
    pub fn finishJob(self: *Client, id: ?protocol.RequestId, sample: protocol.Response) void {
        if (self.revoked or self.closing or !self.validReply()) return self.destroy();
        const port = &self.server.port;
        const response: protocol.Response = blk: {
            if (port.locked(port.context)) break :blk .{ .err = "SessionLocked" };
            if (self.sandbox) |peer| if (!port.allowed(port.context, peer)) break :blk .{ .err = "PermissionDenied" };
            if (sample == .ok) self.snapshot = true;
            break :blk sample;
        };
        self.queueReply(id, response);
    }

    pub fn queueReply(self: *Client, id: ?protocol.RequestId, response: protocol.Response) void {
        protocol.stringifyResponseWithId(id, response, self.writer()) catch return self.destroy();
        if (self.output.items.len > max_backlog) return self.destroy();
        self.interest();
    }

    pub fn writer(self: *Client) protocol.BufferWriter {
        return .{ .list = &self.output, .allocator = a };
    }

    pub fn interest(self: *Client) void {
        self.source.fdUpdate(.{ .readable = !self.closing, .writable = self.output.items.len > 0 }) catch {};
    }

    pub fn ready(_: c_int, mask: wl.EventMask, self: *Client) c_int {
        self.dispatch(mask) catch {
            self.destroy();
            return 0;
        };
        self.interest();
        return 0;
    }

    pub fn dispatch(self: *Client, mask: wl.EventMask) !void {
        if (mask.@"error" or mask.hangup) self.closing = true;
        if (mask.readable and !self.closing) try self.receive();
        if (self.closing) {
            self.cancelWaits();
            self.closePrivateActions();
        }
        if (mask.writable) try self.flush();
        if (self.closing and self.output.items.len == 0) return error.Closed;
        if (self.output.items.len > max_backlog) return error.SlowReader;
    }

    pub fn flush(self: *Client) !void {
        if (self.output.items.len == 0) return;
        // A slow peer must not drain queued window metadata after locking.
        if (!self.validReply() or self.revoked or (self.snapshot and self.server.port.locked(self.server.port.context))) return error.Closed;
        if (self.snapshot or self.stream != null or self.subscribed) if (self.sandbox) |peer| {
            if (!self.server.port.allowed(self.server.port.context, peer)) return error.Closed;
        };
        const sent = c.send(self.fd, self.output.items.ptr, self.output.items.len, std.posix.MSG.NOSIGNAL);
        if (sent < 0) return switch (std.posix.errno(sent)) {
            .AGAIN, .INTR => {},
            else => error.Closed,
        };
        self.output.replaceRangeAssumeCapacity(0, @intCast(sent), &.{});
        if (self.output.items.len == 0) {
            self.snapshot = false;
            self.wait_epoch = null;
            self.wait_layout = null;
            self.hit_epoch = null;
            self.hit_layout = null;
        }
    }

    fn receive(self: *Client) !void {
        var chunk: [4096]u8 = undefined;
        const got = c.read(self.fd, &chunk, chunk.len);
        if (got < 0) return switch (std.posix.errno(got)) {
            .AGAIN, .INTR => {},
            else => error.Closed,
        };
        if (got == 0) {
            self.closing = true;
            return;
        }
        try self.input.appendSlice(a, chunk[0..@intCast(got)]);
        if (self.input.items.len > max_request) return error.RequestTooLong;
        while (std.mem.indexOfScalar(u8, self.input.items, '\n')) |end| {
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const line = std.mem.trim(u8, try arena.allocator().dupe(u8, self.input.items[0..end]), " \t\r");
            self.input.replaceRangeAssumeCapacity(0, end + 1, &.{});
            if (line.len > 0) try self.handle(arena.allocator(), line);
        }
    }

    pub fn handle(self: *Client, arena: std.mem.Allocator, line: []const u8) !void {
        const envelope = protocol.parseEnvelope(arena, line) catch |err| {
            return protocol.stringifyResponse(.{ .err = switch (err) {
                error.InvalidEnvelope => "InvalidEnvelope: expected version 1, command, optional params and id",
                error.InvalidRequestId => "InvalidRequestId: request id must be a string of at most 256 bytes or a non-negative integer",
                else => "InvalidRequest: parse error",
            } }, self.writer());
        };
        const response = self.answer(arena, envelope.id, envelope.request) catch |err| protocol.Response{ .err = @errorName(err) };
        if (response) |found| {
            try protocol.stringifyResponseWithId(envelope.id, found, self.writer());
            // A successful exec restart ends the display loop in this dispatch.
            if (found == .ok and envelope.request == .action and envelope.request.action == .restart_shell)
                try self.flush();
        }
    }

    // Report only real routes, never the entire Classic command registry.
    // Optional fixture-only actions depend on this connection's actual port
    // and cannot be advertised to a sandboxed caller.
    fn capabilities(self: *Client, arena: std.mem.Allocator) !protocol.Response {
        const port = &self.server.port;
        var names: std.ArrayList([]const u8) = .empty;
        try names.appendSlice(arena, &.{ "version", "capabilities", "describe_ipc", "get_runtime_info", "get_camera", "get_keyboard_layouts", "get_input_sources", "windows", "focused_window", "outputs", "workspaces", "get_state", "get_shell_state", "get_scene_tree", "get_layer_surfaces", "get_text_input", "get_window_debug", "get_window_rules", "match_window_rules", "get_capture_state", "get_processes", "get_settings_state", "settings_action", "spawn" });
        if (port.session_action != null) {
            try names.appendSlice(arena, &.{ "get_animations", "get_services", "get_idle_state" });
            if (port.managed_seat) try names.append(arena, "get_night_light");
            if (self.sandbox == null) {
                if (port.can_restart) try names.append(arena, "restart_shell");
                if (port.xwayland) try names.append(arena, "stop_xwayland");
                try names.appendSlice(arena, &.{ "theme.install", "set_service_mode" });
                if (port.managed_seat) try names.appendSlice(arena, &.{ "set_idle_config", "set_night_light" });
                if (port.test_motion != null and port.fixture_reads != null and port.fixture_reads.?(port.context))
                    try names.appendSlice(arena, &.{ "advance_idle_time", "set_anim_time", "set_night_light_clock" });
            }
        }
        if (self.sandbox == null and port.storage != null) try names.appendSlice(arena, &.{ "storage.mount", "storage.unmount" });
        if (port.desktop_events) try names.appendSlice(arena, &.{ "event_stream", "open_launcher" });
        if (self.sandbox == null and port.fixture_reads != null and port.fixture_reads.?(port.context))
            try names.appendSlice(arena, &.{ "get_input_state", "hit_test", "get_widget_tree", "list_panels" });
        if (port.shell_action != null) try names.appendSlice(arena, &.{ "reload_config", "get_config_status", "open_start_menu", "open_control_center", "open_power_menu", "open_appearance", "close_panel", "launch_app", "set_floating_apps", "theme.apply", "set_wallpaper", "set_accent_color", "set_touch_mapping", "set_cursor_theme" });
        if (port.service_query != null)
            try names.appendSlice(arena, &.{ "get_notifications", "get_theme", "theme.list", "get_touchscreens", "get_wallpaper", "get_sounds" });
        if (port.service_action != null)
            try names.appendSlice(arena, &.{ "get_audio_state", "set_master_volume", "toggle_mute", "set_app_volume", "set_app_mute", "dismiss_notification", "invoke_notification_action", "set_dnd", "clear_notifications", "play_sound", "stop_all_capture" });
        const canvas = if (port.canvas_available) |available| available(port.context) else false;
        if (canvas) try names.appendSlice(arena, &.{ "set_camera", "set_zoom", "reset_camera" });
        if (port.window_action != null) {
            if (port.window_zoom_available) |available| if (available(port.context)) try names.append(arena, "set_window_zoom");
            try names.appendSlice(arena, &.{ "focus_window", "close_window", "maximize_window", "minimize_window", "restore_window", "fullscreen_window", "switch_workspace", "move_to_workspace", "move_window_to", "set_desktop_mode", "set_workspace_layout", "set_window_gap", "tiling_action", "set_window_size", "tab_group_join", "tab_group_leave", "undo", "set_always_on_top", "switch_layout", "switch_input_source", "set_output_config", "get_panel_stats", "reset_panel_stats", "get_performance_stats", "reset_performance_stats" });
        }
        if (self.sandbox == null) {
            if (port.test_gestures) |gestures| {
                if (gestures.available(port.context)) {
                    try names.appendSlice(arena, &.{ "swipe", "hold" });
                    if (canvas) try names.append(arena, "pinch");
                }
            }
            if (port.test_motion != null) {
                if (port.window_action == null) try names.append(arena, "focus_window");
                try names.appendSlice(arena, &.{ "move_cursor", "move_cursor_relative", "key_press", "type_text", "click_widget", "hover_widget", "scroll", "drag" });
            }
            if (self.server.inspection) |manager| if (manager.available()) try names.append(arena, "get_client_tree");
            if (port.test_key != null) try names.append(arena, "key");
            if (port.test_button != null) try names.append(arena, "pointer_button");
            if (port.test_click != null) try names.append(arena, "click");
            if (port.observer) |observer| {
                try names.append(arena, "wait_for");
                if (observer.frame_layout != null) {
                    try names.append(arena, "wait_for_frame");
                    if (port.test_capture != null) try names.appendSlice(arena, &.{ "screenshot", "sample_pixels" });
                    if (port.test_dump != null) try names.append(arena, "dump_buffer");
                }
            }
        }
        return .{ .ok = .{ .capabilities = try names.toOwnedSlice(arena) } };
    }

    fn subscribeDesktop(self: *Client, arena: std.mem.Allocator, id: ?protocol.RequestId, filter: protocol.EventFilter) !?protocol.Response {
        const port = &self.server.port;
        if (filter.output != null) return error.Unsupported;
        if (self.sandbox) |peer| if (!port.allowed(port.context, peer)) return error.PermissionDenied;
        var settings_only = false;
        var config_events = false;
        var selected = streams.Filter.empty;
        if (filter.events) |events| {
            if (events.len == 0) return error.Unsupported;
            for (events) |name| {
                if (std.mem.eql(u8, name, "settings_changed")) {
                    settings_only = true;
                } else if (std.mem.eql(u8, name, "config_loaded")) {
                    if (port.config_loaded == null) return error.Unsupported;
                    config_events = true;
                } else {
                    selected.insert(std.meta.stringToEnum(streams.Kind, name) orelse return error.Unsupported);
                }
            }
        } else selected = streams.Filter.full;
        if (selected.count() == 0 and !config_events) {
            // Preserve the existing Settings-only stream without window data.
            if (!settings_only) return error.Unsupported;
            if (self.stream) |*previous| previous.deinit(a);
            self.stream = null;
            self.config_subscribed = false;
            self.subscribed = true;
            return .{ .ok = .handled };
        }
        if (!port.desktop_events and selected.count() != 0) return error.Unsupported;
        const result = try port.query(port.context, arena, .get_state);
        if (result != .ok or result.ok != .state) return error.Unavailable;
        const snap = result.ok.state;
        var next: streams.Stream = .{ .filter = selected, .window_id = filter.window_id };
        errdefer next.deinit(a);
        try next.seed(a, snap.windows, snap.focused_window_id);
        // The acknowledgement and initial snapshot are one queued transaction,
        // rolled back on error rather than releasing a partially encoded line.
        const before = self.output.items.len;
        errdefer self.output.shrinkRetainingCapacity(before);
        try protocol.stringifyResponseWithId(id, .{ .ok = .handled }, self.writer());
        try protocol.stringifyEvent(.{ .state_snapshot = .{
            .seq = self.server.seq,
            .session_id = &self.server.session_id,
            .windows = snap.windows,
            .outputs = snap.outputs,
            .workspaces = snap.workspaces,
            .focused_window_id = snap.focused_window_id,
            .camera = snap.camera,
            .shell = snap.shell,
        } }, self.writer());
        if (config_events) try protocol.stringifyEvent(.{ .config_loaded = port.config_loaded.?(port.context, self.server.seq) }, self.writer());
        if (self.output.items.len > max_backlog) return error.EventSnapshotTooLarge;
        if (self.stream) |*previous| previous.deinit(a);
        self.config_subscribed = config_events;
        if (selected.count() > 0) {
            self.stream = next;
        } else {
            self.stream = null;
            next.deinit(a);
        }
        self.snapshot = true;
        self.subscribed = settings_only;
        return null;
    }

    fn fixtureQuery(self: *Client, arena: std.mem.Allocator, request: protocol.Request) !?protocol.Response {
        const port = &self.server.port;
        const verified = port.fixture_reads orelse return error.Unsupported;
        if (self.sandbox != null or !verified(port.context)) return error.PermissionDenied;
        const observer = port.observer orelse return error.Unsupported;
        self.wait_epoch = try observer.epoch(port.context);
        self.snapshot = true;
        return try port.query(port.context, arena, request);
    }

    pub fn answer(self: *Client, arena: std.mem.Allocator, id: ?protocol.RequestId, request: protocol.Request) !?protocol.Response {
        const port = &self.server.port;
        if (port.locked(port.context)) return error.SessionLocked;
        // One sequence owns this connection's synthetic actions until its
        // reply. Other private callers still face the actual seat lease.
        if (self.drag != null and request == .action) return error.Busy;
        switch (request) {
            .capabilities => {
                if (self.sandbox) |peer| if (!port.allowed(port.context, peer)) return error.PermissionDenied;
                return try self.capabilities(arena);
            },
            .describe_ipc => {
                if (self.sandbox) |peer| if (!port.allowed(port.context, peer)) return error.PermissionDenied;
                const capabilities_response = try self.capabilities(arena);
                const names = capabilities_response.ok.capabilities;
                const info = try port.query(port.context, arena, .get_runtime_info);
                if (info != .ok or info.ok != .runtime_info) return error.Unavailable;
                const runtime = info.ok.runtime_info;
                var commands: std.ArrayList(protocol.CommandDesc) = .empty;
                for (&protocol.commands.descriptions) |desc| {
                    for (names) |name| if (std.mem.eql(u8, name, desc.name)) {
                        // Keep the shared wire schema and describe only the
                        // native operations that the caller can perform.
                        var entry = desc;
                        if (protocol.commands.lookup(.action, name)) |tag| entry.description = switch (tag) {
                            .undo => "Undo one floating XDG move or resize in Classic or Canvas",
                            .tab_group_join => "Pair two equal-size floating XDG windows on one Classic output. Switch with focus or the taskbar",
                            .tab_group_leave => "Separate either window from its pair in place",
                            .set_window_zoom => "Scale one floating window on unit-scale Pixman Canvas. Use configured 55, 70 or 85 percent, or 100 to reset",
                            else => desc.description,
                        };
                        try commands.append(arena, entry);
                        break;
                    };
                }
                var reasons: std.ArrayList([]const u8) = .empty;
                try reasons.append(arena, "Clint: partial Classic IPC parity; unsupported commands and options are refused");
                try reasons.append(arena, "window event stream; ordinary waits cover mapping/focus/settled geometry and native shell state; presentation waits require private qualification");
                try reasons.append(arena, "desktop modes: Classic, Tiling, per-output Scrolling (focus and three-finger swipe, synchronized workspaces), and bounded single-output Canvas (Pixman or composed-only GLES/Vulkan, ordinary XDG clients); Canvas configured pan/zoom keys, three-finger swipe and empty-Canvas physical pinch; mixed workspace layouts, momentum unavailable");
                try reasons.append(arena, "geometry: settled floating XDG windows only");
                if (port.shell_action != null) try reasons.append(arena, "shell: launch_app URI parameters and temporary floating-app rule changes unsupported; wallpaper/accent persistence only; an overriding external accent is refused; cursor theme changes the live Xcursor name and size without writing config; Hyprcursor is refused");
                if (port.test_motion == null) try reasons.append(arena, "synthetic input unavailable outside private qualification");
                if (self.sandbox == null) if (port.test_gestures) |gestures| {
                    if (gestures.available(port.context)) try reasons.append(arena, "private fixture only: hold, three-finger swipe in Canvas or Scrolling, scale-only pinch on empty supported Canvas, one connection per sequence");
                };
                if (port.test_dump != null) try reasons.append(arena, "dump_buffer: fixture metadata for the visible native taskbar, Start menu and power menu; no pixel bytes and no server-side titlebar");
                return .{ .ok = .{ .describe_ipc = .{
                    .backend = runtime.backend,
                    .renderer = runtime.renderer,
                    .renderer_setting = runtime.renderer_setting,
                    .renderer_fallback = runtime.renderer_fallback,
                    .commands = try commands.toOwnedSlice(arena),
                    .unavailable_reasons = try reasons.toOwnedSlice(arena),
                } } };
            },
            .storage_mount, .storage_unmount => |object| {
                if (self.sandbox != null) return error.PermissionDenied;
                const submit = port.storage orelse return error.Unsupported;
                try submit(port.context, .{ .client = self.id, .request = id }, object, request == .storage_unmount);
                return null;
            },
            .get_services, .get_idle_state, .get_night_light, .version, .windows, .focused_window, .outputs, .workspaces, .get_state, .get_shell_state, .get_scene_tree, .get_layer_surfaces, .get_text_input, .get_config_status, .get_theme, .get_window_debug, .get_window_rules, .match_window_rules, .get_capture_state, .get_runtime_info, .get_keyboard_layouts, .get_input_sources => {
                if (self.sandbox) |peer| if (!port.allowed(port.context, peer)) return error.PermissionDenied;
                const response = try port.query(port.context, arena, request);
                self.snapshot = true;
                return response;
            },
            .get_input_state => {
                const read = port.test_input_state orelse return self.fixtureQuery(arena, request);
                const observer = port.observer orelse return error.Unsupported;
                if (self.sandbox != null) return error.PermissionDenied;
                const epoch = try observer.epoch(port.context);
                const layout = try (observer.frame_layout orelse return error.Unsupported)(port.context);
                if (!self.validReply()) {
                    self.revoked = true;
                    return error.Unavailable;
                }
                const response = try read(port.context, self.id, arena);
                self.snapshot = true;
                self.hit_epoch = epoch;
                self.hit_layout = layout;
                return response;
            },
            .hit_test, .get_widget_tree, .get_notifications, .list_panels => {
                if (port.observer == null or port.observer.?.frame_layout == null) {
                    if (request == .get_notifications and port.service_query != null) {
                        if (self.sandbox) |peer| if (!port.allowed(port.context, peer)) return error.PermissionDenied;
                        const response = try port.service_query.?(port.context, arena, request);
                        self.snapshot = true;
                        return response;
                    }
                    return self.fixtureQuery(arena, request);
                }
                // Inspection of arbitrary screen points is private, just
                // like the simulated input and capture observers.
                const observer = port.observer orelse return error.Unsupported;
                if (self.sandbox != null) return error.PermissionDenied;
                const epoch = try observer.epoch(port.context);
                const layout = try (observer.frame_layout orelse return error.Unsupported)(port.context);
                if (!self.validReply()) {
                    self.revoked = true;
                    return error.Unavailable;
                }
                const response = try port.query(port.context, arena, request);
                self.snapshot = true;
                self.hit_epoch = epoch;
                self.hit_layout = layout;
                return response;
            },
            .get_client_tree => |args| {
                if (self.sandbox != null) return error.PermissionDenied;
                const manager = self.server.inspection orelse return error.Unsupported;
                return manager.submit(.{ .client = self.id, .request = id }, args);
            },
            .get_processes => {
                if (self.sandbox) |peer| if (!port.allowed(port.context, peer)) return error.PermissionDenied;
                try @import("native_processes.zig").start(self, id);
                return null;
            },
            .theme_list, .get_touchscreens, .get_wallpaper, .get_sounds => {
                if (self.sandbox) |peer| if (!port.allowed(port.context, peer)) return error.PermissionDenied;
                const service = port.service_query orelse return error.Unsupported;
                const response = try service(port.context, arena, request);
                self.snapshot = true;
                return response;
            },
            .get_settings_state => return .{ .ok = .{ .settings_state = try port.state(port.context, arena) } },
            .event_stream => return self.subscribeDesktop(arena, id, .{}),
            .event_stream_filtered => |filter| return self.subscribeDesktop(arena, id, filter),
            .action => |action| return self.answerAction(arena, id, action),
        }
    }

    fn answerAction(self: *Client, arena: std.mem.Allocator, id: ?protocol.RequestId, action: protocol.Action) !?protocol.Response {
        const port = &self.server.port;
        switch (action) {
            .get_animations, .get_idle_state, .get_night_light => {
                if (self.sandbox) |peer| if (!port.allowed(port.context, peer)) return error.PermissionDenied;
                const response = try port.query(port.context, arena, .{ .action = action });
                self.snapshot = true;
                return response;
            },
            .theme_install, .set_service_mode, .set_night_light, .set_idle_config, .advance_idle_time, .set_night_light_clock, .set_anim_time, .restart_shell, .stop_xwayland => {
                if (self.sandbox != null) return error.PermissionDenied;
                const perform = port.session_action orelse return error.Unsupported;
                return try perform(port.context, .{ .client = self.id, .request = id }, arena, action);
            },
            .open_control_center, .open_power_menu, .open_appearance, .close_panel, .launch_app, .set_floating_apps, .theme_apply, .set_wallpaper, .set_accent_color, .set_touch_mapping, .set_cursor_theme => {
                if (action == .open_control_center or action == .open_appearance or
                    (action == .close_panel and std.mem.eql(u8, action.close_panel.panel, "control_center")))
                {
                    if (port.test_settings_panel) |panel| {
                        if (self.sandbox != null) return error.PermissionDenied;
                        try panel(port.context, action);
                        return .{ .ok = .handled };
                    }
                }
                if (action == .launch_app or action == .open_power_menu or (action == .close_panel and
                    (std.mem.eql(u8, action.close_panel.panel, "start_menu") or std.mem.eql(u8, action.close_panel.panel, "power_menu")))) if (port.test_motion) |move|
                {
                    if (self.sandbox != null) return error.PermissionDenied;
                    return try move(port.context, self.id, arena, action);
                };
                const perform = port.shell_action orelse return error.Unsupported;
                if (self.sandbox) |peer| if (!port.allowed(port.context, peer)) return error.PermissionDenied;
                if (try perform(port.context, .{ .client = self.id, .request = id }, action)) |_| return .{ .ok = .handled };
                return null;
            },
            .get_audio_state => {
                if (self.sandbox) |peer| if (!port.allowed(port.context, peer)) return error.PermissionDenied;
                const response = try port.query(port.context, arena, .{ .action = action });
                self.snapshot = true;
                return response;
            },
            .set_master_volume, .toggle_mute, .set_app_volume, .set_app_mute, .dismiss_notification, .invoke_notification_action, .set_dnd, .clear_notifications, .play_sound, .stop_all_capture => {
                if (self.sandbox) |peer| if (!port.allowed(port.context, peer)) return error.PermissionDenied;
                const service = port.service_action orelse return error.Unsupported;
                const response = try service(port.context, arena, action);
                return response;
            },
            .wait_for => |params| return Wait.begin(self, id, params),
            .wait_for_frame => |params| return Wait.beginFrame(self, id, params),
            .focus_window, .close_window, .maximize_window, .minimize_window, .restore_window, .fullscreen_window, .switch_workspace, .move_to_workspace, .move_window_to, .set_desktop_mode, .set_workspace_layout, .set_window_gap, .tiling_action, .set_window_size, .tab_group_join, .tab_group_leave, .undo, .set_window_zoom, .set_always_on_top, .switch_layout, .switch_input_source, .get_camera, .set_camera, .set_zoom, .reset_camera, .get_panel_stats, .reset_panel_stats, .get_performance_stats, .reset_performance_stats => {
                // Preserve the qualification-only focus adapter and its stricter
                // simulated-seat admission when a private fixture supplied it.
                if (action == .focus_window or port.window_action == null) if (port.test_motion) |move| {
                    if (self.sandbox != null) return error.PermissionDenied;
                    return try move(port.context, self.id, arena, action);
                };
                if (self.sandbox) |peer| if (!port.allowed(port.context, peer)) return error.PermissionDenied;
                if ((action == .set_desktop_mode and action.set_desktop_mode.persist) or
                    (action == .set_window_gap and action.set_window_gap.persist))
                {
                    const perform = port.shell_action orelse return error.Unsupported;
                    if (try perform(port.context, .{ .client = self.id, .request = id }, action)) |_| return .{ .ok = .handled };
                    return null;
                }
                const perform = port.window_action orelse return error.Unsupported;
                return try perform(port.context, arena, action);
            },
            .pinch, .swipe, .hold => {
                const gestures = port.test_gestures orelse return error.Unsupported;
                if (self.sandbox != null) return error.PermissionDenied;
                return try gestures.dispatch(port.context, self.id, action);
            },
            .move_cursor, .move_cursor_relative, .key_press, .type_text, .click_widget, .hover_widget, .scroll => {
                const move = port.test_motion orelse return error.Unsupported;
                if (self.sandbox != null) return error.PermissionDenied;
                return try move(port.context, self.id, arena, action);
            },
            .sample_pixels => |args| {
                const sample = port.test_sample orelse return error.Unsupported;
                if (self.sandbox != null) return error.PermissionDenied;
                const observer = port.observer orelse return error.PermissionDenied;
                const epoch = try observer.epoch(port.context);
                const layout = try (observer.frame_layout orelse return error.Unsupported)(port.context);
                if (self.revoked or !self.validReply()) return error.Unavailable;
                const response = try sample(port.context, arena, args);
                if (response == .ok) {
                    self.snapshot = true;
                    self.hit_epoch = epoch;
                    self.hit_layout = layout;
                }
                return response;
            },
            .screenshot => |args| {
                const capture = port.test_capture orelse return error.Unsupported;
                if (self.sandbox != null or port.observer == null) return error.PermissionDenied;
                try capture(port.context, .{ .client = self.id, .request = id }, args);
                return null;
            },
            .drag => |args| return Drag.begin(self, id, args),
            .dump_buffer => {
                const dump = port.test_dump orelse return error.Unsupported;
                if (self.sandbox != null) return error.PermissionDenied;
                return try dump(port.context, action);
            },
            .pointer_button => |args| {
                const button = port.test_button orelse return error.Unsupported;
                if (self.sandbox != null) return error.PermissionDenied;
                return try button(port.context, self.id, args);
            },
            .click => |args| {
                const click = port.test_click orelse return error.Unsupported;
                if (self.sandbox != null) return error.PermissionDenied;
                return try click(port.context, self.id, args.button);
            },
            .key => |args| {
                const key = port.test_key orelse return error.Unsupported;
                if (self.sandbox != null) return error.PermissionDenied;
                return try key(port.context, self.id, args);
            },
            .reload_config => {
                if (self.sandbox) |peer| if (!port.allowed(port.context, peer)) return error.PermissionDenied;
                const reload = port.reload_config orelse return error.Unsupported;
                try reload(port.context, .{ .client = self.id, .request = id });
                return null;
            },
            .set_output_config => |patch| {
                if (self.sandbox) |peer| if (!port.allowed(port.context, peer)) return error.PermissionDenied;
                if (port.window_action == null) return error.Unsupported;
                const done = try port.action(port.context, .{ .client = self.id, .request = id }, .{ .output = patch });
                _ = done orelse return null;
                self.server.changed();
            },
            .settings_action => |change| {
                const done = port.action(port.context, .{ .client = self.id, .request = id }, change) catch |err| {
                    // Whoever asked may already show it as done.
                    self.server.changed();
                    return err;
                };
                _ = done orelse return null;
                self.server.changed();
            },
            .spawn => |command| try port.spawn(port.context, command.argv),
            .open_launcher, .open_start_menu => try port.open_menu(port.context, if (self.sandbox == null) self.id else null, action == .open_launcher),
        }
        return .{ .ok = .handled };
    }
};
