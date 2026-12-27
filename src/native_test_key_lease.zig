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
