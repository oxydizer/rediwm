//! The multiple-file chooser's committed selection. A path is owned by this
//! list, not by a listing snapshot or the filename editor.
const std = @import("std");
const completion = @import("chooser_completion.zig");
const Allocator = std.mem.Allocator;

pub fn projection(path: []const u8, directory: []const u8) []const u8 {
    return if (std.mem.eql(u8, std.fs.path.dirname(path) orelse "", directory))
        std.fs.path.basename(path)
    else
        path;
}

pub const Selection = struct {
    paths: std.ArrayList([]const u8) = .empty,
    lookup: std.StringHashMapUnmanaged(void) = .empty,

    pub fn deinit(self: *Selection, allocator: Allocator) void {
        self.lookup.deinit(allocator);
        for (self.paths.items) |path| allocator.free(path);
        self.paths.deinit(allocator);
        self.* = .{};
    }

    pub fn contains(self: *const Selection, path: []const u8) bool {
        return self.lookup.contains(path);
    }

    pub fn add(self: *Selection, allocator: Allocator, path: []const u8) !void {
        if (self.contains(path)) return;
        const owned = try allocator.dupe(u8, path);
        errdefer allocator.free(owned);
        try self.paths.ensureUnusedCapacity(allocator, 1);
        try self.lookup.put(allocator, owned, {});
        self.paths.appendAssumeCapacity(owned);
    }

    pub fn format(self: *const Selection, allocator: Allocator, directory: []const u8, limit: usize) ![]u8 {
        var text: std.ArrayList(u8) = .empty;
        errdefer text.deinit(allocator);
        for (self.paths.items, 0..) |path, i| {
            if (i != 0) {
                if (text.items.len >= limit) return error.TextTooLong;
                try text.append(allocator, ' ');
            }
            const name = projection(path, directory);
            const token = try completion.formatToken(allocator, name, limit - text.items.len);
            defer allocator.free(token);
            try text.appendSlice(allocator, token);
        }
        return text.toOwnedSlice(allocator);
    }
};

test "chooser selection owns paths and preserves case and token quoting" {
    const allocator = std.testing.allocator;
    var selection: Selection = .{};
    defer selection.deinit(allocator);
    var first = "/work/a b".*;
    try selection.add(allocator, &first);
    first[0] = '!';
    try selection.add(allocator, "/work/a b");
    try selection.add(allocator, "/work/A B");
    try std.testing.expectEqual(@as(usize, 2), selection.paths.items.len);
    const near = try selection.format(allocator, "/work", 100);
    defer allocator.free(near);
    try std.testing.expectEqualStrings("\"a b\" \"A B\"", near);
    const away = try selection.format(allocator, "/other", 100);
    defer allocator.free(away);
    try std.testing.expectEqualStrings("\"/work/a b\" \"/work/A B\"", away);
    try std.testing.expectError(error.TextTooLong, selection.format(allocator, "/work", 6));
}
