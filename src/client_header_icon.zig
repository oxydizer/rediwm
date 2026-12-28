//! Application-owned titlebars use the same XDG icon resolver and rasterizer
//! as the Classic titlebar. Cache the owned result by theme and device size.
const std = @import("std");
const ui = @import("ui");
const settings = @import("app_kit").settings;
const icon_theme = @import("icon_theme.zig");
const icons = @import("icon_cache.zig");
const ini = @import("key_file");
const a = std.heap.c_allocator;

pub const Icon = struct {
    io: ?std.Io = null,
    environ: std.process.Environ = .empty,
    app_id: []const u8 = "",
    cfg: ?icon_theme.Config = null,
    name: ?[]u8 = null,
    entry: ?icons.Entry = null,
    generation: u64 = 0,
    size: i32 = 0,

    pub fn init(io: std.Io, environ: std.process.Environ, app_id: []const u8) Icon {
        return .{ .io = io, .environ = environ, .app_id = app_id };
    }

    pub fn deinit(self: *Icon) void {
        if (self.entry) |entry| icons.gpa.free(entry.pixels);
        if (self.name) |name| a.free(name);
        if (self.cfg) |cfg| {
            for (cfg.base_dirs) |dir| a.free(dir);
            a.free(cfg.base_dirs);
        }
        self.* = .{};
    }

    /// Exact desktop ID lookup first, then app ID, matching the Classic
    /// catalog's identity for our own installed applications.
    fn desktopIcon(self: *Icon, cfg: icon_theme.Config) ?[]u8 {
        if (self.app_id.len == 0 or std.mem.indexOfAny(u8, self.app_id, "/\\\x00") != null) return null;
        const io = self.io orelse return null;
        for (cfg.base_dirs) |base| {
            if (!std.mem.eql(u8, std.fs.path.basename(base), "icons")) continue;
            const root = std.fs.path.dirname(base) orelse continue;
            const path = std.fmt.allocPrint(a, "{s}/applications/{s}.desktop", .{ root, self.app_id }) catch continue;
            defer a.free(path);
            const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(256 * 1024)) catch continue;
            defer a.free(bytes);
            const raw = ini.get(bytes, "Desktop Entry", "Icon") orelse break;
            if (raw.len == 0) break;
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const name = ini.unescape(arena.allocator(), raw) catch break;
            return a.dupe(u8, name) catch null;
        }
        return a.dupe(u8, self.app_id) catch null;
    }

    pub fn leading(self: *Icon, scale: f64) ui.tab_strip.Leading {
        const io = self.io orelse return .{};
        if (self.cfg == null) {
            const cfg = icon_theme.resolveConfig(a, self.environ) catch return .{};
            self.cfg = cfg;
            self.name = self.desktopIcon(cfg);
        }
        var cfg = self.cfg.?;
        const name = self.name orelse return .{};
        const theme = settings.iconTheme();
        if (theme.len != 0) cfg.theme_name = theme;
        cfg.override_root = settings.iconRoot();
        var hash = std.hash.Wyhash.init(0);
        hash.update(cfg.theme_name);
        hash.update(&.{0});
        hash.update(cfg.override_root);
        const generation = hash.final();
        cfg.generation = generation;
        const size = @import("geometry.zig").devicePixels((ui.window_chrome.Metrics{}).iconSize(), @floatCast(scale));
        if (self.size != size or self.generation != generation) {
            // Only a theme or density/height change can decode again. An
            // ordinary input/hover paint is a cache hit, even on a miss.
            if (self.entry) |entry| icons.gpa.free(entry.pixels);
            self.size = size;
            self.generation = generation;
            self.entry = icons.lookup(cfg, io, name, size) catch null;
        }
        const entry = self.entry orelse return .{};
        return .{ .image = .{ .pixels = entry.pixels, .width = entry.size, .height = entry.size } };
    }

    pub fn provide(context: ?*anyopaque, scale: f64) ui.tab_strip.Leading {
        const self: *Icon = @ptrCast(@alignCast(context orelse return .{}));
        return self.leading(scale);
    }
};
