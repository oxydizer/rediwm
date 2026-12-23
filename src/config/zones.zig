//! System time zone identifiers shared by Region settings and Clock.
const std = @import("std");

pub const directory = "/usr/share/zoneinfo";
pub const max_id_len = 255;

pub fn validId(zone: []const u8) bool {
    if (zone.len == 0 or zone.len > max_id_len or zone[0] == '/' or std.mem.indexOf(u8, zone, "..") != null) return false;
    for (zone) |char| if (!std.ascii.isAlphanumeric(char) and char != '/' and char != '_' and char != '-' and char != '+') return false;
    return true;
}

/// Standard installations link /etc/localtime into the zoneinfo tree.
/// The returned identifier borrows the caller's buffer.
pub fn systemId(io: std.Io, buffer: []u8) ?[]const u8 {
    const len = std.Io.Dir.readLinkAbsolute(io, "/etc/localtime", buffer) catch return null;
    const marker = "zoneinfo/";
    const start = std.mem.indexOf(u8, buffer[0..len], marker) orelse return null;
    const id = buffer[start + marker.len .. len];
    return if (validId(id)) id else null;
}

/// The caller's arena owns the table. Keep UTC available separately, even on
/// systems where tzdata is missing.
pub fn read(arena: std.mem.Allocator, io: std.Io) Iterator {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, directory ++ "/zone.tab", arena, .limited(1 << 20)) catch "";
    return .{ .lines = std.mem.splitScalar(u8, bytes, '\n') };
}

pub const Iterator = struct {
    lines: std.mem.SplitIterator(u8, .scalar),

    pub fn next(self: *Iterator) ?struct { country: []const u8, zone: []const u8 } {
        while (self.lines.next()) |line| {
            if (line.len == 0 or line[0] == '#') continue;
            var columns = std.mem.splitScalar(u8, line, '\t');
            const code = columns.next() orelse continue;
            _ = columns.next() orelse continue;
            const zone = columns.next() orelse continue;
            if (code.len != 2 or !validId(zone)) continue;
            return .{ .country = code, .zone = zone };
        }
        return null;
    }
};
