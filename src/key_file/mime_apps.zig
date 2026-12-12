//! One mimeapps.list in file order. Callers control XDG directory precedence,
//! alias resolution, and which installed applications are usable.
const std = @import("std");
const ini = @import("mod.zig");
const MimeApps = @This();

content: []const u8,

pub const Group = enum {
    defaults,
    added,
    removed,

    fn section(self: Group) []const u8 {
        return switch (self) {
            .defaults => "Default Applications",
            .added => "Added Associations",
            .removed => "Removed Associations",
        };
    }
};

pub fn entries(self: MimeApps, group: Group) ini.Entries {
    return ini.entries(self.content, group.section());
}

pub fn ids(self: MimeApps, group: Group, mime: []const u8) ini.List {
    return .{ .raw = ini.get(self.content, group.section(), mime) orelse "" };
}

/// Resolve a preference list in order. The optional fallback represents a
/// known usable app (e.g. a bundled viewer), even without a desktop file.
/// The result borrows the list, arena or fallback.
pub fn preferred(
    arena: std.mem.Allocator,
    candidates: ini.List,
    fallback: ?[]const u8,
    available: *const fn ([]const u8) bool,
) !?[]const u8 {
    var choices = candidates;
    while (try choices.next(arena)) |raw| {
        const id = std.mem.trim(u8, raw, " \t");
        if (id.len == 0 or std.mem.indexOfScalar(u8, id, 0) != null) continue;
        if (fallback) |known| if (std.mem.eql(u8, id, known)) return known;
        if (available(id)) return id;
    }
    return fallback;
}

/// Replace one ordered list, preserving the other groups. An empty list
/// removes the key. The caller owns the returned file.
pub fn set(self: MimeApps, a: std.mem.Allocator, group: Group, mime: []const u8, desktop_ids: []const []const u8) ![]u8 {
    return ini.set(a, self.content, group.section(), mime, if (desktop_ids.len == 0) null else .{ .list = desktop_ids });
}
