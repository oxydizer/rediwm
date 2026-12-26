//! Asynchronous ordered address fallback and authenticated connection adoption.
const std = @import("std");
const wl = @import("wayland").server.wl;
const connection = @import("connection.zig");
const Connection = connection.Connection;
const address = @import("address.zig");
const Driver = @import("auth_driver.zig").Driver;

pub const Opener = struct {
    driver: Driver = .{},
    allocator: std.mem.Allocator = undefined,
    loop: *wl.EventLoop = undefined,
    addresses: ?[]u8 = null,
    iterator: address.Iterator = .{ .remaining = "" },
    receive_fds: bool = false,
    incoming_limit: usize = connection.session_incoming_limit,
    context: ?*anyopaque = null,
    callback: ?Completion = null,
    last_error: anyerror = error.NoSupportedAddress,

    pub const Completion = *const fn (?*anyopaque, anyerror!*Connection) void;

    /// Stable storage is required until completion or cancellation.
    /// Submission errors never invoke completion. Hello is explicit.
    pub fn start(self: *Opener, allocator: std.mem.Allocator, loop: *wl.EventLoop, addresses: []const u8, receive_fds: bool, context: ?*anyopaque, callback: Completion) !void {
        return self.startWithLimit(allocator, loop, addresses, receive_fds, context, callback, connection.session_incoming_limit);
    }

    /// Async system-bus clients use the same incoming bound as openSystem.
    pub fn startSystem(self: *Opener, allocator: std.mem.Allocator, loop: *wl.EventLoop, addresses: []const u8, receive_fds: bool, context: ?*anyopaque, callback: Completion) !void {
        return self.startWithLimit(allocator, loop, addresses, receive_fds, context, callback, connection.system_incoming_limit);
    }

    fn startWithLimit(self: *Opener, allocator: std.mem.Allocator, loop: *wl.EventLoop, addresses: []const u8, receive_fds: bool, context: ?*anyopaque, callback: Completion, incoming_limit: usize) !void {
        if (self.callback != null) return error.AlreadyStarted;
        // Bound parsing and immediate failed connects in a single dispatch.
        if (addresses.len > 4096 or std.mem.count(u8, addresses, ";") >= 16) return error.TooManyAddresses;
        const owned = try allocator.dupe(u8, addresses);
        self.* = .{ .allocator = allocator, .loop = loop, .addresses = owned, .iterator = .{ .remaining = owned }, .receive_fds = receive_fds, .incoming_limit = incoming_limit, .context = context, .callback = callback };
        errdefer self.cancel();
        try self.next();
    }

    fn next(self: *Opener) !void {
        while (try self.iterator.next()) |addr| {
            self.driver.start(self.loop, addr, self.receive_fds, self, authenticated) catch |err| {
                self.last_error = err;
                continue;
            };
            return;
        }
        return self.last_error;
    }

    pub fn cancel(self: *Opener) void {
        self.driver.cancel();
        if (self.addresses) |owned| self.allocator.free(owned);
        self.addresses = null;
        self.iterator = .{ .remaining = "" };
        self.callback = null;
        self.context = null;
    }

    fn finish(self: *Opener, result: anyerror!*Connection) void {
        const callback = self.callback.?;
        const context = self.context;
        self.cancel();
        callback(context, result);
        // The callback may free or reuse the opener.
    }

    fn authenticated(context: ?*anyopaque, result: anyerror!c_int) void {
        const self: *Opener = @ptrCast(@alignCast(context.?));
        const fd = result catch |err| {
            self.last_error = err;
            self.next() catch |next_err| self.finish(next_err);
            return;
        };
        const conn = Connection.adoptAuthenticated(self.allocator, self.loop, fd, self.receive_fds) catch |err| {
            self.finish(err);
            return;
        };
        conn.incoming_limit = self.incoming_limit;
        self.finish(conn);
    }
};

