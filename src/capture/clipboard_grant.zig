//! One user-initiated capture may publish its encoded result only while
//! the session, selection revision and latest capture intent are current.
const std = @import("std");

pub const max_image_bytes = 64 * 1024 * 1024;
pub const Grant = struct {
    capture_epoch: u64,
    selection_revision: u64,
    sequence: u64,

    pub fn matches(self: Grant, current: Grant, active: bool) bool {
        return active and self.sequence != 0 and self.capture_epoch == current.capture_epoch and
            self.selection_revision == current.selection_revision and self.sequence == current.sequence;
    }
};

pub fn nextSequence(previous: u64) u64 {
    const next = previous +% 1;
    return if (next == 0) 1 else next;
}

// The trusted PNG encoder owns format validation; this is the transport envelope.
pub fn boundedPng(bytes: []const u8) bool {
    return bytes.len >= 24 and bytes.len <= max_image_bytes and std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n");
}

test "native capture clipboard grant retires on lock, newer capture and selection replacement" {
    const granted: Grant = .{ .capture_epoch = 1, .selection_revision = 4, .sequence = 9 };
    try std.testing.expect(granted.matches(granted, true));
    try std.testing.expect(!granted.matches(granted, false));
    var changed = granted;
    changed.capture_epoch += 1;
    try std.testing.expect(!granted.matches(changed, true));
    changed = granted;
    changed.selection_revision += 1;
    try std.testing.expect(!granted.matches(changed, true));
    changed = granted;
    changed.sequence = nextSequence(changed.sequence);
    try std.testing.expect(!granted.matches(changed, true));
    changed.sequence = 0;
    try std.testing.expect(!changed.matches(changed, true));
    try std.testing.expectEqual(@as(u64, 1), nextSequence(std.math.maxInt(u64)));
}

test "native capture clipboard accepts only bounded encoded PNG payloads" {
    var png: [24]u8 = @splat(0);
    @memcpy(png[0..8], "\x89PNG\r\n\x1a\n");
    try std.testing.expect(boundedPng(&png));
    try std.testing.expect(!boundedPng(png[0..8]));
    png[0] = 0;
    try std.testing.expect(!boundedPng(&png));
}
