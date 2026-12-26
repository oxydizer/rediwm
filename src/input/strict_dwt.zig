//! Strict touchpad filtering for physical devices. No timer, no key logging.
//! Event times are the libinput monotonic microsecond timestamps.
const std = @import("std");
pub const cooldown_us: u64 = 500_000;
const code_limit = 768; // Linux KEY_MAX + 1.

/// The evdev key codes for left/right modifiers and lock keys. All other
/// keyboard keys (including editing/navigation keys) count as typing. Do not
/// modify the actual key routing or shortcut handling.
pub fn typingKey(code: u32) bool {
    return code > 0 and code < 0x100 and switch (code) {
        29, 42, 54, 56, 58, 69, 70, 97, 100, 125, 126 => false,
        else => true,
    };
}

pub const Keyboard = struct {
    // Only currently-held keys, not the contents or history of what was typed.
    held: std.StaticBitSet(256) = .empty,
    last: ?u64 = null,

    pub fn observe(self: *Keyboard, code: u32, pressed: bool, now: u64) void {
        if (!typingKey(code)) return;
        if (pressed) self.held.set(code) else {
            if (!self.held.isSet(code)) return;
            self.held.unset(code);
        }
        self.last = @max(self.last orelse now, now);
    }

    pub fn active(self: *const Keyboard, now: u64) bool {
        if (self.held.count() != 0) return true;
        const last = self.last orelse return false;
        return now -| last < cooldown_us;
    }
};

pub const Pointer = struct {
    enabled_once: bool = false,
    forwarded: std.StaticBitSet(code_limit) = .empty,
    suppressed: std.StaticBitSet(code_limit) = .empty,
    axes: [2]enum { idle, forwarded, suppressed } = .{ .idle, .idle },

    /// Keep press/release pairs together, even across the cooldown or a
    /// settings change. The caller forwards accepted events unmodified.
    pub fn button(self: *Pointer, code: u32, pressed: bool, blocked: bool) bool {
        if (code >= code_limit) return true;
        if (pressed) {
            if (self.suppressed.isSet(code)) return false;
            if (self.forwarded.isSet(code)) return true;
            if (blocked) {
                self.suppressed.set(code);
                return false;
            }
            self.forwarded.set(code);
            return true;
        }
        if (self.suppressed.isSet(code)) {
            self.suppressed.unset(code);
            return false;
        }
        if (self.forwarded.isSet(code)) {
            self.forwarded.unset(code);
            return true;
        }
        // Unknown release: preserve old behavior rather than risk trapping a grab.
        return true;
    }

    /// Forward the stop of any sequence that reached a client, but never
    /// generate a stop for a sequence that was wholly suppressed.
    pub fn axis(self: *Pointer, index: usize, moving: bool, blocked: bool) bool {
        const state = &self.axes[index];
        if (!moving) {
            const forward = state.* == .forwarded or (state.* == .idle and !blocked);
            state.* = .idle;
            return forward;
        }
        if (blocked) {
            if (state.* == .idle) state.* = .suppressed;
            return false;
        }
        state.* = .forwarded;
        return true;
    }
};

/// Unknown/virtual devices are explicitly excluded. A real keyboard on the
/// same physical/libinput seat may activate the opted-in policy; this does not
/// claim knowledge of libinput's private built-in-keyboard pairing.
pub fn physical(comptime C: type, device: anytype, tag: [*:0]const u8) bool {
    const udev = C.libinput_device_get_udev_device(device) orelse return false;
    defer _ = C.udev_device_unref(udev);
    const path = C.udev_device_get_syspath(udev) orelse return false;
    const value = C.udev_device_get_property_value(udev, tag) orelse return false;
    return std.mem.startsWith(u8, std.mem.span(path), "/sys/devices/") and
        !std.mem.startsWith(u8, std.mem.span(path), "/sys/devices/virtual/") and
        std.mem.eql(u8, std.mem.span(value), "1");
}

