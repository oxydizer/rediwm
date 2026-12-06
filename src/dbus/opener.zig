//! Asynchronous ordered address fallback and authenticated connection adoption.
const std = @import("std");
const wl = @import("wayland").server.wl;
const Connection = @import("connection.zig").Connection;
const address = @import("address.zig");
const Driver = @import("auth_driver.zig").Driver;

pub const Opener = struct {
    driver: Driver = .{},
    allocator: std.mem.Allocator = undefined,
    loop: *wl.EventLoop = undefined,
    addresses: ?[]u8 = null,
    iterator: address.Iterator = .{ .remaining = "" },
    receive_fds: bool = false,
    context: ?*anyopaque = null,
    callback: ?Completion = null,
    last_error: anyerror = error.NoSupportedAddress,

    pub const Completion = *const fn (?*anyopaque, anyerror!*Connection) void;

    /// Stable storage is required until completion or cancellation.
    /// Submission errors never invoke completion. Hello is explicit.
    pub fn start(self: *Opener, allocator: std.mem.Allocator, loop: *wl.EventLoop, addresses: []const u8, receive_fds: bool, context: ?*anyopaque, callback: Completion) !void {
        if (self.callback != null) return error.AlreadyStarted;
        // Bound parsing and immediate failed connects in a single dispatch.
        if (addresses.len > 4096 or std.mem.count(u8, addresses, ";") >= 16) return error.TooManyAddresses;
        const owned = try allocator.dupe(u8, addresses);
        self.* = .{ .allocator = allocator, .loop = loop, .addresses = owned, .iterator = .{ .remaining = owned }, .receive_fds = receive_fds, .context = context, .callback = callback };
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
        self.finish(Connection.adoptAuthenticated(self.allocator, self.loop, fd, self.receive_fds));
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
