//!  A mode is not visible when offered or even when acknowledged. The
//!  private native XDG host's ordinary acquired update is the visibility point.
//!  A generation distinguishes decoration objects, not just configure serials.
const std = @import("std");

pub const Mode = enum(u32) { client = 1, server = 2 };

pub fn capture(active_generation: ?u64, reset: bool, ack_generation: u64, ack_mode: u32) ?Mode {
    if (active_generation) |generation| {
        if (generation == 0 or generation != ack_generation) return null;
        return switch (ack_mode) {
            1 => .client,
            2 => .server,
            else => null,
        };
    }
    return if (reset) .client else null;
}

test "native read IPC decoration mode is captured only for the current object generation" {
    const t = std.testing;
    try t.expect(capture(null, false, 0, 0) == null);
    try t.expect(capture(1, false, 0, 0) == null);
    try t.expectEqual(Mode.server, capture(1, false, 1, 2).?);
    try t.expectEqual(Mode.client, capture(1, false, 1, 1).?);
    try t.expect(capture(2, false, 1, 2) == null);
    try t.expect(capture(2, false, 2, 0) == null);
    try t.expect(capture(2, false, 2, 100) == null);
    try t.expectEqual(Mode.client, capture(null, true, 1, 2).?);
    // Destroy and recreate before the next commit must retain the previous
    // acquired state until the new object has an acknowledged offer.
    try t.expect(capture(2, true, 1, 2) == null);
    try t.expectEqual(Mode.server, capture(2, true, 2, 2).?);
}
