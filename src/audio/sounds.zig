//! On-demand desktop event sounds. No connection, thread or timer at idle.
//! Uses installed stereo sound themes and paplay; never invokes a shell.
const std = @import("std");
const Server = @import("../Server.zig");
const protocol = @import("../ipc/protocol.zig");
const config = @import("config");

const cues = config.sound_cues.cues;

// Keep the bell and the rest of the existing IPC vocabulary alongside the
// desktop cues. Event hooks only accept names in the catalog.
const other_events = [_][]const u8{
    "bell",       "message",      "message-new-email", "service-login",    "service-logout",
    "power-plug", "power-unplug", "battery-caution",   "window-attention",
};
pub const events = names: {
    var names: [cues.len][]const u8 = undefined;
    for (cues, 0..) |cue, i| names[i] = cue.event;
    break :names names ++ other_events;
};

const player = "paplay";

fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 128 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |char| if (!std.ascii.isAlphanumeric(char) and char != '-' and char != '_' and char != '.') return false;
    return true;
}
/// The player on `PATH` (the session's, so ports under /usr/local count).
fn playerPath(server: *Server, a: std.mem.Allocator) !?[]u8 {
    return config.app_theme.executable(a, server.io, server.environ, player);
}
fn exists(server: *Server, path: []const u8) bool {
    const stat = std.Io.Dir.cwd().statFile(server.io, path, .{}) catch return false;
    return stat.kind == .file;
}
fn roots(server: *Server, a: std.mem.Allocator) ![]const []const u8 {
    var result: std.ArrayList([]const u8) = .empty;
    if (server.environ.getPosix("XDG_DATA_HOME")) |data| {
        if (std.fs.path.isAbsolute(data)) try result.append(a, data);
    } else {
        if (server.environ.getPosix("HOME")) |home| try result.append(a, try std.fmt.allocPrint(a, "{s}/.local/share", .{home})) else {}
    }
    const dirs = server.environ.getPosix("XDG_DATA_DIRS") orelse "/usr/local/share:/usr/share";
    var parts = std.mem.splitScalar(u8, dirs, ':');
    while (parts.next()) |dir| if (std.fs.path.isAbsolute(dir)) {
        try result.append(a, dir);
    };
    return result.items;
}

const Match = struct { path: ?[]const u8 = null, disabled: bool = false };
fn lookup(server: *Server, a: std.mem.Allocator, dirs: []const []const u8, theme_name: []const u8, event: []const u8, depth: u8, budget: *usize) !Match {
    if (depth > 8 or budget.* == 0 or !validName(theme_name)) return .{};
    budget.* -= 1;
    // A .disabled marker is authoritative and stops inherited fallbacks.
    for (dirs) |dir| for ([_][]const u8{ "stereo/", "" }) |sub| {
        const base = try std.fmt.allocPrint(a, "{s}/sounds/{s}/{s}{s}", .{ dir, theme_name, sub, event });
        const disabled = try std.fmt.allocPrint(a, "{s}.disabled", .{base});
        if (exists(server, disabled)) return .{ .disabled = true };
        for ([_][]const u8{ ".oga", ".ogg", ".wav" }) |ext| {
            const path = try std.fmt.allocPrint(a, "{s}{s}", .{ base, ext });
            if (exists(server, path)) return .{ .path = path };
        }
    };
    for (dirs) |dir| {
        const index = try std.fmt.allocPrint(a, "{s}/sounds/{s}/index.theme", .{ dir, theme_name });
        const contents = std.Io.Dir.cwd().readFileAlloc(server.io, index, a, .limited(65536)) catch continue;
        var pairs = @import("key_file").entries(contents, "Sound Theme");
        while (pairs.next()) |pair| {
            if (!std.mem.eql(u8, pair.key, "Inherits")) continue;
            var parents = std.mem.tokenizeAny(u8, pair.value, ",; ");
            while (parents.next()) |parent| {
                const result = try lookup(server, a, dirs, parent, event, depth + 1, budget);
                if (result.path != null or result.disabled) return result;
            }
        }
        break;
    }
    return .{};
}

fn resolveEvent(server: *Server, a: std.mem.Allocator, dirs: []const []const u8, event: []const u8) !Match {
    const theme = server.config.compositor.sound_theme;
    var budget: usize = 32;
    const match = try lookup(server, a, dirs, theme, event, 0, &budget);
    const default_theme = std.mem.eql(u8, theme, "freedesktop");
    if (match.disabled) return match;
    // Opting in selects the bundled cues over stock freedesktop sounds.
    // Preserve explicit themes and their authoritative .disabled markers.
    if (default_theme and server.config.compositor.automatic_sounds) {
        const cue = try bundled(server, a, event);
        return if (cue.path != null) cue else match;
    }
    if (match.path != null) return match;
    if (!default_theme) {
        const fallback = try lookup(server, a, dirs, "freedesktop", event, 0, &budget);
        if (fallback.path != null or fallback.disabled) return fallback;
    }
    return bundled(server, a, event);
}

