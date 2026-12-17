//! Private files under RediWM's XDG state directory. Names are app constants.
const std = @import("std");

pub const path = @import("config").path.statePath;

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
