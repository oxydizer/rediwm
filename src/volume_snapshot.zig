//! Bounded compositor-owned copy of the published PulseAudio lists.
const std = @import("std");
const audio = @import("audio/pipewire.zig");

pub const device_limit = 32;
pub const stream_limit = 64;

fn Text(comptime capacity: usize) type {
    return struct {
        bytes: [capacity]u8 = undefined,
        len: usize = 0,

        fn copy(value: []const u8) @This() {
            var result: @This() = .{};
            var len = @min(capacity, value.len);
            // If the next byte is a continuation, omit the partial character.
            while (len > 0 and len < value.len and value[len] & 0xc0 == 0x80) len -= 1;
            @memcpy(result.bytes[0..len], value[0..len]);
            result.len = len;
            return result;
        }

        fn slice(self: *const @This()) []const u8 {
            return self.bytes[0..self.len];
        }
    };
}

pub const Device = struct {
    index: u32,
    key: Text(255),
    description: Text(192),
    volume: f32,
    muted: bool,
    is_default: bool,

    pub fn name(self: *const Device) []const u8 {
        return self.key.slice();
    }

    pub fn label(self: *const Device) []const u8 {
        return if (self.description.len != 0) self.description.slice() else self.name();
    }
};

pub const Stream = struct {
    index: u32,
    title: Text(192),
    app_id: Text(192),
    volume: f32,
    muted: bool,

    pub fn label(self: *const Stream) []const u8 {
        return self.title.slice();
    }

    pub fn appId(self: *const Stream) []const u8 {
        return self.app_id.slice();
    }
};

pub const Snapshot = struct {
    connected: bool = false,
    generation: ?u32 = null,
    sinks: [device_limit]Device = undefined,
    sources: [device_limit]Device = undefined,
    streams: [stream_limit]Stream = undefined,
    sink_count: usize = 0,
    source_count: usize = 0,
    stream_count: usize = 0,

    pub fn outputs(self: *const Snapshot) []const Device {
        return self.sinks[0..self.sink_count];
    }

    pub fn inputs(self: *const Snapshot) []const Device {
        return self.sources[0..self.source_count];
    }

    pub fn applications(self: *const Snapshot) []const Stream {
        return self.streams[0..self.stream_count];
    }

    pub fn refresh(self: *Snapshot, manager: *audio.AudioManager) bool {
        if (self.generation == manager.generation.load(.monotonic)) return false;
        manager.lock();
        defer manager.unlock();
        self.generation = manager.generation.load(.monotonic);
        // libpulse's threaded-mainloop lock is recursive.
        self.connected = manager.connected();
        self.sink_count = 0;
        self.source_count = 0;
        self.stream_count = 0;
        if (!self.connected) return true;

        self.sink_count = copyDevices(&self.sinks, manager.sinks.items);
        if (defaultDevice(self.outputs())) |index| {
            self.sinks[index].muted = self.sinks[index].muted or manager.mute_timer != null;
        }
        self.source_count = copyDevices(&self.sources, manager.sources.items);
        for (manager.sink_inputs.items[0..@min(manager.sink_inputs.items.len, stream_limit)]) |stream| {
            self.streams[self.stream_count] = .{
                .index = stream.index,
                .title = .copy(stream.name),
                .app_id = .copy(stream.app_id),
                .volume = stream.volume,
                .muted = stream.muted,
            };
            self.stream_count += 1;
        }
        return true;
    }

    /// The visible selection is part of an action's identity, even when
    /// the device/stream list itself has not changed.
    pub fn sameTargets(self: *const Snapshot, other: *const Snapshot) bool {
        return self.sameTopology(other) and
            defaultDevice(self.outputs()) == defaultDevice(other.outputs()) and
            defaultDevice(self.inputs()) == defaultDevice(other.inputs());
    }

    pub fn sameTopology(self: *const Snapshot, other: *const Snapshot) bool {
        if (self.connected != other.connected or self.stream_count != other.stream_count) return false;
        if (!sameDevices(self.outputs(), other.outputs()) or !sameDevices(self.inputs(), other.inputs())) return false;
        for (self.applications(), other.applications()) |left, right| {
            if (left.index != right.index or !std.mem.eql(u8, left.label(), right.label()) or
                !std.mem.eql(u8, left.appId(), right.appId())) return false;
        }
        return true;
    }
};

