//! Event-loop-owned media lifecycle. No polling or background threads.
const std = @import("std");
const wl = @import("wayland").server.wl;
const media = @import("client.zig");
const Registry = @import("registry.zig").Registry;

pub const Lifecycle = struct {
    allocator: std.mem.Allocator,
    loop: *wl.EventLoop,
    addresses: []u8,
    timer: ?*wl.EventSource = null,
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
        try self.timer.?.timerUpdate(1);
        return self;
    }

    /// Call outside connection callbacks.
    pub fn destroy(self: *Lifecycle) void {
        self.stopped = true;
        self.startup.cancel();
        if (self.timer) |timer| timer.remove();
        if (self.client) |client| client.destroy();
        self.allocator.free(self.addresses);
        self.allocator.destroy(self);
    }

    pub fn active(self: *Lifecycle) ?*media.Client {
        const client = self.client orelse return null;
        return if (client.ready()) client else null;
    }

    fn retry(self: *Lifecycle) void {
        if (self.stopped) return;
        self.timer.?.timerUpdate(@intCast(self.delay_ms)) catch |err| {
            std.log.scoped(.media_lifecycle).warn("reconnect timer failed: {}", .{err});
            return;
        };
        self.delay_ms = @min(self.delay_ms * 2, 8000);
    }

    fn onTimer(self: *Lifecycle) c_int {
        if (self.stopped) return 0;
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
