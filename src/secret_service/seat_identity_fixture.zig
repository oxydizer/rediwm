//! Synthetic source metadata only. No device is opened or listened to.
const std = @import("std");
const devices = @import("../input/strict_dwt.zig");
// A synthetic registration lifetime, independent of pointer reuse. The owner
// must revoke before releasing the device, changing focus or leaving the VT.
pub const Registration = struct {
    seat: *const Seat,
    device: *const Device,
    generation: u64,

    pub fn matches(self: Registration, device: *const Device, generation: u64) bool {
        return self.device == device and self.generation != 0 and generation == self.generation and
            self.seat == device.seat and self.seat.active and devices.physical(Udev, device, "ID_INPUT_KEYBOARD");
    }
};
pub const seat_name = "seat0";
pub const Seat = struct { id: u8, name: []const u8 = seat_name, active: bool = true };
pub const Device = struct {
    seat: *const Seat,
    path: ?[*:0]const u8 = "/sys/devices/platform/fixture/input/input0/event0",
    keyboard: bool = true,
};

// The real Clint physical-device filter reads these from libinput/udev.
// No path or device name is sufficient to authenticate a keyboard.
pub const Udev = struct {
    pub fn libinput_device_get_seat(device: *const Device) ?*const Seat {
        return device.seat;
    }
    pub fn libinput_seat_get_physical_name(seat: *const Seat) ?[*:0]const u8 {
        return if (std.mem.eql(u8, seat.name, seat_name)) seat_name else null;
    }
    pub fn libinput_device_get_udev_device(device: *const Device) ?*const Device {
        return device;
    }
    pub fn udev_device_unref(_: *const Device) void {}
    pub fn udev_device_get_syspath(device: *const Device) ?[*:0]const u8 {
        return device.path;
    }
    pub fn udev_device_get_property_value(device: *const Device, tag: [*:0]const u8) ?[*:0]const u8 {
        return if (device.keyboard and std.mem.eql(u8, std.mem.span(tag), "ID_INPUT_KEYBOARD")) "1" else null;
    }
};
