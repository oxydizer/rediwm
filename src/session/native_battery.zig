//! Native power-supply observation, and the firmware's charge limit. Kernel
//! notifications and a minute timer request an owned worker snapshot. ACPI
//! reads and writes never run on the UI thread.
const std = @import("std");
const wl = @import("wayland").server.wl;
const battery = @import("../taskbar/battery.zig");
const Rate = @import("../taskbar/battery_rate.zig");
const platform = @import("platform");
const charge_limit = platform.charge_limit;
const Service = @This();
const Lane = @import("../config_runtime/disk_lane.zig").For(Service);
const a = std.heap.c_allocator;

pub const Scan = *const fn (std.Io, std.mem.Allocator) ?battery.Snapshot;
/// What the firmware has now, after setting `percent` unless it is null.
pub const Limit = *const fn (std.Io, percent: ?u32) Limited;
pub const Limited = struct { state: charge_limit.State, refused: bool = false };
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
limit: Limit = firmwareLimit,
charge: charge_limit.State = .{},
/// From the saved config. 0 leaves the firmware alone. The worker looks again
/// right before it writes.
wanted_limit: std.atomic.Value(u32) = .init(0),
/// The one last asked of the firmware: once per change, not once per read.
asked_limit: u32 = 0,
limit_failed: bool = false,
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

/// The limit from the config; 0 for none.
pub fn setChargeLimit(self: *Service, percent: u32) void {
    if (self.wanted_limit.swap(percent, .acq_rel) == percent) return;
    self.refresh();
}

/// Some firmware rounds to a value it knows, which is not a refusal.
fn firmwareLimit(io: std.Io, percent: ?u32) Limited {
    const value = percent orelse return .{ .state = charge_limit.read(io) };
    return .{ .state = charge_limit.set(io, value) catch |err| {
        std.log.warn("charge limit {d}%: {t}", .{ value, err });
        return .{ .state = charge_limit.read(io), .refused = true };
    } };
}

