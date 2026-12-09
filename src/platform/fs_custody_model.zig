//! Isolated custody model. Synthetic resources only; no native authority.
const std = @import("std");

pub const Key = struct { epoch: u64, slot: usize, generation: u64 };
pub const Role = enum { source, destination };
const State = enum { free, reserved, acquired, ready, job, retiring };
const Slot = struct {
    generation: u64 = 0,
    state: State = .free,
    resource: u64 = 0,
    borrow_generation: u64 = 0,
    borrowed: bool = false,
    admitted: bool = false,
};
pub const Registry = struct {
    epoch: u64,
    slots: [2]Slot = @splat(.{}),
    stopped: bool = false,

    fn lookup(self: *Registry, key: Key) !*Slot {
        if (key.epoch != self.epoch or key.slot >= self.slots.len) return error.Stale;
        const slot = &self.slots[key.slot];
        if (slot.state == .free or slot.generation != key.generation) return error.Stale;
        return slot;
    }

    pub fn reserve(self: *Registry) ![2]Key {
        if (self.stopped or self.epoch == 0) return error.Stopped;
        for (self.slots) |slot| {
            if (slot.state != .free) return error.Capacity;
            if (slot.generation == std.math.maxInt(u64)) return error.Exhausted;
        }
        var keys: [2]Key = undefined;
        for (&self.slots, 0..) |*slot, i| {
            slot.* = .{ .generation = slot.generation + 1, .state = .reserved };
            keys[i] = .{ .epoch = self.epoch, .slot = i, .generation = slot.generation };
        }
        return keys;
    }

    pub fn acquire(self: *Registry, key: Key, role: Role, resource: u64) !void {
        const slot = try self.lookup(key);
        if (slot.state != .reserved or key.slot != @intFromEnum(role)) return error.Invalid;
        slot.resource = resource;
        slot.state = .acquired;
    }

    fn pair(self: *Registry, keys: [2]Key, expected: State, next: State) !void {
        if (keys[0].slot != 0 or keys[1].slot != 1) return error.Invalid;
        const a = try self.lookup(keys[0]);
        const b = try self.lookup(keys[1]);
        if (a.state != expected or b.state != expected or self.stopped) return error.Invalid;
        a.state = next;
        b.state = next;
    }

    pub fn seal(self: *Registry, keys: [2]Key) !void {
        try self.pair(keys, .acquired, .ready);
    }

    pub fn publish(self: *Registry, keys: [2]Key) !void {
        try self.pair(keys, .ready, .job);
    }

    pub const Borrow = struct { lease: Key, generation: u64 };

    pub fn borrow(self: *Registry, key: Key) !Borrow {
        const slot = try self.lookup(key);
        if (self.stopped or slot.state != .job or slot.borrowed) return error.Invalid;
        if (slot.borrow_generation == std.math.maxInt(u64)) return error.Exhausted;
        slot.borrow_generation += 1;
        slot.borrowed = true;
        slot.admitted = false;
        return .{ .lease = key, .generation = slot.borrow_generation };
    }

    fn lookupBorrow(self: *Registry, ticket: Borrow) !*Slot {
        const slot = try self.lookup(ticket.lease);
        if (!slot.borrowed or slot.borrow_generation != ticket.generation) return error.Stale;
        return slot;
    }

    pub fn admit(self: *Registry, ticket: Borrow) !void {
        const slot = try self.lookupBorrow(ticket);
        if (self.stopped or slot.state != .job or slot.admitted) return error.Invalid;
        slot.admitted = true;
    }

    pub fn returnBorrow(self: *Registry, ticket: Borrow) !void {
        const slot = try self.lookupBorrow(ticket);
        slot.borrowed = false;
        slot.admitted = false;
    }

    pub fn retire(self: *Registry, key: Key) !void {
        const slot = try self.lookup(key);
        if (slot.state == .reserved) {
            slot.state = .free;
        } else {
            slot.state = .retiring;
        }
    }

    // Synthetic confirmed release only. Native close dispositions are not modeled.
    pub fn release(self: *Registry, key: Key) !void {
        const slot = try self.lookup(key);
        if (slot.state != .retiring or slot.borrowed) return error.Invalid;
        slot.resource = 0;
        slot.state = .free;
    }
};

test "atomic reservation and publication" {
    var r: Registry = .{ .epoch = 1 };
    const keys = try r.reserve();
    try std.testing.expectError(error.Capacity, r.reserve());
    try r.acquire(keys[0], .source, 10);
    try std.testing.expectError(error.Invalid, r.seal(keys));
    try std.testing.expectEqual(State.acquired, r.slots[0].state);
    try r.acquire(keys[1], .destination, 11);
    try r.seal(keys);
    try r.publish(keys);
    try std.testing.expectEqual(State.job, r.slots[1].state);
}

test "retirement waits for exact return" {
    var r: Registry = .{ .epoch = 1 };
    const keys = try r.reserve();
    try r.acquire(keys[0], .source, 10);
    try r.acquire(keys[1], .destination, 11);
    try r.seal(keys);
    try r.publish(keys);
    const ticket = try r.borrow(keys[0]);
    try r.admit(ticket);
    try std.testing.expectError(error.Invalid, r.admit(ticket));
    try r.retire(keys[0]);
    try std.testing.expectError(error.Invalid, r.release(keys[0]));
    try r.retire(keys[1]);
    try r.release(keys[1]);
    try r.returnBorrow(ticket);
    try std.testing.expectError(error.Stale, r.returnBorrow(ticket));
    try r.release(keys[0]);
    const next = try r.reserve();
    try std.testing.expect(next[0].generation != keys[0].generation);
    try std.testing.expectError(error.Stale, r.returnBorrow(ticket));
}

test "partial acquisition and generation exhaustion" {
    var r: Registry = .{ .epoch = 1 };
    const keys = try r.reserve();
    try r.acquire(keys[0], .source, 10);
    try r.retire(keys[1]);
    try r.retire(keys[0]);
    try r.release(keys[0]);
    r.slots[1].generation = std.math.maxInt(u64);
    try std.testing.expectError(error.Exhausted, r.reserve());
    try std.testing.expectEqual(State.free, r.slots[0].state);
}
