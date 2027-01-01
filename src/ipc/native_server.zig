//! The IPC socket of the native desktop: IPC v1 as `server.zig` speaks it, for
//! Settings and read-only desktop snapshots. Every other command is refused by name,
//! so a client knows it asked the wrong compositor and does not wait.
//!
//! The socket guards, envelope, types and serializer are the shared ones.
//! There is no timer: the socket is read when it is readable, and
//! `settings_changed` goes out once per event loop turn, only to subscribers.
const std = @import("std");
const wl = @import("wayland").server.wl;
const platform = @import("platform");
const protocol = @import("protocol.zig");
const settings = @import("protocol_settings.zig");
const socket = @import("socket.zig");
const log = std.log.scoped(.ipc);
const c = std.posix.system;
const a = std.heap.c_allocator;
const Server = @This();

const max_clients = 32;
const max_request = 64 * 1024;
const max_backlog = 512 * 1024;
pub const max_capture_inline = max_backlog - 16 * 1024;

const window_commands = [_][]const u8{ "focus_window", "close_window", "minimize_window", "restore_window", "maximize_window", "fullscreen_window", "switch_workspace", "move_to_workspace", "move_window_to", "set_window_size", "set_workspace_layout", "tiling_action", "tab_group_join", "tab_group_leave", "show_desktop", "undo" };
const events = @import("native_events.zig");
const drag_sequence = @import("native_drag_sequence.zig");
pub const DragPort = struct {
    prepare: *const fn (*anyopaque, u64, @FieldType(protocol.Action, "drag")) anyerror!drag_sequence.Plan,
    step: *const fn (*anyopaque, u64, drag_sequence.Plan, u8) anyerror!void,
    cancel: *const fn (*anyopaque, u64) void,
};

pub const Port = struct {
    context: *anyopaque,
    observer: ?Observer = null,
    // Dedicated simulated-input host, never enabled in a regular binary.
    test_motion: ?*const fn (*anyopaque, u64, std.mem.Allocator, protocol.Action) anyerror!protocol.Response = null,
    // Read only the private fixture seat and this caller's owned held leases.
    test_input_state: ?*const fn (*anyopaque, u64, std.mem.Allocator) anyerror!protocol.Response = null,
    test_capture: ?*const fn (*anyopaque, Caller, protocol.ScreenshotParams) anyerror!void = null,
    test_sample: ?*const fn (*anyopaque, std.mem.Allocator, protocol.SamplePixelsParams) anyerror!protocol.Response = null,
    test_capture_close: ?*const fn (*anyopaque, u64) void = null,
    test_key: ?*const fn (*anyopaque, u64, @FieldType(protocol.Action, "key")) anyerror!protocol.Response = null,
    test_key_close: ?*const fn (*anyopaque, u64) void = null,
    test_click: ?*const fn (*anyopaque, u64, u32) anyerror!protocol.Response = null,
    test_button: ?*const fn (*anyopaque, u64, @FieldType(protocol.Action, "pointer_button")) anyerror!protocol.Response = null,
    test_button_close: ?*const fn (*anyopaque, u64) void = null,
    test_drag: ?DragPort = null,
    /// Off in a window of another desktop, whose displays are not ours.
    night_light: bool = false,
    reload_config: ?*const fn (*anyopaque, Caller) anyerror!void = null,
    config_loaded: ?*const fn (*anyopaque, u64) protocol.ConfigLoadedEvent = null,
    // The Settings window uses the real desktop launch/close path. Only a
    // private simulated test host installs this action adapter.
    test_settings_panel: ?*const fn (*anyopaque, protocol.Action) anyerror!void = null,
    locked: *const fn (*anyopaque) bool,
    /// `[[sandbox_allow]]` grants this sandboxed caller the ipc group.
    allowed: *const fn (*anyopaque, socket.SandboxCaller) bool,
    query: *const fn (*anyopaque, std.mem.Allocator, protocol.Request) anyerror!protocol.Response,
    state: *const fn (*anyopaque, std.mem.Allocator) anyerror!settings.State,
    /// Ordinary window and workspace commands (`native_window_ipc.zig`).
    /// A private test session answers them through `test_motion` instead.
    window: ?*const fn (*anyopaque, std.mem.Allocator, protocol.Action) anyerror!protocol.Response = null,
    /// Whether a window is mapped, closed, focused or settled right now, for
    /// waits in ordinary sessions. Unlike `observer` it shows no pixels, frames
    /// or controls. A private test session waits through `observer` instead.
    window_wait: ?*const fn (*anyopaque, protocol.WaitCondition) bool = null,
    /// Volume and app streams, as Classic's commands of the same names. Null
    /// without a sound server client.
    audio: ?*const fn (*anyopaque, protocol.Action) anyerror!void = null,
    /// Answered with `respond`, after the worker looked the sounds up.
    sound: ?*const fn (*anyopaque, Caller, SoundRequest) anyerror!void = null,
    /// The installed theme packs. Answered with `respond`, after a worker
    /// looked for them.
    themes: ?*const fn (*anyopaque, Caller) anyerror!void = null,
    /// Null: `reply` follows.
    action: *const fn (*anyopaque, Caller, settings.Action) anyerror!?void,
    spawn: *const fn (*anyopaque, []const []const u8) anyerror!void,
    open_menu: *const fn (*anyopaque, ?u64, bool) anyerror!void,
    /// The connection ended, and with it whatever it was previewing.
    gone: *const fn (*anyopaque, u64) void,
};

pub const SoundRequest = union(enum) { inspect, play: []const u8, preview: []const u8 };

/// Whom to answer later. `request` borrows the request's memory: `own` it.
pub const Caller = struct {
    client: u64,
    request: ?protocol.RequestId,

    pub fn own(self: Caller, allocator: std.mem.Allocator) !Caller {
        const id = self.request orelse return self;
        return .{ .client = self.client, .request = switch (id) {
            .integer => id,
            .string => |text| .{ .string = try allocator.dupe(u8, text) },
        } };
    }
};

port: Port,
loop: *wl.EventLoop,
fd: std.posix.fd_t,
path: []const u8,
source: *wl.EventSource,
clients: std.ArrayList(*Client) = .empty,
next_client: u64 = 1,
seq: u64 = 1,
session_id: [32]u8,
note: ?*wl.EventSource = null,
wait_note: ?*wl.EventSource = null,
window_note: ?*wl.EventSource = null,
pending: usize = 0,
frame_pending: usize = 0,
frame_ticket: u64 = 0,

pub fn create(loop: *wl.EventLoop, env: std.process.Environ, display: []const u8, port: Port) !*Server {
    const runtime = env.getPosix("XDG_RUNTIME_DIR") orelse return error.NoRuntimeDir;
    // Where `REDIWM_SOCKET`'s readers look when it is not set.
    const path = try std.fmt.allocPrint(a, "{s}/rediwm-{s}.sock", .{ runtime, display });
    errdefer a.free(path);
    // The display name is ours by now, so an unanswered socket of that name
    // was left by a compositor that died.
    removeStale(path);
    const fd = try socket.listen(path);
    errdefer {
        socket.closeFd(fd);
        socket.unlinkFile(path);
    }
    const self = try a.create(Server);
    errdefer a.destroy(self);
    var nonce: [16]u8 = undefined;
    try platform.login_io.random(&nonce);
    self.* = .{ .session_id = std.fmt.bytesToHex(nonce, .lower), .port = port, .loop = loop, .fd = fd, .path = path, .source = undefined };
    self.source = try loop.addFd(*Server, fd, .{ .readable = true }, accept, self);
    return self;
}

pub fn destroy(self: *Server) void {
    if (self.wait_note) |source| source.remove();
    if (self.note) |source| source.remove();
    if (self.window_note) |source| source.remove();
    self.note = null;
    self.window_note = null;
    self.source.remove();
    while (self.clients.items.len > 0) self.clients.items[0].destroy();
    self.clients.deinit(a);
    socket.closeFd(self.fd);
    socket.unlinkFile(self.path);
    a.free(self.path);
    a.destroy(self);
}

fn removeStale(path: []const u8) void {
    var addr: std.posix.sockaddr.un = .{ .family = std.posix.AF.UNIX, .path = @splat(0) };
    if (path.len >= addr.path.len) return;
    @memcpy(addr.path[0..path.len], path);
    const fd = c.socket(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC, 0);
    if (fd < 0) return;
    defer socket.closeFd(fd);
    const got = std.c.connect(fd, @ptrCast(&addr), @sizeOf(std.posix.sockaddr.un));
    if (got != 0 and std.posix.errno(got) == .CONNREFUSED) socket.unlinkFile(path);
}

/// Something Settings shows changed, or the session locked or unlocked.
pub fn changed(self: *Server) void {
    // Even a complete lock/unlock between writable notifications revokes
    // the remainder of a queued snapshot. Never splice a truncated JSON line.
    for (self.clients.items) |client| {
        if (client.process_job) |job| if (self.port.locked(self.port.context)) {
            job.revoked = true;
        };
        if (!client.snapshot) continue;
        if (self.port.locked(self.port.context)) client.revoked = true;
        if (client.sandbox) |peer| if (!self.port.allowed(self.port.context, peer)) { client.revoked = true; };
    }
    events.queue(self);
    if (self.note != null) return;
    for (self.clients.items) |client| {
        if (client.subscribed) break;
    } else return;
    self.note = self.loop.addIdle(*Server, tell, self) catch null;
}

fn tell(self: *Server) void {
    self.note = null;
    self.seq += 1;
    const event: protocol.Event = .{ .settings_changed = .{ .seq = self.seq, .locked = self.port.locked(self.port.context) } };
    var i = self.clients.items.len;
    while (i > 0) {
        i -= 1;
        const client = self.clients.items[i];
        if (!client.subscribed) continue;
        protocol.stringifyEvent(event, client.writer()) catch {
            client.destroy();
            continue;
        };
        client.interest();
    }
}

/// The config lane reports its result after applying or rejecting the read.
pub fn configLoaded(self: *Server) void {
    const read = self.port.config_loaded orelse return;
    self.seq += 1;
    if (self.port.locked(self.port.context)) return;
    const event: protocol.Event = .{ .config_loaded = read(self.port.context, self.seq) };
    var i = self.clients.items.len;
    while (i > 0) {
        i -= 1;
        const client = self.clients.items[i];
        if (!client.config_subscribed or client.closing) continue;
        if (client.sandbox) |peer| if (!self.port.allowed(self.port.context, peer)) {
            client.destroy();
            continue;
        };
        protocol.stringifyEvent(event, client.writer()) catch {
            client.destroy();
            continue;
        };
        if (client.output.items.len > max_backlog) {
            client.destroy();
            continue;
        }
        client.snapshot = true;
        client.interest();
    }
}

/// The answer to an action that returned null.
pub fn reply(self: *Server, caller: Caller, result: anyerror!void) void {
    self.respond(caller, if (result) |_| .{ .ok = .handled } else |err| .{ .err = @errorName(err) });
}

/// The session may have locked, or the caller lost its allowance, since it asked.
pub fn respond(self: *Server, caller: Caller, answer: protocol.Response) void {
    const client = self.find(caller.client) orelse return;
    var response = answer;
    if (client.sandbox) |peer| if (!self.port.allowed(self.port.context, peer)) {
        response = .{ .err = "PermissionDenied" };
    };
    if (self.port.locked(self.port.context)) response = .{ .err = "SessionLocked" };
    // A slow reader must not get the rest of it while locked.
    if (response == .ok and (response.ok == .processes or response.ok == .theme_packs)) client.snapshot = true;
    protocol.stringifyResponseWithId(caller.request, response, client.writer()) catch return client.destroy();
    client.interest();
}

/// Deliver the presented image only while the original private peer,
/// capture epoch and layout remain valid. A slow reader is bounded by the
/// existing output limit; an explicit destination avoids a large inline PNG.
pub fn replyCapture(self: *Server, caller: Caller, epoch: u64, layout: u64, answer: protocol.Response) void {
    const client = self.find(caller.client) orelse return;
    if (client.closing or client.sandbox != null) return;
    if (client.revoked or !client.validReply()) return client.destroy();
    const observer = self.port.observer orelse return;
    const current_epoch: ?u64 = observer.epoch(self.port.context) catch null;
    const current_layout: ?u64 = if (observer.frame_layout) |read| read(self.port.context) catch null else null;
    var response = answer;
    if (self.port.locked(self.port.context)) {
        response = .{ .err = "SessionLocked" };
    } else if (current_epoch == null or current_epoch.? != epoch or current_layout == null or current_layout.? != layout) {
        response = .{ .err = "CaptureUnavailable" };
    } else if (answer == .ok and answer.ok == .screenshot) {
        const image = answer.ok.screenshot;
        const size = if (image.data) |data| data.len else 0;
        // Base64 has no JSON escapes; paths and names fit in this reserve.
        if (size > max_capture_inline or client.output.items.len > max_capture_inline - size) {
            response = .{ .err = "CaptureTooLarge: use an explicit path" };
        } else {
            client.snapshot = true;
            client.wait_epoch = epoch;
            client.wait_layout = layout;
        }
    }
    protocol.stringifyResponseWithId(caller.request, response, client.writer()) catch return client.destroy();
    if (client.output.items.len > max_backlog) return client.destroy();
    client.interest();
}

pub fn find(self: *Server, id: u64) ?*Client {
    for (self.clients.items) |client| if (client.id == id) return client;
    return null;
}

/// The config was replaced: a sandboxed caller may have lost its allowance.
pub fn checkAllowances(self: *Server) void {
    var i = self.clients.items.len;
    while (i > 0) {
        i -= 1;
        const client = self.clients.items[i];
        const sandbox = client.sandbox orelse continue;
        if (!self.port.allowed(self.port.context, sandbox)) client.destroy();
    }
}

fn accept(fd: c_int, _: wl.EventMask, self: *Server) c_int {
    const client_fd = std.c.accept4(fd, null, null, std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC);
    if (client_fd < 0) return 0;
    self.admit(client_fd) catch |err| {
        log.warn("rejecting IPC connection: {t}", .{err});
        socket.closeFd(client_fd);
    };
    return 0;
}

