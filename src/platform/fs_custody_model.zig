//! Isolated custody model. Synthetic resources only; no native authority.
const std = @import("std");

pub const Key = struct { epoch: u64, slot: usize, generation: u64 };
pub const Owner = struct { epoch: u64, serial: u64, phase: enum { preparation, ready, job } };
pub const Budget = struct { leases: usize, returns: usize, evidence: usize };
pub const Role = enum { source, destination };
const State = enum { free, reserved, acquired, ready, job, retiring };
const Slot = struct {
    generation: u64 = 0,
    state: State = .free,
    resource: u64 = 0,
    owner: ?Owner = null,
    role: Role = .source,
    borrow_generation: u64 = 0,
    borrowed: bool = false,
    admitted: bool = false,
    cursor_generation: u64 = 0,
    cursor_active: bool = false,
    close_generation: u64 = 0,
    close_pending: bool = false,
    quarantined: bool = false,
};
pub const Disposition = enum { not_admitted, no_effect, known_effect, partial_effect, unknown_effect };
pub const RecoveryKey = struct { epoch: u64, slot: usize, generation: u64 };
const Recovery = struct {
    generation: u64 = 0,
    state: enum { free, reserved, unresolved } = .free,
    ticket: ?Registry.Borrow = null,
    dependencies: [2]Key = undefined,
    disposition: Disposition = .not_admitted,
};
pub const Registry = struct {
    recovery: [2]Recovery = @splat(.{}),
    recovery_used: usize = 0,
    epoch: u64,
    slots: [4]Slot = @splat(.{}),
    serial: u64 = 0,
    limits: Budget = .{ .leases = 4, .returns = 4, .evidence = 4 },
    used: Budget = .{ .leases = 0, .returns = 0, .evidence = 0 },

    fn sameOwner(a: Owner, b: Owner) bool {
        return a.epoch == b.epoch and a.serial == b.serial and a.phase == b.phase;
    }

    fn freeSlot(self: *Registry, slot: *Slot) void {
        slot.* = .{ .generation = slot.generation };
        self.used.leases -= 1;
        self.used.returns -= 1;
        self.used.evidence -= 1;
    }

    pub fn ownerOf(self: *Registry, key: Key) !Owner {
        return (try self.lookup(key)).owner orelse error.Invalid;
    }

    pub fn retireOwner(self: *Registry, owner: Owner) !void {
        var found = false;
        for (&self.slots) |*slot| {
            const current = slot.owner orelse continue;
            if (!sameOwner(current, owner)) continue;
            found = true;
            if (slot.state == .reserved) self.freeSlot(slot) else slot.state = .retiring;
        }
        if (!found) return error.Stale;
    }
    stopped: bool = false,

    fn lookup(self: *Registry, key: Key) !*Slot {
        if (key.epoch != self.epoch or key.slot >= self.slots.len) return error.Stale;
        const slot = &self.slots[key.slot];
        if (slot.state == .free or slot.generation != key.generation) return error.Stale;
        return slot;
    }

    pub fn reserve(self: *Registry) ![2]Key {
        if (self.stopped or self.epoch == 0) return error.Stopped;
        if (self.serial == std.math.maxInt(u64)) return error.Exhausted;
        if (self.used.leases > self.limits.leases or self.limits.leases - self.used.leases < 2 or
            self.used.returns > self.limits.returns or self.limits.returns - self.used.returns < 2 or
            self.used.evidence > self.limits.evidence or self.limits.evidence - self.used.evidence < 2) return error.Capacity;
        var indices: [2]usize = undefined;
        var count: usize = 0;
        for (self.slots, 0..) |slot, i| {
            if (slot.state != .free or slot.generation == std.math.maxInt(u64)) continue;
            indices[count] = i;
            count += 1;
            if (count == 2) break;
        }
        if (count != 2) return error.Capacity;
        self.serial += 1;
        const owner: Owner = .{ .epoch = self.epoch, .serial = self.serial, .phase = .preparation };
        var keys: [2]Key = undefined;
        for (indices, 0..) |i, role| {
            const slot = &self.slots[i];
            slot.* = .{ .generation = slot.generation + 1, .state = .reserved, .owner = owner, .role = @enumFromInt(role) };
            keys[role] = .{ .epoch = self.epoch, .slot = i, .generation = slot.generation };
        }
        self.used.leases += 2;
        self.used.returns += 2;
        self.used.evidence += 2;
        return keys;
    }

    pub fn acquire(self: *Registry, key: Key, role: Role, resource: u64) !void {
        const slot = try self.lookup(key);
        if (slot.state != .reserved or slot.role != role) return error.Invalid;
        slot.resource = resource;
        slot.state = .acquired;
    }

    fn pair(self: *Registry, keys: [2]Key, expected: State, next: State) !void {
        const a = try self.lookup(keys[0]);
        const b = try self.lookup(keys[1]);
        if (a.state != expected or b.state != expected or self.stopped) return error.Invalid;
        if (a.role != .source or b.role != .destination or !sameOwner(a.owner.?, b.owner.?)) return error.Invalid;
        if (self.serial == std.math.maxInt(u64)) return error.Exhausted;
        self.serial += 1;
        const owner: Owner = .{ .epoch = self.epoch, .serial = self.serial, .phase = if (next == .ready) .ready else .job };
        a.owner = owner;
        b.owner = owner;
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
        var dependencies: [2]Key = undefined;
        var count: usize = 0;
        for (self.slots, 0..) |candidate, i| {
            if (candidate.state != .job or candidate.owner == null or !sameOwner(candidate.owner.?, slot.owner.?)) continue;
            dependencies[@intFromEnum(candidate.role)] = .{ .epoch = self.epoch, .slot = i, .generation = candidate.generation };
            count += 1;
        }
        if (count != 2) return error.Invalid;
        for (&self.recovery) |*record| {
            if (record.state != .free or record.generation == std.math.maxInt(u64)) continue;
            record.* = .{ .generation = record.generation + 1, .state = .reserved, .ticket = ticket, .dependencies = dependencies };
            self.recovery_used += 1;
            slot.admitted = true;
            return;
        }
        return error.Capacity;
    }

    fn clearRecovery(self: *Registry, record: *Recovery) void {
        record.* = .{ .generation = record.generation };
        self.recovery_used -= 1;
    }

    pub fn resolveRecovery(self: *Registry, key: RecoveryKey, ticket: Borrow, evidence: enum { confirmed_no_effect, confirmed_effect_reconciled }) !void {
        _ = evidence; // Synthetic qualified evidence; no native authority.
        if (key.epoch != self.epoch or key.slot >= self.recovery.len) return error.Stale;
        const record = &self.recovery[key.slot];
        if (record.state != .unresolved or record.generation != key.generation or !std.meta.eql(record.ticket.?, ticket)) return error.Stale;
        self.clearRecovery(record);
    }

    pub fn returnBorrow(self: *Registry, ticket: Borrow, disposition: Disposition) !?RecoveryKey {
        const slot = try self.lookupBorrow(ticket);
        if (slot.admitted == (disposition == .not_admitted)) return error.Invalid;
        var result: ?RecoveryKey = null;
        if (slot.admitted) {
            for (&self.recovery, 0..) |*record, i| {
                if (record.state != .reserved or !std.meta.eql(record.ticket.?, ticket)) continue;
                if (disposition == .no_effect) {
                    self.clearRecovery(record);
                } else {
                    // Retain known effects too until explicit reconciliation.
                    record.state = .unresolved;
                    record.disposition = disposition;
                    result = .{ .epoch = self.epoch, .slot = i, .generation = record.generation };
                }
                break;
            } else return error.Invalid;
        }
        slot.borrowed = false;
        slot.admitted = false;
        return result;
    }

    pub fn retire(self: *Registry, key: Key) !void {
        const slot = try self.lookup(key);
        if (slot.state == .reserved) {
            self.freeSlot(slot);
        } else {
            slot.state = .retiring;
        }
    }

    pub const Cursor = struct { lease: Key, generation: u64 };
    pub const CloseTicket = struct { lease: Key, generation: u64 };
    pub const CloseDisposition = enum { confirmed_released, confirmed_still_owned, indeterminate };

    pub fn attachCursor(self: *Registry, ticket: Borrow) !Cursor {
        const slot = try self.lookupBorrow(ticket);
        if (self.stopped or slot.state != .job or slot.cursor_active) return error.Invalid;
        if (slot.cursor_generation == std.math.maxInt(u64)) return error.Exhausted;
        slot.cursor_generation += 1;
        slot.cursor_active = true;
        return .{ .lease = ticket.lease, .generation = slot.cursor_generation };
    }

    pub fn retireCursor(self: *Registry, cursor: Cursor) !void {
        const slot = try self.lookup(cursor.lease);
        if (!slot.cursor_active or slot.cursor_generation != cursor.generation) return error.Stale;
        slot.cursor_active = false;
    }

    pub fn nextClose(self: *Registry, key: Key) !CloseTicket {
        const slot = try self.lookup(key);
        if (slot.state != .retiring or slot.borrowed or slot.cursor_active or slot.close_pending or slot.quarantined) return error.Invalid;
        for (self.recovery) |record| {
            if (record.state == .free) continue;
            for (record.dependencies) |dependency| {
                if (std.meta.eql(dependency, key)) return error.Invalid;
            }
        }
        if (slot.close_generation == std.math.maxInt(u64)) return error.Exhausted;
        slot.close_generation += 1;
        slot.close_pending = true;
        return .{ .lease = key, .generation = slot.close_generation };
    }

    pub fn finishClose(self: *Registry, ticket: CloseTicket, disposition: CloseDisposition) !void {
        const slot = try self.lookup(ticket.lease);
        if (!slot.close_pending or slot.close_generation != ticket.generation) return error.Stale;
        slot.close_pending = false;
        switch (disposition) {
            .confirmed_released => self.freeSlot(slot),
            .confirmed_still_owned => {},
            .indeterminate => slot.quarantined = true,
        }
    }

    // Test convenience only: explicitly simulate a confirmed close.
    fn release(self: *Registry, key: Key) !void {
        const ticket = try self.nextClose(key);
        try self.finishClose(ticket, .confirmed_released);
    }
};