test "failed submission and cancellation release owned address storage" {
    const display = try wl.Server.create();
    defer display.destroy();
    const Fixture = struct {
        fn complete(_: ?*anyopaque, _: anyerror!*Connection) void {
            unreachable;
        }
    };
    var opener: Opener = .{};
    defer opener.cancel();
    try std.testing.expectError(error.ConnectFailed, opener.start(std.testing.allocator, display.getEventLoop(), "tcp:host=localhost;unix:path=/dev/null/not-a-socket", false, null, Fixture.complete));
    try std.testing.expect(opener.addresses == null and opener.callback == null);
    try std.testing.expectEqual(@as(c_int, -1), opener.driver.fd);
    opener.cancel();
}

test {
    _ = @import("auth_driver.zig");
}

test "ordered fallback adopts authenticated socket and cancellation is silent" {
    const c = std.posix.system;
    const display = try wl.Server.create();
    defer display.destroy();
    const loop = display.getEventLoop();
    const listener = c.socket(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC, 0);
    if (listener < 0) return error.SocketFailed;
    defer _ = c.close(listener);
    // Linux autobind assigns a unique abstract address.
    var socket: std.posix.sockaddr.un = .{ .family = std.posix.AF.UNIX, .path = @splat(0) };
    if (c.bind(listener, @ptrCast(&socket), @offsetOf(std.posix.sockaddr.un, "path")) != 0) return error.BindFailed;
    var len: std.posix.socklen_t = @sizeOf(@TypeOf(socket));
    if (c.getsockname(listener, @ptrCast(&socket), &len) != 0) return error.AddressFailed;
    if (c.listen(listener, 4) != 0) return error.ListenFailed;
    const name = socket.path[1 .. len - @offsetOf(std.posix.sockaddr.un, "path")];
    const addresses = try std.fmt.allocPrint(std.testing.allocator, "unix:path=/dev/null/not-a-socket;unix:abstract={s}", .{name});
    defer std.testing.allocator.free(addresses);
    const Fixture = struct {
        count: usize = 0,
        connection: ?*Connection = null,
        failure: ?anyerror = null,
        fn complete(context: ?*anyopaque, result: anyerror!*Connection) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.count += 1;
            if (result) |conn| self.connection = conn else |err| self.failure = err;
        }
    };
    var fixture: Fixture = .{};
    defer if (fixture.connection) |conn| conn.destroy();
    var opener: Opener = .{};
    defer opener.cancel();
    try opener.start(std.testing.allocator, loop, addresses, false, &fixture, Fixture.complete);
    const peer = c.accept(listener, null, null);
    if (peer < 0) return error.AcceptFailed;
    defer _ = c.close(peer);
    try loop.dispatch(0);
    var buf: [128]u8 = undefined;
    const n = c.recv(peer, &buf, buf.len, std.posix.MSG.DONTWAIT);
    try std.testing.expect(n > 0);
    try std.testing.expect(std.mem.startsWith(u8, buf[0..@intCast(n)], "\x00AUTH EXTERNAL "));
    const reply = "OK 0123456789abcdef0123456789abcdef\r\n";
    try std.testing.expectEqual(@as(isize, reply.len), c.write(peer, reply.ptr, reply.len));
    for (0..4) |_| {
        if (fixture.count != 0) break;
        try loop.dispatch(0);
    }
    try std.testing.expectEqual(@as(usize, 1), fixture.count);
    try std.testing.expect(fixture.failure == null);
    const conn = fixture.connection orelse return error.NoConnection;
    try std.testing.expect(!conn.closed and !conn.hello_sent);
    try std.testing.expectEqual(connection.session_incoming_limit, conn.incoming_limit);
    try std.testing.expect(opener.addresses == null and opener.driver.fd == -1);
    const begin_len = c.recv(peer, &buf, buf.len, std.posix.MSG.DONTWAIT);
    try std.testing.expect(begin_len > 0);
    try std.testing.expectEqualStrings("BEGIN\r\n", buf[0..@intCast(begin_len)]);
    try opener.start(std.testing.allocator, loop, addresses, false, &fixture, Fixture.complete);
    const canceled_peer = c.accept(listener, null, null);
    if (canceled_peer < 0) return error.AcceptFailed;
    defer _ = c.close(canceled_peer);
    opener.cancel();
    try loop.dispatch(0);
    try std.testing.expectEqual(@as(usize, 1), fixture.count);
    try std.testing.expectEqual(@as(isize, 0), c.recv(canceled_peer, &buf, buf.len, std.posix.MSG.DONTWAIT));
    try std.testing.expect(!conn.closed);
}

