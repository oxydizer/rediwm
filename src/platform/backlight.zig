//! Read-only Linux backlight discovery. Drivers can sleep on reads, so the
//! compositor takes these snapshots on a worker. Writes go through logind.
const std = @import("std");
const Io = std.Io;
const mem = std.mem;

pub const Kind = enum {
    screen,
    keyboard,

    pub fn subsystem(self: Kind) []const u8 {
        return if (self == .screen) "backlight" else "leds";
    }
};

pub const Device = struct {
    name_bytes: [255]u8 = undefined,
    name_len: u8 = 0,
    current: u32,
    maximum: u32,
    interface: Interface = .unknown,

    pub fn name(self: *const Device) []const u8 {
        return self.name_bytes[0..self.name_len];
    }

    pub fn level(self: Device) f32 {
        return @as(f32, @floatFromInt(self.current)) / @as(f32, @floatFromInt(self.maximum));
    }

    fn preferred(self: *const Device, other: *const Device) bool {
        // Linux sysfs-class-backlight recommends firmware, platform, then
        // raw. Keep the choice stable across directory enumeration orders.
        if (self.interface != other.interface) return @backingInt(self.interface) < @backingInt(other.interface);
        return mem.lessThan(u8, self.name(), other.name());
    }
};

const Interface = enum { firmware, platform, raw, unknown };

fn number(dir: Io.Dir, io: Io, field: []const u8) ?u32 {
    var buf: [32]u8 = undefined;
    const bytes = dir.readFile(io, field, &buf) catch return null;
    return std.fmt.parseInt(u32, mem.trim(u8, bytes, " \r\n"), 10) catch null;
}

fn readDevice(root: Io.Dir, io: Io, kind: Kind, name: []const u8) ?Device {
    if (name.len > 255 or !std.unicode.utf8ValidateSlice(name)) return null;
    if (kind == .keyboard and !mem.endsWith(u8, name, "::kbd_backlight")) return null;
    var dir = root.openDir(io, name, .{}) catch return null;
    defer dir.close(io);
    const maximum = number(dir, io, "max_brightness") orelse return null;
    const current = number(dir, io, "brightness") orelse return null;
    if (maximum == 0 or current > maximum) return null;
    var device: Device = .{ .current = current, .maximum = maximum, .name_len = @intCast(name.len) };
    @memcpy(device.name_bytes[0..name.len], name);
    if (kind == .screen) {
        var buf: [32]u8 = undefined;
        const bytes = dir.readFile(io, "type", &buf) catch return device;
        device.interface = std.meta.stringToEnum(Interface, mem.trim(u8, bytes, " \r\n")) orelse .unknown;
    }
    return device;
}

/// A readback must never switch to a different device after a hot unplug.
pub fn read(io: Io, kind: Kind, previous: ?*const Device) ?Device {
    if (@import("builtin").os.tag != .linux) return null;
    const path = if (kind == .screen) "/sys/class/backlight" else "/sys/class/leds";
    var root = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return null;
    defer root.close(io);
    if (previous) |device| return readDevice(root, io, kind, device.name());
    var entries = root.iterate();
    var best: ?Device = null;
    while (entries.next(io) catch return null) |entry| {
        const device = readDevice(root, io, kind, entry.name) orelse continue;
        if (best == null or device.preferred(&best.?)) best = device;
    }
    return best;
}
