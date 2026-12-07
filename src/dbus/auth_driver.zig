//! One nonblocking Unix socket authentication attempt. The caller owns this
//! object until completion or cancellation. Completion transfers the fd on
//! success; failure and cancellation close it. No callback on cancellation.
const std = @import("std");
const wl = @import("wayland").server.wl;
const c = std.posix.system;
const Address = @import("address.zig").Address;
const Auth = @import("auth.zig").Auth;
const nowMs = @import("platform").clock.monotonicMs;

pub const Driver = struct {
    fd: c_int = -1,
    source: ?*wl.EventSource = null,
    timer: ?*wl.EventSource = null,
    auth: Auth = undefined,
    connecting: bool = false,
    deadline: i64 = 0,
    context: ?*anyopaque = null,
    callback: ?Completion = null,

    pub const Completion = *const fn (?*anyopaque, anyerror!c_int) void;

    /// The object must remain at a stable address until completion.
    /// Submission errors are synchronous and do not invoke completion.
    pub fn start(self: *Driver, loop: *wl.EventLoop, addr: Address, receive_fds: bool, context: ?*anyopaque, callback: Completion) !void {
        if (self.fd >= 0) return error.AlreadyStarted;
        const fd = c.socket(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC, 0);
        if (fd < 0) return error.SocketFailed;
        self.* = .{ .fd = fd, .auth = Auth.init(c.getuid(), addr.guid, receive_fds), .deadline = nowMs() + 2000, .context = context, .callback = callback };
        errdefer self.cancel();
        const result = c.connect(fd, @ptrCast(&addr.socket), addr.len);
        if (result < 0) {
            switch (std.posix.errno(result)) {
                .INPROGRESS, .INTR => self.connecting = true,
                // AF_UNIX EAGAIN means the listener backlog is full, not
                // that an asynchronous connection is in progress.
                else => return error.ConnectFailed,
            }
        }
        self.source = try loop.addFd(*Driver, fd, .{ .writable = true }, onFd, self);
        self.timer = try loop.addTimer(*Driver, onTimer, self);
        try self.timer.?.timerUpdate(@intCast(@max(1, self.deadline - nowMs())));
    }

    fn detach(self: *Driver) void {
        if (self.source) |source| source.remove();
        if (self.timer) |timer| timer.remove();
        self.source = null;
        self.timer = null;
    }

    pub fn cancel(self: *Driver) void {
        self.detach();
        if (self.fd >= 0) _ = c.close(self.fd);
        self.fd = -1;
        self.callback = null;
        self.context = null;
    }

    fn finish(self: *Driver, result: anyerror!void) void {
        const callback = self.callback orelse return;
        const context = self.context;
        const fd = self.fd;
        self.detach();
        self.fd = -1;
        self.callback = null;
        self.context = null;
        if (result) |_| {
            callback(context, fd);
        } else |err| {
            _ = c.close(fd);
            callback(context, err);
        }
        // Completion may free or reuse the driver. Do not access it again.
    }

    fn advance(self: *Driver, mask: wl.EventMask) !bool {
        if (nowMs() >= self.deadline) return error.AuthTimeout;
        if (self.connecting) {
            if (!mask.writable) return false;
            var socket_error: c_int = 0;
            var len: std.posix.socklen_t = @sizeOf(c_int);
            if (c.getsockopt(self.fd, std.posix.SOL.SOCKET, std.posix.SO.ERROR, @ptrCast(&socket_error), &len) != 0 or socket_error != 0) return error.ConnectFailed;
            self.connecting = false;
        }
        // Drain any final readable data before handling a peer hangup.
        if ((mask.hangup or mask.@"error") and !mask.readable and !mask.writable) return error.Disconnected;
        // Bound syscalls per dispatch, including interrupted calls.
        for (0..64) |_| {
            if (self.auth.state == .done) return true;
            if (self.auth.wantsRead()) {
                if (!mask.readable) break;
                // Do not read beyond the authentication response.
                var byte: [1]u8 = undefined;
                const got = c.read(self.fd, &byte, 1);
                if (got < 0) {
                    switch (std.posix.errno(got)) {
                        .INTR => continue,
                        .AGAIN => break,
                        else => return error.AuthFailed,
                    }
                }
                if (got == 0) return error.Disconnected;
                _ = try self.auth.received(&byte);
            } else {
                if (!mask.writable) break;
                const bytes = self.auth.pending();
                const sent = c.send(self.fd, bytes.ptr, bytes.len, std.posix.MSG.NOSIGNAL);
                if (sent < 0) {
                    switch (std.posix.errno(sent)) {
                        .INTR => continue,
                        .AGAIN => break,
                        else => return error.AuthFailed,
                    }
                }
                if (sent == 0) return error.Disconnected;
                try self.auth.written(@intCast(sent));
            }
        }
        if (self.auth.state == .done) return true;
        if (mask.hangup or mask.@"error") return error.Disconnected;
        try self.source.?.fdUpdate(.{ .readable = self.auth.wantsRead(), .writable = !self.auth.wantsRead() });
        return false;
    }

    fn onFd(_: c_int, mask: wl.EventMask, self: *Driver) c_int {
        const done = self.advance(mask) catch |err| {
            self.finish(err);
            return 0;
        };
        if (done) self.finish({});
        return 0;
    }

    fn onTimer(self: *Driver) c_int {
        self.finish(error.AuthTimeout);
        return 0;
    }
};

