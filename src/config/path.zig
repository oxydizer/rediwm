const std = @import("std");
const Allocator = std.mem.Allocator;

pub const max_bytes = 1 << 20;

/// The text of `config.toml`, or of the theme file in its place. A pipe or a
/// device there is refused, not waited for: loads and saves share one worker.
pub fn read(allocator: Allocator, path: []const u8) ![]u8 {
    return @import("platform").fs.readRegular(allocator, path, max_bytes, true);
}

/// Of a save's temporary file, beside the file it replaces.
pub const save_suffix = ".setting-save.tmp";

/// Saves `text` as the file `path` leads to; links on the way stay. The file
/// must still say `expected`.
pub fn replace(a: Allocator, io: std.Io, path: []const u8, suffix: []const u8, text: []const u8, expected: []const u8) !void {
    var staged = try @import("platform").replace.Staged.init(a, io, path, suffix, text);
    defer staged.deinit();
    // Check the read-modify-write source while holding the exclusive
    // temporary path. A concurrent Settings or Files save may have won.
    try unchanged(a, path, expected);
    try publish(&staged);
}

pub fn unchanged(a: Allocator, path: []const u8, original: []const u8) !void {
    const current = try read(a, path);
    defer a.free(current);
    if (!std.mem.eql(u8, current, original)) return error.ConfigChanged;
}

pub fn publish(staged: *@import("platform").replace.Staged) !void {
    staged.publish() catch |err| return if (err == error.TargetChanged) error.ConfigChanged else err;
}

/// Makes a config that is not there yet, with its folder. One that appears
/// meanwhile stays: `PathAlreadyExists`.
pub fn create(a: Allocator, io: std.Io, path: []const u8, text: []const u8) !void {
    if (std.fs.path.dirname(path)) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
    try @import("platform").replace.createNew(a, io, path, save_suffix, text);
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
