//! Worker-owned UDisks ObjectManager cache. A path can be reused after removal.
//! Never let a replacement inherit a previous object's automount evidence.
const std = @import("std");
const wire = @import("dbus").wire;
const Record = @import("c_volumes").vol_record;
const a = std.heap.c_allocator;
pub const service = "org.freedesktop.UDisks2";
pub const root = "/org/freedesktop/UDisks2";
pub const filesystem = service ++ ".Filesystem";
pub const manager = "org.freedesktop.DBus.ObjectManager";
const block = service ++ ".Block";
const drive = service ++ ".Drive";
extern fn vol_disk_sequence(number: u64) u64;

pub fn equal(left: []const u8, right: []const u8) bool {
    return std.mem.eql(u8, left, right);
}
pub fn text(field: []const u8) []const u8 {
    return std.mem.sliceTo(field, 0);
}
pub fn copy(dst: []u8, value: []const u8) void {
    @memset(dst, 0);
    if (value.len < dst.len) @memcpy(dst[0..value.len], value);
}
fn label(dst: []u8, value: []const u8) void {
    var len = @min(dst.len - 1, value.len);
    while (len > 0 and len < value.len and value[len] & 0xc0 == 0x80) len -= 1;
    copy(dst, value[0..len]);
}

const Device = struct {
    data: Record = std.mem.zeroes(Record),
    drive_path: [160]u8 = @splat(0),
    serial: [128]u8 = @splat(0),
    number: u64 = 0,
    has_block: bool = false,
    has_filesystem: bool = false,
    has_drive: bool = false,
    ignore_known: bool = false,
    system_known: bool = false,
    optical_known: bool = false,

    fn property(self: *Device, interface: []const u8, name: []const u8, sig: []const u8, value: *wire.Reader) !void {
        const record = &self.data;
        const invalid = sig.len == 0;
        if (equal(interface, filesystem) and equal(name, "MountPoints")) {
            record.mount_state = 0;
            copy(&record.mount, "");
            if (equal(sig, "aay")) {
                var paths = try value.array(4);
                record.mount_state = 1;
                if (paths.offset < paths.bytes.len) {
                    record.mount_state = 2;
                    copy(&record.mount, try bytes(&paths));
                }
                return;
            }
        }
        if (equal(interface, block)) {
            inline for (.{ .{ "Device", "device" }, .{ "PreferredDevice", "preferred_device" } }) |field| {
                if (equal(name, field[0]) and (invalid or equal(sig, "ay"))) {
                    copy(&@field(record, field[1]), if (invalid) "" else try bytes(value));
                    return;
                }
            }
            if (equal(name, "Drive") and (invalid or equal(sig, "o"))) {
                copy(&self.drive_path, if (invalid) "" else try value.objectPath());
                return;
            }
            if (equal(name, "DeviceNumber") and (invalid or equal(sig, "t"))) {
                self.number = if (invalid) 0 else try value.uint64();
                return;
            }
            if (equal(name, "Size") and (invalid or equal(sig, "t"))) {
                record.size = if (invalid) 0 else try value.uint64();
                return;
            }
            inline for (.{ .{ "IdUUID", "uuid" }, .{ "IdLabel", "label" }, .{ "IdType", "fstype" }, .{ "HintName", "hint_name" } }) |field| {
                if (equal(name, field[0]) and (invalid or equal(sig, "s"))) {
                    const string = if (invalid) "" else try value.string();
                    if (comptime equal(field[1], "uuid")) copy(&record.uuid, string) else label(&@field(record, field[1]), string);
                    return;
                }
            }
        }
        if (equal(interface, drive)) {
            inline for (.{ .{ "Media", "media" }, .{ "ConnectionBus", "bus" }, .{ "WWN", "hardware" }, .{ "Serial", "serial" } }) |field| {
                if (equal(name, field[0]) and (invalid or equal(sig, "s"))) {
                    const string = if (invalid) "" else try value.string();
                    if (comptime equal(field[1], "serial")) copy(&self.serial, string) else copy(&@field(record, field[1]), string);
                    return;
                }
            }
        }
        inline for (.{ .{ block, "HintIgnore", "hint_ignore", "ignore_known" }, .{ block, "HintSystem", "hint_system", "system_known" }, .{ drive, "Optical", "optical", "optical_known" }, .{ drive, "Removable", "removable", "" } }) |field| {
            if (equal(interface, field[0]) and equal(name, field[1])) {
                const known = equal(sig, "b");
                if (comptime field[3].len != 0) @field(self, field[3]) = known;
                @field(record, field[2]) = @intFromBool(known and try value.boolean());
                if (known) return;
            }
        }
        if (!invalid) try value.skip(sig);
    }
    fn bytes(value: *wire.Reader) ![]const u8 {
        const data = try value.array(1);
        const string = data.bytes[data.offset..];
        if (string.len == 0 or string[string.len - 1] != 0 or std.mem.indexOfScalar(u8, string[0 .. string.len - 1], 0) != null) return "";
        return string[0 .. string.len - 1];
    }
    fn properties(self: *Device, interface: []const u8, reader: *wire.Reader) !void {
        var props = try reader.array(8);
        while (props.offset < props.bytes.len) {
            try props.alignTo(8);
            const name = try props.string();
            const sig = try props.variant();
            try self.property(interface, name, sig, &props);
        }
    }
};

