//! RediTerm preferences saved across launches.
const std = @import("std");

pub fn path(allocator: std.mem.Allocator, env: std.process.Environ, name: []const u8) !?[]const u8 {
    if (env.getPosix("XDG_STATE_HOME")) |state| {
        if (std.fs.path.isAbsolute(state)) return try std.fs.path.join(allocator, &.{ state, "rediwm", name });
    }
    const home = env.getPosix("HOME") orelse return null;
    if (!std.fs.path.isAbsolute(home)) return null;
    return try std.fs.path.join(allocator, &.{ home, ".local/state/rediwm", name });
}

pub fn loadFont(io: std.Io, file: []const u8) f32 {
    var bytes: [64]u8 = undefined;
    const data = std.Io.Dir.cwd().readFile(io, file, &bytes) catch return 0;
    if (data.len == bytes.len) return 0;
    const delta = std.fmt.parseFloat(f32, std.mem.trim(u8, data, " \t\r\n")) catch return 0;
    return if (std.math.isFinite(delta)) delta else 0;
}

pub fn saveFont(io: std.Io, file: []const u8, delta: f32) !void {
    var bytes: [64]u8 = undefined;
    const data = try std.fmt.bufPrint(&bytes, "{d}\n", .{delta});
    try write(io, file, data);
}

fn write(io: std.Io, file: []const u8, data: []const u8) !void {
    var atomic = try std.Io.Dir.cwd().createFileAtomic(io, file, .{
        .make_path = true,
        .replace = true,
        .permissions = .fromMode(0o600),
    });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, data);
    try atomic.replace(io);
}

/// An on/off preference shared by all windows on this connection.
pub const Toggle = struct {
    file: ?[]const u8,
    on: bool,

    pub fn load(io: std.Io, file: ?[]const u8, default: bool) Toggle {
        var result: Toggle = .{ .file = file, .on = default };
        if (file) |name| {
            var bytes: [16]u8 = undefined;
            const data = std.Io.Dir.cwd().readFile(io, name, &bytes) catch return result;
            result.on = std.mem.eql(u8, std.mem.trim(u8, data, " \t\r\n"), "true");
        }
        return result;
    }

    pub fn toggle(self: *Toggle, io: std.Io) void {
        self.on = !self.on;
        if (self.file) |file| write(io, file, if (self.on) "true\n" else "false\n") catch |err| {
            std.log.warn("could not save terminal preference: {s}", .{@errorName(err)});
        };
    }
};