fn admit(self: *Server, fd: std.posix.fd_t) !void {
    const peer = platform.peer.of(fd) orelse return error.UnknownPeer;
    if (peer.uid != c.getuid()) return error.OtherUser;
    const sandbox = try socket.detectSandbox(peer.pid, fd, a);
    errdefer if (sandbox) |found| if (found.app_id) |id| a.free(id);
    if (sandbox) |found| if (!self.port.allowed(self.port.context, found)) return error.SandboxWithoutAllowance;
    if (self.clients.items.len >= max_clients) return error.TooManyClients;
    const client = try a.create(Client);
    errdefer a.destroy(client);
    client.* = .{ .server = self, .id = self.next_client, .fd = fd, .sandbox = sandbox, .source = undefined };
    client.source = try self.loop.addFd(*Client, fd, .{ .readable = true }, Client.ready, client);
    errdefer client.source.remove();
    try self.clients.append(a, client);
    self.next_client += 1;
}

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
    stream: ?events.Stream = null,
    snapshot: bool = false,
    revoked: bool = false,
    closing: bool = false,
    waits: [16]?*Wait = @splat(null),
    drag: ?*Drag = null,
    process_job: ?*@import("native_processes.zig").Job = null,
    wait_epoch: ?u64 = null,
    wait_layout: ?u64 = null,
    hit_epoch: ?u64 = null,
    hit_layout: ?u64 = null,

    fn validReply(self: *Client) bool {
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

    fn closePrivateActions(self: *Client) void {
        if (self.drag) |drag| drag.cancel();
        if (self.server.port.test_capture_close) |close| close(self.server.port.context, self.id);
        if (self.server.port.test_button_close) |close| close(self.server.port.context, self.id);
        if (self.server.port.test_key_close) |close| close(self.server.port.context, self.id);
    }

    pub fn destroy(self: *Client) void {
        const server = self.server;
        if (self.stream) |*stream| stream.deinit(a);
        self.stream = null;
        self.closePrivateActions();
        for (server.clients.items, 0..) |item, i| if (item == self) {
            _ = server.clients.orderedRemove(i);
            break;
        };
        self.cancelWaits();
        if (self.process_job) |job| job.cancel();
        self.process_job = null;
        self.source.remove();
        socket.closeFd(self.fd);
        self.input.deinit(a);
        self.output.deinit(a);
        if (self.sandbox) |found| if (found.app_id) |id| a.free(id);
        const id = self.id;
        a.destroy(self);
        server.port.gone(server.port.context, id);
    }

    pub fn sendWindows(self: *Client, stream: *events.Stream, wins: []const protocol.WindowData, focus: ?u64) !void {
        const port = &self.server.port;
        if (self.revoked) return error.Closed;
        if (self.sandbox) |peer| if (!port.allowed(port.context, peer)) return error.PermissionDenied;
        const before = self.output.items.len;
        try stream.publish(a, wins, focus, &self.server.seq, &self.server.session_id, self.writer());
        if (self.output.items.len == before) return;
        if (self.output.items.len > max_backlog) return error.SlowReader;
        self.snapshot = true;
        self.interest();
    }

    fn writer(self: *Client) protocol.BufferWriter {
        return .{ .list = &self.output, .allocator = a };
    }

    fn interest(self: *Client) void {
        self.source.fdUpdate(.{ .readable = !self.closing, .writable = self.output.items.len > 0 }) catch {};
    }

    fn ready(_: c_int, mask: wl.EventMask, self: *Client) c_int {
        self.dispatch(mask) catch {
            self.destroy();
            return 0;
        };
        self.interest();
        return 0;
    }

    fn dispatch(self: *Client, mask: wl.EventMask) !void {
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

    fn flush(self: *Client) !void {
        if (self.output.items.len == 0) return;
        // A slow peer must not drain queued window metadata after locking.
        if (!self.validReply() or self.revoked or (self.snapshot and self.server.port.locked(self.server.port.context))) return error.Closed;
        if (self.snapshot) if (self.sandbox) |peer| if (!self.server.port.allowed(self.server.port.context, peer)) return error.Closed;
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

    fn handle(self: *Client, arena: std.mem.Allocator, line: []const u8) !void {
        const envelope = protocol.parseEnvelope(arena, line) catch |err| {
            return protocol.stringifyResponse(.{ .err = switch (err) {
                error.InvalidEnvelope => "InvalidEnvelope: expected version 1, command, optional params and id",
                error.InvalidRequestId => "InvalidRequestId: request id must be a string of at most 256 bytes or a non-negative integer",
                else => "InvalidRequest: parse error",
            } }, self.writer());
        };
        const response = self.answer(arena, envelope.id, envelope.request) catch |err| protocol.Response{ .err = @errorName(err) };
        if (response) |found| try protocol.stringifyResponseWithId(envelope.id, found, self.writer());
    }

    /// The commands this connection can really use, by their wire names. What
    /// a private test build adds is left out for anyone it would refuse.
    fn capabilities(self: *Client, arena: std.mem.Allocator) ![]const []const u8 {
        const port = &self.server.port;
        var names: std.ArrayList([]const u8) = .empty;
        try names.appendSlice(arena, &.{
            "version",          "capabilities",       "describe_ipc",       "windows",
            "focused_window",   "outputs",            "workspaces",         "get_state",
            "get_shell_state",  "get_window_debug",   "get_window_rules",   "match_window_rules",
            "get_theme",        "get_config_status",  "get_runtime_info",   "get_layer_surfaces",
            "get_processes",    "get_settings_state", "settings_action",    "spawn",
            "open_launcher",    "open_start_menu",    "event_stream",
            "get_input_sources", "get_keyboard_layouts", "get_touchscreens", "get_wallpaper",
            "get_camera",        "get_capture_state", "get_services",
        });
        if (port.night_light) try names.append(arena, "get_night_light");
        if (port.reload_config != null) try names.append(arena, "reload_config");
        if (port.sound != null) try names.appendSlice(arena, &.{ "get_sounds", "play_sound" });
        if (port.themes != null) try names.append(arena, "theme.list");
        if (port.audio != null) try names.appendSlice(arena, &.{ "get_audio_state", "set_master_volume", "toggle_mute", "set_app_volume", "set_app_mute" });
        if (port.window != null or (port.test_motion != null and self.sandbox == null)) try names.appendSlice(arena, &window_commands);
        if (port.window_wait != null and port.observer == null) try names.append(arena, "wait_for");
        if (self.sandbox != null) return names.items;
        if (port.observer) |observer| {
            try names.append(arena, "wait_for");
            if (observer.frame_layout != null) {
                try names.appendSlice(arena, &.{ "wait_for_frame", "hit_test", "list_panels" });
                // Only the test host with its own card, or its own bus, answers.
                if (port.test_sample != null) try names.append(arena, "get_widget_tree");
                if (port.query(port.context, arena, .get_notifications)) |_| {
                    try names.append(arena, "get_notifications");
                } else |err| if (err != error.PermissionDenied and err != error.Unsupported) try names.append(arena, "get_notifications");
                if (port.test_input_state != null) try names.append(arena, "get_input_state");
                if (port.test_sample != null) try names.append(arena, "sample_pixels");
            }
            if (port.test_capture != null) try names.append(arena, "screenshot");
        }
        if (port.test_settings_panel != null) try names.appendSlice(arena, &.{ "open_appearance", "open_control_center" });
        if (port.test_settings_panel != null or port.test_motion != null) try names.append(arena, "close_panel");
        if (port.test_drag != null) try names.append(arena, "drag");
        if (port.test_button != null) try names.append(arena, "pointer_button");
        if (port.test_click != null) try names.append(arena, "click");
        if (port.test_key != null) try names.append(arena, "key");
        if (port.test_motion != null) try names.appendSlice(arena, &.{
            "move_cursor",      "move_cursor_relative", "key_press",      "type_text",
            "launch_app",       "scroll",               "set_window_gap", "set_desktop_mode",
            "open_power_menu",
        });
        return names.items;
    }

    fn describe(self: *Client, arena: std.mem.Allocator) !protocol.Response {
        const port = &self.server.port;
        const names = try self.capabilities(arena);
        const info = try port.query(port.context, arena, .get_runtime_info);
        if (info != .ok or info.ok != .runtime_info) return error.Unavailable;
        const runtime = info.ok.runtime_info;
        var commands: std.ArrayList(protocol.CommandDesc) = .empty;
        for (&protocol.commands.descriptions) |description| for (names) |name| {
            if (!std.mem.eql(u8, name, description.name)) continue;
            try commands.append(arena, description);
            break;
        };
        var missing: std.ArrayList([]const u8) = .empty;
        try missing.append(arena, "Clint answers only the commands listed here; every other command is refused as Unsupported");
        try missing.append(arena, "event_stream: only settings_changed, config_loaded and the window events, asked for by name");
        try missing.append(arena, "get_window_rules: Wayland windows only");
        if (port.observer == null) try missing.append(arena, "wait_for: only window_mapped, window_closed, window_focused and window_geometry_settled");
        try missing.append(arena, "undo covers window moves, sizes and layout, not focus; scrolling has no gestures or taskbar reorder");
        if (port.audio == null) try missing.append(arena, "audio unavailable");
        if (port.test_motion == null or self.sandbox != null) try missing.append(arena, "synthetic input, screenshots, pixel reads, temporary desktop modes and power menu commands exist only in private test builds");
        return .{ .ok = .{ .describe_ipc = .{
            .protocol_version = "1",
            .build_version = "0.1.0",
            .backend = runtime.backend,
            .renderer = runtime.renderer,
            .renderer_setting = runtime.renderer_setting,
            .renderer_fallback = runtime.renderer_fallback,
            .commands = commands.items,
            .unavailable_reasons = missing.items,
        } } };
    }

    fn sound(self: *Client, id: ?protocol.RequestId, wanted: SoundRequest) !void {
        const port = &self.server.port;
        const request = port.sound orelse return error.Unsupported;
        if (self.sandbox) |peer| if (!port.allowed(port.context, peer)) return error.PermissionDenied;
        try request(port.context, .{ .client = self.id, .request = id }, wanted);
    }

    fn answer(self: *Client, arena: std.mem.Allocator, id: ?protocol.RequestId, request: protocol.Request) !?protocol.Response {
        const port = &self.server.port;
        if (port.locked(port.context)) return error.SessionLocked;
        // One sequence owns this connection's synthetic actions until its
        // reply. Other private callers still face the actual seat lease.
        if (self.drag != null and request == .action) return error.Busy;
        switch (request) {
            .capabilities => {
                if (self.sandbox) |peer| if (!port.allowed(port.context, peer)) return error.PermissionDenied;
                return .{ .ok = .{ .capabilities = try self.capabilities(arena) } };
            },
            .describe_ipc => {
                if (self.sandbox) |peer| if (!port.allowed(port.context, peer)) return error.PermissionDenied;
                return try self.describe(arena);
            },
            .get_processes => {
                if (self.sandbox) |peer| if (!port.allowed(port.context, peer)) return error.PermissionDenied;
                try @import("native_processes.zig").start(self, id);
                return null;
            },
            .version, .windows, .focused_window, .outputs, .workspaces, .get_state, .get_shell_state, .get_window_debug, .get_window_rules, .match_window_rules, .get_config_status, .get_theme, .get_runtime_info, .get_layer_surfaces, .get_keyboard_layouts, .get_input_sources, .get_touchscreens, .get_wallpaper, .get_night_light, .get_capture_state, .get_services => {
                if (self.sandbox) |peer| if (!port.allowed(port.context, peer)) return error.PermissionDenied;
                const response = try port.query(port.context, arena, request);
                self.snapshot = true;
                return response;
            },
            .get_input_state => {
                const read = port.test_input_state orelse return error.Unsupported;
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
            .theme_list => {
                if (self.sandbox) |peer| if (!port.allowed(port.context, peer)) return error.PermissionDenied;
                try (port.themes orelse return error.Unsupported)(port.context, .{ .client = self.id, .request = id });
                return null;
            },
            .get_sounds => {
                try self.sound(id, .inspect);
                return null;
            },
            .get_settings_state => |params| {
                var snapshot = try port.state(port.context, arena);
                if (!params.diagnostics) snapshot.diagnostics = null;
                return .{ .ok = .{ .settings_state = snapshot } };
            },
            .event_stream_filtered => |filter| {
                const wanted = filter.events orelse return error.Unsupported;
                if (wanted.len == 0) return error.Unsupported;
                if (self.sandbox) |peer| if (!port.allowed(port.context, peer)) return error.PermissionDenied;
                var settings_events = false;
                var config_events = false;
                var window_events: events.Filter = .empty;
                for (wanted) |name| {
                    if (std.mem.eql(u8, name, "settings_changed")) settings_events = true else if (std.mem.eql(u8, name, "config_loaded")) config_events = true else window_events.insert(std.meta.stringToEnum(events.Kind, name) orelse return error.Unsupported);
                }
                const window_stream = window_events.count() > 0;
                // No event says which output a window is on.
                if (window_stream and filter.output != null) return error.Unsupported;
                if (config_events and port.config_loaded == null) return error.Unsupported;
                // Classic's streams start with a snapshot and the current
                // config outcome, in that order. Retain the existing
                // Settings-only transport unchanged.
                var next: ?events.Stream = null;
                errdefer if (next) |*stream| stream.deinit(a);
                if (config_events or window_stream) {
                    const response = try port.query(port.context, arena, .get_state);
                    if (response != .ok or response.ok != .state) return error.Unavailable;
                    const state = response.ok.state;
                    // Serialize the initial bundle before queueing it, so an
                    // allocation failure cannot splice a partial snapshot
                    // between the request acknowledgement and an error.
                    var bundle: std.ArrayList(u8) = .empty;
                    const bundle_writer: protocol.BufferWriter = .{ .list = &bundle, .allocator = arena };
                    try protocol.stringifyResponseWithId(id, .{ .ok = .handled }, bundle_writer);
                    try protocol.stringifyEvent(.{ .state_snapshot = .{
                        .seq = state.seq,
                        .session_id = state.session_id,
                        .windows = state.windows,
                        .outputs = state.outputs,
                        .workspaces = state.workspaces,
                        .focused_window_id = state.focused_window_id,
                        .camera = state.camera,
                        .shell = state.shell,
                    } }, bundle_writer);
                    if (config_events) try protocol.stringifyEvent(.{ .config_loaded = port.config_loaded.?(port.context, self.server.seq) }, bundle_writer);
                    if (window_stream) {
                        next = .{ .filter = window_events, .window_id = filter.window_id };
                        try next.?.seed(a, state.windows, state.focused_window_id);
                    }
                    if (bundle.items.len > max_backlog -| self.output.items.len) return error.SlowReader;
                    try self.output.appendSlice(a, bundle.items);
                    self.snapshot = true;
                }
                if (self.stream) |*previous| previous.deinit(a);
                self.stream = next;
                self.subscribed = settings_events;
                self.config_subscribed = config_events;
                if (config_events or window_stream) return null;
            },
            .action => |action| switch (action) {
                .get_audio_state, .get_camera => {
                    if (self.sandbox) |peer| if (!port.allowed(port.context, peer)) return error.PermissionDenied;
                    const response = try port.query(port.context, arena, request);
                    self.snapshot = true;
                    return response;
                },
                .set_master_volume, .toggle_mute, .set_app_volume, .set_app_mute => {
                    if (self.sandbox) |peer| if (!port.allowed(port.context, peer)) return error.PermissionDenied;
                    const change = port.audio orelse return error.Unsupported;
                    try change(port.context, action);
                },
                .wait_for => |params| return Wait.begin(self, id, params),
                .wait_for_frame => |params| return Wait.beginFrame(self, id, params),
                .open_appearance, .open_control_center => {
                    const panel = port.test_settings_panel orelse return error.Unsupported;
                    if (self.sandbox != null) return error.PermissionDenied;
                    try panel(port.context, action);
                },
                .close_panel => |args| {
                    if (std.mem.eql(u8, args.panel, "control_center")) {
                        const panel = port.test_settings_panel orelse return error.Unsupported;
                        if (self.sandbox != null) return error.PermissionDenied;
                        try panel(port.context, action);
                    } else if (std.mem.eql(u8, args.panel, "start_menu") or std.mem.eql(u8, args.panel, "power_menu")) {
                        const panel = port.test_motion orelse return error.Unsupported;
                        if (self.sandbox != null) return error.PermissionDenied;
                        return try panel(port.context, self.id, arena, action);
                    } else return error.Unsupported;
                },
                .focus_window, .close_window, .minimize_window, .restore_window, .maximize_window, .fullscreen_window, .switch_workspace, .move_to_workspace, .move_window_to, .set_window_size, .set_workspace_layout, .tiling_action, .tab_group_join, .tab_group_leave, .show_desktop, .undo => {
                    if (port.test_motion) |move| {
                        if (self.sandbox != null) return error.PermissionDenied;
                        return try move(port.context, self.id, arena, action);
                    }
                    if (self.sandbox) |peer| if (!port.allowed(port.context, peer)) return error.PermissionDenied;
                    return try (port.window orelse return error.Unsupported)(port.context, arena, action);
                },
                .move_cursor, .move_cursor_relative, .key_press, .type_text, .launch_app, .scroll, .set_desktop_mode, .set_window_gap, .open_power_menu => {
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
                .play_sound => |args| {
                    try self.sound(id, .{ .play = args.event });
                    return null;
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
                else => return error.Unsupported,
            },
            else => return error.Unsupported,
        }
        return .{ .ok = .handled };
    }
};

test "native settings IPC answers later, refuses while locked and tells subscribers once" {
    const t = std.testing;
    var temp = t.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    try t.expectEqual(@as(c_int, 0), std.c.chmod(root, 0o700));
    const runtime = try std.fmt.allocPrintSentinel(t.allocator, "XDG_RUNTIME_DIR={s}", .{root}, 0);
    defer t.allocator.free(runtime);
    const values = [_:null]?[*:0]const u8{runtime.ptr};

    const Desktop = struct {
        is_locked: bool = false,
        waiting: ?Caller = null,
        ended: u32 = 0,
        menu: ?bool = null,
        opens: u32 = 0,

        fn from(context: *anyopaque) *@This() {
            return @ptrCast(@alignCast(context));
        }
        fn locked(context: *anyopaque) bool {
            return from(context).is_locked;
        }
        fn allowed(_: *anyopaque, _: socket.SandboxCaller) bool {
            return false;
        }
        fn state(_: *anyopaque, _: std.mem.Allocator) anyerror!settings.State {
            return .{ .key_repeat_rate = 31 };
        }
        fn action(context: *anyopaque, caller: Caller, change: settings.Action) anyerror!?void {
            if (change != .query_brightness) return error.Refused;
            from(context).waiting = caller;
            return null;
        }
        fn spawn(_: *anyopaque, _: []const []const u8) anyerror!void {}
        fn openMenu(context: *anyopaque, _: ?u64, launcher: bool) anyerror!void {
            const self = from(context);
            self.menu = launcher;
            self.opens += 1;
        }
        fn gone(context: *anyopaque, _: u64) void {
            from(context).ended += 1;
        }
    };
    var desktop: Desktop = .{};
    const loop = try wl.EventLoop.create();
    defer loop.destroy();
    const server = try create(loop, .{ .block = .{ .slice = &values } }, "native-test", .{
        .context = &desktop,
        .locked = Desktop.locked,
        .allowed = Desktop.allowed,
        .state = Desktop.state,
        .query = TestView.query,
        .action = Desktop.action,
        .spawn = Desktop.spawn,
        .open_menu = Desktop.openMenu,
        .gone = Desktop.gone,
    });
    defer server.destroy();
    const Peer = struct {
        fd: c_int,
        loop: *wl.EventLoop,
        buffer: [16 * 1024]u8 = undefined,

        fn ask(self: *@This(), line: []const u8) ![]const u8 {
            _ = c.send(self.fd, line.ptr, line.len, std.posix.MSG.NOSIGNAL);
            return self.hear();
        }
        fn hear(self: *@This()) ![]const u8 {
            for (0..4) |_| try self.loop.dispatch(0);
            const got = c.recv(self.fd, &self.buffer, self.buffer.len, std.posix.MSG.DONTWAIT);
            return if (got <= 0) "" else self.buffer[0..@intCast(got)];
        }
    };
    var peer: Peer = .{ .fd = c.socket(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC, 0), .loop = loop };
    var addr: std.posix.sockaddr.un = .{ .family = std.posix.AF.UNIX, .path = @splat(0) };
    @memcpy(addr.path[0..server.path.len], server.path);
    try t.expectEqual(@as(c_int, 0), std.c.connect(peer.fd, @ptrCast(&addr), @sizeOf(std.posix.sockaddr.un)));

    try t.expect(std.mem.indexOf(u8, try peer.ask("{\"version\":1,\"id\":2,\"command\":\"get_settings_state\"}\n"), "\"key_repeat_rate\":31") != null);
    try t.expect(std.mem.indexOf(u8, try peer.ask("{\"version\":1,\"id\":3,\"command\":\"windows\"}\n"), "sample.app") != null);
    const version = "{\"version\":1,\"id\":6,\"command\":\"version\"}\n";
    try t.expect(std.mem.indexOf(u8, try peer.ask(version), "\"Ok\"") != null);
    const launcher = "{\"version\":1,\"id\":4,\"command\":\"open_launcher\"}\n";
    const start_menu = "{\"version\":1,\"id\":5,\"command\":\"open_start_menu\"}\n";
    try t.expect(std.mem.indexOf(u8, try peer.ask(launcher), "\"Ok\"") != null);
    try t.expectEqual(@as(?bool, true), desktop.menu);
    try t.expect(std.mem.indexOf(u8, try peer.ask(start_menu), "\"Ok\"") != null);
    try t.expectEqual(@as(?bool, false), desktop.menu);
    desktop.is_locked = true;
    try t.expect(std.mem.indexOf(u8, try peer.ask(version), "\"SessionLocked\"") != null);
    try t.expect(std.mem.indexOf(u8, try peer.ask(launcher), "SessionLocked") != null);
    try t.expectEqual(@as(u32, 2), desktop.opens);
    desktop.is_locked = false;
    // Nobody listens yet: a change costs nothing.
    server.changed();
    try t.expect(server.note == null);
    _ = try peer.ask("{\"version\":1,\"id\":1,\"command\":\"event_stream\",\"params\":{\"events\":[\"settings_changed\"]}}\n");
    for (0..5) |_| server.changed();
    const note = try peer.hear();
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, note, "SettingsChanged"));
    try t.expect(std.mem.indexOf(u8, note, "\"locked\":false") != null);

    const query = "{\"version\":1,\"id\":7,\"command\":\"settings_action\",\"params\":{\"action\":{\"query_brightness\":{}}}}\n";
    try t.expectEqualStrings("", try peer.ask(query));
    server.reply(desktop.waiting.?, error.OutputSaveFailed);
    const late = try peer.hear();
    try t.expect(std.mem.indexOf(u8, late, "OutputSaveFailed") != null and std.mem.indexOf(u8, late, "7") != null);
    desktop.is_locked = true;
    try t.expect(std.mem.indexOf(u8, try peer.ask(query), "SessionLocked") != null);
    server.reply(desktop.waiting.?, {});
    try t.expect(std.mem.indexOf(u8, try peer.hear(), "SessionLocked") != null);
    // An answer for someone who left goes nowhere.
    socket.closeFd(peer.fd);
    for (0..4) |_| try loop.dispatch(0);
    try t.expectEqual(@as(u32, 1), desktop.ended);
    server.reply(desktop.waiting.?, {});
}

test "native read IPC samples processes once per caller, and never across a lock or an ended connection" {
    const t = std.testing;
    const Desktop = struct {
        var is_locked = false;
        var is_allowed = false;
        var volumes: u32 = 0;
        fn locked(_: *anyopaque) bool {
            return is_locked;
        }
        fn allowed(_: *anyopaque, _: socket.SandboxCaller) bool {
            return is_allowed;
        }
        /// Two windows of this process and one that shows no process.
        fn query(context: *anyopaque, arena: std.mem.Allocator, request: protocol.Request) anyerror!protocol.Response {
            if (request != .windows) return TestView.query(context, arena, request);
            const rows = try arena.alloc(protocol.WindowData, 3);
            for (rows, 1..) |*row, id| {
                row.* = TestView.sample;
                row.id = id;
                row.pid = if (id == 3) null else @intCast(std.c.getpid());
            }
            return .{ .ok = .{ .windows = rows } };
        }
        fn audio(_: *anyopaque, action: protocol.Action) anyerror!void {
            if (action == .set_master_volume) volumes += 1;
        }
        fn gone(_: *anyopaque, _: u64) void {}
        fn hear(loop: *wl.EventLoop, client: *Client) !void {
            for (0..100) |_| if (client.process_job != null) try loop.dispatch(25);
            try t.expect(client.process_job == null);
        }
    };
    const loop = try wl.EventLoop.create();
    defer loop.destroy();
    var nothing: u8 = 0;
    var server: Server = undefined;
    server.loop = loop;
    server.clients = .empty;
    defer server.clients.deinit(a);
    server.note = null;
    server.port = .{
        .context = &nothing,
        .locked = Desktop.locked,
        .allowed = Desktop.allowed,
        .query = Desktop.query,
        .state = undefined,
        .action = undefined,
        .spawn = undefined,
        .open_menu = undefined,
        .gone = Desktop.gone,
    };
    var pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &pair));
    defer socket.closeFd(pair[1]);
    const client = try a.create(Client);
    client.* = .{ .id = 1, .server = &server, .fd = pair[0], .source = undefined, .sandbox = null };
    client.source = try loop.addFd(*Client, pair[0], .{}, Client.ready, client);
    try server.clients.append(a, client);

    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ask = "{\"version\":1,\"id\":\"sample\",\"command\":\"get_processes\"}";
    try client.handle(arena.allocator(), ask);
    try t.expectEqual(@as(usize, 0), client.output.items.len);
    try client.handle(arena.allocator(), ask);
    try t.expect(std.mem.indexOf(u8, client.output.items, "ProcessSampleBusy") != null);
    client.output.clearRetainingCapacity();
    client.source.fdUpdate(.{}) catch {};
    try Desktop.hear(loop, client);
    try t.expect(std.mem.indexOf(u8, client.output.items, "\"window_ids\":[1,2]") != null);
    try t.expect(std.mem.indexOf(u8, client.output.items, "\"running\":true") != null);
    try t.expect(client.snapshot);

    // Locked and unlocked again before the sample is done.
    client.output.clearRetainingCapacity();
    client.snapshot = false;
    try client.handle(arena.allocator(), ask);
    Desktop.is_locked = true;
    server.changed();
    Desktop.is_locked = false;
    try Desktop.hear(loop, client);
    try t.expect(std.mem.indexOf(u8, client.output.items, "SessionLocked") != null);
    try t.expect(std.mem.indexOf(u8, client.output.items, "window_ids") == null);

    // A sandbox that lost its allowance, and what it is told it can do.
    client.output.clearRetainingCapacity();
    client.sandbox = .{ .app_id = null, .engine = null };
    for ([_][]const u8{ "get_processes", "capabilities", "describe_ipc", "get_window_rules\",\"params\":{\"id\":1},\"x\":\"" }) |command| {
        client.output.clearRetainingCapacity();
        const line = try std.fmt.allocPrint(arena.allocator(), "{{\"version\":1,\"command\":\"{s}\"}}", .{command});
        try client.handle(arena.allocator(), line);
        try t.expect(std.mem.indexOf(u8, client.output.items, "\"Ok\"") == null);
    }
    server.port.audio = Desktop.audio;
    try client.handle(arena.allocator(), "{\"version\":1,\"command\":\"set_master_volume\",\"params\":{\"volume\":0.5}}");
    try t.expectEqual(@as(u32, 0), Desktop.volumes);
    client.sandbox = null;
    try client.handle(arena.allocator(), "{\"version\":1,\"command\":\"set_master_volume\",\"params\":{\"volume\":0.5}}");
    try t.expectEqual(@as(u32, 1), Desktop.volumes);

    // The connection ends first: the worker finishes on its own copy.
    try client.handle(arena.allocator(), ask);
    client.destroy();
    for (0..12) |_| try loop.dispatch(25);
}

test "native read IPC window commands serve ordinary sessions and asks for sandboxed callers" {
    const t = std.testing;
    const Fixture = struct {
        permitted: bool = false,
        calls: usize = 0,
        fn lock(_: *anyopaque) bool {
            return false;
        }
        fn allow(raw: *anyopaque, _: socket.SandboxCaller) bool {
            return (@as(*@This(), @ptrCast(@alignCast(raw)))).permitted;
        }
        fn window(raw: *anyopaque, _: std.mem.Allocator, _: protocol.Action) anyerror!protocol.Response {
            (@as(*@This(), @ptrCast(@alignCast(raw)))).calls += 1;
            return .{ .ok = .handled };
        }
    };
    var fixture: Fixture = .{};
    var server: Server = undefined;
    server.port = .{ .context = &fixture, .locked = Fixture.lock, .allowed = Fixture.allow, .query = undefined, .state = undefined, .action = undefined, .spawn = undefined, .open_menu = undefined, .gone = undefined, .window = Fixture.window };
    var client: Client = .{ .id = 1, .server = &server, .source = undefined, .fd = -1, .sandbox = null };
    const focus: protocol.Request = .{ .action = .{ .focus_window = .{ .id = 1 } } };
    try t.expect((try client.answer(t.allocator, null, focus)).?.ok == .handled);
    // Input synthesis and layout stay with the private test session.
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, .{ .action = .{ .move_cursor = .{ .x = 0, .y = 0 } } }));
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, .{ .action = .{ .set_window_gap = .{ .gap = 1, .persist = false } } }));
    client.sandbox = .{ .app_id = null, .engine = null };
    try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, focus));
    try t.expectEqual(@as(usize, 1), fixture.calls);
    fixture.permitted = true;
    try t.expect((try client.answer(t.allocator, null, focus)).?.ok == .handled);
    try t.expectEqual(@as(usize, 2), fixture.calls);
}

