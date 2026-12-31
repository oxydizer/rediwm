//! Dormant direct-seat evidence model. No live provider or admission path.
//! One instance per observation. A provider must start loss detection BEFORE
//! sampling and reconcile all devices at one ordered stream boundary. If it
//! cannot account for queued edges or a source class, it must return null.
const std = @import("std");
const Monitor = @This();

pub const State = enum { unknown, held, neutral };
pub const Source = enum(u2) { keyboard, button, contact, gesture };
pub fn mask(source: Source) u8 {
    return @as(u8, 1) << @backingInt(source);
}

// IDs are nonzero, never reused registration generations, not addresses,
// file descriptors or persistent settings IDs. The roster owner supplies
// every required class independently of the provider's actual coverage.
pub const Device = struct { registration: u64, required: u8 };
pub const Stamp = struct {
    session: u64,
    roster: u64,
    observation: u64,
    sequence: u64,

    fn same(a: Stamp, b: Stamp) bool {
        return a.session == b.session and a.roster == b.roster and a.observation == b.observation and a.sequence == b.sequence;
    }
};
pub const Snapshot = struct {
    stamp: Stamp,
    registration: u64,
    covered: u8,
    // Opaque provider slots, never key values, text, coordinates or history.
    // A slot stays unique until its matching end. Overflow means loss.
    active: [4]u64,
};
const Entry = struct { device: Device, active: [4]u64 };

stamp: Stamp,
entries: [32]Entry = undefined,
count: usize = 0,
issued: bool = false,

/// The trusted owner must freeze the entire roster and mint a new, never
/// reused observation generation for each start, even after failed reads.
/// provider.snapshot(Device) ?Snapshot and provider.frontier() ?Stamp.
/// The latter independently observes the complete live stream and roster,
/// including loss, rather than echoing the last event delivered to clients.
pub fn start(boundary: Stamp, roster: []const Device, provider: anytype) Monitor {
    var self = Monitor{ .stamp = boundary };
    if (boundary.session == 0 or boundary.roster == 0 or boundary.observation == 0 or
        roster.len == 0 or roster.len > self.entries.len) return self;
    for (roster, 0..) |device, index| {
        if (device.registration == 0 or device.required == 0 or device.required & 0xf0 != 0) return self;
        for (roster[0..index]) |previous| if (previous.registration == device.registration) return self;
        const sample = provider.snapshot(device) orelse return self;
        if (!Stamp.same(sample.stamp, boundary) or sample.registration != device.registration or
            sample.covered != device.required) return self;
        self.entries[index] = .{ .device = device, .active = sample.active };
    }
    self.count = roster.len;
    _ = self.inspect(provider);
    return self;
}

/// Call synchronously on device loss, reset, cancellation without physical
/// ends, session transition, unsupported source, or stream discontinuity.
pub fn invalidate(self: *Monitor) void {
    self.issued = false;
    self.count = 0;
}

/// Observe every physical transition before filtering, mapping, gesture
/// arbitration or delivery. Repeats are not physical transitions.
pub fn edge(self: *Monitor, at: Stamp, registration: u64, source: Source, slot: usize, down: bool) void {
    if (self.count == 0) return;
    self.issued = false;
    var next = self.stamp;
    next.sequence +%= 1;
    if (slot >= 64 or next.sequence == 0 or !Stamp.same(next, at)) return self.invalidate();
    for (self.entries[0..self.count]) |*entry| {
        if (entry.device.registration != registration) continue;
        if (entry.device.required & mask(source) == 0) return self.invalidate();
        const word = &entry.active[@backingInt(source)];
        const bit = @as(u64, 1) << @as(u6, @intCast(slot));
        if ((word.* & bit != 0) == down) return self.invalidate();
        word.* ^= bit;
        self.stamp = at;
        return;
    }
    self.invalidate();
}

pub fn inspect(self: *Monitor, provider: anytype) State {
    if (self.count == 0) return .unknown;
    const live = provider.frontier();
    if (live == null or !Stamp.same(live.?, self.stamp)) {
        self.invalidate();
        return .unknown;
    }
    for (self.entries[0..self.count]) |entry| {
        for (entry.active) |word| if (word != 0) return .held;
    }
    return .neutral;
}

