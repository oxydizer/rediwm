//! One caller owns a private fixture keyboard chord at a time. Physical
//! events never borrow this lease. The caller must cancel before real input,
//! focus authority changes, or loss of the fixture.
const std = @import("std");

pub const Lease = struct {
    pub const Codes = std.StaticBitSet(0x300);
    owner: ?u64 = null,
    keys: Codes = .empty,

    pub fn transition(self: *Lease, caller: u64, code: u32, pressed: bool) !void {
        if (code == 0 or code >= Codes.bit_length) return error.InvalidKey;
        if (self.owner) |owner| {
            if (owner != caller) return error.Busy;
        } else if (!pressed) return error.KeyNotHeld;
        if (self.keys.isSet(code) == pressed) return if (pressed) error.KeyAlreadyHeld else error.KeyNotHeld;
        self.keys.setValue(code, pressed);
        self.owner = if (self.keys.findFirstSet() != null) caller else null;
    }

    /// A diagnostic view of this exact caller's lease, never the physical
    /// keyboard or another IPC connection. No transition or cancellation.
    pub fn readHeld(self: *const Lease, caller: u64, out: []u32) !usize {
        if (self.owner != caller) return 0;
        var count: usize = 0;
        var keys = self.keys.iterator(.{});
        while (keys.next()) |code| {
            if (count == out.len) return error.NoSpaceLeft;
            out[count] = @intCast(code);
            count += 1;
        }
        return count;
    }

    pub fn cancel(self: *Lease, caller: ?u64) Codes {
        if (caller != null and self.owner != caller) return .empty;
        const held = self.keys;
        self.* = .{};
        return held;
    }
};

test "native read IPC key lease owns a complete chord and rejects cross-caller release" {
    var lease: Lease = .{};
    const t = std.testing;
    try t.expectError(error.KeyNotHeld, lease.transition(1, 30, false));
    try t.expectError(error.InvalidKey, lease.transition(1, 0, true));
    try t.expectError(error.InvalidKey, lease.transition(1, 768, true));
    try lease.transition(1, 125, true);
    try lease.transition(1, 30, true);
    try t.expectError(error.KeyAlreadyHeld, lease.transition(1, 30, true));
    try t.expectError(error.Busy, lease.transition(2, 30, false));
    try t.expectError(error.Busy, lease.transition(2, 31, true));
    try t.expect(lease.cancel(2).findFirstSet() == null);
    try lease.transition(1, 30, false);
    try t.expectEqual(@as(?u64, 1), lease.owner);
    const held = lease.cancel(1);
    try t.expect(held.isSet(125) and !held.isSet(30));
    try t.expectEqual(@as(?u64, null), lease.owner);
    try lease.transition(2, 31, true);
    try lease.transition(2, 31, false);
    try t.expectEqual(@as(?u64, null), lease.owner);
}

test "fixture read-only held keys are filtered by caller and reflect real lease cancellation" {
    const t = std.testing;
    var lease: Lease = .{};
    var out: [4]u32 = @splat(0);
    try lease.transition(7, 125, true);
    try lease.transition(7, 30, true);
    try t.expectEqual(@as(usize, 0), try lease.readHeld(8, &out));
    try t.expectEqual(@as(usize, 2), try lease.readHeld(7, &out));
    try t.expectEqualSlices(u32, &.{ 30, 125 }, out[0..2]);
    try t.expectError(error.NoSpaceLeft, lease.readHeld(7, out[0..1]));
    try t.expectEqual(@as(?u64, 7), lease.owner);
    try lease.transition(7, 30, false);
    try t.expectEqual(@as(usize, 1), try lease.readHeld(7, &out));
    try t.expectEqual(@as(u32, 125), out[0]);
    _ = lease.cancel(7);
    try t.expectEqual(@as(usize, 0), try lease.readHeld(7, &out));
}
