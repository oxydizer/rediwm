//! `settings_action`'s `pointer`: set these values on one device, all or none.
//! `settings` is a backend's table of `{ name, getter, setter }`, as
//! `config_runtime/apply.zig` has for wlroots devices.
const Values = @import("ipc/protocol_settings.zig").PointerValues;

pub fn set(comptime settings: anytype, device: anytype, values: Values) !void {
    var before: Values = .{};
    inline for (settings) |field| {
        if (@field(values, field[0])) |value| {
            @field(before, field[0]) = field[1](device) orelse {
                try restore(settings, device, before);
                return error.DeviceUnsupported;
            };
            if (field[2](device, value) != .applied) {
                @field(before, field[0]) = null;
                try restore(settings, device, before);
                return error.DeviceRefused;
            }
        }
    }
}

fn restore(comptime settings: anytype, device: anytype, before: Values) !void {
    var restored = true;
    inline for (settings) |field| {
        if (@field(before, field[0])) |value| {
            if (field[2](device, value) != .applied) restored = false;
        }
    }
    if (!restored) return error.DeviceNotRestored;
}

pub fn read(comptime settings: anytype, device: anytype) Values {
    var values: Values = .{};
    inline for (settings) |field| @field(values, field[0]) = field[1](device);
    return values;
}

test "a refused pointer change restores what it had already set" {
    const testing = @import("std").testing;
    const Result = enum { applied, unsupported, failed };
    const Device = struct { speed: f64 = 0.25, tap: bool = false, stuck: bool = false };
    const Fake = struct {
        fn speed(device: *Device) ?f64 {
            return device.speed;
        }
        fn setSpeed(device: *Device, value: f64) Result {
            if (device.stuck and value == 0.25) return .failed;
            device.speed = value;
            return .applied;
        }
        fn tap(device: *Device) ?bool {
            return device.tap;
        }
        fn refuse(_: *Device, _: bool) Result {
            return .failed;
        }
        fn none(_: *Device) ?bool {
            return null;
        }
    };
    const table = .{ .{ "pointer_speed", Fake.speed, Fake.setSpeed }, .{ "tap_to_click", Fake.tap, Fake.refuse }, .{ "tap_drag", Fake.none, Fake.refuse } };
    var device: Device = .{};
    try set(table, &device, .{ .pointer_speed = 0.5 });
    try testing.expectEqual(@as(f64, 0.5), device.speed);
    device.speed = 0.25;
    try testing.expectError(error.DeviceRefused, set(table, &device, .{ .pointer_speed = 0.75, .tap_to_click = true }));
    try testing.expectEqual(@as(f64, 0.25), device.speed);
    try testing.expectError(error.DeviceUnsupported, set(table, &device, .{ .pointer_speed = 0.75, .tap_drag = true }));
    try testing.expectEqual(@as(f64, 0.25), device.speed);
    device.stuck = true;
    try testing.expectError(error.DeviceNotRestored, set(table, &device, .{ .pointer_speed = 0.75, .tap_to_click = true }));
}
