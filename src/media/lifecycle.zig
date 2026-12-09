//! Event-loop-owned media lifecycle. No polling or background threads.
const std = @import("std");
const wl = @import("wayland").server.wl;
const media = @import("client.zig");
const c = std.posix.system;
const nowMs = @import("dbus").connection.nowMs;
const TimerSpec = extern struct { interval: c.timespec, value: c.timespec };
extern "c" fn timerfd_create(c_int, c_int) c_int;
extern "c" fn timerfd_settime(c_int, c_int, *const TimerSpec, ?*TimerSpec) c_int;
const Registry = @import("registry.zig").Registry;

pub const Lifecycle = struct {
    allocator: std.mem.Allocator,
    loop: *wl.EventLoop,
    addresses: []u8,
    timer: ?*wl.EventSource = null,
    fallback_fd: c_int = -1,
    fallback_source: ?*wl.EventSource = null,
    deadline: ?i64 = null,
    degraded: bool = false,
    startup: media.Startup = .{},
    client: ?*media.Client = null,
    serial: u64 = 0,
    delay_ms: u32 = 250,
    stopped: bool = false,
    context: ?*anyopaque,
    on_change: ?*const fn (?*anyopaque, *const Registry) void,

    pub fn create(allocator: std.mem.Allocator, loop: *wl.EventLoop, addresses: []const u8, context: ?*anyopaque, on_change: ?*const fn (?*anyopaque, *const Registry) void) !*Lifecycle {
        const self = try allocator.create(Lifecycle);
        errdefer allocator.destroy(self);
        const owned = try allocator.dupe(u8, addresses);
        errdefer allocator.free(owned);
        self.* = .{ .allocator = allocator, .loop = loop, .addresses = owned, .context = context, .on_change = on_change };
        self.timer = try loop.addTimer(*Lifecycle, onTimer, self);
        errdefer self.timer.?.remove();
        self.fallback_fd = timerfd_create(1, 0x800 | 0x80000); // CLOCK_MONOTONIC, NONBLOCK, CLOEXEC (Linux)
        if (self.fallback_fd < 0) return error.ReconnectTimerUnavailable;
        errdefer _ = c.close(self.fallback_fd);
        self.fallback_source = try loop.addFd(*Lifecycle, self.fallback_fd, .{ .readable = true }, onFallback, self);
        errdefer self.fallback_source.?.remove();
        if (!self.schedule(1)) return error.ReconnectTimerUnavailable;
        return self;
    }

    /// Call outside connection callbacks.
    pub fn destroy(self: *Lifecycle) void {
        self.stopped = true;
        self.startup.cancel();
        if (self.timer) |timer| timer.remove();
        self.retireFallback();
        if (self.client) |client| client.destroy();
        self.allocator.free(self.addresses);
        self.allocator.destroy(self);
    }

    pub fn active(self: *Lifecycle) ?*media.Client {
        const client = self.client orelse return null;
        return if (client.ready()) client else null;
    }

    fn schedule(self: *Lifecycle, delay: u32) bool {
        if (self.deadline != null) return true;
        self.deadline = nowMs() + @as(i64, delay);
        return self.armScheduled(delay, armPrimary, armFallback);
    }

    const Arm = *const fn (*Lifecycle, u32) bool;

    fn armPrimary(self: *Lifecycle, delay: u32) bool {
        const timer = self.timer orelse return false;
        timer.timerUpdate(@intCast(delay)) catch return false;
        return true;
    }

    fn armScheduled(self: *Lifecycle, delay: u32, primary: Arm, fallback: Arm) bool {
        if (primary(self, delay)) return true;
        if (fallback(self, delay)) return true;
        self.deadline = null;
        self.degraded = true;
        return false;
    }

    fn armFallback(self: *Lifecycle, delay: u32) bool {
        if (self.fallback_fd < 0) return false;
        std.log.scoped(.media_lifecycle).warn("reconnect timer failed, using timerfd", .{});
        const spec: TimerSpec = .{
            .interval = .{ .sec = 0, .nsec = 0 },
            .value = .{ .sec = @intCast(delay / 1000), .nsec = @intCast((delay % 1000) * 1000000) },
        };
        if (timerfd_settime(self.fallback_fd, 0, &spec, null) == 0) return true;
        std.log.scoped(.media_lifecycle).warn("media reconnect unavailable: both schedulers failed", .{});
        return false;
    }

    fn retry(self: *Lifecycle) void {
        if (self.stopped or self.degraded or self.deadline != null) return;
        if (self.schedule(self.delay_ms)) self.delay_ms = @min(self.delay_ms * 2, 8000);
    }

    fn retireFallback(self: *Lifecycle) void {
        if (self.fallback_source) |source| source.remove();
        self.fallback_source = null;
        if (self.fallback_fd >= 0) _ = c.close(self.fallback_fd);
        self.fallback_fd = -1;
    }

    fn fallbackFailed(self: *Lifecycle) void {
        self.retireFallback();
        const deadline = self.deadline orelse return;
        const remaining: u32 = @intCast(@max(1, deadline - nowMs()));
        if (self.armPrimary(remaining)) return;
        self.deadline = null;
        self.degraded = true;
        std.log.scoped(.media_lifecycle).warn("media reconnect unavailable: fallback read and primary scheduler failed", .{});
    }

    fn onFallback(fd: c_int, mask: wl.EventMask, self: *Lifecycle) c_int {
        if (self.stopped or fd != self.fallback_fd) return 0;
        if (mask.hangup or mask.@"error") {
            self.fallbackFailed();
            return 0;
        }
        if (!mask.readable) return 0;
        var expirations: u64 = 0;
        // Bound interrupted reads per dispatch. An unread expiration remains
        // readable and will be delivered again by the event loop.
        for (0..4) |_| {
            const n = c.read(fd, std.mem.asBytes(&expirations), @sizeOf(u64));
            if (n == @sizeOf(u64) and expirations != 0) return onTimer(self);
            if (n < 0) switch (std.posix.errno(n)) {
                .INTR => continue,
                .AGAIN => return 0,
                else => {},
            };
            self.fallbackFailed();
            return 0;
        }
        return 0;
    }

    fn claimDeadline(self: *Lifecycle, now: i64) bool {
        if (self.stopped or self.degraded) return false;
        const deadline = self.deadline orelse return false;
        if (now < deadline) return false;
        self.deadline = null;
        return true;
    }

    fn onTimer(self: *Lifecycle) c_int {
        if (!self.claimDeadline(nowMs())) return 0;
        if (self.startup.callback != null) return 0;
        if (self.client) |client| {
            if (!client.failed and !client.connection.closed) return 0;
            self.serial = client.registry.serial;
            self.client = null;
            client.destroy();
        }
        self.startup.startAddress(self.allocator, self.loop, self.addresses, self, changed, opened) catch {
            self.retry();
        };
        return 0;
    }

    fn opened(context: ?*anyopaque, result: anyerror!*media.Client) void {
        const self: *Lifecycle = @ptrCast(@alignCast(context.?));
        const client = result catch {
            self.retry();
            return;
        };
        client.registry.serial = self.serial;
        self.client = client;
    }

    fn changed(context: ?*anyopaque, registry: *const Registry) void {
        const self: *Lifecycle = @ptrCast(@alignCast(context.?));
        if (self.stopped) return;
        if (self.client) |client| {
            if (client.failed or client.connection.closed) {
                self.retry();
            } else if (client.ready()) {
                self.delay_ms = 250;
            }
        }
        if (self.on_change) |callback| callback(self.context, registry);
    }
};

