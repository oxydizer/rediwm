//! Bounded attachment admission state owned by the session event loop.
//! A physical insertion can expose multiple filesystems.
const std = @import("std");
const insertion = @import("automount_insertion.zig");
const policy = @import("automount_policy.zig");
const Order = @import("automount_order.zig").Order;

pub const Key = struct {
    provider: u64,
    disk: u64,
    object: u64,
};

const Entry = struct {
    key: Key,
    order: Order = .{},
};

pub const Coordinator = struct {
    tracker: insertion.Tracker = .{},
    gate: policy.Gate = .{},
    provider: u64 = 0,
    entries: [256]?Entry = @splat(null),

    pub fn baseline(self: *Coordinator, gate: policy.Gate, provider: u64, sequence: u64) void {
        self.* = .{ .gate = gate, .provider = provider };
        self.tracker.baseline(sequence);
    }

    pub fn invalidate(self: *Coordinator) void {
        self.tracker.invalidate();
        self.entries = @splat(null);
    }

    pub fn removed(self: *Coordinator, disk: u64) void {
        self.tracker.removed(disk);
        for (&self.entries) |*slot| {
            if (slot.*) |entry| {
                if (entry.key.disk == disk) slot.* = null;
            }
        }
    }

    fn findOrInsert(self: *Coordinator, key: Key) ?*Order {
        if (!self.tracker.valid or key.provider == 0 or key.provider != self.provider or key.disk == 0 or key.object == 0) return null;
        for (&self.entries) |*slot| {
            if (slot.*) |*entry| {
                if (std.meta.eql(entry.key, key)) return &entry.order;
            }
        }
        for (&self.entries) |*slot| {
            if (slot.* == null) {
                slot.* = .{ .key = key };
                return &slot.*.?.order;
            }
        }
        self.invalidate();
        return null;
    }

    // Consume a filesystem opportunity even if eligibility or dispatch fails.
    pub fn admit(self: *Coordinator, key: Key, eligible: bool) bool {
        if (!self.gate.open() or self.tracker.evidence(key.disk) == null) return false;
        const order = self.findOrInsert(key) orelse return false;
        if (!order.automatic()) return false;
        if (!eligible) {
            order.automaticDone();
            return false;
        }
        return true;
    }

    // Record manual intent before dispatch, including failed requests.
    pub fn suppress(self: *Coordinator, key: Key) void {
        const order = self.findOrInsert(key) orelse return;
        order.consumed = true;
    }

    pub fn completed(self: *Coordinator, key: Key) void {
        for (&self.entries) |*slot| {
            if (slot.*) |*entry| {
                if (std.meta.eql(entry.key, key) and entry.order.automatic_in_flight) {
                    entry.order.automaticDone();
                    return;
                }
            }
        }
    }
};

test "one insertion admits distinct filesystems once" {
    var coordinator: Coordinator = .{};
    coordinator.baseline(.{ .enabled = true, .ready = true, .active = true, .unlocked = true, .linux = true }, 1, 10);
    try std.testing.expect(coordinator.tracker.attached(.{ .disk_sequence = 7, .event_sequence = 11 }));
    const first: Key = .{ .provider = 1, .disk = 7, .object = 2 };
    const second: Key = .{ .provider = 1, .disk = 7, .object = 3 };
    try std.testing.expect(coordinator.admit(first, true));
    coordinator.completed(first);
    try std.testing.expect(!coordinator.admit(first, true));
    try std.testing.expect(coordinator.admit(second, true));
    coordinator.removed(7);
    try std.testing.expect(!coordinator.admit(second, true));
}

test "manual intent and failed eligibility consume opportunities" {
    var coordinator: Coordinator = .{};
    coordinator.baseline(.{ .enabled = true, .ready = true, .active = true, .unlocked = true, .linux = true }, 1, 10);
    try std.testing.expect(coordinator.tracker.attached(.{ .disk_sequence = 7, .event_sequence = 11 }));
    const first: Key = .{ .provider = 1, .disk = 7, .object = 2 };
    const second: Key = .{ .provider = 1, .disk = 7, .object = 3 };
    coordinator.suppress(first);
    try std.testing.expect(!coordinator.admit(first, true));
    try std.testing.expect(!coordinator.admit(second, false));
    try std.testing.expect(!coordinator.admit(second, true));
    coordinator.invalidate();
    try std.testing.expect(!coordinator.admit(second, true));
}


test "session and provider baselines discard prior insertions" {
    var state: Coordinator = .{};
    const gate: policy.Gate = .{ .enabled = true, .ready = true, .active = true, .unlocked = true, .linux = true };
    const old: Key = .{ .provider = 1, .disk = 7, .object = 2 };
    state.baseline(gate, 1, 10);
    try std.testing.expect(state.tracker.attached(.{ .disk_sequence = 7, .event_sequence = 11 }));
    state.baseline(gate, 1, 12);
    try std.testing.expect(!state.admit(old, true));
    state.baseline(gate, 2, 13);
    try std.testing.expect(!state.admit(old, true));
    try std.testing.expect(state.tracker.attached(.{ .disk_sequence = 8, .event_sequence = 14 }));
    try std.testing.expect(!state.admit(.{ .provider = 1, .disk = 8, .object = 2 }, true));
    try std.testing.expect(state.admit(.{ .provider = 2, .disk = 8, .object = 2 }, true));
}

test "closed session gates cannot admit fresh attachments" {
    const gates = [_]policy.Gate{
        .{ .ready = true, .active = true, .unlocked = true, .linux = true },
        .{ .enabled = true, .active = true, .unlocked = true, .linux = true },
        .{ .enabled = true, .ready = true, .unlocked = true, .linux = true },
        .{ .enabled = true, .ready = true, .active = true, .linux = true },
        .{ .enabled = true, .ready = true, .active = true, .unlocked = true },
    };
    for (gates) |gate| {
        var state: Coordinator = .{};
        state.baseline(gate, 1, 10);
        try std.testing.expect(state.tracker.attached(.{ .disk_sequence = 7, .event_sequence = 11 }));
        try std.testing.expect(!state.admit(.{ .provider = 1, .disk = 7, .object = 2 }, true));
    }
}
