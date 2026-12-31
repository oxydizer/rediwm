//! The IPC socket of the native desktop: IPC v1 as `server.zig` speaks it, for
//! Settings, desktop snapshots and semantic actions. Missing commands are refused by name,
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
const streams = @import("native_events.zig");
pub const socket = @import("socket.zig");
const log = std.log.scoped(.ipc);
const c = std.posix.system;
const a = std.heap.c_allocator;
const Server = @This();

const max_clients = 32;
pub const max_request = 64 * 1024;
pub const max_backlog = 512 * 1024;
pub const max_capture_inline = max_backlog - 16 * 1024;

const drag_sequence = @import("native_drag_sequence.zig");
pub const DragPort = struct {
    prepare: *const fn (*anyopaque, u64, @FieldType(protocol.Action, "drag")) anyerror!drag_sequence.Plan,
    step: *const fn (*anyopaque, u64, drag_sequence.Plan, u8) anyerror!void,
    cancel: *const fn (*anyopaque, u64) void,
};

pub const Port = struct {
    context: *anyopaque,
    observer: ?Observer = null,
    desktop_events: bool = false,
    managed_seat: bool = false,
    can_restart: bool = false,
    xwayland: bool = false,
    session_action: ?*const fn (*anyopaque, Caller, std.mem.Allocator, protocol.Action) anyerror!?protocol.Response = null,
    storage: ?*const fn (*anyopaque, Caller, []const u8, bool) anyerror!void = null,
    // Read-only inspection of a verified simulated seat. No input or pixel access.
    fixture_reads: ?*const fn (*anyopaque) bool = null,
    // Normal semantic window commands, distinct from simulated input.
    service_query: ?*const fn (*anyopaque, std.mem.Allocator, protocol.Request) anyerror!protocol.Response = null,
    service_action: ?*const fn (*anyopaque, std.mem.Allocator, protocol.Action) anyerror!protocol.Response = null,
    window_action: ?*const fn (*anyopaque, std.mem.Allocator, protocol.Action) anyerror!protocol.Response = null,
    window_zoom_available: ?*const fn (*anyopaque) bool = null,
    canvas_available: ?*const fn (*anyopaque) bool = null,
    shell_action: ?*const fn (*anyopaque, Caller, protocol.Action) anyerror!?void = null,
    // Dedicated simulated-input host, never enabled in a regular binary.
    test_gestures: ?struct {
        available: *const fn (*anyopaque) bool,
        dispatch: *const fn (*anyopaque, u64, protocol.Action) anyerror!protocol.Response,
        close: *const fn (*anyopaque, u64) void,
    } = null,
    test_motion: ?*const fn (*anyopaque, u64, std.mem.Allocator, protocol.Action) anyerror!protocol.Response = null,
    // Read only the private fixture seat and this caller's owned held leases.
    test_input_state: ?*const fn (*anyopaque, u64, std.mem.Allocator) anyerror!protocol.Response = null,
    test_capture: ?*const fn (*anyopaque, Caller, protocol.ScreenshotParams) anyerror!void = null,
    test_sample: ?*const fn (*anyopaque, std.mem.Allocator, protocol.SamplePixelsParams) anyerror!protocol.Response = null,
    test_capture_close: ?*const fn (*anyopaque, u64) void = null,
    // Synchronous fixture metadata. Never installed on a production port.
    test_dump: ?*const fn (*anyopaque, protocol.Action) anyerror!protocol.Response = null,
    test_key: ?*const fn (*anyopaque, u64, @FieldType(protocol.Action, "key")) anyerror!protocol.Response = null,
    test_key_close: ?*const fn (*anyopaque, u64) void = null,
    test_click: ?*const fn (*anyopaque, u64, u32) anyerror!protocol.Response = null,
    test_button: ?*const fn (*anyopaque, u64, @FieldType(protocol.Action, "pointer_button")) anyerror!protocol.Response = null,
    test_button_close: ?*const fn (*anyopaque, u64) void = null,
    test_drag: ?DragPort = null,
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
    /// Null: `reply` follows.
    action: *const fn (*anyopaque, Caller, settings.Action) anyerror!?void,
    spawn: *const fn (*anyopaque, []const []const u8) anyerror!void,
    open_menu: *const fn (*anyopaque, ?u64, bool) anyerror!void,
    /// The connection ended, and with it whatever it was previewing.
    gone: *const fn (*anyopaque, u64) void,
};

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

