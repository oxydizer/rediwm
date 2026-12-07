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
        if (self.fallback_source) |source| source.remove();
        if (self.fallback_fd >= 0) _ = c.close(self.fallback_fd);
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
        if (self.timer.?.timerUpdate(@intCast(delay))) |_| {
            return true;
        } else |err| {
            std.log.scoped(.media_lifecycle).warn("reconnect timer failed, using timerfd: {}", .{err});
        }
        const spec: TimerSpec = .{
            .interval = .{ .sec = 0, .nsec = 0 },
            .value = .{ .sec = @intCast(delay / 1000), .nsec = @intCast((delay % 1000) * 1000000) },
        };
        if (timerfd_settime(self.fallback_fd, 0, &spec, null) == 0) return true;
        self.deadline = null;
        self.degraded = true;
        std.log.scoped(.media_lifecycle).err("media reconnect unavailable: both schedulers failed", .{});
        return false;
    }

    fn retry(self: *Lifecycle) void {
        if (self.stopped or self.degraded or self.deadline != null) return;
        if (self.schedule(self.delay_ms)) self.delay_ms = @min(self.delay_ms * 2, 8000);
    }

    fn onFallback(fd: c_int, _: wl.EventLoop.FdMask, self: *Lifecycle) c_int {
        var expirations: u64 = 0;
        if (c.read(fd, &expirations, @sizeOf(u64)) != @sizeOf(u64)) return 0;
        return onTimer(self);
    }

    fn onTimer(self: *Lifecycle) c_int {
        if (self.stopped or self.degraded) return 0;
        const deadline = self.deadline orelse return 0;
        if (nowMs() < deadline) return 0;
        self.deadline = null;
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