test "native read IPC window stream coalesces, waits out a lock, and ends with its allowance" {
    const t = std.testing;
    const Desktop = struct {
        var is_locked = false;
        var is_allowed = true;
        var x: i32 = 0;
        var ids: []const u64 = &.{ 1, 2 };
        var queries: u32 = 0;
        fn locked(_: *anyopaque) bool {
            return is_locked;
        }
        fn allowed(_: *anyopaque, _: socket.SandboxCaller) bool {
            return is_allowed;
        }
        fn query(_: *anyopaque, arena: std.mem.Allocator, request: protocol.Request) anyerror!protocol.Response {
            queries += 1;
            const rows = try arena.alloc(protocol.WindowData, ids.len);
            for (rows, ids) |*row, id| {
                row.* = TestView.sample;
                row.id = id;
                row.x = x;
                row.is_focused = id == ids[0];
            }
            if (request == .windows) return .{ .ok = .{ .windows = rows } };
            return .{ .ok = .{ .state = .{ .seq = 7, .session_id = "fixture", .windows = rows, .focused_window_id = ids[0], .outputs = &.{}, .workspaces = &.{}, .camera = .{ .x = 0, .y = 0, .max_x = 0, .max_y = 0 }, .shell = undefined } } };
        }
        fn gone(_: *anyopaque, _: u64) void {}
    };
    const loop = try wl.EventLoop.create();
    defer loop.destroy();
    var nothing: u8 = 0;
    var server: Server = undefined;
    server.loop = loop;
    server.clients = .empty;
    defer server.clients.deinit(a);
    server.note = null;
    server.window_note = null;
    server.pending = 0;
    server.seq = 7;
    server.session_id = @splat('a');
    server.port = .{ .context = &nothing, .locked = Desktop.locked, .allowed = Desktop.allowed, .query = Desktop.query, .state = undefined, .action = undefined, .spawn = undefined, .open_menu = undefined, .gone = Desktop.gone };
    var pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &pair));
    defer socket.closeFd(pair[1]);
    const client = try a.create(Client);
    client.* = .{ .id = 1, .server = &server, .fd = pair[0], .source = undefined, .sandbox = null };
    client.source = try loop.addFd(*Client, pair[0], .{}, Client.ready, client);
    try server.clients.append(a, client);

    // Without a stream a change reads nothing.
    server.windowsChanged();
    try t.expect(server.window_note == null and Desktop.queries == 0);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "[]", "[\"output_added\"]", "[\"window_closed\",\"notification_shown\"]" }) |unsupported| {
        const line = try std.fmt.allocPrint(arena.allocator(), "{{\"version\":1,\"command\":\"event_stream\",\"params\":{{\"events\":{s}}}}}", .{unsupported});
        try client.handle(arena.allocator(), line);
        try t.expect(client.stream == null and std.mem.indexOf(u8, client.output.items, "Unsupported") != null);
        client.output.clearRetainingCapacity();
    }
    var stream: events.Stream = .{ .filter = events.Filter.full, .window_id = null };
    try stream.seed(a, (try Desktop.query(&nothing, arena.allocator(), .windows)).ok.windows, 1);
    client.stream = stream;
    Desktop.queries = 0;

    for ([_]i32{ 5, 6, 9 }) |x| {
        Desktop.x = x;
        server.windowsChanged();
        server.changed();
    }
    events.tell(&server);
    try t.expectEqual(@as(u32, 1), Desktop.queries);
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, client.output.items, "WindowMoved"));
    try t.expect(std.mem.indexOf(u8, client.output.items, "\"seq\":8") != null and std.mem.indexOf(u8, client.output.items, "\"seq\":11") != null);
    try t.expect(client.snapshot);
    client.output.clearRetainingCapacity();
    client.snapshot = false;
    events.tell(&server);
    try t.expectEqual(@as(usize, 0), client.output.items.len);

    // Nothing while locked; the difference afterwards.
    Desktop.is_locked = true;
    Desktop.ids = &.{1};
    server.windowsChanged();
    events.tell(&server);
    try t.expectEqual(@as(usize, 0), client.output.items.len);
    Desktop.is_locked = false;
    events.tell(&server);
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, client.output.items, "\n"));
    try t.expect(std.mem.indexOf(u8, client.output.items, "WindowClosed") != null);

    // An event still unsent when the session locks is never sent, even if it
    // is unlocked before the reader takes it.
    Desktop.is_locked = true;
    server.changed();
    Desktop.is_locked = false;
    server.changed();
    try t.expectError(error.Closed, client.flush());
    client.revoked = false;
    client.output.clearRetainingCapacity();

    // A sandboxed reader loses the stream together with its allowance.
    client.sandbox = .{ .app_id = null, .engine = null };
    Desktop.is_allowed = false;
    Desktop.x = 40;
    events.tell(&server);
    try t.expectEqual(@as(usize, 0), server.clients.items.len);
    var rest: [8]u8 = undefined;
    try t.expectEqual(@as(isize, 0), c.recv(pair[1], &rest, rest.len, std.posix.MSG.DONTWAIT));
    if (server.window_note) |source| source.remove();
    if (server.note) |source| source.remove();
}

test "native read IPC ordinary window waits end with the change, the deadline, a lock or the allowance" {
    const t = std.testing;
    const Desktop = struct {
        var is_locked = false;
        var is_allowed = true;
        var mapped = false;
        var reads: u32 = 0;
        fn locked(_: *anyopaque) bool {
            return is_locked;
        }
        fn allowed(_: *anyopaque, _: socket.SandboxCaller) bool {
            return is_allowed;
        }
        fn matches(_: *anyopaque, condition: protocol.WaitCondition) bool {
            reads += 1;
            return condition == .window_mapped and mapped;
        }
        fn gone(_: *anyopaque, _: u64) void {}
    };
    const loop = try wl.EventLoop.create();
    defer loop.destroy();
    var nothing: u8 = 0;
    var server: Server = undefined;
    server.loop = loop;
    server.clients = .empty;
    defer server.clients.deinit(a);
    server.note = null;
    server.wait_note = null;
    server.window_note = null;
    server.pending = 0;
    server.frame_pending = 0;
    server.port = .{ .context = &nothing, .locked = Desktop.locked, .allowed = Desktop.allowed, .query = undefined, .state = undefined, .action = undefined, .spawn = undefined, .open_menu = undefined, .gone = Desktop.gone };
    var pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &pair));
    defer socket.closeFd(pair[1]);
    const client = try a.create(Client);
    client.* = .{ .id = 1, .server = &server, .fd = pair[0], .source = undefined, .sandbox = null };
    client.source = try loop.addFd(*Client, pair[0], .{}, Client.ready, client);
    try server.clients.append(a, client);

    const params: protocol.WaitForParams = .{ .condition = .{ .window_mapped = .{ .app_id = "sample.app" } } };
    try t.expectError(error.Unsupported, Wait.begin(client, null, params));
    server.port.window_wait = Desktop.matches;
    // What only the private observer can tell stays refused.
    for ([_]protocol.WaitCondition{ .catalog_published, .menu_opened, .control_center_closed, .wallpaper_presented, .{ .output_frame = .{} }, .{ .widget_present = .{ .path = "taskbar" } }, .{ .launch_started = .{} } }) |condition|
        try t.expectError(error.Unsupported, Wait.begin(client, null, .{ .condition = condition }));
    try t.expectError(error.Unsupported, Wait.beginFrame(client, null, .{}));
    try t.expectEqual(@as(u32, 0), Desktop.reads);

    try t.expect(try Wait.begin(client, .{ .integer = 4 }, params) == null);
    Desktop.reads = 0;
    // Idle until something changes, and one look for several changes.
    try loop.dispatch(0);
    try t.expectEqual(@as(u32, 0), Desktop.reads);
    Desktop.mapped = true;
    for (0..3) |_| server.windowsChanged();
    evaluate(&server);
    try t.expectEqual(@as(u32, 1), Desktop.reads);
    try t.expect(std.mem.startsWith(u8, client.output.items, "{\"id\":4,\"Ok\"") and client.snapshot and server.pending == 0);
    // The answer, still unsent, does not outlive a lock.
    Desktop.is_locked = true;
    server.changed();
    Desktop.is_locked = false;
    try t.expectError(error.Closed, client.flush());
    client.revoked = false;
    client.snapshot = false;
    client.output.clearRetainingCapacity();

    Desktop.mapped = false;
    try t.expect(try Wait.begin(client, null, .{ .condition = params.condition, .timeout_ms = 5 }) == null);
    for (0..20) |_| if (server.pending != 0) try loop.dispatch(10);
    try t.expect(std.mem.indexOf(u8, client.output.items, "Timeout") != null and server.pending == 0);
    client.output.clearRetainingCapacity();

    // Locked and unlocked again before anyone looked, then the window maps.
    try t.expect(try Wait.begin(client, null, params) == null);
    Desktop.is_locked = true;
    server.windowsChanged();
    Desktop.is_locked = false;
    Desktop.mapped = true;
    evaluate(&server);
    try t.expect(std.mem.indexOf(u8, client.output.items, "SessionLocked") != null);
    client.output.clearRetainingCapacity();

    client.sandbox = .{ .app_id = null, .engine = null };
    Desktop.is_allowed = false;
    try t.expectError(error.PermissionDenied, Wait.begin(client, null, params));
    Desktop.is_allowed = true;
    Desktop.mapped = false;
    for (0..16) |_| try t.expect(try Wait.begin(client, null, params) == null);
    try t.expect(std.mem.startsWith(u8, (try Wait.begin(client, null, params)).?.err, "Busy"));
    Desktop.is_allowed = false;
    Desktop.mapped = true;
    evaluate(&server);
    try t.expectEqual(@as(usize, 16), std.mem.count(u8, client.output.items, "PermissionDenied"));
    Desktop.is_allowed = true;
    Desktop.mapped = false;
    try t.expect(try Wait.begin(client, null, params) == null);
    client.destroy();
    try t.expectEqual(@as(usize, 0), server.pending);
    if (server.wait_note) |source| source.remove();
}