test "atomic reservation and publication" {
    var r: Registry = .{ .epoch = 1 };
    const keys = try r.reserve();
    _ = try r.reserve();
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
    try std.testing.expectError(error.Invalid, r.release(keys[1]));
    _ = try r.returnBorrow(ticket, .no_effect);
    try r.release(keys[1]);
    try std.testing.expectError(error.Stale, r.returnBorrow(ticket, .no_effect));
    try r.release(keys[0]);
    const next = try r.reserve();
    try std.testing.expect(next[0].generation != keys[0].generation);
    try std.testing.expectError(error.Stale, r.returnBorrow(ticket, .no_effect));
}

test "partial acquisition and generation exhaustion" {
    var r: Registry = .{ .epoch = 1 };
    const keys = try r.reserve();
    try r.acquire(keys[0], .source, 10);
    try r.retire(keys[1]);
    try r.retire(keys[0]);
    try r.release(keys[0]);
    r.serial = std.math.maxInt(u64);
    try std.testing.expectError(error.Exhausted, r.reserve());
    try std.testing.expectEqual(State.free, r.slots[0].state);
}

// Reconstruct charges from slots, independently of the accounting transitions.
fn checkConservation(r: *const Registry) !void {
    var count: usize = 0;
    for (r.slots) |slot| {
        if (slot.state == .free) {
            try std.testing.expect(slot.owner == null and !slot.borrowed and !slot.admitted);
        } else {
            count += 1;
            try std.testing.expect(slot.owner != null);
            try std.testing.expect(!slot.admitted or slot.borrowed);
            if (slot.close_pending or slot.quarantined) {
                try std.testing.expect(slot.state == .retiring and !slot.borrowed and !slot.cursor_active);
                try std.testing.expect(!(slot.close_pending and slot.quarantined));
            }
        }
    }
    var recovery_count: usize = 0;
    for (r.recovery) |record| {
        if (record.state == .free) continue;
        recovery_count += 1;
        try std.testing.expect(record.ticket != null);
        for (record.dependencies, 0..) |key, role| {
            try std.testing.expect(key.epoch == r.epoch and key.slot < r.slots.len);
            const slot = r.slots[key.slot];
            try std.testing.expect(slot.state != .free and slot.generation == key.generation);
            try std.testing.expectEqual(role, @as(usize, @intFromEnum(slot.role)));
        }
        if (record.state == .reserved) {
            const ticket = record.ticket.?;
            const slot = r.slots[ticket.lease.slot];
            try std.testing.expect(slot.borrowed and slot.admitted and slot.borrow_generation == ticket.generation);
        }
    }
    try std.testing.expectEqual(recovery_count, r.recovery_used);
    try std.testing.expectEqual(count, r.used.leases);
    try std.testing.expectEqual(count, r.used.returns);
    try std.testing.expectEqual(count, r.used.evidence);
}

