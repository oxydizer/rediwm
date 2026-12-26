//! Shared read-only selection of the configured compositor wallpaper.
const std = @import("std");
const config = @import("config");

pub fn resolve(a: std.mem.Allocator, io: std.Io, cfg: *const config.loader.Config) ![]u8 {
    if (cfg.compositor.wallpaper.len == 0) {
        if (cfg.theme_pack) |theme_pack| if (theme_pack.wallpaper.len > 0) {
            // Built-in presets have no root: their wallpaper is a bundled name.
            if (theme_pack.root.len == 0) return @import("wallpapers.zig").resolve(a, io, theme_pack.wallpaper);
            const rel = try std.fs.path.join(a, &.{ "wallpapers", theme_pack.wallpaper });
            defer a.free(rel);
            if (config.theme_pack.asset(a, io, theme_pack.root, rel)) |path| return @constCast(path) else |_| {}
            // Installed system packs (redi-blue, arctic-blue…) name one of
            // RediWM's own wallpapers instead of carrying a copy.
            if (std.mem.indexOfScalar(u8, theme_pack.wallpaper, '/') == null) {
                const shared = try @import("wallpapers.zig").resolve(a, io, theme_pack.wallpaper);
                if (std.Io.Dir.cwd().access(io, shared, .{})) |_| return shared else |_| a.free(shared);
            }
        };
    }
    return @import("wallpapers.zig").resolve(a, io, cfg.compositor.wallpaper);
}
