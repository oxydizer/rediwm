//! Recovery policy for discovery requests, never playback commands.
const std = @import("std");

pub const initial_ms: u32 = 250;
pub const maximum_ms: u32 = 8000;

pub const Backoff = struct {
    deadline: ?i64 = null,
    delay_ms: u32 = initial_ms,

    /// Coalesce demand without moving an already scheduled deadline.
    pub fn deferUntil(self: *Backoff, now: i64) void {
        if (self.deadline != null) return;
        self.deadline = now +| @as(i64, self.delay_ms);
        self.delay_ms = @min(self.delay_ms * 2, maximum_ms);
    }

    pub fn promote(self: *Backoff, now: i64) bool {
        const deadline = self.deadline orelse return false;
        if (now < deadline) return false;
        self.deadline = null;
        return true;
    }

    pub fn reset(self: *Backoff) void {
        self.* = .{};
    }
};

pub fn transient(err: anyerror) bool {
    return switch (err) {
        error.Timeout, error.OutOfMemory => true,
        else => false,
    };
}

test "recovery coalesces demand and caps delay" {
    var retry: Backoff = .{};
    var now: i64 = 100;
    for ([_]i64{ 250, 500, 1000, 2000, 4000, 8000, 8000 }) |delay| {
        retry.deferUntil(now);
        retry.deferUntil(now + 1);
        try std.testing.expectEqual(@as(?i64, now + delay), retry.deadline);
        try std.testing.expect(!retry.promote(now + delay - 1));
        now += delay;
        try std.testing.expect(retry.promote(now));
        try std.testing.expect(!retry.promote(now));
    }
    retry.reset();
    try std.testing.expectEqual(initial_ms, retry.delay_ms);
    try std.testing.expect(retry.deadline == null);
}

test "capacity and protocol failures are not timed retries" {
    try std.testing.expect(transient(error.Timeout));
    try std.testing.expect(transient(error.OutOfMemory));
    try std.testing.expect(!transient(error.QueueFull));
    try std.testing.expect(!transient(error.TooManyPendingCalls));
    try std.testing.expect(!transient(error.InvalidReply));
    try std.testing.expect(!transient(error.Disconnected));
}
