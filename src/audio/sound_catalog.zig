//! Shared sound theme resolution, independent of either compositor.
//! Installed stereo sound themes and the existing paplay event catalogue.
const std = @import("std");
const protocol = @import("../ipc/protocol.zig");
const config = @import("config");

pub const Context = struct {
    io: std.Io,
    environ: std.process.Environ,
    prefs: *const config.loader.CompositorConfig,
};

pub const events = [_][]const u8{
    "bell",          "dialog-information",  "dialog-warning",      "dialog-error",
    "message",       "message-new-instant", "message-new-email",   "complete",
    "service-login", "service-logout",      "desktop-login",       "desktop-logout",
    "device-added",  "device-removed",      "power-plug",          "power-unplug",
    "battery-low",   "battery-caution",     "audio-volume-change", "window-attention",
};
const player = "paplay";

fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 128 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |char| if (!std.ascii.isAlphanumeric(char) and char != '-' and char != '_' and char != '.') return false;
    return true;
}
/// The player on `PATH` (the session's, so ports under /usr/local count).
fn playerPath(context: Context, a: std.mem.Allocator) !?[]u8 {
    return config.app_theme.executable(a, context.io, context.environ, player);
}
fn exists(context: Context, path: []const u8) bool {
    const stat = std.Io.Dir.cwd().statFile(context.io, path, .{}) catch return false;
    return stat.kind == .file;
}
fn roots(context: Context, a: std.mem.Allocator) ![]const []const u8 {
    var result: std.ArrayList([]const u8) = .empty;
    if (context.environ.getPosix("XDG_DATA_HOME")) |data| {
        if (std.fs.path.isAbsolute(data)) try result.append(a, data);
    } else {
        if (context.environ.getPosix("HOME")) |home| try result.append(a, try std.fmt.allocPrint(a, "{s}/.local/share", .{home})) else {}
    }
    const dirs = context.environ.getPosix("XDG_DATA_DIRS") orelse "/usr/local/share:/usr/share";
    var parts = std.mem.splitScalar(u8, dirs, ':');
    while (parts.next()) |dir| if (std.fs.path.isAbsolute(dir)) {
        try result.append(a, dir);
    };
    return result.items;
}

const Match = struct { path: ?[]const u8 = null, disabled: bool = false };
fn lookup(context: Context, a: std.mem.Allocator, dirs: []const []const u8, theme_name: []const u8, event: []const u8, depth: u8, budget: *usize) !Match {
    if (depth > 8 or budget.* == 0 or !validName(theme_name)) return .{};
    budget.* -= 1;
    // A .disabled marker is authoritative and stops inherited fallbacks.
    for (dirs) |dir| for ([_][]const u8{ "stereo/", "" }) |sub| {
        const base = try std.fmt.allocPrint(a, "{s}/sounds/{s}/{s}{s}", .{ dir, theme_name, sub, event });
        const disabled = try std.fmt.allocPrint(a, "{s}.disabled", .{base});
        if (exists(context, disabled)) return .{ .disabled = true };
        for ([_][]const u8{ ".oga", ".ogg", ".wav" }) |ext| {
            const path = try std.fmt.allocPrint(a, "{s}{s}", .{ base, ext });
            if (exists(context, path)) return .{ .path = path };
        }
    };
    for (dirs) |dir| {
        const index = try std.fmt.allocPrint(a, "{s}/sounds/{s}/index.theme", .{ dir, theme_name });
        const contents = std.Io.Dir.cwd().readFileAlloc(context.io, index, a, .limited(65536)) catch continue;
        var pairs = @import("key_file").entries(contents, "Sound Theme");
        while (pairs.next()) |pair| {
            if (!std.mem.eql(u8, pair.key, "Inherits")) continue;
            var parents = std.mem.tokenizeAny(u8, pair.value, ",; ");
            while (parents.next()) |parent| {
                const result = try lookup(context, a, dirs, parent, event, depth + 1, budget);
                if (result.path != null or result.disabled) return result;
            }
        }
        break;
    }
    return .{};
}

fn resolveEvent(context: Context, a: std.mem.Allocator, dirs: []const []const u8, event: []const u8) !Match {
    const theme = context.prefs.*.sound_theme;
    var budget: usize = 32;
    const match = try lookup(context, a, dirs, theme, event, 0, &budget);
    if (match.path != null or match.disabled or std.mem.eql(u8, theme, "freedesktop")) return match;
    return lookup(context, a, dirs, "freedesktop", event, 0, &budget);
}

fn eventEnabled(context: Context, event: []const u8) bool {
    const cfg = context.prefs.*;
    if (!cfg.sound_enabled) return false;
    for (cfg.sound_disabled_events) |disabled| {
        if (std.mem.eql(u8, disabled, event)) return false;
    }
    return true;
}

pub fn inspect(context: Context, a: std.mem.Allocator) !protocol.SoundsResult {
    const cfg = context.prefs.*;
    const dirs = try roots(context, a);
    const rows = try a.alloc(protocol.SoundEventData, events.len);
    for (events, rows) |event, *row| {
        const match = try resolveEvent(context, a, dirs, event);
        row.* = .{ .name = event, .enabled = eventEnabled(context, event) and !match.disabled, .available = match.path != null, .path = match.path };
    }
    return .{ .theme = cfg.sound_theme, .enabled = cfg.sound_enabled, .player_available = (try playerPath(context, a)) != null, .events = rows };
}

/// Build an argv, never a shell command. The launch owner supplies its
/// real child environment and tracks the resulting process.
pub fn playbackArgs(context: Context, a: std.mem.Allocator, event: []const u8) ![]const []const u8 {
    for (events) |name| {
        if (std.mem.eql(u8, name, event)) break;
    } else return error.UnknownSoundEvent;
    const player_path = try playerPath(context, a) orelse return error.SoundPlayerUnavailable;
    if (!eventEnabled(context, event)) return error.SoundEventDisabled;
    const match = try resolveEvent(context, a, try roots(context, a), event);
    if (match.disabled) return error.SoundEventDisabled;
    const path = match.path orelse return error.SoundEventUnavailable;
    const args = try a.alloc([]const u8, 5);
    args[0..5].* = .{ player_path, "--client-name=RediWM", "--property=media.role=event", "--", path };
    return args;
}