test "native read IPC lists only what the connection can use" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const Has = struct {
        fn name(names: []const []const u8, wanted: []const u8) bool {
            for (names) |found| if (std.mem.eql(u8, found, wanted)) return true;
            return false;
        }
        fn motion(_: *anyopaque, _: u64, _: std.mem.Allocator, _: protocol.Action) anyerror!protocol.Response {
            return error.Unsupported;
        }
        fn themes(_: *anyopaque, _: Caller) anyerror!void {}
    };
    var nothing: u8 = 0;
    var server: Server = undefined;
    server.port = .{ .context = &nothing, .locked = undefined, .allowed = undefined, .query = undefined, .state = undefined, .action = undefined, .spawn = undefined, .open_menu = undefined, .gone = undefined };
    var client: Client = .{ .id = 1, .server = &server, .fd = -1, .source = undefined, .sandbox = null };
    const private = [_][]const u8{ "get_input_state", "hit_test", "get_widget_tree", "get_notifications", "list_panels", "screenshot", "sample_pixels", "key", "click", "focus_window" };
    const plain = try client.capabilities(arena.allocator());
    for (private) |name| try t.expect(!Has.name(plain, name));
    for ([_][]const u8{ "switch_layout", "switch_input_source", "set_touch_mapping", "set_wallpaper" }) |name| try t.expect(!Has.name(plain, name));
    try t.expect(Has.name(plain, "get_keyboard_layouts") and Has.name(plain, "get_input_sources") and Has.name(plain, "get_touchscreens") and Has.name(plain, "get_wallpaper"));
    try t.expect(Has.name(plain, "get_camera") and Has.name(plain, "get_capture_state") and Has.name(plain, "get_services") and !Has.name(plain, "get_night_light"));
    try t.expect(!Has.name(plain, "theme.list"));
    server.port.themes = Has.themes;
    try t.expect(Has.name(try client.capabilities(arena.allocator()), "theme.list"));
    server.port.night_light = true;
    try t.expect(Has.name(try client.capabilities(arena.allocator()), "get_night_light"));
    try t.expect(Has.name(plain, "get_processes") and !Has.name(plain, "set_master_volume"));
    for (plain) |name| {
        const known = for (&protocol.commands.descriptions) |description| {
            if (std.mem.eql(u8, description.name, name)) break true;
        } else false;
        try t.expect(known);
    }
    server.port.test_motion = Has.motion;
    try t.expect(Has.name(try client.capabilities(arena.allocator()), "focus_window"));
    client.sandbox = .{ .app_id = null, .engine = null };
    for (private) |name| try t.expect(!Has.name(try client.capabilities(arena.allocator()), name));
}

const TestView = struct {
    const sample: protocol.WindowData = .{ .id = 42, .app_id = "sample.app", .title = "Sample", .is_focused = true, .is_minimized = false, .is_maximized = false, .x = -10, .y = 0, .width = 20, .height = 15 };

    fn query(_: *anyopaque, arena: std.mem.Allocator, request: protocol.Request) anyerror!protocol.Response {
        if (request == .get_runtime_info) return .{ .ok = .{ .runtime_info = .{
            .wlroots_version = "none",
            .backend = "drm",
            .renderer = "gles2",
            .outputs_count = 1,
            .audio_available = false,
            .session_id = "fixture",
        } } };
        return @import("desktop_queries.zig").answer(TestView{}, arena, request);
    }
    pub fn windows(_: TestView, _: std.mem.Allocator) ![]const protocol.WindowData {
        return &.{sample};
    }
    pub fn focused(_: TestView) !?protocol.WindowData {
        return sample;
    }
    pub fn outputs(_: TestView, _: std.mem.Allocator) ![]const protocol.OutputData {
        return &.{};
    }
    pub fn workspaces(_: TestView, _: std.mem.Allocator) ![]const protocol.WorkspaceData {
        return &.{.{ .id = 1, .is_visible = false }};
    }
};

test "native read IPC desktop envelopes, access checks and queued lock" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var server: Server = undefined;
    server.port.test_capture = null;
    server.port.test_sample = null;
    server.port.test_capture_close = null;
    server.port.test_key_close = null;
    server.port.test_button_close = null;
    server.port.test_key = null;
    server.port.test_click = null;
    server.port.test_button = null;
    server.note = null;
    var locked = false;
    server.port.context = &locked;
    server.port.locked = struct {
        fn check(ptr: *anyopaque) bool {
            return @as(*bool, @ptrCast(ptr)).*;
        }
    }.check;
    server.port.allowed = struct {
        fn check(_: *anyopaque, _: socket.SandboxCaller) bool {
            return false;
        }
    }.check;
    server.port.query = TestView.query;
    var client: Client = .{ .id = 1, .server = &server, .fd = -1, .source = undefined, .sandbox = null };
    defer client.output.deinit(a);
    const request = "{\"version\":1,\"id\":3,\"command\":\"windows\"}";
    try client.handle(arena.allocator(), "{\"version\":1,\"id\":\"a\",\"command\":\"outputs\"}");
    try std.testing.expectEqualStrings("{\"id\":\"a\",\"Ok\":{\"Outputs\":[]}}\n", client.output.items);
    client.output.clearRetainingCapacity();
    try client.handle(arena.allocator(), "{\"version\":1,\"id\":4,\"command\":\"get_runtime_info\"}");
    try std.testing.expect(std.mem.indexOf(u8, client.output.items, "\"RuntimeInfo\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, client.output.items, "\"renderer\":\"gles2\"") != null);
    client.output.clearRetainingCapacity();
    for ([_]protocol.Request{ .get_runtime_info, .get_keyboard_layouts, .get_input_sources, .get_touchscreens, .get_wallpaper, .get_night_light, .get_capture_state, .get_services, .theme_list, .{ .action = .get_camera } }) |query| {
        client.sandbox = .{};
        try std.testing.expectError(error.PermissionDenied, client.answer(arena.allocator(), null, query));
        client.sandbox = null;
        locked = true;
        try std.testing.expectError(error.SessionLocked, client.answer(arena.allocator(), null, query));
        locked = false;
    }
    try std.testing.expectError(error.Unsupported, client.answer(arena.allocator(), null, .event_stream));
    client.sandbox = .{};
    try client.handle(arena.allocator(), request);
    try std.testing.expectEqualStrings("{\"id\":3,\"Err\":\"PermissionDenied\"}\n", client.output.items);
    client.sandbox = null;
    try client.handle(arena.allocator(), request);
    try std.testing.expect(std.mem.indexOf(u8, client.output.items, "sample.app") != null);
    // A queued snapshot cannot drain after the peer loses its IPC grant.
    client.sandbox = .{};
    try std.testing.expectError(error.Closed, client.flush());
    client.sandbox = null;
    locked = true;
    try std.testing.expectError(error.Closed, client.flush());
    try std.testing.expectError(error.SessionLocked, client.answer(arena.allocator(), null, .focused_window));
    var peers = [_]*Client{&client};
    server.clients = .empty;
    server.clients.items = &peers;
    server.clients.capacity = peers.len;
    server.changed();
    locked = false;
    try std.testing.expectError(error.Closed, client.flush());
}

// Private qualification only. One deadline per pending request, no tick or
// repaint. Window removal signals before clearing map_id, so read after dispatch.
const nowMs = platform.clock.monotonicMs;
pub const Observer = struct {
    epoch: *const fn (*anyopaque) anyerror!u64,
    matches: *const fn (*anyopaque, protocol.WaitCondition) bool,
    // Optional because window waits need no presentation-capable backend.
    frame_layout: ?*const fn (*anyopaque) anyerror!u64 = null,
    output_exists: ?*const fn (*anyopaque, []const u8) bool = null,
    launch_token: ?*const fn (*anyopaque, u64, ?[]const u8) anyerror!u64 = null,
    launch_started: ?*const fn (*anyopaque, u64, u64) anyerror!bool = null,
    widget_wait: ?*const fn (*anyopaque, protocol.WaitCondition) anyerror!bool = null,
};

pub fn windowsChanged(self: *Server) void {
    events.queue(self);
    if (self.port.observer == null and self.pending == 0) return;
    for (self.clients.items) |client| {
        if (!client.validReply()) client.revoked = true;
        if (self.pending == 0) continue;
        for (client.waits) |slot| {
            const wait = slot orelse continue;
            if (wait.failure == null) wait.authorized() catch |err| {
                wait.failure = err;
            };
        }
    }
    if (self.pending == 0) return;
    if (self.wait_note == null) self.wait_note = self.loop.addIdle(*Server, evaluate, self) catch null;
}

// Reserve correlation only for a naturally submitted frame. This function
// must never request rendering or add obligations to a backend.
pub fn frameSubmitted(self: *Server) u64 {
    return self.observationTicket(false);
}

pub fn observationTicket(self: *Server, other_observer: bool) u64 {
    if ((!other_observer and self.frame_pending == 0) or self.frame_ticket == std.math.maxInt(u64)) return 0;
    self.frame_ticket += 1;
    return self.frame_ticket;
}

// Backends call this only for actual, matching presentation receipts.
pub fn framePresented(self: *Server, ticket: u64, name: []const u8) void {
    if (ticket == 0 or self.frame_pending == 0) return;
    self.seq +%= 1;
    var i = self.clients.items.len;
    while (i > 0) {
        i -= 1;
        const client = self.clients.items[i];
        for (client.waits) |slot| {
            const wait = slot orelse continue;
            if (wait.layout == null or ticket <= wait.after_ticket) continue;
            if (wait.condition.output_frame.output) |requested| {
                if (!std.mem.eql(u8, requested, name)) continue;
            }
            wait.present(name, self.seq) catch {
                client.destroy();
                break;
            };
        }
    }
}

fn evaluate(self: *Server) void {
    self.wait_note = null;
    var i = self.clients.items.len;
    while (i != 0) {
        i -= 1;
        const client = self.clients.items[i];
        for (client.waits) |slot| {
            const wait = slot orelse continue;
            wait.check(false) catch {
                client.destroy();
                break;
            };
        }
    }
}

const Drag = struct {
    client: *Client,
    plan: drag_sequence.Plan,
    port: DragPort,
    caller: Caller,
    timer: *wl.EventSource,
    arena: std.heap.ArenaAllocator,
    next: u8 = 1,

    fn begin(client: *Client, id: ?protocol.RequestId, args: @FieldType(protocol.Action, "drag")) !?protocol.Response {
        const port = client.server.port.test_drag orelse return error.Unsupported;
        if (client.sandbox != null) return error.PermissionDenied;
        if (client.drag != null) return error.Busy;
        const context = client.server.port.context;
        const plan = try port.prepare(context, client.id, args);
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const caller = try (Caller{ .client = client.id, .request = id }).own(arena.allocator());
        const drag = try a.create(Drag);
        errdefer a.destroy(drag);
        const timer = try client.server.loop.addTimer(*Drag, advance, drag);
        errdefer timer.remove();
        drag.* = .{ .client = client, .plan = plan, .port = port, .caller = caller, .timer = timer, .arena = arena };
        // Preflight excluded any pre-existing button lease for this caller.
        errdefer port.cancel(context, client.id);
        try port.step(context, client.id, plan, 0);
        try timer.timerUpdate(drag_sequence.interval_ms);
        client.drag = drag;
        return null;
    }

    fn detach(self: *Drag, failed: bool) void {
        self.client.drag = null;
        self.timer.remove();
        if (failed) self.port.cancel(self.client.server.port.context, self.caller.client);
    }

    fn free(self: *Drag) void {
        self.arena.deinit();
        a.destroy(self);
    }

    fn cancel(self: *Drag) void {
        self.detach(true);
        self.free();
    }

    fn finish(self: *Drag, result: anyerror!void) void {
        const failed = if (result) |_| false else |_| true;
        const server = self.client.server;
        self.detach(failed);
        // Reply can retire the client on write failure; the drag has already
        // detached and owns its request ID until this call returns.
        server.reply(self.caller, result);
        self.free();
    }

    fn advance(self: *Drag) c_int {
        const server = self.client.server;
        if (self.client.closing or self.client.revoked) {
            self.cancel();
            return 0;
        }
        if (server.port.locked(server.port.context)) {
            self.finish(error.SessionLocked);
            return 0;
        }
        self.port.step(server.port.context, self.caller.client, self.plan, self.next) catch |err| {
            self.finish(err);
            return 0;
        };
        if (self.next == drag_sequence.release) {
            self.finish({});
            return 0;
        }
        self.next += 1;
        self.timer.timerUpdate(drag_sequence.interval_ms) catch |err| self.finish(err);
        return 0;
    }
};

