//! Explicit pack actions share one path between Appearance and IPC.
const std = @import("std");
const Server = @import("../Server.zig");
const config = @import("config");
const main = @import("../main.zig");

pub fn apply(server: *Server, id: []const u8) !void {
    try select(server, id, false);
}

pub fn reset(server: *Server, id: []const u8) !void {
    try select(server, id, true);
}

fn select(server: *Server, id: []const u8, reset_overrides: bool) !void {
    if (server.greeter_mode or server.locker != null) return error.SessionLocked;
    var arena = std.heap.ArenaAllocator.init(main.gpa);
    defer arena.deinit();
    _ = (try config.theme_pack.find(arena.allocator(), server.io, server.environ, server.config.path, id)) orelse return error.ThemeNotFound;
    if (server.config.path.len == 0) return error.NoConfigPath;
    try config.setting_save.selectTheme(main.gpa, server.io, server.config.path, id, reset_overrides);
    const loaded = try config.loader.load(server.config.path, main.gpa, server.io, server.environ);
    if (!std.mem.eql(u8, loaded.theme_base, id)) {
        var failed = loaded;
        failed.deinit();
        return error.SaveFailed;
    }
    @import("watcher.zig").applyLoadedConfig(server, loaded);
}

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
        if (server.notifications) |manager| manager.iconThemeChanged();
        if (server.desktop) |desktop| desktop.app.worker.updateTheme(svc.cfg);
    }
}