test "inactive cancellation is idempotent" {
    var driver: Driver = .{};
    driver.cancel();
    driver.cancel();
    try std.testing.expectEqual(@as(c_int, -1), driver.fd);
    try std.testing.expect(driver.source == null and driver.timer == null);
}

test "failed submission leaves no sources or callback" {
    const display = try wl.Server.create();
    defer display.destroy();
    const Fixture = struct {
        fn completed(_: ?*anyopaque, _: anyerror!c_int) void {
            unreachable;
        }
    };
    var driver: Driver = .{};
    defer driver.cancel();
    var addresses: @import("address.zig").Iterator = .{ .remaining = "unix:path=/dev/null/not-a-socket" };
    const addr = (try addresses.next()).?;
    try std.testing.expectError(error.ConnectFailed, driver.start(display.getEventLoop(), addr, false, null, Fixture.completed));
    try std.testing.expectEqual(@as(c_int, -1), driver.fd);
    try std.testing.expect(driver.source == null and driver.timer == null and driver.callback == null);
}

const ok_reply = "OK 0123456789abcdef0123456789abcdef\r\n";

const SocketFixture = struct {
    const Self = @This();
    driver: Driver = .{},
    fd: c_int = -1,
    completed: usize = 0,
    failure: ?anyerror = null,

    fn callback(owner: ?*anyopaque, result: anyerror!c_int) void {
        const self: *Self = @ptrCast(@alignCast(owner.?));
        self.completed += 1;
        if (result) |fd| self.fd = fd else |err| self.failure = err;
    }

    fn cleanup(self: *Self) void {
        self.driver.cancel();
        if (self.fd >= 0) _ = c.close(self.fd);
        self.fd = -1;
    }
};

fn socketPairFixture() ![2]c_int {
    var fds: [2]c_int = undefined;
    if (c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC, 0, &fds) != 0) return error.SocketFailed;
    return fds;
}

fn attachConnectedForTest(self: *Driver, loop: *wl.EventLoop, fd: c_int, fds: bool) !void {
    self.* = .{ .fd = fd, .auth = Auth.init(c.getuid(), null, fds), .deadline = nowMs() + 2000 };
    errdefer self.cancel();
    self.source = try loop.addFd(*Driver, fd, .{ .writable = true }, Driver.onFd, self);
    self.timer = try loop.addTimer(*Driver, Driver.onTimer, self);
    try self.timer.?.timerUpdate(2000);
}

test "live socket fragmented auth, readiness and exactly-once ownership" {
    const display = try wl.Server.create();
    defer display.destroy();
    const loop = display.getEventLoop();
    const pair = try socketPairFixture();
    defer _ = c.close(pair[1]);
    var fixture: SocketFixture = .{};
    defer fixture.cleanup();
    try attachConnectedForTest(&fixture.driver, loop, pair[0], false);
    fixture.driver.context = &fixture;
    fixture.driver.callback = SocketFixture.callback;
    try loop.dispatch(0);
    var auth_buf: [80]u8 = undefined;
    const auth_len = c.read(pair[1], &auth_buf, auth_buf.len);
    try std.testing.expect(auth_len > 0);
    try std.testing.expect(std.mem.startsWith(u8, auth_buf[0..@intCast(auth_len)], "\x00AUTH EXTERNAL "));
    try std.testing.expectEqual(@as(usize, 0), fixture.completed);
    for (ok_reply) |byte| {
        const written = c.write(pair[1], (&[_]u8{byte})[0..].ptr, 1);
        try std.testing.expectEqual(@as(isize, 1), written);
        try loop.dispatch(0);
    }
    // A readable event advances the state to send_begin. The writable
    // readiness notification that sends BEGIN arrives on the next dispatch.
    for (0..4) |_| {
        if (fixture.completed != 0) break;
        try loop.dispatch(0);
    }
    try std.testing.expectEqual(@as(usize, 1), fixture.completed);
    try std.testing.expect(fixture.failure == null);
    try std.testing.expect(fixture.fd >= 0);
    try std.testing.expectEqual(@as(c_int, -1), fixture.driver.fd);
    try std.testing.expect(fixture.driver.source == null and fixture.driver.timer == null);
    var begin_buf: [16]u8 = undefined;
    const n = c.read(pair[1], &begin_buf, begin_buf.len);
    try std.testing.expectEqualStrings("BEGIN\r\n", begin_buf[0..@intCast(n)]);
    try loop.dispatch(0);
    try std.testing.expectEqual(@as(usize, 1), fixture.completed);
}

