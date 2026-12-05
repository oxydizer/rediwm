//! Shell arguments for paths pasted into the terminal.
const std = @import("std");

/// Quote each absolute path as one shell word, with a trailing argument gap.
/// Control bytes cannot survive the terminal's paste filtering unchanged.
pub fn quotePaths(allocator: std.mem.Allocator, paths: []const []const u8) ![]u8 {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(allocator);
    for (paths) |path| {
        if (!std.fs.path.isAbsolute(path)) return error.InvalidPath;
        var size: usize = 3;
        for (path) |char| {
            if (char < 32 or char == 127) return error.ControlCharacter;
            size += if (char == '\'') @as(usize, 4) else 1;
            if (size > @import("../transfer.zig").limit) return error.TooLong;
        }
        if (bytes.items.len > @import("../transfer.zig").limit - size) return error.TooLong;
        try bytes.append(allocator, '\'');
        for (path) |char| {
            if (char == '\'') try bytes.appendSlice(allocator, "'\\''") else try bytes.append(allocator, char);
        }
        try bytes.appendSlice(allocator, "' ");
    }
    return bytes.toOwnedSlice(allocator);
}
