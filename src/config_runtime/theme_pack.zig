//! Explicit pack actions share one path between Appearance and IPC.
const std = @import("std");
const service_host = @import("../service_host.zig");
const Server = service_host.Server;
const config = @import("config");

const jobs = @import("save_jobs.zig");
const allocator = std.heap.c_allocator;
const After = struct { context: []const u8, callback: *const fn (*Server, []const u8, anyerror!void) void };

pub fn apply(server: *Server, id: []const u8) !void {
    try request(server, id, false, null);
}

pub fn reset(server: *Server, id: []const u8) !void {
    try request(server, id, true, null);
}

pub fn request(server: *Server, id: []const u8, reset_overrides: bool, reply: ?jobs.Reply) !void {
    try select(server, id, reset_overrides, reply, null);
}

/// Run the removal of the old pack only after the fallback has loaded.
pub fn applyThen(server: *Server, id: []const u8, context: []const u8, done: *const fn (*Server, []const u8, anyerror!void) void) !void {
    try select(server, id, false, null, .{ .context = context, .callback = done });
}

fn select(server: *Server, id: []const u8, reset_overrides: bool, reply: ?jobs.Reply, after: ?After) !void {
    if (server.locker != null or (!service_host.in_settings and server.greeter_mode)) return error.SessionLocked;
    if (!config.theme_pack.validId(id)) return error.ThemeNotFound;
    const disk = server.config_disk orelse return error.ConfigDiskUnavailable;
    if (server.config.path.len == 0) return error.NoConfigPath;
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    try disk.submit(Select, .{
        .arena = arena,
        .environ = server.environ,
        .path = try a.dupe(u8, server.config.path),
        .id = try a.dupe(u8, id),
        .reset_overrides = reset_overrides,
        .reply = if (reply) |target| try jobs.Reply.capture(a, target.client_id, target.request_id) else null,
        .after = if (after) |next| .{ .context = try a.dupe(u8, next.context), .callback = next.callback } else null,
    });
}

const Select = struct {
    pub const finish_on_shutdown = true;
    arena: std.heap.ArenaAllocator,
    environ: std.process.Environ,
    path: []const u8,
    id: []const u8,
    reset_overrides: bool,
    reply: ?jobs.Reply,
    after: ?After,
    result: anyerror!config.loader.Config = error.NotFinished,

    pub fn run(self: *Select, io: std.Io) void {
        self.result = self.saveAndLoad(io);
    }

    fn saveAndLoad(self: *Select, io: std.Io) !config.loader.Config {
        _ = (try config.theme_pack.find(self.arena.allocator(), io, self.environ, self.path, self.id)) orelse return error.ThemeNotFound;
        try config.setting_save.selectTheme(allocator, io, self.path, self.id, self.reset_overrides);
        var loaded = try config.loader.load(self.path, allocator, io, self.environ);
        errdefer loaded.deinit();
        if (!std.mem.eql(u8, loaded.theme_base, self.id)) return error.SaveFailed;
        return loaded;
    }

    pub fn complete(self: *Select, owner: *Server) void {
        const status: anyerror!void = if (self.result) |loaded| blk: {
            self.result = error.Taken;
            @import("watcher.zig").applyLoadedConfig(owner, loaded);
            break :blk {};
        } else |err| err;
        if (self.after) |next| {
            next.callback(owner, next.context, status);
        } else if (self.reply) |target| {
            target.send(owner, status);
        } else {
            status catch |err| if (service_host.in_settings) owner.themeFailed(err) else std.log.warn("theme change failed: {s}", .{@errorName(err)});
        }
    }

    pub fn deinit(self: *Select) void {
        if (self.result) |value| {
            var loaded = value;
            loaded.deinit();
        } else |_| {}
        self.arena.deinit();
    }
};

pub fn wallpaperPath(server: *Server, a: std.mem.Allocator) ![]u8 {
    if (server.config.compositor.wallpaper.len == 0) {
        if (server.config.theme_pack) |theme_pack| if (theme_pack.wallpaper.len > 0) {
            // Built-in presets have no root: their wallpaper is a bundled name.
            if (theme_pack.root.len == 0) return @import("../wallpapers.zig").resolve(a, server.io, theme_pack.wallpaper);
            const rel = try std.fs.path.join(a, &.{ "wallpapers", theme_pack.wallpaper });
            defer a.free(rel);
            if (config.theme_pack.asset(a, server.io, theme_pack.root, rel)) |path| return @constCast(path) else |_| {}
            // Installed system packs (redi-blue, arctic-blue…) name one of
            // RediWM's own wallpapers instead of carrying a copy.
            if (std.mem.indexOfScalar(u8, theme_pack.wallpaper, '/') == null) {
                const shared = try @import("../wallpapers.zig").resolve(a, server.io, theme_pack.wallpaper);
                if (std.Io.Dir.cwd().access(server.io, shared, .{})) |_| return shared else |_| a.free(shared);
            }
        };
    }
    return @import("../wallpapers.zig").resolve(a, server.io, server.config.compositor.wallpaper);
}

pub fn configureIcons(server: *Server) void {
    var cfg = server.icon_theme_cfg;
    cfg.generation += 1;
    cfg.override_root = if (server.config.theme_pack) |theme_pack| theme_pack.root else "";
    cfg.theme_name = if (server.config.theme_pack) |theme_pack| (if (theme_pack.icon_theme.len > 0) theme_pack.icon_theme else server.config.compositor.icon_theme) else server.config.compositor.icon_theme;
    if (cfg.theme_name.len == 0) cfg.theme_name = server.environ.getPosix("REDIWM_ICON_THEME") orelse "Adwaita";
    if (server.icon_service) |svc| {
        defer server.icon_theme_cfg = svc.cfg;
        svc.reconfigure(cfg) catch |err| {
            std.log.warn("icon theme reload: {s}", .{@errorName(err)});
            return;
        };
        server.icon_theme_cfg = svc.cfg;
        if (service_host.in_settings) return;
        if (server.notifications) |manager| manager.iconThemeChanged();
        if (server.desktop) |desktop| desktop.app.worker.updateTheme(svc.cfg);
    }
}
