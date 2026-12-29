//! Writes a saved window layout whole or not at all, readable by the user only.
const std = @import("std");

/// `last_hash`, if given, skips bytes that were the last ones written.
pub fn write(io: std.Io, path: []const u8, bytes: []const u8, last_hash: ?*?u64) !void {
    const hash = std.hash.Wyhash.hash(0, bytes);
    if (last_hash) |last| if (last.* == hash) return;
    if (std.fs.path.dirname(path)) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
    const temporary = try std.fmt.allocPrint(std.heap.c_allocator, "{s}.tmp", .{path});
    defer std.heap.c_allocator.free(temporary);
    const file = try std.Io.Dir.cwd().createFile(io, temporary, .{ .permissions = .fromMode(0o600) });
    defer file.close(io);
    defer std.Io.Dir.cwd().deleteFile(io, temporary) catch {};
    try file.writeStreamingAll(io, bytes);
    try file.sync(io);
    try std.Io.Dir.rename(.cwd(), temporary, .cwd(), path, io);
    if (last_hash) |last| last.* = hash;
}
