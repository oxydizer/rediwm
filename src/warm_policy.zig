//! Admission for bundled single-process apps. No title or app-id heuristics
//! grant permission to start an executable or take ownership of a window.
const std = @import("std");
const Server = @import("Server.zig");
const Top = @import("Toplevel.zig");
const apps = @import("start_menu/applications.zig");
const platform = @import("platform");
const app_key = @import("app_key.zig");
const proc = @import("system_monitor/proc.zig");
pub const Mode = @import("config").loader.WarmMode;

pub const App = enum {
    calculator,
    system_monitor,

    pub fn executable(app: App) []const u8 {
        return switch (app) {
            .calculator => "rediwm-calculator",
            .system_monitor => "rediwm-monitor",
        };
    }

    pub fn desktop(app: App) []const u8 {
        return switch (app) {
            .calculator => "rediwm-calculator.desktop",
            .system_monitor => "rediwm-monitor.desktop",
        };
    }

    pub fn mode(app: App, server: *Server) Mode {
        const cfg = &server.config.compositor;
        return switch (app) {
            .calculator => cfg.warm_calculator,
            .system_monitor => cfg.warm_system_monitor,
        };
    }

    pub fn valid(app: App, entry: *const apps.AppEntry) bool {
        if (entry.dbus_activatable or entry.terminal or (entry.path != null and entry.path.?.len != 0) or
            !std.mem.eql(u8, app.desktop(), entry.id)) return false;
        var path: [platform.exe.max_path]u8 = undefined;
        const sibling = platform.exe.sibling(&path, app.executable()) orelse return false;
        return std.mem.eql(u8, sibling, entry.exec) and std.c.access(sibling.ptr, std.posix.X_OK) == 0;
    }

    pub fn installed(app: App, server: *Server) bool {
        const snapshot = server.start_menu_catalog.retainSnapshot();
        defer snapshot.release();
        if (snapshot.provisional) return false;
        const entry = @import("config_runtime/default_apps.zig").find(snapshot.entries, app.desktop()) orelse return false;
        return app.valid(entry);
    }

    pub fn busy(app: App, server: *Server, except: ?*Top) bool {
        if (server.launch_feedback.pendingDesktop(app.desktop())) return true;
        for (server.config.autostart) |cmd| {
            if (std.mem.indexOf(u8, cmd, app.executable()) != null) return true;
        }
        var iterator = server.world.toplevels.iterator(.forward);
        while (iterator.next()) |top| {
            if (top != except and top.in_world and std.mem.eql(u8, top.appId(), app.executable())) return true;
        }
        return false;
    }
};

pub const mib = 1024 * 1024;
pub const reserve = 96 * mib;
pub const max_budget = 256 * mib;
pub const recovery_ms = 60_000;
// Two deliberate opens earn four points. A login costs one point.
pub const learning_threshold = 3;
const max_score = 8;

pub fn canPresent(server: *Server) bool {
    if (server.greeter_mode or server.shutting_down or server.restart_requested or
        server.locker != null or server.polkit_dialog != null or !server.session_startup.launched or
        !server.session_startup.presented) return false;
    if (server.session) |session| if (!session.active) return false;
    var outputs = server.outputs.iterator(.forward);
    while (outputs.next()) |out| if (out.isAvailable() and !out.power_off and !out.idle_blanked) return true;
    return false;
}

/// Two small apps at most. The automatic policy keeps room for ordinary
/// launches, with extra headroom on recovery from a pressure notification.
pub fn budget(memory: proc.Memory, mode: Mode, recovering: bool) u64 {
    if (mode == .never or (mode == .automatic and memory.total < 10 * 1024 * mib)) return 0;
    const headroom = @max(1024 * mib, memory.total / 10) + @as(u64, if (recovering) 512 * mib else 0);
    return @min(max_budget, (memory.available -| headroom) / 2);
}

