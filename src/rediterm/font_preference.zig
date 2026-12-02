//! The zoom offset inherited by new RediTerm windows.
const std = @import("std");

pub fn path(allocator: std.mem.Allocator, env: std.process.Environ) !?[]const u8 {
    if (env.getPosix("XDG_STATE_HOME")) |state| {
        if (std.fs.path.isAbsolute(state)) return try std.fs.path.join(allocator, &.{ state, "rediwm", "terminal-font" });
    }
    const home = env.getPosix("HOME") orelse return null;
    if (!std.fs.path.isAbsolute(home)) return null;
    return try std.fs.path.join(allocator, &.{ home, ".local/state/rediwm/terminal-font" });
}

pub fn load(io: std.Io, file: []const u8) f32 {
    var bytes: [64]u8 = undefined;
    const data = std.Io.Dir.cwd().readFile(io, file, &bytes) catch return 0;
    if (data.len == bytes.len) return 0;
    const delta = std.fmt.parseFloat(f32, std.mem.trim(u8, data, " \t\r\n")) catch return 0;
    return if (std.math.isFinite(delta)) delta else 0;
}

pub fn save(io: std.Io, file: []const u8, delta: f32) !void {
    var bytes: [64]u8 = undefined;
    const data = try std.fmt.bufPrint(&bytes, "{d}\n", .{delta});
    var atomic = try std.Io.Dir.cwd().createFileAtomic(io, file, .{
        .make_path = true,
        .replace = true,
        .permissions = .fromMode(0o600),
    });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, data);
    try atomic.replace(io);
}
