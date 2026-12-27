//! Which keys are physically down, on which keyboard. The seat only knows the
//! ones a client was told about: shortcuts, the lock and input methods consume
//! theirs. A keymap must not change under any of them.
const std = @import("std");

/// `Device` identifies a keyboard while it is plugged in.
pub fn For(comptime Device: type) type {
    return struct {
        const Self = @This();
        pub const Codes = std.StaticBitSet(0x300); // up to KEY_MAX
        const Keyboards = std.AutoHashMapUnmanaged(Device, Codes);

        keyboards: Keyboards = .empty,

        pub fn add(self: *Self, a: std.mem.Allocator, device: Device) !void {
            try self.keyboards.put(a, device, .empty);
        }

        pub fn observe(self: *Self, device: Device, code: u32, pressed: bool) void {
            const codes = self.keyboards.getPtr(device) orelse return;
            if (code < Codes.bit_length) codes.setValue(code, pressed);
        }

        /// The keyboard is gone. Returns the keys only it still held.
        pub fn remove(self: *Self, device: Device) Codes {
            var alone = (self.keyboards.fetchRemove(device) orelse return .empty).value;
            var others = self.keyboards.valueIterator();
            while (others.next()) |codes| alone.setIntersection(codes.complement());
            return alone;
        }

        /// Null means the device/code was never enrolled.
        pub fn down(self: *const Self, device: Device, code: u32) ?bool {
            const keys = self.keyboards.get(device) orelse return null;
            if (code >= Codes.bit_length) return null;
            return keys.isSet(code);
        }

        /// Admit a tap candidate only from an enrolled device and a genuine
        /// transition. A press with another physical key held cannot begin it.
        pub fn tapTransition(self: *const Self, device: Device, code: u32, pressed: bool) bool {
            const was_down = self.down(device, code) orelse return false;
            return was_down != pressed and (!pressed or !self.any());
        }

        pub fn any(self: *const Self) bool {
            var all = self.keyboards.valueIterator();
            while (all.next()) |codes| if (codes.findFirstSet() != null) return true;
            return false;
        }

        pub fn deinit(self: *Self, a: std.mem.Allocator) void {
            self.keyboards.deinit(a);
        }
    };
}

test "native held keys end with the last keyboard that holds one" {
    const t = std.testing;
    var held: For(u8) = .{};
    defer held.deinit(t.allocator);
    try held.add(t.allocator, 1);
    try held.add(t.allocator, 2);
    try t.expect(!held.any());
    // The same key on both: libinput reports the seat one press and one release.
    held.observe(1, 30, true);
    held.observe(2, 30, true);
    held.observe(1, 30, false);
    try t.expect(held.any());
    held.observe(2, 30, false);
    try t.expect(!held.any());
    // Unplugged with keys down: a key the other one also holds stays down.
    held.observe(1, 30, true);
    held.observe(1, 125, true);
    held.observe(2, 125, true);
    const alone = held.remove(1);
    try t.expect(alone.isSet(30) and !alone.isSet(125) and held.any());
    try t.expect(held.remove(2).isSet(125) and !held.any());
    // Unknown keyboards and codes are ignored, not stored.
    held.observe(1, 30, true);
    try held.add(t.allocator, 1);
    held.observe(1, 0x300, true);
    try t.expect(!held.any() and held.remove(9).findFirstSet() == null);
}

test "native held keys lone Super gesture rejects duplicate and other keyboards" {
    const t = std.testing;
    var held: For(u8) = .{};
    defer held.deinit(t.allocator);
    try held.add(t.allocator, 1);
    try held.add(t.allocator, 2);
    try t.expect(!held.tapTransition(3, 125, true));
    try t.expect(held.tapTransition(1, 125, true));
    held.observe(1, 125, true);
    try t.expect(!held.tapTransition(1, 125, true));
    try t.expect(!held.tapTransition(2, 125, true));
    try t.expect(!held.tapTransition(2, 126, true));
    try t.expect(!held.tapTransition(2, 125, false));
    held.observe(2, 125, true);
    try t.expect(held.tapTransition(1, 125, false));
    held.observe(1, 125, false);
    try t.expect(held.any());
    _ = held.remove(2);
    try t.expect(!held.any() and !held.tapTransition(2, 125, false));
    try t.expect(held.tapTransition(1, 126, true));
}

test "native held keys consumed console chord still fences lone Super until final aggregate release" {
    const t = std.testing;
    var held: For(u8) = .{};
    defer held.deinit(t.allocator);
    try held.add(t.allocator, 1);
    try held.add(t.allocator, 2);
    // The console handler keeps F3 out of the client/gesture ledger. The
    // direct input physical ledger sees it before that decision, though.
    held.observe(1, 29, true); // Ctrl
    held.observe(1, 56, true); // Alt
    held.observe(1, 61, true); // consumed F3
    held.observe(1, 56, false);
    held.observe(1, 29, false);
    try t.expect(!held.tapTransition(2, 125, true));
    held.observe(2, 125, true);
    held.observe(2, 125, false);
    // The duplicate F3 must not end the consumed aggregate pair when one
    // keyboard disappears. Only the last physical owner produces its up.
    try t.expect(!held.tapTransition(2, 61, true));
    held.observe(2, 61, true);
    const first = held.remove(1);
    try t.expect(!first.isSet(61) and held.any());
    try t.expect(!held.tapTransition(2, 125, true));
    const last = held.remove(2);
    try t.expect(last.isSet(61) and !held.any());
    try held.add(t.allocator, 2);
    try t.expect(held.tapTransition(2, 125, true));
}