test "typing window follows held keys and release, not modifiers or stray releases" {
    var keys: Keyboard = .{};
    try std.testing.expect(!keys.active(100));
    keys.observe(42, true, 100);
    keys.observe(30, false, 101);
    try std.testing.expect(!keys.active(102));
    keys.observe(30, true, 150);
    try std.testing.expect(keys.active(1_000_000));
    keys.observe(48, true, 1_000_000);
    keys.observe(30, false, 1_000_001);
    try std.testing.expect(keys.active(3_000_000));
    keys.observe(48, false, 3_000_000);
    keys.observe(42, false, 3_100_000);
    try std.testing.expect(keys.active(3_499_999));
    try std.testing.expect(!keys.active(3_500_000));
}

test "buttons preserve forwarded release and suppress a pair across policy changes" {
    var pad: Pointer = .{};
    try std.testing.expect(pad.button(272, true, false));
    try std.testing.expect(!pad.button(273, true, true));
    try std.testing.expect(pad.button(272, false, true));
    try std.testing.expect(!pad.button(273, false, false));
    try std.testing.expect(pad.button(273, true, false));
    try std.testing.expect(pad.button(273, false, false));
    try std.testing.expectEqual(@as(usize, 0), pad.forwarded.count());
}

test "finger scroll stop retains only a previously forwarded sequence" {
    var pad: Pointer = .{};
    try std.testing.expect(pad.axis(0, true, false));
    try std.testing.expect(!pad.axis(0, true, true));
    try std.testing.expect(!pad.axis(1, true, true));
    try std.testing.expect(pad.axis(0, false, true));
    try std.testing.expect(!pad.axis(1, false, false));
    try std.testing.expect(pad.axis(0, true, false));
    try std.testing.expect(pad.axis(0, false, false));
}

test "device eligibility requires real kernel path and explicit udev tag" {
    const Fake = struct {
        const Device = struct { path: [:0]const u8, keyboard: bool, pad: bool, pointingstick: bool = false };
        pub fn libinput_device_get_udev_device(device: *const Device) ?*const Device {
            return device;
        }
        pub fn udev_device_unref(_: *const Device) void {}
        pub fn udev_device_get_syspath(device: *const Device) ?[*:0]const u8 {
            return device.path.ptr;
        }
        pub fn udev_device_get_property_value(device: *const Device, key: [*:0]const u8) ?[*:0]const u8 {
            const name = std.mem.span(key);
            if (std.mem.eql(u8, name, "ID_INPUT_KEYBOARD")) return if (device.keyboard) "1" else null;
            if (std.mem.eql(u8, name, "ID_INPUT_TOUCHPAD")) return if (device.pad) "1" else null;
            if (std.mem.eql(u8, name, "ID_INPUT_POINTINGSTICK")) return if (device.pointingstick) "1" else null;
            return null;
        }
    };
    const real: Fake.Device = .{ .path = "/sys/devices/platform/i8042/input/keyboard", .keyboard = true, .pad = false };
    const virtual: Fake.Device = .{ .path = "/sys/devices/virtual/input/input0", .keyboard = true, .pad = true };
    const mouse: Fake.Device = .{ .path = "/sys/devices/pci0000/usb/input0", .keyboard = false, .pad = false };
    const pad: Fake.Device = .{ .path = "/sys/devices/pci0000/i2c/input0", .keyboard = false, .pad = true };
    try std.testing.expect(physical(Fake, &real, "ID_INPUT_KEYBOARD"));
    try std.testing.expect(!physical(Fake, &virtual, "ID_INPUT_KEYBOARD"));
    try std.testing.expect(!physical(Fake, &virtual, "ID_INPUT_TOUCHPAD"));
    try std.testing.expect(!physical(Fake, &mouse, "ID_INPUT_TOUCHPAD"));
    try std.testing.expect(physical(Fake, &pad, "ID_INPUT_TOUCHPAD"));
}
