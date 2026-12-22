//! RediTerm preferences saved across launches.
const std = @import("std");
const state = @import("app_kit").state;
const Scheme = @import("../files/terminal/paint.zig").Scheme;

/// Shared by windows on this connection and loaded from disk on launch.
pub const Colors = struct {
    file: ?[]const u8,
    scheme: Scheme = .system,

    pub fn load(io: std.Io, file: ?[]const u8) Colors {
        var result: Colors = .{ .file = file };
        if (file) |name| {
            var bytes: [16]u8 = undefined;
            const data = std.Io.Dir.cwd().readFile(io, name, &bytes) catch return result;
            result.scheme = std.meta.stringToEnum(Scheme, std.mem.trim(u8, data, " \t\r\n")) orelse .system;
        }
        return result;
    }

    pub fn set(self: *Colors, io: std.Io, scheme: Scheme) void {
        if (self.scheme == scheme) return;
        self.scheme = scheme;
        const value: []const u8 = switch (scheme) {
            .system => "system\n",
            .light => "light\n",
            .dark => "dark\n",
        };
        if (self.file) |file| state.write(io, file, value) catch |err| {
            std.log.warn("could not save terminal colors: {s}", .{@errorName(err)});
        };
    }
};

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
    try state.write(io, file, data);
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
        if (self.file) |file| state.write(io, file, if (self.on) "true\n" else "false\n") catch |err| {
            std.log.warn("could not save terminal preference: {s}", .{@errorName(err)});
        };
    }
};
