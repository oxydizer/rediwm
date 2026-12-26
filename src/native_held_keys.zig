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
