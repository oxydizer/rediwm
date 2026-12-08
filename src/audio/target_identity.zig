//! Pure authorization model. No backend capability is enabled by default.
const std = @import("std");

pub const Category = enum { sink, source, stream };
pub const Capability = enum { unqualified, serial_index };
pub const Identity = struct {
    epoch: u64,
    category: Category,
    serial: u64,
    index: u32,
    monitor: bool = false,

    pub fn valid(self: Identity, capability: Capability) bool {
        return capability == .serial_index and self.epoch != 0 and
            self.index != 0 and self.index != std.math.maxInt(u32) and
            self.serial == @as(u64, self.index) and
            (!self.monitor or self.category == .source);
    }

    pub fn matches(self: Identity, live: Identity, capability: Capability) bool {
        return self.valid(capability) and live.valid(capability) and
            std.meta.eql(self, live);
    }
};

pub const Target = union(enum) {
    dynamic_default: enum { sink, source },
    explicit: Identity,
};

pub const Outcome = enum {
    rejected,
    queued,
    deferred,
    dispatched,
    confirmed,
    failed,
    unknown,
};

test "explicit identity requires qualified nonreserved exact serial mapping" {
    const id: Identity = .{ .epoch = 1, .category = .sink, .serial = 42, .index = 42 };
    try std.testing.expect(id.valid(.serial_index));
    try std.testing.expect(!id.valid(.unqualified));
    var other = id;
    other.index = 0;
    other.serial = 0;
    try std.testing.expect(!other.valid(.serial_index));
    other.index = std.math.maxInt(u32);
    other.serial = other.index;
    try std.testing.expect(!other.valid(.serial_index));
    other = id;
    other.serial += @as(u64, 1) << 32;
    try std.testing.expect(!other.valid(.serial_index));
}

test "identity rejects replacement epoch category and monitor alias" {
    const id: Identity = .{ .epoch = 1, .category = .source, .serial = 42, .index = 42 };
    try std.testing.expect(id.matches(id, .serial_index));
    var other = id;
    other.epoch += 1;
    try std.testing.expect(!id.matches(other, .serial_index));
    other = id;
    other.category = .sink;
    try std.testing.expect(!id.matches(other, .serial_index));
    other = id;
    other.monitor = true;
    try std.testing.expect(!id.matches(other, .serial_index));
    other = id;
    other.serial += 1;
    other.index += 1;
    try std.testing.expect(!id.matches(other, .serial_index));
    try std.testing.expect(!id.matches(id, .unqualified));
}

pub const LiveEvidence = struct {
    epoch: u64,
    capability: Capability = .unqualified,
    complete: bool = false,
    objects: []const Identity,

    // Borrowed evidence is used only during this synchronous check.
    // The returned identity is owned by value.
    pub fn resolveExplicit(self: LiveEvidence, expected: Identity) ?Identity {
        if (!self.complete or expected.epoch != self.epoch or
            !expected.valid(self.capability)) return null;
        var found: ?Identity = null;
        for (self.objects) |live| {
            if (live.category != expected.category or live.index != expected.index) continue;
            if (found != null or !expected.matches(live, self.capability)) return null;
            found = live;
        }
        return found;
    }
};

test "explicit resolution rejects absent incomplete and ambiguous evidence" {
    const id: Identity = .{ .epoch = 1, .category = .sink, .serial = 42, .index = 42 };
    const objects = [_]Identity{id};
    var evidence: LiveEvidence = .{ .epoch = 1, .capability = .serial_index, .complete = true, .objects = &objects };
    try std.testing.expectEqual(id, evidence.resolveExplicit(id).?);
    evidence.complete = false;
    try std.testing.expect(evidence.resolveExplicit(id) == null);
    evidence.complete = true;
    evidence.objects = &.{};
    try std.testing.expect(evidence.resolveExplicit(id) == null);
    const duplicate = [_]Identity{ id, id };
    evidence.objects = &duplicate;
    try std.testing.expect(evidence.resolveExplicit(id) == null);
    evidence.objects = &objects;
    evidence.epoch = 2;
    try std.testing.expect(evidence.resolveExplicit(id) == null);
}

test "explicit resolution never substitutes a new default or replacement" {
    const id: Identity = .{ .epoch = 1, .category = .source, .serial = 42, .index = 42 };
    var replacement = id;
    replacement.monitor = true;
    var other = id;
    other.index = 43;
    other.serial = 43;
    const objects = [_]Identity{ replacement, other };
    const evidence: LiveEvidence = .{ .epoch = 1, .capability = .serial_index, .complete = true, .objects = &objects };
    try std.testing.expect(evidence.resolveExplicit(id) == null);
    try std.testing.expectEqual(other, evidence.resolveExplicit(other).?);
}
