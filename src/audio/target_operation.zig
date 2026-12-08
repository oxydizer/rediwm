const std = @import("std");
const identity = @import("target_identity.zig");

pub const Key = struct { epoch: u64, sequence: u64 };
pub const Command = union(enum) {
    volume: f32,
    relative: f32,
    balance: f32,
    mute: bool,
    toggle_mute,
};
pub const Operation = struct {
    key: Key,
    target: identity.Target,
    command: Command,
    outcome: identity.Outcome = .queued,

    // Completion belongs to the exact operation, never to a recycled slot.
    pub fn transition(self: *Operation, key: Key, next: identity.Outcome) bool {
        if (!std.meta.eql(self.key, key)) return false;
        const allowed = switch (self.outcome) {
            .queued => next == .rejected or next == .deferred or next == .dispatched,
            .deferred => next == .rejected or next == .dispatched or next == .failed,
            .dispatched => next == .confirmed or next == .failed or next == .unknown,
            .rejected, .confirmed, .failed, .unknown => false,
        };
        if (!allowed) return false;
        self.outcome = next;
        return true;
    }
};

pub fn Queue(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        items: [capacity]Operation = undefined,
        len: usize = 0,

        pub fn push(self: *Self, operation: Operation) bool {
            if (self.len == capacity or operation.outcome != .queued or
                operation.key.epoch == 0 or operation.key.sequence == 0) return false;
            for (self.items[0..self.len]) |item| {
                if (std.meta.eql(item.key, operation.key)) return false;
            }
            self.items[self.len] = operation;
            self.len += 1;
            return true;
        }

        pub fn pop(self: *Self) ?Operation {
            if (self.len == 0) return null;
            const first = self.items[0];
            for (1..self.len) |i| self.items[i - 1] = self.items[i];
            self.len -= 1;
            return first;
        }
    };
}

fn example(sequence: u64) Operation {
    return .{
        .key = .{ .epoch = 1, .sequence = sequence },
        .target = .{ .dynamic_default = .sink },
        .command = .{ .relative = 0.05 },
    };
}

test "queue rejects overflow and duplicate pending keys without losing FIFO order" {
    var queue: Queue(2) = .{};
    try std.testing.expect(queue.push(example(1)));
    try std.testing.expect(!queue.push(example(1)));
    try std.testing.expect(queue.push(example(2)));
    try std.testing.expect(!queue.push(example(3)));
    try std.testing.expectEqual(@as(u64, 1), queue.pop().?.key.sequence);
    try std.testing.expectEqual(@as(u64, 2), queue.pop().?.key.sequence);
    try std.testing.expect(queue.pop() == null);
}

test "deferred work is not confirmed and stale completion cannot retire current work" {
    var op = example(1);
    try std.testing.expect(op.transition(op.key, .deferred));
    try std.testing.expect(!op.transition(op.key, .confirmed));
    try std.testing.expect(op.transition(op.key, .dispatched));
    try std.testing.expect(!op.transition(example(2).key, .confirmed));
    try std.testing.expect(op.transition(op.key, .unknown));
    try std.testing.expect(!op.transition(op.key, .confirmed));
}

test "rejection before dispatch is terminal" {
    var op = example(1);
    try std.testing.expect(op.transition(op.key, .rejected));
    try std.testing.expect(!op.transition(op.key, .dispatched));
}

pub const Allocator = struct {
    epoch: u64 = 0,
    sequence: u64 = 0,
    active: bool = false,

    pub fn begin(self: *Allocator) bool {
        if (self.active or self.epoch == std.math.maxInt(u64)) return false;
        self.epoch += 1;
        self.sequence = 0;
        self.active = true;
        return true;
    }

    pub fn retire(self: *Allocator) void {
        self.active = false;
    }

    pub fn allocate(self: *Allocator) ?Key {
        if (!self.active or self.sequence == std.math.maxInt(u64)) return null;
        self.sequence += 1;
        return .{ .epoch = self.epoch, .sequence = self.sequence };
    }

    pub fn admits(self: Allocator, target: identity.Target, capability: identity.Capability) bool {
        if (!self.active) return false;
        return switch (target) {
            .dynamic_default => true,
            .explicit => |id| id.epoch == self.epoch and id.valid(capability),
        };
    }
};

test "allocator never reuses keys across retirement" {
    var allocator: Allocator = .{};
    try std.testing.expect(allocator.allocate() == null);
    try std.testing.expect(allocator.begin());
    const first = allocator.allocate().?;
    try std.testing.expect(!allocator.begin());
    allocator.retire();
    try std.testing.expect(allocator.allocate() == null);
    try std.testing.expect(allocator.begin());
    const second = allocator.allocate().?;
    try std.testing.expect(first.epoch != second.epoch);
    try std.testing.expectEqual(first.sequence, second.sequence);
}

test "allocator exhaustion fails closed" {
    var allocator: Allocator = .{ .epoch = 1, .sequence = std.math.maxInt(u64), .active = true };
    try std.testing.expect(allocator.allocate() == null);
    allocator.retire();
    allocator.epoch = std.math.maxInt(u64);
    try std.testing.expect(!allocator.begin());
    try std.testing.expect(allocator.allocate() == null);
}

test "admission requires active epoch and qualified explicit identity" {
    var allocator: Allocator = .{};
    try std.testing.expect(allocator.begin());
    const target: identity.Target = .{ .explicit = .{
        .epoch = allocator.epoch, .category = .sink, .serial = 42, .index = 42,
    } };
    try std.testing.expect(allocator.admits(target, .serial_index));
    try std.testing.expect(!allocator.admits(target, .unqualified));
    try std.testing.expect(allocator.admits(.{ .dynamic_default = .sink }, .unqualified));
    allocator.retire();
    try std.testing.expect(!allocator.admits(target, .serial_index));
    try std.testing.expect(allocator.begin());
    try std.testing.expect(!allocator.admits(target, .serial_index));
}