test "concurrent owners retain independent retirement at saturation" {
    var r: Registry = .{ .epoch = 7 };
    const a = try r.reserve();
    const b = try r.reserve();
    try checkConservation(&r);
    try std.testing.expectError(error.Capacity, r.reserve());
    for ([_][2]Key{ a, b }) |keys| {
        try r.acquire(keys[0], .source, 10);
        try r.acquire(keys[1], .destination, 11);
    }
    try std.testing.expectError(error.Invalid, r.seal(.{ a[0], b[1] }));
    const old = try r.ownerOf(a[0]);
    try r.seal(a);
    try r.publish(a);
    try r.seal(b);
    try r.publish(b);
    try std.testing.expectError(error.Stale, r.retireOwner(old));
    const ticket = try r.borrow(a[0]);
    try r.admit(ticket);
    try r.retireOwner(try r.ownerOf(a[0]));
    try std.testing.expectError(error.Invalid, r.release(a[0]));
    const other = try r.borrow(b[0]);
    try r.admit(other);
    _ = try r.returnBorrow(other, .no_effect);
    try r.retireOwner(try r.ownerOf(b[0]));
    try r.release(b[0]);
    try r.release(b[1]);
    try checkConservation(&r);
    _ = try r.returnBorrow(ticket, .no_effect);
    try r.release(a[0]);
    try r.release(a[1]);
    try checkConservation(&r);
    try std.testing.expectEqual(@as(usize, 0), r.used.leases);
}