pub fn issue(self: *Monitor, provider: anytype) ?Stamp {
    if (self.inspect(provider) != .neutral or self.issued) return null;
    self.issued = true;
    return self.stamp;
}

/// Recheck at use. A complete press/release pair still expires an earlier
/// neutral observation. This result grants no input or authentication rights.
pub fn valid(self: *Monitor, issued: Stamp, provider: anytype) bool {
    return self.inspect(provider) == .neutral and self.issued and Stamp.same(issued, self.stamp);
}

test "direct neutrality requires a complete roster and continuous pre-delivery edges" {
    const Fake = struct {
        live: ?Stamp,
        samples: [2]Snapshot,

        pub fn frontier(self: *const @This()) ?Stamp {
            return self.live;
        }
        pub fn snapshot(self: *const @This(), device: Device) ?Snapshot {
            for (self.samples) |sample| if (sample.registration == device.registration) return sample;
            return null;
        }
        fn send(self: *@This(), monitor: *Monitor, id: u64, source: Source, slot: usize, down: bool) void {
            self.live.?.sequence += 1;
            monitor.edge(self.live.?, id, source, slot, down);
        }
    };
    const expect = std.testing.expect;
    const base = Stamp{ .session = 1, .roster = 2, .observation = 3, .sequence = 10 };
    const roster = [_]Device{
        .{ .registration = 7, .required = mask(.keyboard) },
        .{ .registration = 9, .required = mask(.button) | mask(.contact) | mask(.gesture) },
    };
    var fake = Fake{ .live = base, .samples = .{
        .{ .stamp = base, .registration = 7, .covered = roster[0].required, .active = .{ 1, 0, 0, 0 } },
        .{ .stamp = base, .registration = 9, .covered = roster[1].required, .active = @splat(0) },
    } };
    var monitor = start(base, &roster, &fake);
    try expect(monitor.inspect(&fake) == .held and monitor.issue(&fake) == null);
    fake.send(&monitor, 7, .keyboard, 0, false);
    const lease = monitor.issue(&fake) orelse return error.ExpectedNeutral;
    try expect(monitor.valid(lease, &fake) and monitor.issue(&fake) == null);
    fake.send(&monitor, 9, .button, 1, true); // suppressed by DWT
    fake.send(&monitor, 9, .contact, 2, true); // unmapped
    fake.send(&monitor, 9, .gesture, 3, true);
    fake.send(&monitor, 9, .gesture, 4, true);
    fake.send(&monitor, 9, .button, 1, false);
    fake.send(&monitor, 9, .contact, 2, false);
    fake.send(&monitor, 9, .gesture, 3, false);
    try expect(monitor.inspect(&fake) == .held);
    fake.send(&monitor, 9, .gesture, 4, false);
    try expect(monitor.issue(&fake) != null and !monitor.valid(lease, &fake));
    fake.live.?.sequence += 1; // observed upstream but not consumed
    try expect(monitor.inspect(&fake) == .unknown);
    fake.live.?.sequence -= 1;
    try expect(monitor.inspect(&fake) == .unknown);

    fake.live = base;
    fake.samples[0].active = @splat(0);
    const clean = start(base, &roster, &fake);
    monitor = clean;
    fake.send(&monitor, 42, .button, 0, true);
    try expect(monitor.inspect(&fake) == .unknown);
    fake.live = base;
    monitor = clean;
    fake.live.?.roster += 1;
    try expect(monitor.inspect(&fake) == .unknown);
    fake.live = base;
    monitor = clean;
    fake.live.?.session += 1;
    try expect(monitor.inspect(&fake) == .unknown);
    fake.live = null;
    monitor = clean;
    try expect(monitor.inspect(&fake) == .unknown);
    fake.live = base;
    monitor = clean;
    monitor.invalidate(); // reset cannot stand in for a release
    try expect(monitor.issue(&fake) == null);
    monitor = clean;
    fake.send(&monitor, 9, .button, 5, false); // unmatched end
    try expect(monitor.inspect(&fake) == .unknown);
    fake.live = base;
    fake.samples[1].stamp.observation += 1;
    monitor = start(base, &roster, &fake);
    try expect(monitor.inspect(&fake) == .unknown);
    fake.samples[1].stamp = base;
    fake.samples[1].covered &= ~mask(.gesture);
    monitor = start(base, &roster, &fake);
    try expect(monitor.inspect(&fake) == .unknown);
}