fn eventEnabled(server: *Server, event: []const u8) bool {
    const cfg = server.config.compositor;
    if (!cfg.sound_enabled) return false;
    for (cfg.sound_disabled_events) |disabled| {
        if (std.mem.eql(u8, disabled, event)) return false;
    }
    return true;
}

pub fn inspect(server: *Server, a: std.mem.Allocator) !protocol.SoundsResult {
    const cfg = server.config.compositor;
    const dirs = try roots(server, a);
    const rows = try a.alloc(protocol.SoundEventData, events.len);
    for (events, rows) |event, *row| {
        const match = try resolveEvent(server, a, dirs, event);
        row.* = .{ .name = event, .enabled = eventEnabled(server, event) and !match.disabled, .available = match.path != null, .path = match.path };
    }
    return .{ .theme = cfg.sound_theme, .enabled = cfg.sound_enabled, .player_available = (try playerPath(server, a)) != null, .events = rows };
}

pub fn play(server: *Server, a: std.mem.Allocator, event: []const u8) !?std.posix.pid_t {
    for (events) |name| {
        if (std.mem.eql(u8, name, event)) break;
    } else return error.UnknownSoundEvent;
    if (!eventEnabled(server, event)) return error.SoundEventDisabled;
    const match = try resolveEvent(server, a, try roots(server, a), event);
    if (match.disabled) return error.SoundEventDisabled;
    const path = match.path orelse return error.SoundEventUnavailable;
    return spawn(server, a, path);
}

fn spawn(server: *Server, a: std.mem.Allocator, path: []const u8) !?std.posix.pid_t {
    const manager = server.services orelse return error.SoundPlayerUnavailable;
    const player_path = try playerPath(server, a) orelse return error.SoundPlayerUnavailable;
    var env = try server.environ.createMap(a);
    defer env.deinit();
    try server.applyChildEnv(&env);
    var child = try std.process.spawn(server.io, .{
        .argv = &.{ player_path, "--client-name=RediWM", "--property=media.role=event", "--", path },
        .environ_map = &env,
    });
    errdefer child.kill(server.io);
    if (child.id) |pid| try manager.trackChild(pid);
    return child.id;
}

// The build installs one theme beside the binary, even under a private
// prefix outside XDG_DATA_DIRS. Previews always audition this exact set.
fn bundled(server: *Server, a: std.mem.Allocator, event: []const u8) !Match {
    for (cues) |cue| {
        if (std.mem.eql(u8, event, cue.event)) break;
    } else return .{};
    const bin = try std.process.executableDirPathAlloc(server.io, a);
    const filename = try std.fmt.allocPrint(a, "{s}.wav", .{event});
    const path = try std.fs.path.resolve(a, &.{ bin, "../share/sounds/enterprise-lcars/stereo", filename });
    return .{ .path = if (exists(server, path)) path else null };
}

const max_players = 4;
pub const Playback = struct {
    children: [max_players]?std.posix.pid_t = @splat(null),
    last_ms: [cues.len]?i64 = @splat(null),
};

fn playCue(server: *Server, index: usize, mode: enum { automatic, preview }) !void {
    const manager = server.services orelse return error.SoundPlayerUnavailable;
    const playback = &server.event_sounds;
    for (&playback.children) |*slot| {
        if (slot.*) |pid| if (manager.isTracked(pid)) continue;
        var arena = std.heap.ArenaAllocator.init(@import("../main.zig").gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const event = cues[index].event;
        slot.* = switch (mode) {
            .automatic => try play(server, a, event),
            .preview => try spawn(server, a, (try bundled(server, a, event)).path orelse return error.SoundEventUnavailable),
        };
        return;
    }
    return error.SoundPlayersBusy;
}

pub fn preview(server: *Server, index: usize) !void {
    if (server.greeter_mode or server.locker != null or server.shutting_down) return error.SoundEventDisabled;
    if (index >= cues.len) return error.UnknownSoundEvent;
    try playCue(server, index, .preview);
}

/// Only real sessions emit automatic sounds. No work is scheduled at idle.
pub fn emit(server: *Server, comptime event: []const u8) void {
    const index = comptime for (cues, 0..) |cue, i| {
        if (std.mem.eql(u8, event, cue.event)) break i;
    } else @compileError("Unregistered desktop sound " ++ event);
    if (@import("builtin").is_test) return;
    if (!server.config.compositor.automatic_sounds or server.greeter_mode or
        server.shutting_down or server.restart_requested or !server.session_startup.launched or
        server.polkit_dialog != null) return;
    if (server.locker != null and !std.mem.eql(u8, event, "screen-lock")) return;

    // Coalesce key repeats, slider motion and multi-interface hotplug bursts.
    const interval_ms = 150;
    const now = @import("platform").clock.monotonicMs();
    const last = &server.event_sounds.last_ms[index];
    if (last.*) |previous| if (now - previous < interval_ms) return;
    last.* = now;
    playCue(server, index, .automatic) catch return;
}