test "reconnect fallback and duplicate deadline delivery" {
    const Fixture = struct {
        fn fail(_: *Lifecycle, _: u32) bool { return false; }
        fn succeed(_: *Lifecycle, _: u32) bool { return true; }
        fn unexpected(_: *Lifecycle, _: u32) bool { unreachable; }
    };
    var lifecycle: Lifecycle = .{
        .allocator = std.testing.allocator, .loop = undefined,
        .addresses = undefined, .context = null, .on_change = null,
    };
    lifecycle.deadline = 250;
    try std.testing.expect(lifecycle.armScheduled(250, Fixture.fail, Fixture.succeed));
    try std.testing.expect(!lifecycle.degraded);
    try std.testing.expect(!lifecycle.claimDeadline(249));
    try std.testing.expect(lifecycle.claimDeadline(250));
    try std.testing.expect(!lifecycle.claimDeadline(250));
    lifecycle.deadline = 500;
    try std.testing.expect(lifecycle.armScheduled(250, Fixture.succeed, Fixture.unexpected));
    try std.testing.expect(lifecycle.claimDeadline(500));
    lifecycle.deadline = 750;
    try std.testing.expect(!lifecycle.armScheduled(250, Fixture.fail, Fixture.fail));
    try std.testing.expect(lifecycle.degraded);
    try std.testing.expect(lifecycle.deadline == null);
    try std.testing.expect(!lifecycle.claimDeadline(750));
    lifecycle.retry();
    try std.testing.expect(lifecycle.deadline == null);
}

test "real timerfd dispatch and retirement" {
    const display = try wl.Server.create();
    defer display.destroy();
    const loop = display.getEventLoop();
    const lifecycle = try Lifecycle.create(std.testing.allocator, loop, "", null, null);
    var owned = true;
    defer if (owned) lifecycle.destroy();
    // Force the actual fallback path, without relying on a failing kernel.
    lifecycle.timer.?.remove();
    lifecycle.timer = null;
    lifecycle.deadline = null;
    try std.testing.expect(lifecycle.schedule(1));
    // Prevent startup from obscuring deadline consumption: the empty address
    // fails startup and schedules another retry. Observe that transition.
    for (0..20) |_| {
        if (lifecycle.delay_ms > 250) break;
        try loop.dispatch(20);
    }
    try std.testing.expect(lifecycle.delay_ms > 250);
    try std.testing.expect(lifecycle.deadline != null);
    const fd = lifecycle.fallback_fd;
    // An armed source must be removed before the fd is closed.
    lifecycle.destroy();
    owned = false;
    try std.testing.expectEqual(@as(c_int, -1), c.fcntl(fd, std.posix.F.GETFD));
    try loop.dispatch(0);
}

test "fallback stale readiness and permanent failure" {
    const display = try wl.Server.create();
    defer display.destroy();
    const loop = display.getEventLoop();
    const lifecycle = try Lifecycle.create(std.testing.allocator, loop, "", null, null);
    defer lifecycle.destroy();
    const deadline = lifecycle.deadline;
    const fd = lifecycle.fallback_fd;
    _ = Lifecycle.onFallback(fd, .{ .readable = true }, lifecycle);
    try std.testing.expectEqual(deadline, lifecycle.deadline);
    try std.testing.expectEqual(fd, lifecycle.fallback_fd);
    // Simulate a terminal event. The still-available primary owns recovery.
    _ = Lifecycle.onFallback(fd, .{ .hangup = true }, lifecycle);
    try std.testing.expect(lifecycle.fallback_source == null);
    try std.testing.expectEqual(@as(c_int, -1), lifecycle.fallback_fd);
    try std.testing.expectEqual(deadline, lifecycle.deadline);
    try std.testing.expect(!lifecycle.degraded);
}
