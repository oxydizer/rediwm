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
    pub const LIBINPUT_DEVICE_CAP_KEYBOARD = 1;
    pub fn libinput_device_has_capability(device: *const Device, _: c_int) c_int {
        return @intFromBool(device.keyboard);
    }
    pub fn libinput_device_get_seat(device: *const Device) ?*const Seat {
        return device.seat;
    }
    pub fn libinput_seat_get_physical_name(seat: *const Seat) ?[*:0]const u8 {
        if (std.mem.eql(u8, seat.name, "seat1")) return "seat1";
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

const Fence = @import("../capture/prompt_fence.zig");

// Stand-ins exercise metadata and epoch checks, never a real backend.
// Parent and child each start a fresh disposable roster for one device.
pub fn initial(fence: *Fence, device: *const Device) !Registration {
    if (!device.seat.active) return error.InactiveSeat;
    fence.enterSeat(device.seat, device.seat.name);
    fence.keyboardAdded(Udev, device.seat, device, @as(?*const Device, device));
    const bound = fence.roster.lookup(device) orelse return error.MissingSyntheticRegistration;
    return .{ .seat = device.seat, .device = device, .generation = bound.generation };
}

pub fn checkRoster() !void {
    const seat: Seat = .{ .id = 1 };
    const foreign: Seat = .{ .id = 2, .name = "seat1" };
    var device: Device = .{ .seat = &seat };
    const handle: ?*const Device = &device;
    var fence: Fence = .{};
    _ = try initial(&fence, &device);
    const first = fence.roster.lookup(&device) orelse return error.NoFirstDevice;
    if (!fence.roster.current(first, seat_name) or fence.roster.current(first, "seat1")) return error.BadPhysicalSeat;
    const other: Device = .{ .seat = &seat };
    fence.keyboardAdded(Udev, &seat, &other, @as(?*const Device, &other));
    const changed = fence.roster.lookup(&device) orelse return error.LostSurvivingDevice;
    if (first.generation == 0 or first.seat_epoch == 0 or fence.roster.current(first, seat_name) or
        !fence.roster.current(changed, seat_name)) return error.StaleRoster;
    fence.removed(&other);
    if (fence.roster.current(changed, seat_name)) return error.StaleNeutralState;
    fence.removed(&device);
    if (fence.roster.lookup(&device) != null or fence.roster.current(first, seat_name)) return error.RemovalSurvived;
    fence.keyboardAdded(Udev, &seat, &device, handle);
    const second = fence.roster.lookup(&device) orelse return error.NoSecondDevice;
    if (first.generation == second.generation or first.seat_epoch == second.seat_epoch or
        fence.roster.current(first, seat_name)) return error.ReusedRegistration;
    // Absent backend handle, even at the same object address, is a veto.
    fence.keyboardAdded(Udev, &seat, &device, @as(?*const Device, null));
    if (fence.roster.lookup(&device) != null) return error.MissingHandleAccepted;
    device.seat = &foreign;
    fence.keyboardAdded(Udev, &seat, &device, handle);
    if (fence.roster.lookup(&device) != null) return error.OtherSeatAccepted;
    device.seat = &seat;
    device.path = "/sys/devices/virtual/input/input0/event0";
    fence.keyboardAdded(Udev, &seat, &device, handle);
    if (fence.roster.lookup(&device) != null) return error.VirtualAccepted;
    device = .{ .seat = &seat, .keyboard = false };
    fence.keyboardAdded(Udev, &seat, &device, handle);
    if (fence.roster.lookup(&device) != null) return error.NonKeyboardAccepted;
    device = .{ .seat = &seat };
    fence.keyboardAdded(Udev, &seat, &device, handle);
    const before = fence.roster.lookup(&device) orelse return error.NoBeforeDevice;
    fence.lose(.deactivate);
    fence.keyboardAdded(Udev, &seat, &device, handle);
    if (fence.roster.lookup(&device) != null) return error.InactiveRegistration;
    _ = try initial(&fence, &device);
    const after = fence.roster.lookup(&device) orelse return error.NoAfterDevice;
    if (after.generation == before.generation or after.seat_epoch == before.seat_epoch or
        fence.roster.current(before, seat_name)) return error.StaleSeatEpoch;
    var exhausted = fence;
    exhausted.roster.last_generation = std.math.maxInt(u64);
    exhausted.keyboardAdded(Udev, &seat, &device, handle);
    if (exhausted.roster.lookup(&device) != null or !exhausted.roster.terminal) return error.GenerationWrapped;
    exhausted = fence;
    exhausted.roster.epoch = std.math.maxInt(u64);
    exhausted.removed(&device);
    if (exhausted.roster.lookup(&device) != null or !exhausted.roster.terminal) return error.EpochWrapped;
    fence.lose(.end);
    fence.enterSeat(&seat, seat_name);
    fence.keyboardAdded(Udev, &seat, &device, handle);
    if (fence.roster.lookup(&device) != null) return error.ReopenedTerminalSeat;
}