test "each budget refusal leaves reservation unchanged" {
    for ([_]Budget{
        .{ .leases = 1, .returns = 4, .evidence = 4 },
        .{ .leases = 4, .returns = 1, .evidence = 4 },
        .{ .leases = 4, .returns = 4, .evidence = 1 },
    }) |limits| {
        var r: Registry = .{ .epoch = 1, .limits = limits };
        try std.testing.expectError(error.Capacity, r.reserve());
        try std.testing.expectEqual(@as(u64, 0), r.serial);
        try checkConservation(&r);
    }
}

test "unknown effects retain both leases and independent recovery obligations" {
    var r: Registry = .{ .epoch = 9 };
    const a = try r.reserve();
    const b = try r.reserve();
    for ([_][2]Key{ a, b }) |keys| {
        try r.acquire(keys[0], .source, 10);
        try r.acquire(keys[1], .destination, 11);
        try r.seal(keys);
        try r.publish(keys);
    }
    const first = try r.borrow(a[0]);
    try r.admit(first);
    try std.testing.expectError(error.Invalid, r.returnBorrow(first, .not_admitted));
    const second = try r.borrow(a[1]);
    try r.admit(second);
    const other = try r.borrow(b[0]);
    try std.testing.expectError(error.Capacity, r.admit(other));
    try checkConservation(&r);
    try r.retireOwner(try r.ownerOf(a[0]));
    const x = (try r.returnBorrow(first, .unknown_effect)).?;
    const y = (try r.returnBorrow(second, .partial_effect)).?;
    try std.testing.expectError(error.Stale, r.returnBorrow(first, .unknown_effect));
    try std.testing.expectError(error.Invalid, r.release(a[0]));
    try std.testing.expectError(error.Invalid, r.release(a[1]));
    try std.testing.expectError(error.Stale, r.resolveRecovery(x, second, .confirmed_effect_reconciled));
    try r.resolveRecovery(x, first, .confirmed_effect_reconciled);
    try std.testing.expectError(error.Stale, r.resolveRecovery(x, first, .confirmed_effect_reconciled));
    try std.testing.expectError(error.Invalid, r.release(a[0]));
    try r.admit(other);
    _ = try r.returnBorrow(other, .no_effect);
    try r.retireOwner(try r.ownerOf(b[0]));
    try r.release(b[0]);
    try r.release(b[1]);
    try checkConservation(&r);
    try r.resolveRecovery(y, second, .confirmed_effect_reconciled);
    try r.release(a[0]);
    try r.release(a[1]);
    try checkConservation(&r);
    try std.testing.expectEqual(@as(usize, 0), r.recovery_used);
}

test "cursor and exact close tickets retain custody through retirement" {
    var r: Registry = .{ .epoch = 12 };
    const keys = try r.reserve();
    try r.acquire(keys[0], .source, 10);
    try r.acquire(keys[1], .destination, 11);
    try r.seal(keys);
    try r.publish(keys);
    const borrow_ticket = try r.borrow(keys[0]);
    const cursor = try r.attachCursor(borrow_ticket);
    _ = try r.returnBorrow(borrow_ticket, .not_admitted);
    try r.retireOwner(try r.ownerOf(keys[0]));
    try std.testing.expectError(error.Invalid, r.nextClose(keys[0]));
    try r.retireCursor(cursor);
    try std.testing.expectError(error.Stale, r.retireCursor(cursor));
    const first = try r.nextClose(keys[0]);
    try std.testing.expectError(error.Invalid, r.nextClose(keys[0]));
    try r.finishClose(first, .confirmed_still_owned);
    const second = try r.nextClose(keys[0]);
    try std.testing.expectError(error.Stale, r.finishClose(first, .confirmed_released));
    try r.finishClose(second, .indeterminate);
    try std.testing.expectError(error.Stale, r.finishClose(second, .confirmed_released));
    try std.testing.expectError(error.Invalid, r.nextClose(keys[0]));
    try r.release(keys[1]);
    try checkConservation(&r);
    try std.testing.expectEqual(@as(usize, 1), r.used.leases);
    try std.testing.expect(r.slots[keys[0].slot].quarantined);
    const other = try r.reserve();
    try r.retire(other[0]);
    try r.retire(other[1]);
    try checkConservation(&r);
}
