//! Opt-in test adapter for externally supplied touchpad momentum. No loader
//! work occurs without an explicit absolute library name. The model sees
//! logical pixels that have already been delivered to the one shell target.
const std = @import("std");

// Use the same ABI and validation as first-party client viewports.
pub const Api = @import("touchpad_momentum").Api;
pub const validTick = @import("touchpad_momentum").validTick;

/// The identity of the physical pad, current seat/layout, popup incarnation
/// and exact retained widget tree. Pointer motion also revokes the lease.
pub const Scope = struct {
    device: usize,
    epoch: u64,
    layout: u64,
    popup: u64,
    tree: u64,
    geometry: u64,
    panel: u32,
    x: i32,
    y: i32,

    pub fn matches(self: Scope, other: Scope) bool {
        return std.meta.eql(self, other);
    }
};

/// Libinput can end one axis before another. Keep the raw contact's axis
/// occupancy even when DWT suppresses the sequence, so a new target cannot
/// inherit the tail of that same gesture. Index 0 is vertical, index 1 horizontal.
pub const Frame = struct {
    before: u2,
    after: u2,
    values: [2]?f64,

    pub fn from(before: u2, values: [2]?f64) Frame {
        var after = before;
        inline for (0..2) |i| {
            if (values[i]) |value| {
                const bit: u2 = @as(u2, 1) << i;
                if (value == 0) after &= ~bit else after |= bit;
            }
        }
        return .{ .before = before, .after = after, .values = values };
    }

    pub fn begins(self: Frame) bool {
        return self.before == 0 and self.after != 0;
    }

    pub fn ends(self: Frame) bool {
        return self.before != 0 and self.after == 0;
    }

    pub fn admitted(self: Frame, axes: [2]bool) bool {
        var present = false;
        for (self.values, axes) |value, allowed| {
            if (value) |delta| {
                present = true;
                if (!allowed or !std.math.isFinite(delta)) return false;
            }
        }
        return present;
    }
};

test "a raw finger sequence ends only after both axes stop and cannot be partially admitted" {
    const t = std.testing;
    const first = Frame.from(0, .{ 2, 3 });
    try t.expect(first.begins() and !first.ends());
    try t.expect(first.admitted(.{ true, true }));
    try t.expect(!first.admitted(.{ true, false }));
    const partial = Frame.from(first.after, .{ 0, null });
    try t.expect(!partial.begins() and !partial.ends());
    try t.expect(partial.admitted(.{ true, false }));
    const last = Frame.from(partial.after, .{ null, 0 });
    try t.expect(last.ends());
    try t.expect(!Frame.from(0, .{ 0, 0 }).ends());
    try t.expect(!Frame.from(0, .{ std.math.nan(f64), null }).admitted(.{ true, false }));
}

test "scope rejects a new device, epoch, layout, panel, popup, tree, geometry or pointer location" {
    const t = std.testing;
    const scope: Scope = .{ .device = 1, .epoch = 2, .layout = 3, .popup = 4, .tree = 5, .geometry = 6, .panel = 1, .x = 7, .y = 8 };
    try t.expect(scope.matches(scope));
    inline for (.{ "device", "epoch", "layout", "popup", "tree", "geometry", "panel", "x", "y" }) |name| {
        var changed = scope;
        @field(changed, name) += 1;
        try t.expect(!scope.matches(changed));
    }
}
