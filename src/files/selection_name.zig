//! Shared naming suggestions for operations on selected filesystem entries.
const std = @import("std");

const separators = " \t\r\n-_.";

pub fn commonPrefix(left: []const u8, right: []const u8) []const u8 {
    var len: usize = 0;
    while (len < @min(left.len, right.len) and left[len] == right[len]) : (len += 1) {}
    // The first differing byte can be partway through a UTF-8 character.
    while (len > 0 and len < left.len and left[len] & 0xc0 == 0x80) len -= 1;
    return left[0..len];
}

pub fn suggestion(
    prefix: []const u8,
    shortest_stem: usize,
    fallback: []const u8,
) []const u8 {
    var trimmed = std.mem.trimEnd(u8, prefix, separators);
    // Omit the shared leading digits of a differing sequence number.
    if (trimmed.len == prefix.len and prefix.len < shortest_stem) {
        const number_start = std.mem.trimEnd(u8, trimmed, "0123456789").len;
        if (number_start > 0 and number_start < trimmed.len and
            std.mem.indexOfScalar(u8, separators, trimmed[number_start - 1]) != null)
            trimmed = std.mem.trimEnd(u8, trimmed[0..number_start], separators);
    }
    if (!std.unicode.utf8ValidateSlice(trimmed) or
        std.mem.trim(u8, trimmed, separators).len == 0) return fallback;
    return trimmed;
}

/// Accumulates borrowed stems. The caller must keep their storage alive
/// until the resulting suggestion has been consumed or copied.
pub const Builder = struct {
    prefix: ?[]const u8 = null,
    shortest_stem: usize = std.math.maxInt(usize),

    pub fn add(self: *Builder, stem: []const u8) void {
        self.shortest_stem = @min(self.shortest_stem, stem.len);
        self.prefix = if (self.prefix) |previous|
            commonPrefix(previous, stem)
        else
            stem;
    }

    pub fn name(self: Builder, fallback: []const u8) []const u8 {
        return std.mem.trim(
            u8,
            suggestion(self.prefix orelse "", self.shortest_stem, fallback),
            " \t\r\n",
        );
    }
};

test "selection name trims separators and preserves UTF-8 boundaries" {
    try std.testing.expectEqualStrings(
        "Trip",
        suggestion(commonPrefix("Trip - 01", "Trip - 02"), 9, "Archive"),
    );
    try std.testing.expectEqualStrings(
        "Caf",
        suggestion(commonPrefix("Café", "Cafè"), 5, "Archive"),
    );
}

test "selection name supports operation-specific fallbacks" {
    var builder: Builder = .{};
    try std.testing.expectEqualStrings("Archive", builder.name("Archive"));
    builder.add("Report");
    builder.add("Notes");
    try std.testing.expectEqualStrings("Archive", builder.name("Archive"));
    try std.testing.expectEqualStrings("New Folder", builder.name("New Folder"));
}

test "selection name removes shared sequence digits" {
    var builder: Builder = .{};
    builder.add("Holiday 01");
    builder.add("Holiday 02");
    builder.add("Holiday 03");
    try std.testing.expectEqualStrings("Holiday", builder.name("Archive"));
}

test "selection name preserves a complete single stem" {
    var builder: Builder = .{};
    builder.add("Holiday 01");
    try std.testing.expectEqualStrings("Holiday 01", builder.name("Archive"));
}

test "selection name rejects meaningless and invalid prefixes" {
    try std.testing.expectEqualStrings(
        "Archive",
        suggestion(" -_.", 4, "Archive"),
    );
    try std.testing.expectEqualStrings(
        "Archive",
        suggestion("\xff", 1, "Archive"),
    );
}
