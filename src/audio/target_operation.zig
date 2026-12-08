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