// Regression: a connected first address that rejects authentication must
// release its descriptor and advance to the next address asynchronously.
test "asynchronous authentication rejection falls back and completes once" {
    const c = std.posix.system;
    const display = try wl.Server.create();
    defer display.destroy();
    const loop = display.getEventLoop();
    const Fixture = struct {
        count: usize = 0,
        connection: ?*Connection = null,
        failure: ?anyerror = null,
        fn complete(context: ?*anyopaque, result: anyerror!*Connection) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.count += 1;
            if (result) |conn| self.connection = conn else |err| self.failure = err;
        }
    };
    const Listener = struct {
        fd: c_int,
        socket: std.posix.sockaddr.un,
        len: std.posix.socklen_t,
        fn init() !@This() {
            const fd = c.socket(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC, 0);
            if (fd < 0) return error.SocketFailed;
            errdefer _ = c.close(fd);
            var socket: std.posix.sockaddr.un = .{ .family = std.posix.AF.UNIX, .path = @splat(0) };
            if (c.bind(fd, @ptrCast(&socket), @offsetOf(std.posix.sockaddr.un, "path")) != 0) return error.BindFailed;
            var len: std.posix.socklen_t = @sizeOf(@TypeOf(socket));
            if (c.getsockname(fd, @ptrCast(&socket), &len) != 0) return error.AddressFailed;
            if (c.listen(fd, 4) != 0) return error.ListenFailed;
            return .{ .fd = fd, .socket = socket, .len = len };
        }
        fn address(self: *@This()) []const u8 {
            return self.socket.path[1 .. self.len - @offsetOf(std.posix.sockaddr.un, "path")];
        }
    };
    var first = try Listener.init();
    defer _ = c.close(first.fd);
    var second = try Listener.init();
    defer _ = c.close(second.fd);
    const addresses = try std.fmt.allocPrint(std.testing.allocator, "unix:abstract={s};unix:abstract={s}", .{ first.address(), second.address() });
    defer std.testing.allocator.free(addresses);
    var fixture: Fixture = .{};
    defer if (fixture.connection) |conn| conn.destroy();
    var opener: Opener = .{};
    defer opener.cancel();
    try opener.startSystem(std.testing.allocator, loop, addresses, false, &fixture, Fixture.complete);
    const rejected_peer = c.accept(first.fd, null, null);
    if (rejected_peer < 0) return error.AcceptFailed;
    defer _ = c.close(rejected_peer);
    try loop.dispatch(0);
    var buf: [128]u8 = undefined;
    try std.testing.expect(c.recv(rejected_peer, &buf, buf.len, std.posix.MSG.DONTWAIT) > 0);
    const rejection = "REJECTED EXTERNAL\r\n";
    try std.testing.expectEqual(@as(isize, rejection.len), c.write(rejected_peer, rejection.ptr, rejection.len));
    try loop.dispatch(0);
    try std.testing.expectEqual(@as(usize, 0), fixture.count);
    const accepted_peer = c.accept(second.fd, null, null);
    if (accepted_peer < 0) return error.AcceptFailed;
    defer _ = c.close(accepted_peer);
    try loop.dispatch(0);
    try std.testing.expect(c.recv(accepted_peer, &buf, buf.len, std.posix.MSG.DONTWAIT) > 0);
    const ok = "OK 0123456789abcdef0123456789abcdef\r\n";
    try std.testing.expectEqual(@as(isize, ok.len), c.write(accepted_peer, ok.ptr, ok.len));
    for (0..4) |_| {
        if (fixture.count > 0) break;
        try loop.dispatch(0);
    }
    try std.testing.expectEqual(@as(usize, 1), fixture.count);
    try std.testing.expect(fixture.failure == null and fixture.connection != null);
    try std.testing.expectEqual(connection.system_incoming_limit, fixture.connection.?.incoming_limit);
    try std.testing.expectEqual(@as(isize, 0), c.recv(rejected_peer, &buf, buf.len, std.posix.MSG.DONTWAIT));
    try loop.dispatch(0);
    try std.testing.expectEqual(@as(usize, 1), fixture.count);
}