const Wait = struct {
    client: *Client,
    slot: usize,
    id: ?protocol.RequestId,
    condition: protocol.WaitCondition,
    epoch: u64,
    start: i64,
    deadline: i64,
    timer: *wl.EventSource,
    arena: std.heap.ArenaAllocator,
    failure: ?anyerror = null,
    layout: ?u64 = null,
    after_ticket: u64 = 0,
    frame_reply: bool = false,
    launch_token: ?u64 = null,
    widget_layout: ?u64 = null,
    /// An ordinary window wait: no epoch, but the caller's IPC permission.
    ordinary: bool = false,

    fn success(condition: protocol.WaitCondition, elapsed: u64) protocol.Response {
        return .{ .ok = .{ .wait_for = .{ .condition = @tagName(condition), .elapsed_ms = elapsed } } };
    }

    fn begin(client: *Client, id: ?protocol.RequestId, params: protocol.WaitForParams) !?protocol.Response {
        return register(client, id, params, false);
    }

    fn beginFrame(client: *Client, id: ?protocol.RequestId, params: protocol.WaitForFrameParams) !?protocol.Response {
        return register(client, id, .{ .condition = .{ .output_frame = .{ .output = params.output } }, .timeout_ms = params.timeout_ms }, true);
    }

    fn register(client: *Client, id: ?protocol.RequestId, params: protocol.WaitForParams, frame_reply: bool) !?protocol.Response {
        const server = client.server;
        const observer = server.port.observer orelse return registerOrdinary(client, id, params);
        if (client.sandbox != null) return error.PermissionDenied;
        const epoch = try observer.epoch(server.port.context);
        var condition = params.condition;
        var widget_layout: ?u64 = null;
        var launch_token: ?u64 = null;
        const layout: ?u64 = switch (condition) {
            .window_mapped, .window_closed, .window_focused, .window_geometry_settled => null,
            .control_center_opened, .control_center_closed => if (server.port.test_settings_panel != null) null else return error.Unsupported,
            .catalog_published, .menu_opened, .menu_closed, .power_menu_opened, .power_menu_closed => if (server.port.test_motion != null) null else return error.Unsupported,
            .launch_started => |args| blk: {
                if (server.port.test_motion == null or observer.launch_started == null) return error.Unsupported;
                const token = observer.launch_token orelse return error.Unsupported;
                launch_token = try token(server.port.context, client.id, args.desktop_id);
                break :blk null;
            },
            .widget_present, .widget_absent, .widget_state, .panel_settled => blk: {
                if (server.port.test_motion == null or observer.widget_wait == null) return error.Unsupported;
                // One outstanding retained-tree predicate per connection.
                // Consume only the normal wait deadline, no polling timer.
                for (client.waits) |pending| if (pending) |existing| {
                    if (existing.widget_layout != null) return error.Busy;
                };
                const generation = observer.frame_layout orelse return error.Unsupported;
                widget_layout = try generation(server.port.context);
                break :blk null;
            },
            .wallpaper_presented => blk: {
                const generation = observer.frame_layout orelse return error.Unsupported;
                _ = try generation(server.port.context);
                break :blk null;
            },
            .output_frame => |args| blk: {
                const generation = observer.frame_layout orelse return error.Unsupported;
                const exists = observer.output_exists orelse return error.Unsupported;
                if (args.output) |name| if (!exists(server.port.context, name)) return error.UnknownOutput;
                break :blk try generation(server.port.context);
            },
            else => return error.Unsupported,
        };
        const start = nowMs();
        const ready = if (launch_token) |token|
            try observer.launch_started.?(server.port.context, client.id, token)
        else if (widget_layout != null)
            try observer.widget_wait.?(server.port.context, condition)
        else
            layout == null and observer.matches(server.port.context, condition);
        if (ready) {
            if (widget_layout) |scope| {
                if (!client.validReply() or client.revoked) return error.Closed;
                client.wait_layout = scope;
            }
            if (condition == .wallpaper_presented) {
                if (!client.validReply() or client.revoked) return error.Closed;
                client.wait_layout = try observer.frame_layout.?(server.port.context);
            }
            client.wait_epoch = epoch;
            return success(condition, 0);
        }
        if (params.timeout_ms > std.math.maxInt(i32)) return error.InvalidRequest;
        const slot = for (client.waits, 0..) |item, i| {
            if (item == null) break i;
        } else return .{ .err = "Busy: wait limit per client reached" };
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const alloc = arena.allocator();
        const owned = if (id) |rid| try rid.clone(alloc) else null;
        if (condition == .window_mapped) {
            const args = &condition.window_mapped;
            if (args.app_id) |app| args.app_id = try alloc.dupe(u8, app);
            if (args.title) |title| args.title = try alloc.dupe(u8, title);
        }
        if (condition == .launch_started) {
            if (condition.launch_started.desktop_id) |name| condition.launch_started.desktop_id = try alloc.dupe(u8, name);
        }
        switch (condition) {
            .widget_present => |*args| args.path = try alloc.dupe(u8, args.path),
            .widget_absent => |*args| args.path = try alloc.dupe(u8, args.path),
            .widget_state => |*args| {
                args.path = try alloc.dupe(u8, args.path);
                args.field = try alloc.dupe(u8, args.field);
                if (args.equals == .string) args.equals.string = try alloc.dupe(u8, args.equals.string);
            },
            .panel_settled => |*args| args.panel = try alloc.dupe(u8, args.panel),
            else => {},
        }
        if (condition == .output_frame) {
            if (condition.output_frame.output) |name| condition.output_frame.output = try alloc.dupe(u8, name);
        }
        const wait = try a.create(Wait);
        errdefer a.destroy(wait);
        const timer = try server.loop.addTimer(*Wait, expired, wait);
        errdefer timer.remove();
        const deadline = start + @as(i64, @intCast(params.timeout_ms));
        try timer.timerUpdate(@intCast(@max(1, deadline - nowMs())));
        wait.* = .{ .client = client, .slot = slot, .epoch = epoch, .start = start, .deadline = deadline, .condition = condition, .id = owned, .arena = arena, .timer = timer, .layout = layout, .after_ticket = if (layout != null) server.frame_ticket else 0, .frame_reply = frame_reply, .launch_token = launch_token, .widget_layout = widget_layout };
        client.waits[slot] = wait;
        server.pending += 1;
        if (layout != null) server.frame_pending += 1;
        return null;
    }

    fn registerOrdinary(client: *Client, id: ?protocol.RequestId, params: protocol.WaitForParams) !?protocol.Response {
        const server = client.server;
        const port = &server.port;
        const matches = port.window_wait orelse return error.Unsupported;
        switch (params.condition) {
            .window_mapped, .window_closed, .window_focused, .window_geometry_settled => {},
            else => return error.Unsupported,
        }
        if (client.sandbox) |peer| if (!port.allowed(port.context, peer)) return error.PermissionDenied;
        if (params.timeout_ms > std.math.maxInt(i32)) return error.InvalidRequest;
        if (matches(port.context, params.condition)) {
            client.snapshot = true;
            return success(params.condition, 0);
        }
        const slot = for (client.waits, 0..) |item, i| {
            if (item == null) break i;
        } else return .{ .err = "Busy: wait limit per client reached" };
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const alloc = arena.allocator();
        const owned = if (id) |rid| try rid.clone(alloc) else null;
        var condition = params.condition;
        if (condition == .window_mapped) {
            const args = &condition.window_mapped;
            if (args.app_id) |app| args.app_id = try alloc.dupe(u8, app);
            if (args.title) |title| args.title = try alloc.dupe(u8, title);
        }
        const wait = try a.create(Wait);
        errdefer a.destroy(wait);
        const timer = try server.loop.addTimer(*Wait, expired, wait);
        errdefer timer.remove();
        const start = nowMs();
        try timer.timerUpdate(@intCast(@max(1, params.timeout_ms)));
        wait.* = .{ .client = client, .slot = slot, .epoch = 0, .start = start, .deadline = start + @as(i64, @intCast(params.timeout_ms)), .condition = condition, .id = owned, .arena = arena, .timer = timer, .ordinary = true };
        client.waits[slot] = wait;
        server.pending += 1;
        return null;
    }

    fn authorized(self: *Wait) !void {
        const port = &self.client.server.port;
        if (port.locked(port.context)) return error.SessionLocked;
        if (self.ordinary) {
            if (self.client.sandbox) |peer| if (!port.allowed(port.context, peer)) return error.PermissionDenied;
            return;
        }
        const observer = port.observer orelse return error.Unsupported;
        if (try observer.epoch(port.context) != self.epoch) return error.Unavailable;
        const layout_scope = if (self.layout != null) self.layout else self.widget_layout;
        if (layout_scope) |layout| {
            const generation = observer.frame_layout orelse return error.Unsupported;
            if (try generation(port.context) != layout) return error.Unavailable;
        }
    }

    fn present(self: *Wait, name: []const u8, seq: u64) !void {
        if (self.failure) |err| return self.finish(.{ .err = @errorName(err) });
        self.authorized() catch |err| return self.finish(.{ .err = @errorName(err) });
        const now = nowMs();
        if (now >= self.deadline) return self.timeout();
        // Do not overwrite the fence on an older queued response.
        if (!self.client.validReply() or self.client.revoked) return error.Closed;
        self.client.wait_epoch = self.epoch;
        self.client.wait_layout = self.layout;
        const elapsed: u64 = @intCast(now - self.start);
        return self.finish(if (self.frame_reply) .{ .ok = .{ .wait_for_frame = .{ .output = name, .frame_seq = seq, .elapsed_ms = elapsed } } } else success(self.condition, elapsed));
    }

    fn timeout(self: *Wait) !void {
        if (self.launch_token != null) return self.finish(.{ .err = "Timeout: launch not started" });
        if (self.layout != null) return self.finish(.{ .err = if (self.frame_reply) "Timeout: frame presentation not received" else "Timeout: output frame not received" });
        var buf: [256]u8 = undefined;
        const diagnostic = switch (self.condition) {
            .menu_opened => "Timeout: start menu not open",
            .menu_closed => "Timeout: start menu not closed",
            .power_menu_opened => "Timeout: power menu not open",
            .power_menu_closed => "Timeout: power menu not closed",
            .catalog_published => "Timeout: catalog not published",
            .wallpaper_presented => "Timeout: wallpaper not presented",
            .widget_present => "Timeout: widget not present",
            .widget_absent => "Timeout: widget still present",
            .widget_state => "Timeout: widget state not matched",
            .panel_settled => "Timeout: panel not settled",
            .control_center_opened => "Timeout: control center not open",
            .control_center_closed => "Timeout: control center not closed",
            else => @import("protocol_wait.zig").windowTimeout(self.condition, @intCast(self.deadline - self.start), &buf),
        };
        return self.finish(.{ .err = diagnostic });
    }

    fn expired(self: *Wait) c_int {
        const client = self.client;
        self.check(true) catch client.destroy();
        return 0;
    }

    fn check(self: *Wait, timer_fired: bool) !void {
        if (self.failure) |err| return self.finish(.{ .err = @errorName(err) });
        self.authorized() catch |err| return self.finish(.{ .err = @errorName(err) });
        const port = &self.client.server.port;
        const matched = if (self.ordinary)
            port.window_wait.?(port.context, self.condition)
        else if (self.launch_token) |token|
            (port.observer.?.launch_started orelse return self.finish(.{ .err = "Unsupported" }))(port.context, self.client.id, token) catch |err|
                return self.finish(.{ .err = @errorName(err) })
        else if (self.widget_layout != null)
            (port.observer.?.widget_wait orelse return self.finish(.{ .err = "Unsupported" }))(port.context, self.condition) catch |err| return self.finish(.{ .err = @errorName(err) })
        else
            self.layout == null and port.observer.?.matches(port.context, self.condition);
        const now = nowMs();
        if (now >= self.deadline) return self.timeout();
        if (matched) {
            if (self.widget_layout) |scope| {
                if (!self.client.validReply() or self.client.revoked) return error.Closed;
                self.client.wait_layout = scope;
            }
            if (self.condition == .wallpaper_presented) {
                if (!self.client.validReply() or self.client.revoked) return error.Closed;
                self.client.wait_layout = try port.observer.?.frame_layout.?(port.context);
            }
            if (self.ordinary) self.client.snapshot = true else self.client.wait_epoch = self.epoch;
            return self.finish(success(self.condition, @intCast(now - self.start)));
        }
        // A timer can round down. Keep the original absolute deadline.
        if (timer_fired) try self.timer.timerUpdate(@intCast(self.deadline - now));
    }

    fn finish(self: *Wait, response: protocol.Response) !void {
        const client = self.client;
        try protocol.stringifyResponseWithId(self.id, response, client.writer());
        if (client.output.items.len > max_backlog) return error.SlowReader;
        client.interest();
        self.cancel();
    }

    fn cancel(self: *Wait) void {
        self.client.waits[self.slot] = null;
        self.client.server.pending -= 1;
        if (self.layout != null) self.client.server.frame_pending -= 1;
        self.timer.remove();
        self.arena.deinit();
        a.destroy(self);
    }
};

test "native read IPC window and readiness waits own envelopes, timeout, revoke and disconnect" {
    const t = std.testing;
    const Fixture = struct {
        mapped: bool = false,
        catalog: bool = false,
        menu: bool = false,
        power: bool = false,
        launched: bool = false,
        locked: bool = false,
        generation: u64 = 1,
        ended: bool = false,

        fn motion(_: *anyopaque, _: u64, _: std.mem.Allocator, _: protocol.Action) !protocol.Response {
            return error.Unsupported;
        }
        fn launchToken(ptr: *anyopaque, caller: u64, id: ?[]const u8) !u64 {
            _ = ptr;
            if (caller != 9 or !std.mem.eql(u8, id orelse "", "sample.desktop")) return error.NoLaunch;
            return 10;
        }
        fn launchStarted(ptr: *anyopaque, caller: u64, token: u64) !bool {
            if (caller != 9 or token != 10) return error.Unavailable;
            return from(ptr).launched;
        }
        fn from(ptr: *anyopaque) *@This() {
            return @ptrCast(@alignCast(ptr));
        }
        fn lock(ptr: *anyopaque) bool {
            return from(ptr).locked;
        }
        fn epoch(ptr: *anyopaque) !u64 {
            return from(ptr).generation;
        }
        fn matches(ptr: *anyopaque, condition: protocol.WaitCondition) bool {
            const self = from(ptr);
            return switch (condition) {
                .catalog_published => self.catalog,
                .menu_opened => self.menu,
                .menu_closed => !self.menu,
                .power_menu_opened => self.power,
                .power_menu_closed => !self.power,
                .window_mapped => self.mapped and std.mem.eql(u8, condition.window_mapped.app_id.?, "sample.app"),
                else => false,
            };
        }
        fn gone(ptr: *anyopaque, _: u64) void {
            from(ptr).ended = true;
        }
    };
    var fixture = Fixture{};
    const loop = try wl.EventLoop.create();
    defer loop.destroy();
    var server: Server = undefined;
    server.port.test_capture = null;
    server.port.test_sample = null;
    server.port.test_capture_close = null;
    server.port.test_key_close = null;
    server.port.test_button_close = null;
    server.port.test_key = null;
    server.port.test_click = null;
    server.port.test_button = null;
    server.loop = loop;
    server.clients = .empty;
    defer server.clients.deinit(a);
    server.pending = 0;
    server.frame_pending = 0;
    server.frame_ticket = 0;
    server.seq = 1;
    server.wait_note = null;
    server.port.context = &fixture;
    server.port.locked = Fixture.lock;
    server.port.gone = Fixture.gone;
    server.port.observer = null;
    server.port.window_wait = null;
    server.port.test_motion = null;
    server.port.window = null;
    var pipes: [2]c_int = undefined;
    try t.expect(std.c.pipe2(&pipes, .{ .CLOEXEC = true, .NONBLOCK = true }) == 0);
    defer socket.closeFd(pipes[1]);
    const client = try a.create(Client);
    client.* = .{ .server = &server, .id = 9, .fd = pipes[0], .sandbox = null, .source = undefined };
    client.source = try loop.addFd(*Client, client.fd, .{ .readable = true }, Client.ready, client);
    try server.clients.append(a, client);
    defer if (!fixture.ended) client.destroy();
    const params: protocol.WaitForParams = .{ .condition = .{ .window_mapped = .{ .app_id = "sample.app" } } };
    try t.expectError(error.Unsupported, Wait.begin(client, null, params));
    server.port.observer = .{ .epoch = Fixture.epoch, .matches = Fixture.matches };
    client.sandbox = .{};
    try t.expectError(error.PermissionDenied, Wait.begin(client, null, params));
    client.sandbox = null;
    try t.expectError(error.Unsupported, Wait.begin(client, null, .{ .condition = .{ .output_frame = .{} } }));
    const catalog: protocol.WaitForParams = .{ .condition = .catalog_published };
    const opened: protocol.WaitForParams = .{ .condition = .menu_opened };
    const closed: protocol.WaitForParams = .{ .condition = .menu_closed };
    const power_opened: protocol.WaitForParams = .{ .condition = .power_menu_opened };
    const power_closed: protocol.WaitForParams = .{ .condition = .power_menu_closed };
    try t.expectError(error.Unsupported, Wait.begin(client, null, catalog));
    try t.expectError(error.Unsupported, Wait.begin(client, null, opened));
    try t.expectError(error.Unsupported, Wait.begin(client, null, power_opened));
    try t.expectError(error.Unsupported, Wait.begin(client, null, power_closed));
    server.port.test_motion = Fixture.motion;
    client.sandbox = .{};
    try t.expectError(error.PermissionDenied, Wait.begin(client, null, catalog));
    try t.expectError(error.PermissionDenied, Wait.begin(client, null, power_opened));
    client.sandbox = null;
    try t.expect((try Wait.begin(client, null, closed)).?.ok.wait_for.elapsed_ms == 0);
    try t.expect(try Wait.begin(client, null, catalog) == null);
    try t.expect(try Wait.begin(client, null, opened) == null);
    server.windowsChanged();
    try loop.dispatch(0);
    try t.expect(server.pending == 2 and client.output.items.len == 0);
    fixture.catalog = true;
    server.windowsChanged();
    try loop.dispatch(0);
    try t.expect(server.pending == 1);
    try t.expect(std.mem.indexOf(u8, client.output.items, "catalog_published") != null);
    fixture.menu = true;
    server.windowsChanged();
    try loop.dispatch(0);
    try t.expect(server.pending == 0);
    try t.expect(std.mem.indexOf(u8, client.output.items, "menu_opened") != null);
    client.output.clearRetainingCapacity();
    try t.expect(try Wait.begin(client, null, closed) == null);
    fixture.menu = false;
    server.windowsChanged();
    try loop.dispatch(0);
    try t.expect(server.pending == 0);
    try t.expect(std.mem.indexOf(u8, client.output.items, "menu_closed") != null);
    client.output.clearRetainingCapacity();
    const launch: protocol.WaitForParams = .{ .condition = .{ .launch_started = .{ .desktop_id = "sample.desktop" } } };
    try t.expectError(error.Unsupported, Wait.begin(client, null, launch));
    server.port.test_motion = Fixture.motion;
    server.port.observer.?.launch_token = Fixture.launchToken;
    server.port.observer.?.launch_started = Fixture.launchStarted;
    client.sandbox = .{};
    try t.expectError(error.PermissionDenied, Wait.begin(client, null, launch));
    client.sandbox = null;
    try t.expectError(error.NoLaunch, Wait.begin(client, null, .{ .condition = .{ .launch_started = .{ .desktop_id = "other.desktop" } } }));
    try t.expectError(error.Unsupported, Wait.begin(client, null, .{ .condition = .{ .launch_matched = .{ .desktop_id = "sample.desktop" } } }));
    try t.expect(try Wait.begin(client, null, launch) == null);
    server.windowsChanged();
    try loop.dispatch(0);
    try t.expect(server.pending == 1 and client.output.items.len == 0);
    fixture.launched = true;
    server.windowsChanged();
    try loop.dispatch(0);
    try t.expect(server.pending == 0);
    try t.expect(std.mem.indexOf(u8, client.output.items, "launch_started") != null);
    client.output.clearRetainingCapacity();
    try t.expect((try Wait.begin(client, null, power_closed)).?.ok.wait_for.elapsed_ms == 0);
    try t.expect(try Wait.begin(client, null, power_opened) == null);
    fixture.power = true;
    server.windowsChanged();
    try loop.dispatch(0);
    try t.expect(server.pending == 0);
    try t.expect(std.mem.indexOf(u8, client.output.items, "power_menu_opened") != null);
    client.output.clearRetainingCapacity();
    try t.expect(try Wait.begin(client, null, power_closed) == null);
    fixture.power = false;
    server.windowsChanged();
    try loop.dispatch(0);
    try t.expect(server.pending == 0);
    try t.expect(std.mem.indexOf(u8, client.output.items, "power_menu_closed") != null);
    client.output.clearRetainingCapacity();
    // Expiry of an unmatched menu must reply, not enter the window-only
    // timeout formatter's unreachable branch.
    try t.expect(try Wait.begin(client, null, power_opened) == null);
    try client.waits[0].?.timeout();
    try t.expect(server.pending == 0);
    try t.expect(std.mem.indexOf(u8, client.output.items, "Timeout: power menu not open") != null);
    client.output.clearRetainingCapacity();
    server.windowsChanged();
    try t.expect(server.wait_note == null);
    {
        var request = std.heap.ArenaAllocator.init(t.allocator);
        defer request.deinit();
        try client.handle(request.allocator(), "{\"version\":1,\"id\":\"first\",\"command\":\"wait_for\",\"params\":{\"condition\":{\"window_mapped\":{\"app_id\":\"sample.app\"}}}}");
    }
    try t.expect(client.output.items.len == 0 and server.pending == 1);
    try t.expect(try Wait.begin(client, .{ .integer = 2 }, params) == null);
    fixture.mapped = true;
    server.windowsChanged();
    server.windowsChanged();
    try loop.dispatch(0);
    try t.expect(server.pending == 0 and server.wait_note == null);
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, client.output.items, "\"WaitFor\""));
    try t.expect(std.mem.indexOf(u8, client.output.items, "\"id\":\"first\"") != null);
    try t.expect((try Wait.begin(client, null, params)).?.ok.wait_for.elapsed_ms == 0);
    client.output.clearRetainingCapacity();
    fixture.mapped = false;
    try t.expect(try Wait.begin(client, null, .{ .condition = params.condition, .timeout_ms = 5 }) == null);
    for (0..3) |_| {
        if (server.pending == 0) break;
        try loop.dispatch(100);
    }
    try t.expectEqualStrings("{\"Err\":\"Timeout: window not mapped\"}\n", client.output.items);
    client.output.clearRetainingCapacity();
    try t.expect(try Wait.begin(client, null, params) == null);
    fixture.locked = true;
    server.windowsChanged();
    fixture.locked = false;
    try t.expect(client.revoked);
    fixture.mapped = true;
    try loop.dispatch(0);
    try t.expectEqualStrings("{\"Err\":\"SessionLocked\"}\n", client.output.items);
    client.output.clearRetainingCapacity();
    fixture.mapped = false;
    try t.expect(try Wait.begin(client, null, params) == null);
    fixture.generation += 1;
    server.windowsChanged();
    try loop.dispatch(0);
    try t.expectEqualStrings("{\"Err\":\"Unavailable\"}\n", client.output.items);
    client.output.clearRetainingCapacity();
    for (0..16) |_| try t.expect(try Wait.begin(client, null, params) == null);
    try t.expect(std.mem.startsWith(u8, (try Wait.begin(client, null, params)).?.err, "Busy"));
    server.windowsChanged();
    client.destroy();
    try loop.dispatch(0);
    try t.expect(fixture.ended and server.pending == 0 and server.clients.items.len == 0 and server.wait_note == null);
}