fn copyDevices(storage: *[device_limit]Device, devices: anytype) usize {
    var count: usize = 0;
    for (devices) |device| {
        if (device.name.len > 255 or (count == storage.len and !device.is_default)) continue;
        const index = @min(count, storage.len - 1);
        storage[index] = .{
            .index = device.index,
            .key = .copy(device.name),
            .description = .copy(device.description),
            .volume = device.volume,
            .muted = device.muted,
            .is_default = device.is_default,
        };
        count = @min(count + 1, storage.len);
    }
    return count;
}

fn sameDevices(left: []const Device, right: []const Device) bool {
    if (left.len != right.len) return false;
    for (left, right) |lhs, rhs| {
        if (lhs.index != rhs.index or !std.mem.eql(u8, lhs.name(), rhs.name()) or
            !std.mem.eql(u8, lhs.label(), rhs.label())) return false;
    }
    return true;
}

pub fn defaultDevice(devices: []const Device) ?usize {
    for (devices, 0..) |device, index| {
        if (device.is_default) return index;
    }
    return null;
}

test "snapshot owns device text and keeps the default at the device limit" {
    const Info = struct {
        index: u32 = 0,
        name: []const u8 = "device",
        description: []const u8 = "Device",
        volume: f32 = 0.5,
        muted: bool = false,
        is_default: bool = false,
    };
    var name: [3]u8 = .{ 'u', 's', 'b' };
    var devices: [device_limit + 1]Info = @splat(.{});
    devices[device_limit] = .{ .index = 42, .name = &name, .is_default = true };
    var snapshot: Snapshot = .{};
    snapshot.sink_count = copyDevices(&snapshot.sinks, &devices);
    name[0] = 'x';
    const selected = defaultDevice(snapshot.outputs()).?;
    try std.testing.expectEqual(device_limit - 1, selected);
    try std.testing.expectEqual(@as(u32, 42), snapshot.sinks[selected].index);
    try std.testing.expectEqualStrings("usb", snapshot.sinks[selected].name());
    const truncated = Text(3).copy("a€");
    try std.testing.expectEqualStrings("a", truncated.slice());
}

test "mixer topology compares stream identity and ignores current levels" {
    var left: Snapshot = .{ .connected = true, .stream_count = 2 };
    left.streams[0] = .{ .index = 10, .title = .copy("One App"), .app_id = .copy("app"), .volume = 0.4, .muted = false };
    left.streams[1] = left.streams[0];
    left.streams[1].index = 22;
    var right = left;
    right.streams[1].volume = 1;
    right.streams[1].muted = true;
    try std.testing.expect(left.sameTopology(&right));
    right.streams[1].index = 23;
    try std.testing.expect(!left.sameTopology(&right));
    right.stream_count = 1;
    try std.testing.expect(!left.sameTopology(&right));
    right.connected = false;
    try std.testing.expect(!left.sameTopology(&right));
}

test "mixer topology preserves the displayed default as an action target" {
    var left: Snapshot = .{ .connected = true, .sink_count = 2 };
    left.sinks[0] = .{ .index = 1, .key = .copy("first"), .description = .{}, .volume = 0.5, .muted = false, .is_default = true };
    left.sinks[1] = .{ .index = 2, .key = .copy("second"), .description = .{}, .volume = 0.5, .muted = false, .is_default = false };
    var right = left;
    right.sinks[0].is_default = false;
    right.sinks[1].is_default = true;
    try std.testing.expect(left.sameTopology(&right));
    try std.testing.expect(!left.sameTargets(&right));
}
