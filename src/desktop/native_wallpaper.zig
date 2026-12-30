//! Native desktop wallpaper selection. All file access and decoding run on the
//! desktop filesystem worker. Unlike the embedded classic desktop, this is the
//! compositor background, not the optional desktop-local wallpaper layer.
const std = @import("std");
const config = @import("config");
const selection = @import("../wallpaper_selection.zig");
const wallpapers = @import("../wallpapers.zig");
const wallpaper = @import("wallpaper.zig");
const log = std.log.scoped(.native_wallpaper);

/// What became of one load. The strings belong to whoever holds it; null where
/// the worker did not get that far.
pub const Status = struct {
    /// `Worker.wallpaper_request` when the load began. 0: none has ended yet.
    request: u64 = 0,
    /// `[compositor] wallpaper` as this load had it.
    configured: ?[]const u8 = null,
    /// The file it stands for.
    resolved: ?[]const u8 = null,
    /// The one that decoded: that file or a default.
    loaded: ?[]const u8 = null,
    /// It was not the chosen one, or there was none.
    failed: bool = false,
    /// There was none, and `loaded` is the picture from before.
    kept: bool = false,

    /// What there is no memory for stays unknown.
    pub fn copy(self: Status, mem: std.mem.Allocator) Status {
        return .{
            .request = self.request,
            .configured = dupe(mem, self.configured),
            .resolved = dupe(mem, self.resolved),
            .loaded = dupe(mem, self.loaded),
            .failed = self.failed,
            .kept = self.kept,
        };
    }

    pub fn eql(self: Status, other: Status) bool {
        return self.request == other.request and self.failed == other.failed and self.kept == other.kept and
            same(self.configured, other.configured) and same(self.resolved, other.resolved) and same(self.loaded, other.loaded);
    }

    fn same(first: ?[]const u8, second: ?[]const u8) bool {
        return std.mem.eql(u8, first orelse return second == null, second orelse return false);
    }

    pub fn free(self: Status, mem: std.mem.Allocator) void {
        for ([_]?[]const u8{ self.configured, self.resolved, self.loaded }) |text| if (text) |value| mem.free(value);
    }

    fn dupe(mem: std.mem.Allocator, text: ?[]const u8) ?[]const u8 {
        return mem.dupe(u8, text orelse return null) catch null;
    }
};

pub const Load = struct { image: ?wallpaper.Image = null, status: Status };

fn configuredPath(mem: std.mem.Allocator, io: std.Io, env: std.process.Environ, configured: *?[]const u8) ![]u8 {
    const path = try config.loader.resolvePath(env, mem);
    // Read without generating or migrating a user's configuration.
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, mem, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => {
            configured.* = "";
            return wallpapers.resolve(mem, io, "");
        },
        else => return err,
    };
    var loaded = try config.loader.loadFromBytes(mem, bytes, path, env, io);
    defer loaded.deinit();
    configured.* = mem.dupe(u8, loaded.compositor.wallpaper) catch null;
    return selection.resolve(mem, io, &loaded);
}

fn chosenPath(mem: std.mem.Allocator, io: std.Io, choice: selection.Choice, configured: *?[]const u8) ![]u8 {
    configured.* = mem.dupe(u8, choice.wallpaper) catch null;
    return selection.resolveChoice(mem, io, choice);
}

/// `choice` is the desktop's own, once it has another than the file had at the
/// start: it can be a preview that nobody saved.
/// Everything in the result is of `arena`, and lives as long.
pub fn load(arena: std.mem.Allocator, io: std.Io, env: std.process.Environ, choice: ?selection.Choice, request: u64) Load {
    var status: Status = .{ .request = request };
    status.resolved = (if (choice) |chosen| chosenPath(arena, io, chosen, &status.configured) else configuredPath(arena, io, env, &status.configured)) catch |err| blk: {
        log.warn("could not resolve configured wallpaper: {t}", .{err});
        break :blk null;
    };
    const fallback = wallpapers.resolve(arena, io, "") catch null;
    const bundled_dir = wallpapers.bundledDir(arena, io) catch null;
    const bundled = if (bundled_dir) |dir| std.fs.path.join(arena, &.{ dir, wallpapers.default_name }) catch null else null;

    var attempted: [3][]const u8 = undefined;
    var count: usize = 0;
    candidates: for ([_]?[]const u8{ status.resolved, fallback, bundled }, 0..) |candidate, index| {
        const path = candidate orelse continue;
        for (attempted[0..count]) |previous| {
            if (std.mem.eql(u8, previous, path)) break;
        } else {
            attempted[count] = path;
            count += 1;
            // Keep the shared decoder, including isolation of foreign files.
            const image = wallpaper.load(arena, io, path, .fill) catch |err| {
                log.warn("wallpaper candidate {d} could not be decoded: {t}", .{ index + 1, err });
                continue :candidates;
            };
            status.loaded = path;
            status.failed = index != 0;
            return .{ .image = image, .status = status };
        }
    }
    log.warn("no usable configured or default wallpaper", .{});
    status.failed = true;
    return .{ .status = status };
}

test "native read IPC wallpaper status names the chosen file, its default and a failure" {
    const t = std.testing;
    const io = t.io;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const mem = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", mem);
    const settings = try std.fs.path.join(mem, &.{ root, "config.toml" });
    const variable = try std.fmt.allocPrintSentinel(mem, "REDIWM_CONFIG={s}", .{settings}, 0);
    const env: std.process.Environ = .{ .block = .{ .slice = &.{variable.ptr} } };
    // No picture at all: this program has no share directory beside it.
    const absent = try std.fs.path.join(mem, &.{ root, "absent.png" });
    try tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data = try std.fmt.allocPrint(mem, "[compositor]\nwallpaper = \"{s}\"\n", .{absent}) });
    const none = load(mem, io, env, null, 7);
    try t.expect(none.image == null and none.status.failed and none.status.loaded == null and none.status.request == 7);
    try t.expectEqualStrings(absent, none.status.configured.?);
    try t.expectEqualStrings(absent, none.status.resolved.?);

    // The desktop's own choice comes before what the file says.
    const other = load(mem, io, env, .{ .wallpaper = "/nowhere/other.png" }, 8);
    try t.expectEqualStrings("/nowhere/other.png", other.status.resolved.?);

    // Without memory the texts are unknown, and the rest still holds.
    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 1 });
    const partial = none.status.copy(failing.allocator());
    defer partial.free(failing.allocator());
    try t.expect(partial.configured != null and partial.resolved == null and partial.failed and partial.request == 7);
}