test "live socket fd negotiation and final descriptor ownership" {
    const display = try wl.Server.create();
    defer display.destroy();
    const loop = display.getEventLoop();
    const pair = try socketPairFixture();
    defer _ = c.close(pair[1]);
    var fixture: SocketFixture = .{};
    defer fixture.cleanup();
    try attachConnectedForTest(&fixture.driver, loop, pair[0], true);
    fixture.driver.context = &fixture;
    fixture.driver.callback = SocketFixture.callback;
    try loop.dispatch(0);
    var buf: [80]u8 = undefined;
    _ = c.read(pair[1], &buf, buf.len);
    try std.testing.expectEqual(@as(isize, ok_reply.len), c.write(pair[1], ok_reply.ptr, ok_reply.len));
    try loop.dispatch(0);
    // Receiving OK changes readiness from readable to writable. Drain the
    // next event before checking the nonblocking peer socket.
    try loop.dispatch(0);
    const n = c.read(pair[1], &buf, buf.len);
    try std.testing.expect(n > 0);
    try std.testing.expectEqualStrings("NEGOTIATE_UNIX_FD\r\n", buf[0..@intCast(n)]);
    try std.testing.expectEqual(@as(usize, 0), fixture.completed);
    const agreement = "AGREE_UNIX_FD\r\n";
    try std.testing.expectEqual(@as(isize, agreement.len), c.write(pair[1], agreement.ptr, agreement.len));
    try loop.dispatch(0);
    try loop.dispatch(0);
    const begin_len = c.read(pair[1], &buf, buf.len);
    try std.testing.expect(begin_len > 0);
    try std.testing.expectEqualStrings("BEGIN\r\n", buf[0..@intCast(begin_len)]);
    try std.testing.expectEqual(@as(usize, 1), fixture.completed);
    try std.testing.expect(fixture.fd >= 0);
}

test "deadline timer completes exactly once and closes the socket" {
    const display = try wl.Server.create();
    defer display.destroy();
    const loop = display.getEventLoop();
    const pair = try socketPairFixture();
    defer _ = c.close(pair[1]);
    var fixture: SocketFixture = .{};
    defer fixture.cleanup();
    try attachConnectedForTest(&fixture.driver, loop, pair[0], false);
    fixture.driver.context = &fixture;
    fixture.driver.callback = SocketFixture.callback;
    fixture.driver.deadline = nowMs() - 1;
    try fixture.driver.timer.?.timerUpdate(1);
    try loop.dispatch(20);
    try std.testing.expectEqual(@as(usize, 1), fixture.completed);
    try std.testing.expectEqual(error.AuthTimeout, fixture.failure.?);
    try std.testing.expect(fixture.driver.source == null and fixture.driver.timer == null);
    try loop.dispatch(0);
    try std.testing.expectEqual(@as(usize, 1), fixture.completed);
}

test "cancellation removes sources without completion" {
    const display = try wl.Server.create();
    defer display.destroy();
    const loop = display.getEventLoop();
    const pair = try socketPairFixture();
    defer _ = c.close(pair[1]);
    var fixture: SocketFixture = .{};
    defer fixture.cleanup();
    try attachConnectedForTest(&fixture.driver, loop, pair[0], false);
    fixture.driver.context = &fixture;
    fixture.driver.callback = SocketFixture.callback;
    fixture.driver.cancel();
    fixture.driver.cancel();
    try loop.dispatch(0);
    try std.testing.expectEqual(@as(usize, 0), fixture.completed);
    try std.testing.expect(fixture.driver.source == null and fixture.driver.timer == null);
}
