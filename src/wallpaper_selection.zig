//! Shared read-only selection of the configured compositor wallpaper.
const std = @import("std");
const config = @import("config");

/// All of a configuration that decides it.
pub const Choice = struct {
    /// `[compositor] wallpaper`.
    wallpaper: []const u8 = "",
    pack_root: []const u8 = "",
    pack_wallpaper: []const u8 = "",

    pub fn of(cfg: *const config.loader.Config) Choice {
        const theme_pack = cfg.theme_pack orelse return .{ .wallpaper = cfg.compositor.wallpaper };
        return .{ .wallpaper = cfg.compositor.wallpaper, .pack_root = theme_pack.root, .pack_wallpaper = theme_pack.wallpaper };
    }

    pub fn copy(self: Choice, a: std.mem.Allocator) !Choice {
        const wallpaper = try a.dupe(u8, self.wallpaper);
        errdefer a.free(wallpaper);
        const root = try a.dupe(u8, self.pack_root);
        errdefer a.free(root);
        return .{ .wallpaper = wallpaper, .pack_root = root, .pack_wallpaper = try a.dupe(u8, self.pack_wallpaper) };
    }

    pub fn free(self: Choice, a: std.mem.Allocator) void {
        for ([_][]const u8{ self.wallpaper, self.pack_root, self.pack_wallpaper }) |text| a.free(text);
    }
};

pub fn resolve(a: std.mem.Allocator, io: std.Io, cfg: *const config.loader.Config) ![]u8 {
    return resolveChoice(a, io, .of(cfg));
}

pub fn resolveChoice(a: std.mem.Allocator, io: std.Io, choice: Choice) ![]u8 {
    if (choice.wallpaper.len == 0) {
        if (choice.pack_wallpaper.len > 0) {
            // Built-in presets have no root: their wallpaper is a bundled name.
            if (choice.pack_root.len == 0) return @import("wallpapers.zig").resolve(a, io, choice.pack_wallpaper);
            const rel = try std.fs.path.join(a, &.{ "wallpapers", choice.pack_wallpaper });
            defer a.free(rel);
            if (config.theme_pack.asset(a, io, choice.pack_root, rel)) |path| return @constCast(path) else |_| {}
            // Installed system packs (redi-blue, arctic-blue…) name one of
            // RediWM's own wallpapers instead of carrying a copy.
            if (std.mem.indexOfScalar(u8, choice.pack_wallpaper, '/') == null) {
                const shared = try @import("wallpapers.zig").resolve(a, io, choice.pack_wallpaper);
                if (std.Io.Dir.cwd().access(io, shared, .{})) |_| return shared else |_| a.free(shared);
            }
        }
    }
    return @import("wallpapers.zig").resolve(a, io, choice.wallpaper);
}
