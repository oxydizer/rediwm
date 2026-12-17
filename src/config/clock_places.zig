//! Clock's saved place identities and aliases, shared with the calendar popup.
const std = @import("std");
const zones = @import("zones.zig");
pub const max_rows = 64;
pub const Saved = struct { id: []const u8, zone: []const u8 };
pub const File = struct { version: u8, places: []const Saved };

pub fn path(a: std.mem.Allocator, env: std.process.Environ) !?[]const u8 {
    return @import("path.zig").statePath(a, env, "clock/places.json");
}

pub fn read(arena: std.mem.Allocator, io: std.Io, name: []const u8) !?[]const Saved {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, name, arena, .limited(64 * 1024)) catch |err| {
        if (err == error.FileNotFound) return null;
        return err;
    };
    return try parse(arena, bytes);
}

fn parse(arena: std.mem.Allocator, bytes: []const u8) ![]const Saved {
    const saved = try std.json.parseFromSliceLeaky(File, arena, bytes, .{});
    if (saved.version != 1 or saved.places.len > max_rows) return error.InvalidPlaces;
    for (saved.places, 0..) |entry, i| {
        if (!zones.validId(entry.id)) return error.InvalidPlaces;
        for (saved.places[0..i]) |previous| {
            if (std.mem.eql(u8, previous.id, entry.id)) return error.InvalidPlaces;
        }
        if (std.mem.eql(u8, entry.id, "local")) {
            if (entry.zone.len != 0) return error.InvalidPlaces;
        } else if (!zones.validId(entry.zone)) return error.InvalidPlaces;
    }
    return saved.places;
}

/// Names for saved cities only. Local time already has its own header.
pub fn city(entry: Saved, storage: []u8) ?[]const u8 {
    if (entry.zone.len == 0) return null;
    for (aliases) |alias| {
        if (std.mem.eql(u8, alias.id, entry.id) and std.mem.eql(u8, alias.zone, entry.zone))
            return alias.city;
    }
    if (!std.mem.eql(u8, entry.id, entry.zone)) return null;
    const name = std.fs.path.basename(entry.zone);
    if (name.len == 0 or name.len > storage.len) return null;
    @memcpy(storage[0..name.len], name);
    std.mem.replaceScalar(u8, storage[0..name.len], '_', ' ');
    return storage[0..name.len];
}

pub const aliases = [_]struct { id: []const u8, city: []const u8, zone: []const u8 }{
    .{ .id = "san-francisco", .city = "San Francisco", .zone = "America/Los_Angeles" },
    .{ .id = "seattle", .city = "Seattle", .zone = "America/Los_Angeles" },
    .{ .id = "boston", .city = "Boston", .zone = "America/New_York" },
    .{ .id = "washington-dc", .city = "Washington, D.C.", .zone = "America/New_York" },
    .{ .id = "miami", .city = "Miami", .zone = "America/New_York" },
    .{ .id = "dallas", .city = "Dallas", .zone = "America/Chicago" },
    .{ .id = "manchester", .city = "Manchester", .zone = "Europe/London" },
    .{ .id = "edinburgh", .city = "Edinburgh", .zone = "Europe/London" },
    .{ .id = "munich", .city = "Munich", .zone = "Europe/Berlin" },
    .{ .id = "barcelona", .city = "Barcelona", .zone = "Europe/Madrid" },
    .{ .id = "mumbai", .city = "Mumbai", .zone = "Asia/Kolkata" },
    .{ .id = "new-delhi", .city = "New Delhi", .zone = "Asia/Kolkata" },
    .{ .id = "beijing", .city = "Beijing", .zone = "Asia/Shanghai" },
    .{ .id = "wellington", .city = "Wellington", .zone = "Pacific/Auckland" },
    .{ .id = "christchurch", .city = "Christchurch", .zone = "Pacific/Auckland" },
};

test "saved world cities retain order and aliases, but local is not a city" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const entries = try parse(arena.allocator(),
        \\{"version":1,"places":[{"id":"local","zone":""},{"id":"seattle","zone":"America/Los_Angeles"},{"id":"America/Los_Angeles","zone":"America/Los_Angeles"}]}
    );
    var storage: [zones.max_id_len]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 3), entries.len);
    try std.testing.expect(city(entries[0], &storage) == null);
    try std.testing.expectEqualStrings("Seattle", city(entries[1], &storage).?);
    try std.testing.expectEqualStrings("Los Angeles", city(entries[2], &storage).?);
}