pub fn available(server: *Server, mode: Mode) u64 {
    const until = server.warm_apps.cooldown_until;
    if (platform.clock.monotonicMs() < until) return 0;
    if (server.power_profiles) |manager| if (manager.active == .power_saver) return 0;
    var buf: [8192]u8 = undefined;
    return budget(proc.memoryTotals(&buf) orelse return 0, mode, until != 0);
}

const record_size = @sizeOf(app_key.Digest) + 1;
const storage_size = (std.enums.values(App).len + @import("prelaunch.zig").capacity) * record_size;

pub fn earned(score: u8) u8 {
    return @min(max_score, score + 2);
}

fn readScore(server: *Server, bytes: []const u8, id: []const u8) u8 {
    const digest = app_key.hash(@import("app_float.zig").contextOf(server), id) orelse return 0;
    for (0..bytes.len / record_size) |index| {
        const record = bytes[index * record_size ..][0..record_size];
        if (std.mem.eql(u8, record[0..digest.len], &digest))
            return @min(max_score, record[digest.len]) -| 1;
    }
    return 0;
}

fn writeScore(server: *Server, storage: []u8, id: []const u8, score: u8) !usize {
    if (score == 0) return 0;
    const digest = app_key.hashCreating(@import("app_float.zig").contextOf(server), id) orelse return error.NoKey;
    @memcpy(storage[0..digest.len], &digest);
    storage[digest.len] = score;
    return record_size;
}

/// Only explicit Automatic choices learn. No executable strings or timestamps
/// go to disk. Each new login ages old scores by one after reading them.
pub const Usage = struct {
    loaded: bool = false,
    scores: [2]u8 = @splat(0),

    pub fn load(self: *Usage, server: *Server) void {
        if (self.loaded or server.greeter_mode) return;
        self.loaded = true;
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = app_key.statePath(server.environ, &path_buf, "warm_usage") orelse return;
        var storage: [storage_size + 1]u8 = undefined;
        const bytes = std.Io.Dir.cwd().readFile(server.io, path, &storage) catch return;
        if (bytes.len % record_size != 0) return;
        for (std.enums.values(App)) |app| {
            if (app.mode(server) == .automatic) self.scores[@backingInt(app)] = readScore(server, bytes, app.desktop());
        }
        for (server.warm_apps.external.entries.items) |entry| {
            if (entry.mode == .automatic) entry.score = readScore(server, bytes, entry.id);
        }
        self.save(server);
    }

    pub fn opened(self: *Usage, server: *Server, app: App) void {
        if (app.mode(server) != .automatic) return;
        self.load(server);
        const score = &self.scores[@backingInt(app)];
        score.* = earned(score.*);
        self.save(server);
    }

    pub fn save(self: *Usage, server: *Server) void {
        if (!self.loaded or server.greeter_mode) return;
        var storage: [storage_size]u8 = undefined;
        var length: usize = 0;
        for (std.enums.values(App)) |app| {
            if (app.mode(server) != .automatic) continue;
            length += writeScore(server, storage[length..], app.desktop(), self.scores[@backingInt(app)]) catch return;
        }
        for (server.warm_apps.external.entries.items) |entry| {
            if (entry.mode != .automatic) continue;
            length += writeScore(server, storage[length..], entry.id, entry.score) catch return;
        }
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = app_key.statePath(server.environ, &path_buf, "warm_usage") orelse return;
        _ = app_key.writePrivate(server.io, path, storage[0..length]);
    }
};

test "automatic admission leaves low-memory desktops alone and pressure overrides explicit choices" {
    const small: proc.Memory = .{ .total = 8 * 1024 * mib, .available = 4 * 1024 * mib, .swap_total = null, .swap_free = null };
    try std.testing.expectEqual(0, budget(small, .automatic, false));
    try std.testing.expectEqual(max_budget, budget(small, .always_ready, false));
    var large = small;
    large.total *= 4;
    try std.testing.expect(budget(large, .automatic, false) >= reserve);
    large.available = 1024 * mib;
    try std.testing.expectEqual(0, budget(large, .always_ready, false));
}