inspection: ?*@import("../native_client_inspection.zig") = null,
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
window_note: ?*wl.EventSource = null,
wait_note: ?*wl.EventSource = null,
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
    self.window_note = null;
    self.note = null;
    self.source.remove();
    while (self.clients.items.len > 0) self.clients.items[0].destroy();
    if (self.inspection) |manager| manager.destroy();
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
    if (self.inspection) |manager| manager.changed();
    // Even a complete lock/unlock between writable notifications revokes
    // the remainder of a queued snapshot. Never splice a truncated JSON line.
    for (self.clients.items) |client| {
        if (!client.snapshot and client.stream == null and client.process_job == null and !client.config_subscribed) continue;
        if (self.port.locked(self.port.context)) client.revoked = true;
        if (client.sandbox) |peer| if (!self.port.allowed(self.port.context, peer)) { client.revoked = true; };
    }
    self.queueWindowEvents();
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
    const client = self.find(caller.client) orelse return;
    const locked = self.port.locked(self.port.context);
    const response: protocol.Response = if (locked) .{ .err = "SessionLocked" } else if (result) |_| .{ .ok = .handled } else |err| .{ .err = @errorName(err) };
    protocol.stringifyResponseWithId(caller.request, response, client.writer()) catch return client.destroy();
    client.interest();
}

/// The inspection manager has rechecked the mapping and authority. Fence
/// queued bytes through the same epoch and layout checks as private pixels.
pub fn replyInspection(self: *Server, caller: Caller, epoch: u64, layout: u64, response: protocol.Response) void {
    const client = self.find(caller.client) orelse return;
    if (client.closing or client.sandbox != null) return;
    if (client.revoked or !client.validReply()) return client.destroy();
    if (response == .ok) {
        client.snapshot = true;
        client.wait_epoch = epoch;
        client.wait_layout = layout;
    }
    client.queueReply(caller.request, response);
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
    } else if (answer == .ok and answer.ok == .sample_pixels) {
        const size = answer.ok.sample_pixels.pixels.len *| 11 +| 512;
        if (size > max_capture_inline or client.output.items.len > max_capture_inline - size) {
            response = .{ .err = "CaptureTooLarge" };
        } else {
            client.snapshot = true;
            client.wait_epoch = epoch;
            client.wait_layout = layout;
        }
    }
    client.queueReply(caller.request, response);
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

const native_client = @import("native_client.zig");
pub const Client = native_client.Client;

test {
    _ = @import("native_server_tests.zig");
}

// Leave optional adapters disabled unless a test installs them explicitly.
const test_port: Port = .{
    .context = undefined,
    .locked = undefined,
    .allowed = undefined,
    .query = undefined,
    .state = undefined,
    .action = undefined,
    .spawn = undefined,
    .open_menu = undefined,
    .gone = undefined,
};

pub const test_server: Server = .{
    .port = test_port,
    .loop = undefined,
    .fd = -1,
    .path = "",
    .source = undefined,
    .session_id = @splat('0'),
};

// Desktop subscriptions are independent of the private automation observer.
// Query at idle, after map/unmap and focus changes have finished dispatching.
fn queueWindowEvents(self: *Server) void {
    for (self.clients.items) |client| {
        if (client.stream != null) break;
    } else return;
    if (self.port.locked(self.port.context)) {
        for (self.clients.items) |client| if (client.stream != null) {
            client.revoked = true;
        };
    }
    if (self.window_note == null) self.window_note = self.loop.addIdle(*Server, tellWindows, self) catch null;
}

fn tellWindows(self: *Server) void {
    self.window_note = null;
    const locked = self.port.locked(self.port.context);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    // A lock transition revokes the entire window stream, including a queued
    // event for a slow reader. The peer must reconnect for a fresh snapshot.
    const result: ?protocol.Response = if (locked) null else self.port.query(self.port.context, arena.allocator(), .windows) catch null;
    var i = self.clients.items.len;
    while (i > 0) {
        i -= 1;
        const client = self.clients.items[i];
        const stream = if (client.stream) |*active| active else continue;
        const permitted = if (client.sandbox) |peer| self.port.allowed(self.port.context, peer) else true;
        if (locked or client.revoked or !permitted or result == null or result.? != .ok or result.?.ok != .windows) {
            client.destroy();
            continue;
        }
        const wins = result.?.ok.windows;
        const focus = for (wins) |win| {
            if (win.is_focused) break win.id;
        } else null;
        const before = client.output.items.len;
        stream.publish(a, wins, focus, &self.seq, &self.session_id, client.writer()) catch {
            client.destroy();
            continue;
        };
        if (client.output.items.len > max_backlog) {
            client.destroy();
            continue;
        }
        if (client.output.items.len != before) {
            client.snapshot = true;
            client.interest();
        }
    }
}

// Window observation is ordinary IPC. Pixel/presentation proof is still
// private qualification only. One deadline per request, no tick or repaint.
// Window removal signals before clearing map_id, so read after dispatch.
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
    if (self.inspection) |manager| manager.changed();
    self.queueWindowEvents();
    self.observationsChanged();
}

/// Shell changes can satisfy a wait without publishing window-list events.
pub fn shellChanged(self: *Server) void {
    if (self.pending != 0) self.observationsChanged();
}

fn observationsChanged(self: *Server) void {
    if (self.port.observer == null) return;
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

const native_wait = @import("native_wait.zig");
pub const Drag = native_wait.Drag;
pub const Wait = native_wait.Wait;

test {
    _ = @import("native_input_tests.zig");
}

test {
    _ = @import("native_action_tests.zig");
}

test {
    _ = streams;
}