test "native read IPC frame waits match a new presented ticket and exact output" {
    const t = std.testing;
    const Fixture = struct {
        generation: u64 = 2,
        layout: u64 = 3,
        locked: bool = false,
        wallpaper: bool = false,
        fn from(raw: *anyopaque) *@This() {
            return @ptrCast(@alignCast(raw));
        }
        fn lock(raw: *anyopaque) bool {
            return from(raw).locked;
        }
        fn epoch(raw: *anyopaque) !u64 {
            return from(raw).generation;
        }
        fn layoutEpoch(raw: *anyopaque) !u64 {
            return from(raw).layout;
        }
        fn exists(_: *anyopaque, name: []const u8) bool {
            return std.mem.eql(u8, name, "A") or std.mem.eql(u8, name, "B");
        }
        fn matches(raw: *anyopaque, condition: protocol.WaitCondition) bool {
            if (condition == .wallpaper_presented) return from(raw).wallpaper;
            // A scene query must never satisfy a presentation predicate.
            return true;
        }
        fn gone(_: *anyopaque, _: u64) void {}
    };
    var fixture: Fixture = .{};
    const loop = try wl.EventLoop.create();
    defer loop.destroy();
    var server: Server = undefined;
    server.port.test_capture = null;
    server.port.test_sample = null;
    server.port.test_capture_close = null;
    server.port.test_key_close = null;
    server.port.test_button_close = null;
    server.port.test_key = null;
    server.port.test_click = null;
    server.port.test_button = null;
    server.loop = loop;
    server.clients = .empty;
    defer server.clients.deinit(a);
    server.pending = 0;
    server.frame_pending = 0;
    server.frame_ticket = 0;
    server.seq = 1;
    server.wait_note = null;
    server.port.context = &fixture;
    server.port.locked = Fixture.lock;
    server.port.gone = Fixture.gone;
    server.port.observer = .{ .epoch = Fixture.epoch, .matches = Fixture.matches, .frame_layout = Fixture.layoutEpoch, .output_exists = Fixture.exists };
    var pipes: [2]c_int = undefined;
    try t.expect(std.c.pipe2(&pipes, .{ .CLOEXEC = true, .NONBLOCK = true }) == 0);
    defer socket.closeFd(pipes[1]);
    const client = try a.create(Client);
    client.* = .{ .server = &server, .id = 5, .fd = pipes[0], .sandbox = null, .source = undefined };
    client.source = try loop.addFd(*Client, client.fd, .{ .readable = true }, Client.ready, client);
    try server.clients.append(a, client);
    defer client.destroy();

    try t.expect(server.frameSubmitted() == 0);
    client.sandbox = .{};
    try t.expectError(error.PermissionDenied, Wait.beginFrame(client, null, .{}));
    client.sandbox = null;
    try t.expectError(error.UnknownOutput, Wait.beginFrame(client, null, .{ .output = "absent" }));
    try t.expect(try Wait.beginFrame(client, .{ .integer = 1 }, .{ .output = "A" }) == null);
    const old = server.frameSubmitted();
    try t.expect(old != 0);
    try t.expect(try Wait.beginFrame(client, .{ .integer = 2 }, .{ .output = "A" }) == null);
    server.windowsChanged();
    try loop.dispatch(0);
    try t.expect(client.output.items.len == 0 and server.frame_pending == 2);
    server.framePresented(old, "B");
    try t.expect(client.output.items.len == 0);
    server.framePresented(old, "A"); // the newer wait must not see an old submission
    try t.expect(server.frame_pending == 1);
    try t.expect(std.mem.indexOf(u8, client.output.items, "\"id\":1") != null);
    try t.expect(std.mem.indexOf(u8, client.output.items, "\"id\":2") == null);
    const fresh = server.frameSubmitted();
    try t.expect(fresh > old);
    server.framePresented(fresh, "A");
    try t.expect(server.frame_pending == 0);
    try t.expect(std.mem.indexOf(u8, client.output.items, "\"id\":2") != null);
    try t.expect(std.mem.count(u8, client.output.items, "\"WaitForFrame\"") == 2);

    // A queued successful reply must not leak after a layout replacement.
    fixture.layout += 1;
    try t.expectError(error.Closed, client.flush());
    client.output.clearRetainingCapacity();
    client.wait_epoch = null;
    client.wait_layout = null;
    try t.expect(try Wait.begin(client, null, .{ .condition = .{ .output_frame = .{} } }) == null);
    const stale = server.frameSubmitted();
    fixture.layout += 1;
    server.framePresented(stale, "A");
    try t.expectEqualStrings("{\"Err\":\"Unavailable\"}\n", client.output.items);
    client.output.clearRetainingCapacity();
    try t.expect(try Wait.beginFrame(client, null, .{ .timeout_ms = 5 }) == null);
    _ = server.frameSubmitted(); // a discarded submission has no presented receipt
    for (0..3) |_| {
        if (server.pending == 0) break;
        try loop.dispatch(100);
    }
    try t.expectEqualStrings("{\"Err\":\"Timeout: frame presentation not received\"}\n", client.output.items);
    client.output.clearRetainingCapacity();
    try t.expect(try Wait.begin(client, null, .{ .condition = .{ .output_frame = .{} } }) == null);
    server.framePresented(server.frameSubmitted(), "B");
    try t.expect(std.mem.indexOf(u8, client.output.items, "\"condition\":\"output_frame\"") != null);
    try t.expect(server.frame_pending == 0 and server.pending == 0);
    client.output.clearRetainingCapacity();
    client.wait_epoch = null;
    client.wait_layout = null;

    const wallpaper: protocol.WaitForParams = .{ .condition = .wallpaper_presented };
    try t.expect(try Wait.begin(client, null, wallpaper) == null);
    try t.expect(server.frame_pending == 0 and server.frameSubmitted() == 0);
    const image_ticket = server.observationTicket(true);
    try t.expect(image_ticket != 0);
    server.framePresented(image_ticket, "A");
    try t.expect(server.pending == 1 and client.output.items.len == 0);
    fixture.wallpaper = true;
    server.windowsChanged();
    try loop.dispatch(0);
    try t.expect(server.pending == 0);
    try t.expect(std.mem.indexOf(u8, client.output.items, "\"condition\":\"wallpaper_presented\"") != null);
    fixture.layout += 1;
    try t.expectError(error.Closed, client.flush());
    client.output.clearRetainingCapacity();
    client.wait_epoch = null;
    client.wait_layout = null;
    fixture.wallpaper = false;
    try t.expect(try Wait.begin(client, null, .{ .condition = .wallpaper_presented, .timeout_ms = 5 }) == null);
    for (0..3) |_| {
        if (server.pending == 0) break;
        try loop.dispatch(100);
    }
    try t.expectEqualStrings("{\"Err\":\"Timeout: wallpaper not presented\"}\n", client.output.items);
}

test "native read IPC motion is absent by default and authorization precedes dispatch" {
    const t = std.testing;
    const Fixture = struct {
        locked: bool = false,
        calls: usize = 0,
        fn lock(context: *anyopaque) bool {
            return (@as(*@This(), @ptrCast(@alignCast(context)))).locked;
        }
        fn pointerButton(context: *anyopaque, caller: u64, args: @FieldType(protocol.Action, "pointer_button")) !protocol.Response {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (caller != 1 or args.button != 0x110) return error.InvalidButton;
            self.calls += 1;
            return .{ .ok = .handled };
        }
        fn click(context: *anyopaque, caller: u64, button: u32) !protocol.Response {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (caller != 1 or button != 0x110) return error.InvalidButton;
            self.calls += 1;
            return .{ .ok = .handled };
        }
        fn motion(context: *anyopaque, _: u64, _: std.mem.Allocator, action: protocol.Action) !protocol.Response {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (action != .move_cursor and action != .move_cursor_relative and action != .focus_window and action != .close_window and action != .key_press and action != .type_text and action != .launch_app and action != .move_window_to and action != .set_window_size and action != .scroll) return error.Unsupported;
            if (action == .scroll and (action.scroll.dx != 3.25 or action.scroll.dy != -5.5 or !action.scroll.finger)) return error.InvalidDelta;
            self.calls += 1;
            return .{ .ok = .handled };
        }
    };
    var fixture: Fixture = .{};
    var server: Server = undefined;
    server.port.test_capture = null;
    server.port.test_sample = null;
    server.port.test_capture_close = null;
    server.port.test_key_close = null;
    server.port.test_button_close = null;
    server.port.test_key = null;
    server.port.test_click = null;
    server.port.test_button = null;
    server.port.context = &fixture;
    server.port.locked = Fixture.lock;
    server.port.test_motion = null;
    server.port.window = null;
    var client: Client = .{ .id = 1, .server = &server, .source = undefined, .fd = -1, .sandbox = null };
    const request: protocol.Request = .{ .action = .{ .move_cursor = .{ .x = 0, .y = 0 } } };
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, request));
    const focus: protocol.Request = .{ .action = .{ .focus_window = .{ .id = 10 } } };
    const scroll_request: protocol.Request = .{ .action = .{ .scroll = .{ .dx = 3.25, .dy = -5.5, .finger = true } } };
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, scroll_request));
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, focus));
    const close: protocol.Request = .{ .action = .{ .close_window = .{ .id = 10 } } };
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, close));
    const move_window: protocol.Request = .{ .action = .{ .move_window_to = .{ .id = 10, .x = 20, .y = 30 } } };
    const size_window: protocol.Request = .{ .action = .{ .set_window_size = .{ .id = 10, .width = 320, .height = 240 } } };
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, move_window));
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, size_window));
    const click_request: protocol.Request = .{ .action = .{ .click = .{} } };
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, click_request));
    const button_request: protocol.Request = .{ .action = .{ .pointer_button = .{ .button = 0x110, .pressed = true } } };
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, button_request));
    const named: protocol.Request = .{ .action = .{ .key_press = .{ .key = "Return" } } };
    const typing: protocol.Request = .{ .action = .{ .type_text = .{ .text = "A!" } } };
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, named));
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, typing));
    const launch_app: protocol.Request = .{ .action = .{ .launch_app = .{ .desktop_id = "fixture.desktop" } } };
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, launch_app));
    server.port.test_button = Fixture.pointerButton;
    server.port.test_click = Fixture.click;
    server.port.test_motion = Fixture.motion;
    client.sandbox = .{};
    try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, request));
    try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, focus));
    try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, scroll_request));
    try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, close));
    try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, move_window));
    try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, size_window));
    try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, click_request));
    try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, button_request));
    try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, named));
    try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, typing));
    try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, launch_app));
    client.sandbox = null;
    fixture.locked = true;
    try t.expectError(error.SessionLocked, client.answer(t.allocator, null, request));
    try t.expectError(error.SessionLocked, client.answer(t.allocator, null, focus));
    try t.expectError(error.SessionLocked, client.answer(t.allocator, null, scroll_request));
    try t.expectError(error.SessionLocked, client.answer(t.allocator, null, close));
    try t.expectError(error.SessionLocked, client.answer(t.allocator, null, move_window));
    try t.expectError(error.SessionLocked, client.answer(t.allocator, null, size_window));
    try t.expectError(error.SessionLocked, client.answer(t.allocator, null, click_request));
    try t.expectError(error.SessionLocked, client.answer(t.allocator, null, button_request));
    try t.expectError(error.SessionLocked, client.answer(t.allocator, null, named));
    try t.expectError(error.SessionLocked, client.answer(t.allocator, null, typing));
    try t.expectError(error.SessionLocked, client.answer(t.allocator, null, launch_app));
    fixture.locked = false;
    try t.expect(fixture.calls == 0);
    try t.expect((try client.answer(t.allocator, null, named)).?.ok == .handled);
    try t.expect((try client.answer(t.allocator, null, typing)).?.ok == .handled);
    try t.expect((try client.answer(t.allocator, null, launch_app)).?.ok == .handled);
    try t.expect((try client.answer(t.allocator, null, request)).?.ok == .handled);
    try t.expect((try client.answer(t.allocator, null, .{ .action = .{ .move_cursor_relative = .{ .dx = 2, .dy = -2 } } })).?.ok == .handled);
    try t.expect((try client.answer(t.allocator, null, focus)).?.ok == .handled);
    try t.expect((try client.answer(t.allocator, null, scroll_request)).?.ok == .handled);
    try t.expect((try client.answer(t.allocator, null, close)).?.ok == .handled);
    try t.expect((try client.answer(t.allocator, null, click_request)).?.ok == .handled);
    try t.expect((try client.answer(t.allocator, null, button_request)).?.ok == .handled);
    try t.expect((try client.answer(t.allocator, null, move_window)).?.ok == .handled);
    try t.expect((try client.answer(t.allocator, null, size_window)).?.ok == .handled);
    try t.expect(fixture.calls == 12);
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, .{ .action = .{ .key = .{ .keycode = 1, .pressed = true } } }));
}

test "native read IPC private key authority uses caller identity and revokes before destruction" {
    const t = std.testing;
    const Fixture = struct {
        lease: @import("../native_test_key_lease.zig").Lease = .{},
        locked: bool = false,
        fn from(ptr: *anyopaque) *@This() {
            return @ptrCast(@alignCast(ptr));
        }
        fn lock(ptr: *anyopaque) bool {
            return from(ptr).locked;
        }
        fn key(ptr: *anyopaque, client: u64, args: @FieldType(protocol.Action, "key")) !protocol.Response {
            try from(ptr).lease.transition(client, args.keycode, args.pressed);
            return .{ .ok = .handled };
        }
        fn close(ptr: *anyopaque, client: u64) void {
            _ = from(ptr).lease.cancel(client);
        }
    };
    var fixture: Fixture = .{};
    var server: Server = undefined;
    server.port.test_capture = null;
    server.port.test_sample = null;
    server.port.test_capture_close = null;
    server.port.context = &fixture;
    server.port.locked = Fixture.lock;
    server.port.test_key = null;
    server.port.test_click = null;
    server.port.test_button = null;
    server.port.test_key_close = null;
    server.port.test_button_close = null;
    var first: Client = .{ .id = 11, .server = &server, .source = undefined, .fd = -1, .sandbox = null };
    var second: Client = .{ .id = 12, .server = &server, .source = undefined, .fd = -1, .sandbox = null };
    const press: protocol.Request = .{ .action = .{ .key = .{ .keycode = 56, .pressed = true } } };
    try t.expectError(error.Unsupported, first.answer(t.allocator, null, press));
    server.port.test_key = Fixture.key;
    server.port.test_key_close = Fixture.close;
    first.sandbox = .{};
    try t.expectError(error.PermissionDenied, first.answer(t.allocator, null, press));
    first.sandbox = null;
    fixture.locked = true;
    try t.expectError(error.SessionLocked, first.answer(t.allocator, null, press));
    fixture.locked = false;
    try t.expect((try first.answer(t.allocator, null, press)).?.ok == .handled);
    try t.expectError(error.Busy, second.answer(t.allocator, null, press));
    second.closePrivateActions();
    try t.expectEqual(@as(?u64, 11), fixture.lease.owner);
    first.closePrivateActions();
    try t.expectEqual(@as(?u64, null), fixture.lease.owner);
    try t.expect((try second.answer(t.allocator, null, press)).?.ok == .handled);
}

