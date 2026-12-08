const std = @import("std");
const identity = @import("target_identity.zig");

pub fn Publication(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        pub const Ticket = struct { epoch: u64, revision: u64 };
        epoch: u64 = 0,
        revision: u64 = 0,
        active: ?Ticket = null,
        ready: bool = false,
        complete: bool = false,
        scratch: [capacity]identity.Identity = undefined,
        scratch_len: usize = 0,
        failed: bool = false,
        published: [capacity]identity.Identity = undefined,
        published_len: usize = 0,

        pub fn reset(self: *Self, epoch: u64) void {
            self.* = .{ .epoch = epoch };
        }

        pub fn invalidate(self: *Self) void {
            self.complete = false;
            if (self.active != null) self.failed = true;
        }

        pub fn begin(self: *Self) ?Ticket {
            if (!self.ready or self.epoch == 0 or self.active != null or
                self.revision == std.math.maxInt(u64)) return null;
            self.revision += 1;
            self.complete = false;
            self.scratch_len = 0;
            self.failed = false;
            const ticket: Ticket = .{ .epoch = self.epoch, .revision = self.revision };
            self.active = ticket;
            return ticket;
        }

        fn owns(self: *const Self, ticket: Ticket) bool {
            return if (self.active) |active| std.meta.eql(active, ticket) else false;
        }

        pub fn append(self: *Self, ticket: Ticket, entry: identity.Identity) void {
            if (!self.owns(ticket) or self.failed) return;
            if (entry.epoch != self.epoch or self.scratch_len == capacity) {
                self.failed = true;
                return;
            }
            self.scratch[self.scratch_len] = entry;
            self.scratch_len += 1;
        }

        pub fn finish(self: *Self, ticket: Ticket, success: bool) bool {
            if (!self.owns(ticket)) return false;
            self.active = null;
            if (!success or self.failed or !self.ready) return false;
            @memcpy(self.published[0..self.scratch_len], self.scratch[0..self.scratch_len]);
            self.published_len = self.scratch_len;
            self.complete = true;
            return true;
        }

        pub fn evidence(self: *const Self, capability: identity.Capability) identity.LiveEvidence {
            return .{ .epoch = self.epoch, .capability = capability,
                .complete = self.ready and self.complete,
                .objects = self.published[0..self.published_len] };
        }
    };
}

const item: identity.Identity = .{ .epoch = 1, .category = .sink, .serial = 42, .index = 42 };

test "single flight and invalidation during collection" {
    var p: Publication(2) = .{ .epoch = 1, .ready = true };
    const a = p.begin().?;
    try std.testing.expect(p.begin() == null);
    p.append(a, item);
    p.invalidate();
    try std.testing.expect(!p.finish(a, true));
    const b = p.begin().?;
    p.append(b, item);
    try std.testing.expect(p.finish(b, true));
    try std.testing.expect(p.evidence(.serial_index).resolveExplicit(item) != null);
    p.invalidate();
    try std.testing.expect(p.evidence(.serial_index).resolveExplicit(item) == null);
}

test "negative completion and overflow cannot publish partial evidence" {
    var p: Publication(1) = .{ .epoch = 1, .ready = true };
    const a = p.begin().?;
    p.append(a, item);
    try std.testing.expect(!p.finish(a, false));
    const b = p.begin().?;
    p.append(b, item);
    p.append(b, item);
    try std.testing.expect(!p.finish(b, true));
    try std.testing.expect(!p.evidence(.serial_index).complete);
}

test "late callbacks cannot affect a new epoch" {
    var p: Publication(1) = .{ .epoch = 1, .ready = true };
    const a = p.begin().?;
    p.reset(2);
    try std.testing.expect(p.begin() == null);
    p.ready = true;
    const b = p.begin().?;
    p.append(a, item);
    try std.testing.expect(!p.finish(a, true));
    try std.testing.expect(p.finish(b, true));
    try std.testing.expectEqual(@as(usize, 0), p.evidence(.serial_index).objects.len);
}