pub const Cache = struct {
    devices: std.StringHashMapUnmanaged(*Device) = .empty,
    incarnation: u64 = 0,
    generation: u64 = 0,
    pub fn clear(self: *Cache) void {
        var it = self.devices.valueIterator();
        while (it.next()) |item| a.destroy(item.*);
        self.devices.deinit(a);
        self.devices = .empty;
    }
    pub fn snapshot(self: *Cache, reader: *wire.Reader) !void {
        self.clear();
        errdefer self.clear();
        var items = try reader.array(8);
        while (items.offset < items.bytes.len) {
            try items.alignTo(8);
            try self.add(&items);
        }
    }
    fn getOrCreate(self: *Cache, path: []const u8) !*Device {
        if (self.devices.get(path)) |item| return item;
        const device = try a.create(Device);
        errdefer a.destroy(device);
        device.* = .{};
        self.incarnation = try std.math.add(u64, self.incarnation, 1);
        device.data.object_incarnation = self.incarnation;
        device.data.provider_generation = self.generation;
        copy(&device.data.object, path);
        try self.devices.put(a, text(&device.data.object), device);
        return device;
    }
    pub fn add(self: *Cache, reader: *wire.Reader) !void {
        const path = try reader.objectPath();
        var interfaces = try reader.array(8);
        if (path.len >= 160) return;
        while (interfaces.offset < interfaces.bytes.len) {
            try interfaces.alignTo(8);
            const interface = try interfaces.string();
            // Transient objects such as jobs have unique paths and never
            // receive a Block or Drive removal. Skip their property maps.
            if (!equal(interface, block) and !equal(interface, filesystem) and !equal(interface, drive)) {
                _ = try interfaces.array(8);
                continue;
            }
            const item = try self.getOrCreate(path);
            if (equal(interface, block)) item.has_block = true;
            if (equal(interface, filesystem)) item.has_filesystem = true;
            if (equal(interface, drive)) item.has_drive = true;
            try item.properties(interface, &interfaces);
        }
    }
    pub fn remove(self: *Cache, reader: *wire.Reader) !void {
        const path = try reader.objectPath();
        const item = self.devices.get(path) orelse return;
        var names = try reader.array(4);
        while (names.offset < names.bytes.len) {
            const name = try names.string();
            if (equal(name, filesystem)) {
                // A replacement filesystem on the same block object must
                // invalidate commands queued for its predecessor.
                self.incarnation = try std.math.add(u64, self.incarnation, 1);
                item.data.object_incarnation = self.incarnation;
                item.has_filesystem = false;
                item.data.mount_state = 0;
                copy(&item.data.mount, "");
            }
            if (equal(name, block) or equal(name, drive)) {
                _ = self.devices.remove(path);
                a.destroy(item);
                return;
            }
        }
    }
    pub fn change(self: *Cache, path: []const u8, reader: *wire.Reader) !void {
        const item = self.devices.get(path) orelse return;
        const interface = try reader.string();
        try item.properties(interface, reader);
        var invalid = try reader.array(4);
        while (invalid.offset < invalid.bytes.len) try item.property(interface, try invalid.string(), "", reader);
    }
    pub fn mountable(self: *Cache, path: []const u8) bool {
        return (self.devices.get(path) orelse return false).has_filesystem;
    }
    pub fn record(self: *Cache, path: []const u8) ?Record {
        const device = self.devices.get(path) orelse return null;
        if (!device.has_block or !device.has_filesystem) return null;
        var result = device.data;
        if (device.number != 0) result.disk_sequence = vol_disk_sequence(device.number);
        if (self.devices.get(text(&device.drive_path))) |source| {
            if (source.has_drive) {
                result.bus = source.data.bus;
                result.media = source.data.media;
                result.hardware = if (source.data.hardware[0] != 0) source.data.hardware else source.serial;
                result.removable = source.data.removable;
                result.optical = source.data.optical;
                result.policy_flags_known = @intFromBool(device.ignore_known and device.system_known and source.optical_known);
            }
        }
        return result;
    }
};