test "native read IPC private hit query denies default, sandbox, lock and stale queued layout" {
    const t = std.testing;
    const Fixture = struct {
        locked: bool = false,
        enabled: bool = true,
        generation: u64 = 1,
        calls: usize = 0,
        fn from(context: *anyopaque) *@This() {
            return @ptrCast(@alignCast(context));
        }
        fn lock(context: *anyopaque) bool {
            return from(context).locked;
        }
        fn readEpoch(context: *anyopaque) !u64 {
            if (!from(context).enabled) return error.AutomationDisabled;
            return 1;
        }
        fn layout(context: *anyopaque) !u64 {
            return from(context).generation;
        }
        fn matches(_: *anyopaque, _: protocol.WaitCondition) bool {
            return false;
        }
        fn query(context: *anyopaque, _: std.mem.Allocator, req: protocol.Request) !protocol.Response {
            try t.expect(req == .hit_test or req == .get_widget_tree);
            from(context).calls += 1;
            if (req == .get_widget_tree) return .{ .ok = .{ .widget_tree = .{ .panel = req.get_widget_tree.panel, .widgets = &.{} } } };
            return .{ .ok = .{ .hit_test = .{ .target_type = "desktop", .local_x = 0, .local_y = 0, .layout_x = 0, .layout_y = 0 } } };
        }
    };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const mem = arena.allocator();
    var fixture: Fixture = .{};
    var server: Server = undefined;
    server.port.context = &fixture;
    server.port.locked = Fixture.lock;
    server.port.query = Fixture.query;
    server.port.observer = null;
    var client: Client = .{ .id = 1, .server = &server, .fd = -1, .source = undefined, .sandbox = null };
    defer client.output.deinit(a);
    const request: protocol.Request = .{ .hit_test = .{ .x = 0, .y = 0 } };
    const widgets: protocol.Request = .{ .get_widget_tree = .{ .panel = "start_menu" } };
    try t.expectError(error.Unsupported, client.answer(mem, null, request));
    try t.expectError(error.Unsupported, client.answer(mem, null, widgets));
    server.port.observer = .{ .epoch = Fixture.readEpoch, .frame_layout = Fixture.layout, .matches = Fixture.matches };
    client.sandbox = .{};
    try t.expectError(error.PermissionDenied, client.answer(mem, null, request));
    try t.expectError(error.PermissionDenied, client.answer(mem, null, widgets));
    client.sandbox = null;
    fixture.enabled = false;
    try t.expectError(error.AutomationDisabled, client.answer(mem, null, request));
    try t.expectError(error.AutomationDisabled, client.answer(mem, null, widgets));
    fixture.enabled = true;
    fixture.locked = true;
    try t.expectError(error.SessionLocked, client.answer(mem, null, request));
    try t.expectError(error.SessionLocked, client.answer(mem, null, widgets));
    fixture.locked = false;
    try t.expectEqual(@as(usize, 0), fixture.calls);
    try client.handle(mem, "{\"version\":1,\"command\":\"get_widget_tree\",\"params\":{\"panel\":\"start_menu\"}}");
    try t.expect(std.mem.indexOf(u8, client.output.items, "WidgetTree") != null);
    try client.handle(mem, "{\"version\":1,\"command\":\"hit_test\",\"params\":{\"x\":0,\"y\":0}}");
    try t.expect(std.mem.indexOf(u8, client.output.items, "HitTest") != null);
    fixture.generation += 1;
    try t.expectError(error.Closed, client.flush());
    try t.expectError(error.Unavailable, client.answer(mem, null, request));
    try t.expect(client.revoked);
    try t.expectEqual(@as(usize, 2), fixture.calls);
}

test "native read IPC screenshot replies fence the captured epoch and layout" {
    const t = std.testing;
    const Fixture = struct {
        locked: bool = false,
        epoch: u64 = 1,
        layout: u64 = 2,
        fn from(ptr: *anyopaque) *@This() {
            return @ptrCast(@alignCast(ptr));
        }
        fn lock(ptr: *anyopaque) bool {
            return from(ptr).locked;
        }
        fn readEpoch(ptr: *anyopaque) !u64 {
            return from(ptr).epoch;
        }
        fn readLayout(ptr: *anyopaque) !u64 {
            return from(ptr).layout;
        }
        fn exists(_: *anyopaque, _: []const u8) bool {
            return true;
        }
        fn matches(_: *anyopaque, _: protocol.WaitCondition) bool {
            return false;
        }
    };
    var fixture: Fixture = .{};
    const loop = try wl.EventLoop.create();
    defer loop.destroy();
    var server: Server = undefined;
    server.clients = .empty;
    defer server.clients.deinit(a);
    server.port.context = &fixture;
    server.port.locked = Fixture.lock;
    server.port.observer = .{
        .epoch = Fixture.readEpoch,
        .matches = Fixture.matches,
        .frame_layout = Fixture.readLayout,
        .output_exists = Fixture.exists,
    };
    var pipes: [2]c_int = undefined;
    try t.expect(std.c.pipe2(&pipes, .{ .CLOEXEC = true, .NONBLOCK = true }) == 0);
    defer socket.closeFd(pipes[0]);
    defer socket.closeFd(pipes[1]);
    var client: Client = .{ .id = 5, .server = &server, .fd = pipes[0], .sandbox = null, .source = undefined };
    client.source = try loop.addFd(*Client, client.fd, .{ .readable = true }, Client.ready, &client);
    defer client.source.remove();
    defer client.output.deinit(a);
    try server.clients.append(a, &client);
    const caller: Caller = .{ .client = 5, .request = .{ .integer = 43 } };
    const image: protocol.Response = .{ .ok = .{ .screenshot = .{
        .width = 1,
        .height = 1,
        .output_name = "A",
        .capture_mode = "output",
        .frame_seq = 9,
        .data = "AAAA",
    } } };
    server.replyCapture(caller, 1, 2, image);
    try t.expect(client.snapshot and client.wait_epoch == 1 and client.wait_layout == 2);
    try t.expect(std.mem.indexOf(u8, client.output.items, "AAAA") != null);
    fixture.layout = 3;
    try t.expect(!client.validReply()); // queued pixels cannot drain after topology changes
    client.output.clearRetainingCapacity();
    client.snapshot = false;
    client.wait_epoch = null;
    client.wait_layout = null;
    server.replyCapture(caller, 1, 2, image);
    try t.expect(std.mem.indexOf(u8, client.output.items, "CaptureUnavailable") != null);
    try t.expect(std.mem.indexOf(u8, client.output.items, "AAAA") == null);
    client.output.clearRetainingCapacity();
    fixture.locked = true;
    server.replyCapture(caller, 1, 3, image);
    try t.expect(std.mem.indexOf(u8, client.output.items, "SessionLocked") != null);
}

test "native read IPC reload config is asynchronous and uses the caller" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const Fixture = struct {
        locked: bool = false,
        caller: ?Caller = null,
        fn from(context: *anyopaque) *@This() {
            return @ptrCast(@alignCast(context));
        }
        fn lockedFn(context: *anyopaque) bool {
            return from(context).locked;
        }
        fn allowed(_: *anyopaque, _: socket.SandboxCaller) bool {
            return false;
        }
        fn reload(context: *anyopaque, caller: Caller) !void {
            from(context).caller = caller;
        }
    };
    var fixture: Fixture = .{};
    var server: Server = undefined;
    server.port = .{
        .context = &fixture,
        .locked = Fixture.lockedFn,
        .allowed = Fixture.allowed,
        .query = undefined,
        .state = undefined,
        .action = undefined,
        .spawn = undefined,
        .open_menu = undefined,
        .gone = undefined,
        .reload_config = Fixture.reload,
    };
    var client: Client = .{ .id = 12, .fd = -1, .source = undefined, .sandbox = null, .server = &server };
    defer client.output.deinit(a);
    const command = "{\"version\":1,\"id\":\"reload\",\"command\":\"reload_config\"}";
    try client.handle(arena.allocator(), command);
    try t.expectEqual(@as(usize, 0), client.output.items.len);
    try t.expectEqual(@as(u64, 12), fixture.caller.?.client);
    try t.expectEqualStrings("reload", fixture.caller.?.request.?.string);
    fixture.caller = null;
    fixture.locked = true;
    try client.handle(arena.allocator(), command);
    try t.expectEqualStrings("{\"id\":\"reload\",\"Err\":\"SessionLocked\"}\n", client.output.items);
    try t.expect(fixture.caller == null);
    fixture.locked = false;
    client.sandbox = .{};
    client.output.clearRetainingCapacity();
    try client.handle(arena.allocator(), command);
    try t.expectEqualStrings("{\"id\":\"reload\",\"Err\":\"PermissionDenied\"}\n", client.output.items);
    try t.expect(fixture.caller == null);
}

test "native read IPC Settings actions require a private adapter before dispatch" {
    const t = std.testing;
    const Fixture = struct {
        locked: bool = false,
        open: usize = 0,
        close: usize = 0,
        appearance: usize = 0,
        power: usize = 0,
        shell_close: usize = 0,

        fn lock(context: *anyopaque) bool {
            return (@as(*@This(), @ptrCast(@alignCast(context)))).locked;
        }
        fn shell(context: *anyopaque, caller: u64, _: std.mem.Allocator, action: protocol.Action) !protocol.Response {
            const self: *@This() = @ptrCast(@alignCast(context));
            try t.expectEqual(@as(u64, 1), caller);
            switch (action) {
                .open_power_menu => self.power += 1,
                .close_panel => |args| {
                    try t.expect(std.mem.eql(u8, args.panel, "start_menu") or std.mem.eql(u8, args.panel, "power_menu"));
                    self.shell_close += 1;
                },
                else => return error.Unsupported,
            }
            return .{ .ok = .handled };
        }
        fn panel(context: *anyopaque, action: protocol.Action) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            switch (action) {
                .open_appearance => self.appearance += 1,
                .open_control_center => |args| {
                    try t.expectEqual(@as(?protocol.SettingsPage, .input), args.page);
                    self.open += 1;
                },
                .close_panel => |args| {
                    try t.expectEqualStrings("control_center", args.panel);
                    self.close += 1;
                },
                else => return error.Unsupported,
            }
        }
    };
    var fixture: Fixture = .{};
    var server: Server = undefined;
    server.port.context = &fixture;
    server.port.locked = Fixture.lock;
    server.port.test_settings_panel = null;
    server.port.test_motion = null;
    server.port.window = null;
    var client: Client = .{ .id = 1, .server = &server, .source = undefined, .fd = -1, .sandbox = null };
    const open: protocol.Request = .{ .action = .{ .open_control_center = .{ .page = .input } } };
    const close: protocol.Request = .{ .action = .{ .close_panel = .{ .panel = "control_center" } } };
    const appearance: protocol.Request = .{ .action = .open_appearance };
    const power: protocol.Request = .{ .action = .open_power_menu };
    const close_start: protocol.Request = .{ .action = .{ .close_panel = .{ .panel = "start_menu" } } };
    const close_power: protocol.Request = .{ .action = .{ .close_panel = .{ .panel = "power_menu" } } };
    for ([_]protocol.Request{ appearance, power, close_start, close_power }) |request|
        try t.expectError(error.Unsupported, client.answer(t.allocator, null, request));
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, open));
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, close));
    server.port.test_settings_panel = Fixture.panel;
    server.port.test_motion = Fixture.shell;
    client.sandbox = .{};
    try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, open));
    try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, close));
    for ([_]protocol.Request{ appearance, power, close_start, close_power }) |request|
        try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, request));
    client.sandbox = null;
    fixture.locked = true;
    try t.expectError(error.SessionLocked, client.answer(t.allocator, null, open));
    try t.expectError(error.SessionLocked, client.answer(t.allocator, null, close));
    for ([_]protocol.Request{ appearance, power, close_start, close_power }) |request|
        try t.expectError(error.SessionLocked, client.answer(t.allocator, null, request));
    fixture.locked = false;
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, .{ .action = .{ .close_panel = .{ .panel = "unknown" } } }));
    try t.expect(fixture.open == 0 and fixture.close == 0);
    try t.expect((try client.answer(t.allocator, null, open)).?.ok == .handled);
    try t.expect((try client.answer(t.allocator, null, close)).?.ok == .handled);
    try t.expect(fixture.open == 1 and fixture.close == 1);
    try t.expect(fixture.appearance == 0 and fixture.power == 0 and fixture.shell_close == 0);
    for ([_]protocol.Request{ appearance, power, close_start, close_power }) |request|
        try t.expect((try client.answer(t.allocator, null, request)).?.ok == .handled);
    try t.expect(fixture.appearance == 1 and fixture.power == 1 and fixture.shell_close == 2);
}

test "native input state query requires a private observer and reports only requesting caller" {
    const t = std.testing;
    const Fixture = struct {
        locked: bool = false,
        generation: u64 = 1,
        calls: usize = 0,
        fn self(context: *anyopaque) *@This() {
            return @ptrCast(@alignCast(context));
        }
        fn lock(context: *anyopaque) bool {
            return self(context).locked;
        }
        fn epoch(context: *anyopaque) !u64 {
            return self(context).generation;
        }
        fn layout(_: *anyopaque) !u64 {
            return 91;
        }
        fn matches(_: *anyopaque, _: protocol.WaitCondition) bool {
            return false;
        }
        fn read(context: *anyopaque, caller: u64, _: std.mem.Allocator) !protocol.Response {
            self(context).calls += 1;
            return .{ .ok = .{ .input_state = .{
                .pointer_x = -10.25,
                .pointer_y = 20.5,
                .held_buttons = if (caller == 7) &.{0x110} else &.{},
                .held_keys = if (caller == 7) &.{30} else &.{},
                .cursor_mode = "passthrough",
            } } };
        }
    };
    var fixture: Fixture = .{};
    var server: Server = undefined;
    server.port.context = &fixture;
    server.port.locked = Fixture.lock;
    server.port.observer = null;
    server.port.test_input_state = null;
    var first: Client = .{ .id = 7, .server = &server, .fd = -1, .source = undefined, .sandbox = null };
    var second: Client = .{ .id = 8, .server = &server, .fd = -1, .source = undefined, .sandbox = null };
    try t.expectError(error.Unsupported, first.answer(t.allocator, null, .get_input_state));
    server.port.test_input_state = Fixture.read;
    try t.expectError(error.Unsupported, first.answer(t.allocator, null, .get_input_state));
    server.port.observer = .{ .epoch = Fixture.epoch, .matches = Fixture.matches, .frame_layout = Fixture.layout };
    first.sandbox = .{};
    try t.expectError(error.PermissionDenied, first.answer(t.allocator, null, .get_input_state));
    first.sandbox = null;
    fixture.locked = true;
    try t.expectError(error.SessionLocked, first.answer(t.allocator, null, .get_input_state));
    fixture.locked = false;
    try t.expectEqual(@as(usize, 0), fixture.calls);
    const own = (try first.answer(t.allocator, null, .get_input_state)).?.ok.input_state;
    try t.expectEqual(@as(f64, -10.25), own.pointer_x);
    try t.expectEqualSlices(u32, &.{30}, own.held_keys);
    try t.expectEqualSlices(u32, &.{0x110}, own.held_buttons);
    const other = (try second.answer(t.allocator, null, .get_input_state)).?.ok.input_state;
    try t.expect(other.held_keys.len == 0 and other.held_buttons.len == 0);
    try t.expectEqual(@as(usize, 2), fixture.calls);
    fixture.generation += 1;
    try t.expectError(error.Unavailable, first.answer(t.allocator, null, .get_input_state));
    try t.expectEqual(@as(usize, 2), fixture.calls);
}

