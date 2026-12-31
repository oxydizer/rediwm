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

        /// One update per libinput edge, before seat-wide duplicate collapse.
        /// The result is the lone-tap decision, never device authentication.
        pub inline fn observePhysical(self: *Self, device: Device, code: u32, pressed: bool) bool {
            const tap = self.tapTransition(device, code, pressed);
            self.observe(device, code, pressed);
            return tap;
        }

        pub fn any(self: *const Self) bool {
            var all = self.keyboards.valueIterator();
            while (all.next()) |codes| if (codes.findFirstSet() != null) return true;
            return false;
        }

        // Replay owns one frozen session. Only known, registered physical
        // stand-ins enter its held map. No live enrollment or key delivery.
        const ModalReplay = if (@import("builtin").is_test) struct {
            const Replay = @This();
            const Source = enum { physical, virtual, injected, repeat };
            const Decision = enum { reject, swallow, press };
            held: Self = .{},
            epoch: u64 = 0,
            phase: enum { idle, modal, draining, lost } = .idle,

            fn register(self: *Replay, a: std.mem.Allocator, device: Device) !void {
                if (self.phase != .idle) self.sessionLost();
                if (self.held.keyboards.contains(device)) {
                    self.sessionLost();
                    return error.DuplicateKeyboard;
                }
                try self.held.add(a, device);
            }

            fn unplug(self: *Replay, device: Device) void {
                self.sessionLost();
                _ = self.held.remove(device);
            }

            fn sessionLost(self: *Replay) void {
                self.phase = .lost;
            }

            fn begin(self: *Replay, epoch: u64, modifiers: bool) bool {
                if (self.phase != .idle or epoch <= self.epoch or modifiers or
                    self.held.keyboards.count() == 0 or self.held.any()) return false;
                self.epoch = epoch;
                self.phase = .modal;
                return true;
            }

            fn retire(self: *Replay) void {
                if (self.phase == .modal) self.phase = .draining;
            }

            fn drained(self: *Replay, modifiers: bool) bool {
                if (self.phase != .draining or modifiers or self.held.any()) return false;
                self.phase = .idle;
                return true;
            }

            fn edge(self: *Replay, epoch: u64, device: Device, code: u32, pressed: bool, source: Source) Decision {
                if (source != .physical or epoch != self.epoch or
                    (self.phase != .modal and self.phase != .draining)) return .reject;
                const down_before = self.held.down(device, code) orelse {
                    self.sessionLost();
                    return .reject;
                };
                // A second owner of the same key is ambiguous. Record both
                // so neither release alone can reopen ordinary delivery.
                if (down_before == pressed) self.retire();
                if (pressed) {
                    var devices = self.held.keyboards.valueIterator();
                    while (devices.next()) |codes| if (codes.isSet(code)) {
                        self.retire();
                        break;
                    };
                }
                _ = self.held.observePhysical(device, code, pressed);
                return if (pressed and self.phase == .modal) .press else .swallow;
            }
        } else void;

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

test "modal pre-aggregate keyboard replay quarantines held input and drains only physical owners" {
    const t = std.testing;
    var replay: For(u8).ModalReplay = .{};
    defer replay.held.deinit(t.allocator);
    try replay.register(t.allocator, 1);
    try replay.register(t.allocator, 2);
    replay.held.observe(1, 28, true); // Return before takeover
    try t.expect(!replay.begin(1, false));
    replay.held.observe(1, 28, false);
    try t.expect(!replay.begin(1, true)); // depressed or latched modifier
    try t.expect(replay.begin(1, false));
    try t.expect(replay.edge(1, 1, 30, true, .injected) == .reject);
    try t.expect(replay.edge(1, 1, 30, true, .physical) == .press);
    try t.expect(replay.edge(1, 1, 30, true, .repeat) == .reject);
    try t.expect(replay.edge(1, 2, 30, true, .physical) == .swallow);
    try t.expect(replay.edge(1, 1, 30, false, .physical) == .swallow);
    try t.expect(replay.edge(1, 2, 30, false, .virtual) == .reject);
    try t.expect(!replay.drained(false));
    try t.expect(replay.edge(1, 2, 30, false, .physical) == .swallow);
    try t.expect(!replay.drained(true) and replay.drained(false));
    try t.expect(replay.begin(2, false));
    try t.expect(replay.edge(2, 1, 31, true, .physical) == .press);
    replay.retire();
    try t.expect(replay.edge(2, 1, 31, false, .injected) == .reject);
    try t.expect(!replay.drained(false));
    try t.expect(replay.edge(2, 1, 31, false, .physical) == .swallow);
    try t.expect(replay.drained(false));
    try t.expect(replay.begin(3, false));
    try t.expect(replay.edge(3, 1, 31, true, .physical) == .press);
    try t.expect(replay.edge(3, 1, 31, true, .physical) == .swallow);
    try t.expect(replay.edge(3, 1, 31, false, .physical) == .swallow);
    try t.expect(replay.drained(false) and !replay.begin(3, false));
    try t.expect(replay.begin(4, false));
    replay.unplug(1);
    try replay.register(t.allocator, 1); // same address, new lifetime
    try t.expect(replay.edge(4, 1, 31, true, .physical) == .reject);
    try t.expect(!replay.drained(false) and !replay.begin(5, false));
    var foreign: For(u8).ModalReplay = .{};
    defer foreign.held.deinit(t.allocator);
    try foreign.register(t.allocator, 1);
    try t.expect(foreign.begin(1, false));
    try t.expect(foreign.edge(1, 3, 30, true, .physical) == .reject);
    try t.expect(foreign.edge(1, 1, 30, true, .physical) == .reject);

    var vt: For(u8).ModalReplay = .{};
    defer vt.held.deinit(t.allocator);
    try vt.register(t.allocator, 1);
    try t.expect(vt.begin(5, false));
    try t.expect(vt.edge(5, 1, 42, true, .physical) == .press);
    vt.sessionLost();
    try t.expect(vt.edge(5, 1, 42, false, .physical) == .reject);
    try t.expect(!vt.drained(false) and !vt.begin(6, false));
}
