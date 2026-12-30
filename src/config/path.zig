const std = @import("std");
const Allocator = std.mem.Allocator;

pub const max_bytes = 1 << 20;

/// The text of `config.toml`, or of the theme file in its place. A pipe or a
/// device there is refused, not waited for: loads and saves share one worker.
pub fn read(allocator: Allocator, path: []const u8) ![]u8 {
    return @import("platform").fs.readRegular(allocator, path, max_bytes, true);
}

pub fn resolvePath(environ: std.process.Environ, allocator: Allocator) ![]const u8 {
    if (environ.getPosix("REDIWM_CONFIG")) |value| {
        if (value.len > 0) return allocator.dupe(u8, value);
    }
    if (environ.getPosix("XDG_CONFIG_HOME")) |xdg| {
        if (xdg.len > 0) return std.fmt.allocPrint(allocator, "{s}/rediwm/config.toml", .{xdg});
    }
    const home = environ.getPosix("HOME") orelse return error.NoHome;
    return std.fmt.allocPrint(allocator, "{s}/.config/rediwm/config.toml", .{home});
}

pub fn statePath(allocator: std.mem.Allocator, env: std.process.Environ, name: []const u8) !?[]const u8 {
    if (env.getPosix("XDG_STATE_HOME")) |state| {
        if (std.fs.path.isAbsolute(state)) return try std.fs.path.join(allocator, &.{ state, "rediwm", name });
    }
    const home = env.getPosix("HOME") orelse return null;
    if (!std.fs.path.isAbsolute(home)) return null;
    return try std.fs.path.join(allocator, &.{ home, ".local/state/rediwm", name });
}