test "native pixel sampling is absent by default and private replies are epoch scoped" {
    const t = std.testing;
    const Fixture = struct {
        locked: bool = false,
        generation: u64 = 1,
        calls: usize = 0,
        fn from(raw: *anyopaque) *@This() {
            return @ptrCast(@alignCast(raw));
        }
        fn lock(raw: *anyopaque) bool {
            return from(raw).locked;
        }
        fn epoch(raw: *anyopaque) !u64 {
            return from(raw).generation;
        }
        fn layout(_: *anyopaque) !u64 {
            return 2;
        }
        fn matches(_: *anyopaque, _: protocol.WaitCondition) bool {
            return false;
        }
        fn sample(raw: *anyopaque, _: std.mem.Allocator, args: protocol.SamplePixelsParams) !protocol.Response {
            from(raw).calls += 1;
            return .{ .ok = .{ .sample_pixels = .{
                .output = "NATIVE-1", .x = args.x, .y = args.y, .width = 1, .height = 1,
                .pixels = &.{0xff123456}, .gpu_readback = false,
            } } };
        }
    };
    var fixture: Fixture = .{};
    var server: Server = undefined;
    server.port.context = &fixture;
    server.port.locked = Fixture.lock;
    server.port.observer = null;
    server.port.test_sample = null;
    var client: Client = .{ .id = 1, .server = &server, .source = undefined, .fd = -1, .sandbox = null };
    const request: protocol.Request = .{ .action = .{ .sample_pixels = .{ .x = 1, .y = 2 } } };
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, request));
    server.port.test_sample = Fixture.sample;
    try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, request));
    server.port.observer = .{ .epoch = Fixture.epoch, .frame_layout = Fixture.layout, .matches = Fixture.matches };
    client.sandbox = .{};
    try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, request));
    client.sandbox = null;
    fixture.locked = true;
    try t.expectError(error.SessionLocked, client.answer(t.allocator, null, request));
    fixture.locked = false;
    try t.expectEqual(@as(usize, 0), fixture.calls);
    const response = (try client.answer(t.allocator, null, request)).?;
    try t.expectEqual(@as(u32, 0xff123456), response.ok.sample_pixels.pixels[0]);
    try t.expect(!response.ok.sample_pixels.gpu_readback);
    try t.expect(client.validReply());
    fixture.generation += 1;
    try t.expect(!client.validReply());
    try t.expectError(error.Unavailable, client.answer(t.allocator, null, request));
    try t.expectEqual(@as(usize, 1), fixture.calls);
}

test "native notification observation uses private route before querying model" {
    const t = std.testing;
    const Fixture = struct {
        locked: bool = false,
        enabled: bool = true,
        generation: u64 = 1,
        calls: usize = 0,
        fn from(context: *anyopaque) *@This() {
            return @ptrCast(@alignCast(context));
        }
        fn lock(context: *anyopaque) bool {
            return from(context).locked;
        }
        fn epoch(context: *anyopaque) !u64 {
            if (!from(context).enabled) return error.AutomationDisabled;
            return 1;
        }
        fn layout(context: *anyopaque) !u64 {
            return from(context).generation;
        }
        fn matches(_: *anyopaque, _: protocol.WaitCondition) bool {
            return false;
        }
        fn query(context: *anyopaque, _: std.mem.Allocator, req: protocol.Request) !protocol.Response {
            try t.expect(req == .get_notifications);
            from(context).calls += 1;
            return .{ .ok = .{ .notifications = .{} } };
        }
    };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const mem = arena.allocator();
    var fixture: Fixture = .{};
    var server: Server = undefined;
    server.port.context = &fixture;
    server.port.locked = Fixture.lock;
    server.port.query = Fixture.query;
    server.port.observer = null;
    var client: Client = .{ .id = 1, .server = &server, .fd = -1, .source = undefined, .sandbox = null };
    defer client.output.deinit(a);
    try t.expectError(error.Unsupported, client.answer(mem, null, .get_notifications));
    server.port.observer = .{ .epoch = Fixture.epoch, .frame_layout = Fixture.layout, .matches = Fixture.matches };
    client.sandbox = .{};
    try t.expectError(error.PermissionDenied, client.answer(mem, null, .get_notifications));
    client.sandbox = null;
    fixture.enabled = false;
    try t.expectError(error.AutomationDisabled, client.answer(mem, null, .get_notifications));
    fixture.enabled = true;
    fixture.locked = true;
    try t.expectError(error.SessionLocked, client.answer(mem, null, .get_notifications));
    fixture.locked = false;
    try t.expectEqual(@as(usize, 0), fixture.calls);
    try client.handle(mem, "{\"version\":1,\"command\":\"get_notifications\",\"params\":{}}");
    try t.expect(std.mem.indexOf(u8, client.output.items, "Notifications") != null);
    fixture.generation += 1;
    try t.expectError(error.Closed, client.flush());
    try t.expectEqual(@as(usize, 1), fixture.calls);
}

test "private window and workspace actions are gated before native WM dispatch" {
    const t = std.testing;
    const Fixture = struct {
        locked: bool = false,
        calls: usize = 0,
        fn lock(raw: *anyopaque) bool {
            return (@as(*@This(), @ptrCast(@alignCast(raw)))).locked;
        }
        fn motion(raw: *anyopaque, _: u64, _: std.mem.Allocator, action: protocol.Action) !protocol.Response {
            switch (action) {
                .minimize_window, .restore_window, .maximize_window, .fullscreen_window, .switch_workspace, .move_to_workspace, .set_workspace_layout, .tiling_action, .tab_group_join, .tab_group_leave, .set_desktop_mode, .set_window_gap => {},
                else => return error.Unsupported,
            }
            (@as(*@This(), @ptrCast(@alignCast(raw)))).calls += 1;
            return .{ .ok = .handled };
        }
    };
    var fixture: Fixture = .{};
    var server: Server = undefined;
    server.port.context = &fixture;
    server.port.locked = Fixture.lock;
    server.port.test_motion = null;
    server.port.window = null;
    var client: Client = .{ .id = 1, .server = &server, .source = undefined, .fd = -1, .sandbox = null };
    const requests = [_]protocol.Request{
        .{ .action = .{ .minimize_window = .{ .id = 1 } } },
        .{ .action = .{ .restore_window = .{ .id = 1 } } },
        .{ .action = .{ .maximize_window = .{ .id = 1 } } },
        .{ .action = .{ .fullscreen_window = .{ .id = 1 } } },
        .{ .action = .{ .switch_workspace = .{ .workspace = 2 } } },
        .{ .action = .{ .move_to_workspace = .{ .id = 1, .workspace = 2 } } },
        .{ .action = .{ .set_workspace_layout = .{ .workspace = 2, .layout = .floating } } },
        .{ .action = .{ .tiling_action = .{ .id = 1, .action = .toggle_floating } } },
        .{ .action = .{ .tab_group_join = .{ .id = 1, .into = 2 } } },
        .{ .action = .{ .tab_group_leave = .{ .id = 1 } } },
        .{ .action = .{ .set_desktop_mode = .{ .mode = .tiling, .persist = false } } },
        .{ .action = .{ .set_window_gap = .{ .gap = 12, .persist = false } } },
    };
    for (requests) |request| try t.expectError(error.Unsupported, client.answer(t.allocator, null, request));
    server.port.test_motion = Fixture.motion;
    client.sandbox = .{};
    for (requests) |request| try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, request));
    client.sandbox = null;
    fixture.locked = true;
    for (requests) |request| try t.expectError(error.SessionLocked, client.answer(t.allocator, null, request));
    fixture.locked = false;
    try t.expectEqual(@as(usize, 0), fixture.calls);
    for (requests) |request| try t.expect((try client.answer(t.allocator, null, request)).?.ok == .handled);
    try t.expectEqual(@as(usize, requests.len), fixture.calls);
}

test "native read IPC audio state uses shared reply and fences queued metadata" {
    const t = std.testing;
    const Fixture = struct {
        locked: bool = false,
        available: bool = false,
        calls: usize = 0,
        fn lock(context: *anyopaque) bool {
            return (@as(*@This(), @ptrCast(@alignCast(context)))).locked;
        }
        fn allowed(_: *anyopaque, _: socket.SandboxCaller) bool {
            return false;
        }
        fn query(context: *anyopaque, _: std.mem.Allocator, request: protocol.Request) !protocol.Response {
            const self: *@This() = @ptrCast(@alignCast(context));
            try t.expect(request == .action and request.action == .get_audio_state);
            self.calls += 1;
            if (!self.available) return error.Unsupported;
            return .{ .ok = .{ .audio_state = .{
                .master_volume = 0.5,
                .master_muted = true,
                .default_sink = "fixture",
                .streams = &.{},
            } } };
        }
    };
    var fixture: Fixture = .{};
    var server: Server = undefined;
    server.port.context = &fixture;
    server.port.locked = Fixture.lock;
    server.port.allowed = Fixture.allowed;
    server.port.query = Fixture.query;
    var client: Client = .{ .id = 1, .server = &server, .source = undefined, .fd = -1, .sandbox = null };
    defer client.output.deinit(a);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const request: protocol.Request = .{ .action = .get_audio_state };
    try t.expectError(error.Unsupported, client.answer(arena.allocator(), null, request));
    fixture.available = true;
    try client.handle(arena.allocator(), "{\"version\":1,\"id\":5,\"command\":\"get_audio_state\"}");
    try t.expectEqualStrings("{\"id\":5,\"Ok\":{\"AudioState\":{\"master_volume\":0.5,\"master_muted\":true,\"default_sink\":\"fixture\",\"streams\":[]}}}\n", client.output.items);
    try t.expect(client.snapshot);
    client.sandbox = .{};
    try t.expectError(error.PermissionDenied, client.answer(arena.allocator(), null, request));
    client.sandbox = null;
    fixture.locked = true;
    try t.expectError(error.SessionLocked, client.answer(arena.allocator(), null, request));
    try t.expectError(error.Closed, client.flush());
    try t.expectEqual(@as(usize, 2), fixture.calls);
}


test "native private drag runs separated event-loop steps and retires its owner on lock" {
    const t = std.testing;
    const Fixture = struct {
        locked: bool = false,
        held: bool = false,
        count: usize = 0,
        cancels: usize = 0,
        ended: bool = false,
        fn from(raw: *anyopaque) *@This() {
            return @ptrCast(@alignCast(raw));
        }
        fn lock(raw: *anyopaque) bool {
            return from(raw).locked;
        }
        fn prepare(raw: *anyopaque, caller: u64, args: @FieldType(protocol.Action, "drag")) !drag_sequence.Plan {
            if (caller != 7 or from(raw).held) return error.Busy;
            if (args.from_x < 0) return error.InvalidCoordinates;
            return .{ .start = .{ .x = 0, .y = 0 }, .end = .{ .x = 25, .y = 13 }, .button = args.button, .epoch = 1, .layout = 1 };
        }
        fn step(raw: *anyopaque, caller: u64, plan: drag_sequence.Plan, index: u8) !void {
            const self = from(raw);
            try t.expectEqual(@as(u64, 7), caller);
            try t.expectEqual(@as(u32, 0x110), plan.button);
            if (index == 0) {
                try t.expect(!self.held);
                self.held = true;
                self.count = 0;
            }
            try t.expect(self.held);
            try t.expectEqual(self.count, @as(usize, index));
            self.count += 1;
            if (index == drag_sequence.release) self.held = false;
        }
        fn cancel(raw: *anyopaque, caller: u64) void {
            const self = from(raw);
            if (caller == 7) {
                self.held = false;
                self.cancels += 1;
            }
        }
        fn gone(raw: *anyopaque, _: u64) void {
            from(raw).ended = true;
        }
    };
    var fixture: Fixture = .{};
    const loop = try wl.EventLoop.create();
    defer loop.destroy();
    var server: Server = undefined;
    server.loop = loop;
    server.clients = .empty;
    defer server.clients.deinit(a);
    server.pending = 0;
    server.frame_pending = 0;
    server.port.context = &fixture;
    server.port.locked = Fixture.lock;
    server.port.gone = Fixture.gone;
    server.port.test_drag = null;
    server.port.test_capture_close = null;
    server.port.test_button_close = null;
    server.port.test_key_close = null;
    var pipes: [2]c_int = undefined;
    try t.expect(std.c.pipe2(&pipes, .{ .CLOEXEC = true, .NONBLOCK = true }) == 0);
    defer socket.closeFd(pipes[1]);
    const client = try a.create(Client);
    client.* = .{ .id = 7, .server = &server, .fd = pipes[0], .sandbox = null, .source = undefined };
    client.source = try loop.addFd(*Client, client.fd, .{ .readable = true }, Client.ready, client);
    try server.clients.append(a, client);
    defer if (!fixture.ended) client.destroy();

    const request: protocol.Request = .{ .action = .{ .drag = .{ .from_x = 0, .from_y = 0, .to_x = 25, .to_y = 13 } } };
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, request));
    server.port.test_drag = .{ .prepare = Fixture.prepare, .step = Fixture.step, .cancel = Fixture.cancel };
    client.sandbox = .{};
    try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, request));
    client.sandbox = null;
    fixture.locked = true;
    try t.expectError(error.SessionLocked, client.answer(t.allocator, null, request));
    fixture.locked = false;
    var invalid = request;
    invalid.action.drag.from_x = -1;
    try t.expectError(error.InvalidCoordinates, client.answer(t.allocator, null, invalid));
    try t.expect(fixture.count == 0 and !fixture.held);
    try t.expect(try client.answer(t.allocator, .{ .integer = 8 }, request) == null);
    try t.expect(fixture.count == 1 and fixture.held and client.output.items.len == 0);
    try t.expectError(error.Busy, client.answer(t.allocator, null, request));
    // Each actual Wayland event-loop timeout advances at most one move.
    for (0..20) |_| {
        if (client.drag == null) break;
        const previous = fixture.count;
        try loop.dispatch(100);
        try t.expect(fixture.count <= previous + 1);
    }
    try t.expect(client.drag == null and fixture.count == 12 and !fixture.held and fixture.cancels == 0);
    try t.expect(std.mem.indexOf(u8, client.output.items, "\"id\":8") != null);
    client.output.clearRetainingCapacity();
    try t.expect(try client.answer(t.allocator, null, request) == null);
    fixture.locked = true;
    try loop.dispatch(100);
    try t.expect(client.drag == null and !fixture.held and fixture.cancels == 1);
    try t.expect(std.mem.indexOf(u8, client.output.items, "SessionLocked") != null);
    fixture.locked = false;
    client.output.clearRetainingCapacity();
    try t.expect(try client.answer(t.allocator, null, request) == null);
    client.destroy();
    try t.expect(fixture.ended and !fixture.held and fixture.cancels == 2);
    try loop.dispatch(0);
}

test "private widget wait owns its request and does not fake readiness" {
    const t = std.testing;
    const Fixture = struct {
        ready: bool = false,
        layout: u64 = 1,
        ended: bool = false,
        fn from(raw: *anyopaque) *@This() {
            return @ptrCast(@alignCast(raw));
        }
        fn lock(_: *anyopaque) bool {
            return false;
        }
        fn epoch(_: *anyopaque) !u64 {
            return 3;
        }
        fn generation(raw: *anyopaque) !u64 {
            return from(raw).layout;
        }
        fn matches(_: *anyopaque, _: protocol.WaitCondition) bool {
            return false;
        }
        fn motion(_: *anyopaque, _: u64, _: std.mem.Allocator, _: protocol.Action) !protocol.Response {
            return error.Unsupported;
        }
        fn widget(raw: *anyopaque, condition: protocol.WaitCondition) !bool {
            if (condition != .widget_state) return error.Unsupported;
            const args = condition.widget_state;
            if (!std.mem.eql(u8, args.path, "start_menu/item")) return error.Unsupported;
            try t.expectEqualStrings("label", args.field);
            try t.expectEqualStrings("ready", args.equals.string);
            return from(raw).ready;
        }
        fn gone(raw: *anyopaque, _: u64) void {
            from(raw).ended = true;
        }
    };
    var fixture: Fixture = .{};
    const loop = try wl.EventLoop.create();
    defer loop.destroy();
    var server: Server = undefined;
    server.loop = loop;
    server.clients = .empty;
    defer server.clients.deinit(a);
    server.pending = 0;
    server.frame_pending = 0;
    server.wait_note = null;
    server.port.context = &fixture;
    server.port.locked = Fixture.lock;
    server.port.gone = Fixture.gone;
    server.port.test_motion = null;
    server.port.window = null;
    server.port.test_capture_close = null;
    server.port.test_button_close = null;
    server.port.test_key_close = null;
    server.port.observer = .{ .epoch = Fixture.epoch, .frame_layout = Fixture.generation, .matches = Fixture.matches, .widget_wait = Fixture.widget };
    var pipes: [2]c_int = undefined;
    try t.expect(std.c.pipe2(&pipes, .{ .CLOEXEC = true, .NONBLOCK = true }) == 0);
    defer socket.closeFd(pipes[1]);
    const client = try a.create(Client);
    client.* = .{ .server = &server, .id = 7, .fd = pipes[0], .sandbox = null, .source = undefined };
    client.source = try loop.addFd(*Client, client.fd, .{ .readable = true }, Client.ready, client);
    try server.clients.append(a, client);
    defer if (!fixture.ended) client.destroy();

    var path = "start_menu/item".*;
    var field = "label".*;
    var equals = "ready".*;
    const params: protocol.WaitForParams = .{ .condition = .{ .widget_state = .{ .path = &path, .field = &field, .equals = .{ .string = &equals } } } };
    try t.expectError(error.Unsupported, Wait.begin(client, null, params));
    server.port.test_motion = Fixture.motion;
    client.sandbox = .{};
    try t.expectError(error.PermissionDenied, Wait.begin(client, null, params));
    client.sandbox = null;
    try t.expectError(error.Unsupported, Wait.begin(client, null, .{ .condition = .{ .widget_present = .{ .path = "window/5" } } }));
    try t.expect(try Wait.begin(client, .{ .integer = 9 }, params) == null);
    try t.expectError(error.Busy, Wait.begin(client, null, params));
    @memset(&path, 'x');
    @memset(&field, 'x');
    @memset(&equals, 'x');
    server.windowsChanged();
    try loop.dispatch(0);
    try t.expect(server.pending == 1 and client.output.items.len == 0);
    fixture.ready = true;
    server.windowsChanged();
    try loop.dispatch(0);
    try t.expect(server.pending == 0);
    try t.expect(std.mem.indexOf(u8, client.output.items, "widget_state") != null);
    // A changed output layout revokes even an already queued response.
    fixture.layout += 1;
    try t.expect(!client.validReply());
}
