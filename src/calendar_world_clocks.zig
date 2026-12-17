//! Read-only snapshot of Clock's saved cities; rebuilt when Calendar opens.
const std = @import("std");
const config = @import("config");
const places = config.clock_places;
const Zone = @import("clock/timezone.zig").Zone;
const WorldClocks = @This();

const Entry = struct {
    name: [config.zones.max_id_len]u8,
    name_len: usize,
    zone: Zone,
};

entries: [4]Entry = undefined,
len: usize = 0,

pub fn load(self: *WorldClocks, io: std.Io, env: std.process.Environ) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = (places.path(a, env) catch return) orelse return;
    const saved = (places.read(a, io, path) catch return) orelse return;
    for (saved) |place| {
        if (self.len >= self.entries.len) break;
        const entry = &self.entries[self.len];
        var storage: [config.zones.max_id_len]u8 = undefined;
        const name = places.city(place, &storage) orelse continue;
        const zone = Zone.init(place.zone) orelse continue;
        @memcpy(entry.name[0..name.len], name);
        entry.name_len = name.len;
        entry.zone = zone;
        self.len += 1;
    }
}

pub fn deinit(self: *WorldClocks) void {
    for (self.entries[0..self.len]) |entry| entry.zone.deinit();
    self.len = 0;
}
