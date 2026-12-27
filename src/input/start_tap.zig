//! Shared policy for a lone Super gesture. Backends own device identity,
//! physical key accounting, XKB lookup, authorization and input routing.
//! The reducer has no timers, allocation, focus mutations or key synthesis.
const std = @import("std");

pub fn superSymbol(sym: u32) bool {
    // XKB_KEY_Super_L and XKB_KEY_Super_R, stable X11/XKB keysyms.
    return sym == 0xffeb or sym == 0xffec;
}

/// Virtual input and explicit bindings (including no-op) cannot arm a tap.
/// The caller supplies the actual keymap symbol and binding lookup result.
pub fn symbolAllowed(sym: u32, virtual: bool, bound: bool) bool {
    return superSymbol(sym) and !virtual and !bound;
}

pub const PressReceipt = struct {
    pressed: bool = false,
    genuine: bool = false,
    lone: bool = false,
    unmodified: bool = false,
    permitted: bool = false,

    /// A caller can check this before consulting an expensive shell policy.
    pub fn physicalAllowed(self: PressReceipt) bool {
        return self.pressed and self.genuine and self.lone and self.unmodified and self.permitted;
    }
};

/// Classic uses a keyboard object as owner. Clint's direct adapter proves
/// a unique physical keyboard transition before the aggregate seat event;
/// the nested parent exposes only one seat-wide keyboard identity.
pub fn Lease(comptime Owner: type) type {
    return struct {
        const Self = @This();
        owner: Owner,
        code: u32,

        pub fn arm(owner: Owner, code: u32, receipt: PressReceipt, symbol_allowed: bool) ?Self {
            if (!receipt.physicalAllowed() or !symbol_allowed) return null;
            return .{ .owner = owner, .code = code };
        }

        /// Every key event retires the previous lease, including a consumed
        /// shortcut or wrong release. Other input sources cancel the same
        /// optional lease by setting it to null. No synthesized release.
        pub fn take(pending: *?Self) ?Self {
            const previous = pending.*;
            pending.* = null;
            return previous;
        }

        /// This is only a receipt, not permission to mutate shell focus.
        /// The adapter delivers the ordinary release before toggling and
        /// rechecks its live modal/lock/seat conditions.
        pub fn matchesRelease(pending: ?Self, owner: Owner, code: u32, pressed: bool, genuine: bool) bool {
            const key = pending orelse return false;
            return !pressed and genuine and key.owner == owner and key.code == code;
        }
    };
}

const ready: PressReceipt = .{ .pressed = true, .genuine = true, .lone = true, .unmodified = true, .permitted = true };

test "shared Start tap rejects bindings and virtual or non-Super symbols" {
    const t = std.testing;
    try t.expect(symbolAllowed(0xffeb, false, false));
    try t.expect(symbolAllowed(0xffec, false, false));
    try t.expect(!symbolAllowed(0xffeb, false, true)); // explicit no-op
    try t.expect(!symbolAllowed(0xffec, true, false));
    try t.expect(!symbolAllowed(' ', false, false)); // ordinary chord key
    try t.expect(!symbolAllowed(0xffe9, false, false)); // Alt_L
}

test "shared Start tap refuses held or synthetic input and modal policy" {
    const t = std.testing;
    const Tap = Lease(u8);
    try t.expect(Tap.arm(1, 125, ready, false) == null);
    inline for (.{ "pressed", "genuine", "lone", "unmodified", "permitted" }) |field| {
        var denied = ready;
        @field(denied, field) = false;
        try t.expect(Tap.arm(1, 125, denied, true) == null);
    }
    try t.expect(Tap.arm(1, 125, ready, true) != null);
}

test "shared Start tap consumes one receipt and cannot steal another owner or key" {
    const t = std.testing;
    var a: u8 = 0;
    var b: u8 = 0;
    const Tap = Lease(*u8);
    var pending = Tap.arm(&a, 125, ready, true);
    const receipt = Tap.take(&pending);
    try t.expect(pending == null);
    try t.expect(!Tap.matchesRelease(receipt, &b, 125, false, true));
    try t.expect(!Tap.matchesRelease(receipt, &a, 126, false, true));
    try t.expect(!Tap.matchesRelease(receipt, &a, 125, true, true));
    try t.expect(!Tap.matchesRelease(receipt, &a, 125, false, false)); // unplug
    try t.expect(Tap.matchesRelease(receipt, &a, 125, false, true));
    try t.expect(!Tap.matchesRelease(Tap.take(&pending), &a, 125, false, true)); // duplicate release
    pending = Tap.arm(&a, 126, ready, true);
    _ = Tap.take(&pending); // any chord press, even if consumed
    try t.expect(!Tap.matchesRelease(Tap.take(&pending), &a, 126, false, true));
    pending = Tap.arm(&a, 125, ready, true);
    pending = null; // pointer/lock/keymap/focus/device cancellation
    try t.expect(!Tap.matchesRelease(Tap.take(&pending), &a, 125, false, true));
}
