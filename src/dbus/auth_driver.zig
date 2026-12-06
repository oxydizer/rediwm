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
        if (mask.hangup or mask.@"error") return error.Disconnected;
        if (self.connecting) {
            if (!mask.writable) return false;
            var socket_error: c_int = 0;
            var len: std.posix.socklen_t = @sizeOf(c_int);
            if (c.getsockopt(self.fd, std.posix.SOL.SOCKET, std.posix.SO.ERROR, @ptrCast(&socket_error), &len) != 0 or socket_error != 0) return error.ConnectFailed;
            self.connecting = false;
        }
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
