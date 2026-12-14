//! Private files under RediWM's XDG state directory. Names are app constants.
const std = @import("std");

pub fn path(allocator: std.mem.Allocator, env: std.process.Environ, name: []const u8) !?[]const u8 {
    if (env.getPosix("XDG_STATE_HOME")) |state| {
        if (std.fs.path.isAbsolute(state)) return try std.fs.path.join(allocator, &.{ state, "rediwm", name });
    }
    const home = env.getPosix("HOME") orelse return null;
    if (!std.fs.path.isAbsolute(home)) return null;
    return try std.fs.path.join(allocator, &.{ home, ".local/state/rediwm", name });
}

pub fn write(io: std.Io, file: []const u8, data: []const u8) !void {
    var atomic = try std.Io.Dir.cwd().createFileAtomic(io, file, .{
        .make_path = true,
        .replace = true,
        .permissions = .fromMode(0o600),
    });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, data);
    try atomic.replace(io);
}
