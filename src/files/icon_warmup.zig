//! Loads icons before a window has to draw them. Reading a theme's index takes
//! tens of milliseconds and an icon up to two, which the first frames used to
//! wait for. Also hands out the generation that all windows of the process share,
//! because they share one icon cache.
const std = @import("std");
const theme = @import("../icon_theme.zig");
const icons = @import("../icon_cache.zig");
const Item = @import("worker.zig").Item;
const a = std.heap.c_allocator;

/// Identifies what the current generation was made for. The user interface
/// thread owns both.
var generation: u64 = 0;
var identity: u64 = 0;

/// The generation of the icons for this configuration. A window that opens with
/// the same theme shares what is loaded; a new theme gets a new generation, so
/// no window can see an icon of the old one.
pub fn adopt(cfg: theme.Config) u64 {
    var hash: std.hash.Wyhash = .init(0);
    hash.update(cfg.theme_name);
    hash.update("\x00");
    hash.update(cfg.override_root);
    const wanted = hash.final();
    if (wanted == identity) return generation;
    identity = wanted;
    return renew();
}

/// A new generation, also when only the theme's files may have changed.
pub fn renew() u64 {
    generation += 1;
    theme.forgetParsedThemes(a);
    return generation;
}

/// Reads the theme's index while the first window is being set up.
pub const Launch = struct {
    thread: ?std.Thread = null,
    arena: std.heap.ArenaAllocator = .init(a),

    /// `self` must not move until `finish`.
    pub fn start(self: *Launch, io: std.Io, environ: std.process.Environ) void {
        self.tryStart(io, environ) catch return; // The first frame reads it then.
    }

    fn tryStart(self: *Launch, io: std.Io, environ: std.process.Environ) !void {
        const settings = @import("app_kit").settings;
        const mem = self.arena.allocator();
        var cfg = try theme.resolveConfig(mem, environ);
        // The settings can change while the thread runs.
        if (settings.iconTheme().len > 0) cfg.theme_name = try mem.dupe(u8, settings.iconTheme());
        cfg.override_root = try mem.dupe(u8, settings.iconRoot());
        cfg.generation = adopt(cfg);
        self.thread = try std.Thread.spawn(.{}, run, .{ io, cfg });
    }

    fn run(io: std.Io, cfg: theme.Config) void {
        // One name the theme has, so only its own index is read. A name it lacks
        // would read all the themes it falls back to under one lock, and the
        // first frame would wait for them. The listing thread does that later.
        if (theme.find(a, io, cfg, "folder", 24) catch return) |found| a.free(found.path);
    }

    pub fn finish(self: *Launch) void {
        if (self.thread) |thread| thread.join();
        self.arena.deinit();
    }
};

/// What a window draws its items with, for the listing thread to load. Guarded
/// by the worker's mutex.
pub const Request = struct {
    cfg: theme.Config,
    size: i32,

    pub fn eql(self: Request, cfg: theme.Config, size: i32) bool {
        return self.size == size and self.cfg.generation == cfg.generation;
    }

    /// Owns its strings, except `base_dirs`, which the worker keeps.
    pub fn init(mem: std.mem.Allocator, cfg: theme.Config, size: i32) !Request {
        const name = try mem.dupe(u8, cfg.theme_name);
        errdefer mem.free(name);
        var copy = cfg;
        copy.override_root = try mem.dupe(u8, cfg.override_root);
        copy.theme_name = name;
        return .{ .cfg = copy, .size = size };
    }

    pub fn deinit(self: Request, mem: std.mem.Allocator) void {
        mem.free(self.cfg.theme_name);
        mem.free(self.cfg.override_root);
    }

    /// The icon an item is drawn with.
    pub fn icon(cfg: theme.Config, io: std.Io, candidates: []const []const u8, name: []const u8, is_dir: bool, size: i32) ?icons.Entry {
        for (candidates) |candidate| {
            if (icons.get(cfg, io, candidate, size)) |entry| return entry;
        }
        if (icons.get(cfg, io, name, size)) |entry| return entry;
        return if (is_dir) icons.get(cfg, io, "folder", size) else null;
    }

    /// Loads the icons of a listing. The listing waits for this, so an unusual
    /// folder stops at the limit and leaves the rest to the window.
    pub fn load(self: Request, io: std.Io, items: []const Item) void {
        const limit_ms = 100;
        const start = @import("platform").clock.monotonicMs();
        var kinds: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer kinds.deinit(a);
        for (items) |item| {
            var hash: std.hash.Wyhash = .init(@intFromBool(item.is_dir));
            for (item.icon_candidates) |candidate| {
                hash.update(candidate);
                hash.update("\x00");
            }
            hash.update(item.icon_name);
            if ((kinds.getOrPut(a, hash.final()) catch return).found_existing) continue;
            _ = icon(self.cfg, io, item.icon_candidates, item.icon_name, item.is_dir, self.size);
            if (@import("platform").clock.monotonicMs() - start > limit_ms) return;
        }
    }
};

test "windows with one icon theme share a generation, and no other theme gets it" {
    const first = adopt(.{ .theme_name = "One", .base_dirs = &.{} });
    try std.testing.expectEqual(first, adopt(.{ .theme_name = "One", .base_dirs = &.{} }));
    const second = adopt(.{ .theme_name = "Two", .base_dirs = &.{} });
    try std.testing.expect(second > first);
    try std.testing.expect(adopt(.{ .theme_name = "Two", .override_root = "/pack", .base_dirs = &.{} }) > second);
    // Back to the first theme: its files may have changed since.
    const again = adopt(.{ .theme_name = "One", .base_dirs = &.{} });
    try std.testing.expect(again > second);
    try std.testing.expect(renew() > again);
}