pub fn refresh(self: *Service) void {
    const lane = self.lane orelse return;
    if (self.pending) {
        self.again = true;
        return;
    }
    const wanted = self.wanted_limit.load(.acquire);
    const change: ?u32 = if (wanted != self.asked_limit and wanted != 0) wanted else null;
    lane.submit(Task, .{ .scan = self.scan, .limit = self.limit, .percent = change, .wanted = &self.wanted_limit }) catch return;
    self.asked_limit = wanted;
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

fn publish(self: *Service, snapshot: ?battery.Snapshot, limited: Limited, asked: ?u32, superseded: bool) void {
    if (superseded) {
        self.asked_limit = 0;
        self.again = true;
    }
    const charge = limited.state;
    var changed = !std.meta.eql(self.charge, charge);
    const failed = if (asked != null) limited.refused else self.limit_failed and self.asked_limit != 0;
    changed = changed or failed != self.limit_failed;
    // The first battery with a limit appeared, or the permission arrived late.
    // Another battery beside one that has it already is not noticed.
    if (asked == null and !superseded and charge.writable and !self.charge.writable and self.asked_limit != 0) {
        self.asked_limit = 0;
        self.again = true;
    }
    self.charge = charge;
    self.limit_failed = failed;
    if (snapshot) |value| {
        var state = value.state();
        var time: std.posix.timespec = undefined;
        if (std.posix.errno(std.posix.system.clock_gettime(platform.system.boot_clock, &time)) == .SUCCESS) {
            const seconds = @as(f64, @floatFromInt(time.sec)) + @as(f64, @floatFromInt(time.nsec)) / std.time.ns_per_s;
            state = self.rate.estimateSnapshot(value, seconds);
        }
        if (state.valid and !std.meta.eql(self.state, state)) {
            self.state = state;
            changed = true;
        }
    }
    if (changed) if (self.port) |port| port.changed(port.context, self.state);
    self.pending = false;
    if (self.again) {
        self.again = false;
        self.refresh();
    }
}

const Task = struct {
    scan: Scan,
    limit: Limit,
    percent: ?u32,
    wanted: *const std.atomic.Value(u32),
    superseded: bool = false,
    snapshot: ?battery.Snapshot = null,
    limited: Limited = .{ .state = .{} },
    pub fn run(self: *Task, io: std.Io) void {
        // Changed since this was queued. A write that has begun stays.
        if (self.percent) |percent| if (self.wanted.load(.acquire) != percent) {
            self.percent = null;
            self.superseded = true;
        };
        self.limited = self.limit(io, self.percent);
        self.snapshot = self.scan(io, a);
    }
    pub fn complete(self: *Task, service: *Service) void {
        service.publish(self.snapshot, self.limited, self.percent, self.superseded);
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
        fn limit(_: std.Io, _: ?u32) Limited {
            return .{ .state = .{} };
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
    var service: Service = .{ .scan = Fixture.scan, .limit = Fixture.limit };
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

test "native battery charge limit is asked for once per change, and again when a battery with one appears" {
    const Fixture = struct {
        var firmware: charge_limit.State = .{};
        var writes: u32 = 0;
        var refuses: bool = false;
        calls: u32 = 0,
        fn scan(_: std.Io, _: std.mem.Allocator) ?battery.Snapshot {
            return null;
        }
        fn limit(_: std.Io, percent: ?u32) Limited {
            const value = percent orelse return .{ .state = firmware };
            writes += 1;
            if (firmware.writable and !refuses) firmware.percent = value;
            return .{ .state = firmware, .refused = refuses };
        }
        fn changed(ctx: *anyopaque, _: battery.State) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
        }
        fn settle(service: *Service, loop: *wl.EventLoop) !void {
            var attempts: usize = 0;
            while (service.pending and attempts < 100) : (attempts += 1) try loop.dispatch(25);
            try std.testing.expect(!service.pending);
        }
    };
    const t = std.testing;
    const present: charge_limit.State = .{ .supported = true, .writable = true, .percent = 100 };
    Fixture.firmware = present;
    Fixture.writes = 0;
    Fixture.refuses = false;
    var fixture: Fixture = .{};
    const display = try wl.Server.create();
    defer display.destroy();
    const loop = display.getEventLoop();
    var service: Service = .{ .scan = Fixture.scan, .limit = Fixture.limit, .wanted_limit = .init(80) };
    defer service.deinit();
    try service.startWith(t.io, loop, true, .{ .context = &fixture, .changed = Fixture.changed }, false);
    try Fixture.settle(&service, loop);
    try t.expect(service.charge.percent == 80 and !service.limit_failed);
    try t.expect(Fixture.writes == 1 and fixture.calls == 1);
    // Reads, and the same value again, ask for nothing.
    service.setChargeLimit(80);
    service.refresh();
    try Fixture.settle(&service, loop);
    try t.expect(Fixture.writes == 1 and fixture.calls == 1);
    // Another program changed it: shown, not fought over.
    Fixture.firmware.percent = 60;
    service.refresh();
    try Fixture.settle(&service, loop);
    try t.expect(service.charge.percent == 60 and Fixture.writes == 1 and !service.limit_failed);
    // Refused, and then accepted.
    Fixture.refuses = true;
    service.setChargeLimit(90);
    try Fixture.settle(&service, loop);
    try t.expect(service.limit_failed and service.charge.percent == 60);
    service.refresh();
    try Fixture.settle(&service, loop);
    try t.expect(service.limit_failed and Fixture.writes == 2);
    Fixture.refuses = false;
    service.setChargeLimit(70);
    try Fixture.settle(&service, loop);
    try t.expect(!service.limit_failed and service.charge.percent == 70);
    // The battery is taken out, and another one is put in.
    Fixture.firmware = .{};
    service.refresh();
    try Fixture.settle(&service, loop);
    Fixture.firmware = present;
    service.refresh();
    try Fixture.settle(&service, loop);
    try t.expect(service.charge.percent == 70 and Fixture.writes == 4);
    // Changed before the worker got to it: the older value is never written.
    var queued: Task = .{ .scan = Fixture.scan, .limit = Fixture.limit, .percent = 90, .wanted = &service.wanted_limit };
    queued.run(t.io);
    try t.expect(queued.superseded and Fixture.writes == 4 and Fixture.firmware.percent == 70);
    service.asked_limit = 90;
    queued.complete(&service);
    try Fixture.settle(&service, loop);
    try t.expect(Fixture.writes == 5 and Fixture.firmware.percent == 70);
    // Off leaves the firmware as it is.
    service.setChargeLimit(0);
    try Fixture.settle(&service, loop);
    try t.expect(service.charge.percent == 70 and Fixture.writes == 5);
}
