//! The window subscribes to one owner per display. Closed windows leave
//! running timers and alarms with that owner. Every reply is a complete,
//! durable snapshot, so a reconnect needs no command replay.
const std = @import("std");
const c = @import("c_gfx");
const platform = @import("platform");
const model = @import("alert_model.zig");
const wire = @import("alert_state.zig");
const owner = @import("alert_service.zig");

pub const Alarm = model.Alarm;
pub const Command = model.Command;
pub const max_alarms = model.max_alarms;
pub const max_label = model.max_label;
pub const nextAlarm = model.nextAlarm;
pub const localTime = model.localTime;

pub fn service(init: std.process.Init) !void {
    try owner.run(init, false);
}

pub fn restore(init: std.process.Init) !void {
    try owner.run(init, true);
}

pub const Client = struct {
    state: model.State = .{},
    failed: bool = false,
    ready: bool = false,
    fd: c_int = -1,
    child: ?Child = null,
    endpoint: ?wire.Endpoint = null,
    io: std.Io,
    retry_ms: ?i64 = null,
    attempts: usize = 0,

    const Child = struct { pid: std.posix.pid_t, handle: platform.child.Handle };
    const delays = [_]i64{ 15, 30, 75, 150, 300, 500, 1000, 2000 };

    pub fn init(process: std.process.Init) Client {
        var self: Client = .{
            .io = process.io,
            .endpoint = wire.Endpoint.init(process.minimal.environ) catch null,
        };
        self.connect(platform.clock.monotonicMs());
        return self;
    }

    pub fn deinit(self: *Client) void {
        if (self.fd >= 0) _ = c.close(self.fd);
        if (self.child) |child| {
            _ = platform.child.reap(child.pid);
            child.handle.close();
        }
    }

    fn spawn(self: *Client) !void {
        var buffer: [platform.exe.max_path]u8 = undefined;
        const path = platform.exe.path(&buffer) orelse return error.NoExecutable;
        var process = try std.process.spawn(self.io, .{
            .argv = &.{ path, "--service" },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        errdefer process.kill(self.io);
        const pid = process.id orelse return error.SpawnFailed;
        self.child = .{ .pid = pid, .handle = try platform.child.Handle.open(pid) };
    }

    fn tryConnect(self: *Client) !void {
        const endpoint = &(self.endpoint orelse return error.NoEndpoint);
        const fd = try wire.Endpoint.open();
        errdefer _ = c.close(fd);
        if (std.c.connect(fd, @ptrCast(&endpoint.address), @sizeOf(c.struct_sockaddr_un)) != 0) {
            return switch (std.posix.errno(@as(c_int, -1))) {
                .NOENT, .CONNREFUSED, .AGAIN => error.Unavailable,
                else => error.ConnectionFailed,
            };
        }
        if (!wire.trusted(fd)) return error.InvalidPeer;
        self.fd = fd;
    }

    fn connect(self: *Client, now_ms: i64) void {
        self.retry_ms = null;
        self.tryConnect() catch |err| {
            if (err == error.Unavailable and self.attempts < delays.len) {
                if (self.child == null and (self.attempts == 0 or self.attempts == 4)) self.spawn() catch {
                    self.failed = true;
                    return;
                };
                self.retry_ms = now_ms + delays[self.attempts];
                self.attempts += 1;
            } else {
                self.failed = true;
            }
        };
    }

    fn lost(self: *Client) void {
        _ = c.close(self.fd);
        self.fd = -1;
        self.failed = true;
        self.ready = false;
        if (self.attempts < delays.len) {
            self.retry_ms = platform.clock.monotonicMs() + delays[self.attempts];
            self.attempts += 1;
        }
    }

    pub fn send(self: *Client, command: Command) bool {
        if (!self.ready) {
            self.failed = true;
            if (self.retry_ms == null and self.fd < 0) {
                self.attempts = 0;
                self.connect(platform.clock.monotonicMs());
            }
            return false;
        }
        wire.send(self.fd, command) catch {
            self.lost();
            return false;
        };
        return true;
    }

    pub fn onLoop(self: *Client, now_ms: i64) bool {
        if (now_ms < (self.retry_ms orelse return false)) return false;
        self.connect(now_ms);
        return true;
    }

    pub fn timeoutMs(self: *const Client, now_ms: i64) ?i64 {
        return @max(0, (self.retry_ms orelse return null) - now_ms);
    }

    pub fn pollFds(self: *const Client, fds: []c.struct_pollfd) usize {
        fds[0] = .{ .fd = self.fd, .events = c.POLLIN, .revents = 0 };
        fds[1] = .{ .fd = if (self.child) |child| child.handle.fd else -1, .events = c.POLLIN, .revents = 0 };
        return 2;
    }

    fn readSnapshot(self: *Client) !void {
        var packet: [wire.max_packet]u8 = undefined;
        const parsed = try std.json.parseFromSlice(wire.Snapshot, std.heap.c_allocator, try wire.read(self.fd, &packet), .{});
        defer parsed.deinit();
        self.state = try parsed.value.decode();
        self.failed = parsed.value.failed;
        self.ready = true;
        self.attempts = 0;
    }

    pub fn pollReady(self: *Client, fds: []const c.struct_pollfd) bool {
        if (fds[1].revents != 0) {
            if (self.child) |child| {
                _ = platform.child.reap(child.pid);
                child.handle.close();
                self.child = null;
            }
        }
        if (fds[0].revents == 0 or fds[0].fd != self.fd or self.fd < 0) return false;
        self.readSnapshot() catch self.lost();
        return true;
    }
};

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(Client);
    _ = model;
    _ = wire;
}
