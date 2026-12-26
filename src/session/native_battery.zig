//! Native power-supply observation. Kernel notifications and a minute timer
//! request an owned worker snapshot. ACPI reads never run on the UI thread.
const std = @import("std");
const wl = @import("wayland").server.wl;
const battery = @import("../taskbar/battery.zig");
const Rate = @import("../taskbar/battery_rate.zig");
const platform = @import("platform");
const Service = @This();
const Lane = @import("../config_runtime/disk_lane.zig").For(Service);
const a = std.heap.c_allocator;

pub const Scan = *const fn (std.Io, std.mem.Allocator) ?battery.Snapshot;
pub const Port = struct {
    context: *anyopaque,
    changed: *const fn (*anyopaque, battery.State) void,
};

state: battery.State = .{},
rate: Rate = .{},
port: ?Port = null,
lane: ?*Lane = null,
timer: ?*wl.EventSource = null,
uevent_source: ?*wl.EventSource = null,
uevent_fd: c_int = -1,
scan: Scan = battery.scan,
pending: bool = false,
again: bool = false,

/// A nested/headless instance must not poll the host's hardware.
/// Failed uevent setup falls back to the minute timer.
pub fn start(self: *Service, io: std.Io, loop: *wl.EventLoop, managed: bool, port: Port) !void {
    return self.startWith(io, loop, managed, port, true);
}

fn startWith(self: *Service, io: std.Io, loop: *wl.EventLoop, managed: bool, port: Port, subscribe: bool) !void {
    if (!managed or self.lane != null) return;
    self.lane = try Lane.createWith(self, io, loop);
    errdefer self.deinit();
    self.port = port;
    self.timer = try loop.addTimer(*Service, minute, self);
    try self.timer.?.timerUpdate(60_000);
    if (subscribe) if (battery.openUeventSocket()) |fd| {
        self.uevent_fd = fd;
        self.uevent_source = loop.addFd(*Service, fd, .{ .readable = true }, uevent, self) catch null;
        if (self.uevent_source == null) {
            _ = std.posix.system.close(fd);
            self.uevent_fd = -1;
        }
    };
    self.refresh();
}

pub fn deinit(self: *Service) void {
    if (self.timer) |timer| timer.remove();
    if (self.uevent_source) |source| source.remove();
    if (self.uevent_fd >= 0) _ = std.posix.system.close(self.uevent_fd);
    if (self.lane) |lane| lane.destroy();
    self.* = .{};
}

pub fn refresh(self: *Service) void {
    const lane = self.lane orelse return;
    if (self.pending) {
        self.again = true;
        return;
    }
    lane.submit(Task, .{ .scan = self.scan }) catch return;
    self.pending = true;
}

fn minute(self: *Service) c_int {
    self.refresh();
    if (self.timer) |timer| timer.timerUpdate(60_000) catch {};
    return 0;
}

fn uevent(fd: c_int, _: wl.EventMask, self: *Service) c_int {
    if (battery.drainUevents(fd)) self.refresh();
    return 0;
}

fn publish(self: *Service, snapshot: ?battery.Snapshot) void {
    if (snapshot) |value| {
        var state = value.state();
        var time: std.posix.timespec = undefined;
        if (std.posix.errno(std.posix.system.clock_gettime(platform.system.boot_clock, &time)) == .SUCCESS) {
            const seconds = @as(f64, @floatFromInt(time.sec)) + @as(f64, @floatFromInt(time.nsec)) / std.time.ns_per_s;
            state = self.rate.estimateSnapshot(value, seconds);
        }
        if (state.valid and !std.meta.eql(self.state, state)) {
            self.state = state;
            if (self.port) |port| port.changed(port.context, state);
        }
    }
    self.pending = false;
    if (self.again) {
        self.again = false;
        self.refresh();
    }
}

const Task = struct {
    scan: Scan,
    snapshot: ?battery.Snapshot = null,
    pub fn run(self: *Task, io: std.Io) void {
        self.snapshot = self.scan(io, a);
    }
    pub fn complete(self: *Task, service: *Service) void {
        service.publish(self.snapshot);
    }
    pub fn deinit(_: *Task) void {}
};

test "native battery worker coalesces reads and publishes only changed snapshots" {
    const Fixture = struct {
        var reads: std.atomic.Value(u32) = .init(0);
        calls: u32 = 0,
        last: battery.State = .{},
        fn scan(_: std.Io, _: std.mem.Allocator) ?battery.Snapshot {
            const n = reads.fetchAdd(1, .monotonic);
            if (n == 2) return null; // Transient sysfs read failure preserves last state.
            var snapshot: battery.Snapshot = .{};
            if (n < 3) snapshot.add("POWER_SUPPLY_TYPE=Battery\nPOWER_SUPPLY_CAPACITY=42\nPOWER_SUPPLY_STATUS=Discharging\n");
            return snapshot;
        }
        fn changed(ctx: *anyopaque, state: battery.State) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            self.last = state;
        }
    };
    Fixture.reads.store(0, .monotonic);
    var fixture: Fixture = .{};
    const display = try wl.Server.create();
    defer display.destroy();
    const loop = display.getEventLoop();
    var service: Service = .{ .scan = Fixture.scan };
    defer service.deinit();
    const port: Port = .{ .context = &fixture, .changed = Fixture.changed };
    try service.start(std.testing.io, loop, false, port);
    try std.testing.expect(service.lane == null);
    try service.startWith(std.testing.io, loop, true, port, false);
    for (0..30) |_| service.refresh();
    var attempts: usize = 0;
    while (service.pending and attempts < 100) : (attempts += 1) try loop.dispatch(25);
    try std.testing.expect(!service.pending);
    try std.testing.expectEqual(@as(u32, 2), Fixture.reads.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 1), fixture.calls);
    try std.testing.expectEqual(@as(?u8, 42), fixture.last.percent);
    service.refresh();
    attempts = 0;
    while (service.pending and attempts < 100) : (attempts += 1) try loop.dispatch(25);
    try std.testing.expectEqual(@as(u32, 1), fixture.calls);
    service.refresh();
    attempts = 0;
    while (service.pending and attempts < 100) : (attempts += 1) try loop.dispatch(25);
    try std.testing.expectEqual(@as(u32, 2), fixture.calls);
    try std.testing.expect(!fixture.last.present);
}
