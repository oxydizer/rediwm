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

pub const Port = struct {
    context: *anyopaque,
    observer: ?Observer = null,
    locked: *const fn (*anyopaque) bool,
    /// `[[sandbox_allow]]` grants this sandboxed caller the ipc group.
    allowed: *const fn (*anyopaque, socket.SandboxCaller) bool,
    query: *const fn (*anyopaque, std.mem.Allocator, protocol.Request) anyerror!protocol.Response,
    state: *const fn (*anyopaque, std.mem.Allocator) anyerror!settings.State,
    /// Null: `reply` follows.
    action: *const fn (*anyopaque, Caller, settings.Action) anyerror!?void,
    spawn: *const fn (*anyopaque, []const []const u8) anyerror!void,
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
pending: usize = 0,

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
    self.note = null;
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
    if (self.port.locked(self.port.context)) {
        for (self.clients.items) |client| {
            if (client.snapshot) client.revoked = true;
        }
    }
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

/// The answer to an action that returned null.
pub fn reply(self: *Server, caller: Caller, result: anyerror!void) void {
    const client = self.find(caller.client) orelse return;
    const locked = self.port.locked(self.port.context);
    const response: protocol.Response = if (locked) .{ .err = "SessionLocked" } else if (result) |_| .{ .ok = .handled } else |err| .{ .err = @errorName(err) };
    protocol.stringifyResponseWithId(caller.request, response, client.writer()) catch return client.destroy();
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
    snapshot: bool = false,
    revoked: bool = false,
    closing: bool = false,
    waits: [16]?*Wait = @splat(null),
    wait_epoch: ?u64 = null,

    fn validReply(self: *Client) bool {
        const expected = self.wait_epoch orelse return true;
        const port = &self.server.port;
        const observer = port.observer orelse return false;
        return !port.locked(port.context) and (observer.epoch(port.context) catch return false) == expected;
    }

    fn cancelWaits(self: *Client) void {
        for (self.waits) |slot| if (slot) |wait| wait.cancel();
    }

    fn destroy(self: *Client) void {
        const server = self.server;
        for (server.clients.items, 0..) |item, i| if (item == self) {
            _ = server.clients.orderedRemove(i);
            break;
        };
        self.cancelWaits();
        self.source.remove();
        socket.closeFd(self.fd);
        self.input.deinit(a);
        self.output.deinit(a);
        if (self.sandbox) |found| if (found.app_id) |id| a.free(id);
        const id = self.id;
        a.destroy(self);
        server.port.gone(server.port.context, id);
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
        if (self.closing) self.cancelWaits();
        if (mask.writable) try self.flush();
        if (self.closing and self.output.items.len == 0) return error.Closed;
        if (self.output.items.len > max_backlog) return error.SlowReader;
    }

    fn flush(self: *Client) !void {
        if (self.output.items.len == 0) return;
        // A slow peer must not drain queued window metadata after locking.
        if (!self.validReply() or self.revoked or (self.snapshot and self.server.port.locked(self.server.port.context))) return error.Closed;
        const sent = c.send(self.fd, self.output.items.ptr, self.output.items.len, std.posix.MSG.NOSIGNAL);
        if (sent < 0) return switch (std.posix.errno(sent)) {
            .AGAIN, .INTR => {},
            else => error.Closed,
        };
        self.output.replaceRangeAssumeCapacity(0, @intCast(sent), &.{});
        if (self.output.items.len == 0) {
            self.snapshot = false;
            self.wait_epoch = null;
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

    fn answer(self: *Client, arena: std.mem.Allocator, id: ?protocol.RequestId, request: protocol.Request) !?protocol.Response {
        const port = &self.server.port;
        if (port.locked(port.context)) return error.SessionLocked;
        switch (request) {
            .version, .windows, .focused_window, .outputs, .workspaces, .get_state => {
                if (self.sandbox) |peer| if (!port.allowed(port.context, peer)) return error.PermissionDenied;
                const response = try port.query(port.context, arena, request);
                self.snapshot = true;
                return response;
            },
            .get_settings_state => return .{ .ok = .{ .settings_state = try port.state(port.context, arena) } },
            .event_stream_filtered => |filter| {
                const events = filter.events orelse return error.Unsupported;
                if (events.len == 0) return error.Unsupported;
                for (events) |name| if (!std.mem.eql(u8, name, "settings_changed")) return error.Unsupported;
                self.subscribed = true;
            },
            .action => |action| switch (action) {
                .wait_for => |params| return Wait.begin(self, id, params),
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

const TestView = struct {
    const sample: protocol.WindowData = .{ .id = 42, .app_id = "sample.app", .title = "Sample", .is_focused = true, .is_minimized = false, .is_maximized = false, .x = -10, .y = 0, .width = 20, .height = 15 };

    fn query(_: *anyopaque, arena: std.mem.Allocator, request: protocol.Request) anyerror!protocol.Response {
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
    try std.testing.expectError(error.Unsupported, client.answer(arena.allocator(), null, .event_stream));
    client.sandbox = .{};
    try client.handle(arena.allocator(), request);
    try std.testing.expectEqualStrings("{\"id\":3,\"Err\":\"PermissionDenied\"}\n", client.output.items);
    client.sandbox = null;
    try client.handle(arena.allocator(), request);
    try std.testing.expect(std.mem.indexOf(u8, client.output.items, "sample.app") != null);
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
};

pub fn windowsChanged(self: *Server) void {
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

    fn success(condition: protocol.WaitCondition, elapsed: u64) protocol.Response {
        return .{ .ok = .{ .wait_for = .{ .condition = @tagName(condition), .elapsed_ms = elapsed } } };
    }

    fn begin(client: *Client, id: ?protocol.RequestId, params: protocol.WaitForParams) !?protocol.Response {
        const server = client.server;
        const observer = server.port.observer orelse return error.Unsupported;
        if (client.sandbox != null) return error.PermissionDenied;
        const epoch = try observer.epoch(server.port.context);
        var condition = params.condition;
        switch (condition) {
            .window_mapped, .window_closed, .window_focused => {},
            else => return error.Unsupported,
        }
        const start = nowMs();
        if (observer.matches(server.port.context, condition)) {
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
        const wait = try a.create(Wait);
        errdefer a.destroy(wait);
        const timer = try server.loop.addTimer(*Wait, expired, wait);
        errdefer timer.remove();
        const deadline = start + @as(i64, @intCast(params.timeout_ms));
        try timer.timerUpdate(@intCast(@max(1, deadline - nowMs())));
        wait.* = .{ .client = client, .slot = slot, .epoch = epoch, .start = start, .deadline = deadline, .condition = condition, .id = owned, .arena = arena, .timer = timer };
        client.waits[slot] = wait;
        server.pending += 1;
        return null;
    }

    fn authorized(self: *Wait) !void {
        const port = &self.client.server.port;
        if (port.locked(port.context)) return error.SessionLocked;
        const observer = port.observer orelse return error.Unsupported;
        if (try observer.epoch(port.context) != self.epoch) return error.Unavailable;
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
        const matched = port.observer.?.matches(port.context, self.condition);
        const now = nowMs();
        if (now >= self.deadline) {
            var buf: [256]u8 = undefined;
            const diagnostic = @import("protocol_wait.zig").windowTimeout(self.condition, @intCast(self.deadline - self.start), &buf);
            return self.finish(.{ .err = diagnostic });
        }
        if (matched) {
            self.client.wait_epoch = self.epoch;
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
        self.timer.remove();
        self.arena.deinit();
        a.destroy(self);
    }
};

test "native read IPC window waits own envelopes, timeout, revoke and disconnect" {
    const t = std.testing;
    const Fixture = struct {
        mapped: bool = false,
        locked: bool = false,
        generation: u64 = 1,
        ended: bool = false,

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
            return from(ptr).mapped and std.mem.eql(u8, condition.window_mapped.app_id.?, "sample.app");
        }
        fn gone(ptr: *anyopaque, _: u64) void {
            from(ptr).ended = true;
        }
    };
    var fixture = Fixture{};
    const loop = try wl.EventLoop.create();
    defer loop.destroy();
    var server: Server = undefined;
    server.loop = loop;
    server.clients = .empty;
    defer server.clients.deinit(a);
    server.pending = 0;
    server.wait_note = null;
    server.port.context = &fixture;
    server.port.locked = Fixture.lock;
    server.port.gone = Fixture.gone;
    server.port.observer = null;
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
