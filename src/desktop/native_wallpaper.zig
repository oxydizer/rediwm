//! Native desktop wallpaper selection. All file access and decoding run on the
//! desktop filesystem worker. Unlike the embedded classic desktop, this is the
//! compositor background, not the optional desktop-local wallpaper layer.
const std = @import("std");
const config = @import("config");
const selection = @import("../wallpaper_selection.zig");
const wallpapers = @import("../wallpapers.zig");
const wallpaper = @import("wallpaper.zig");
const log = std.log.scoped(.native_wallpaper);

/// The source metadata travels with the decoded image. It is never inferred
/// from the current config after a fallback or an asynchronous replacement.
pub const Status = struct {
    configured: ?[]const u8 = null,
    theme_base: ?[]const u8 = null,
    requested: ?[]const u8 = null,
    loaded: ?[]const u8 = null,
    failed: bool = false,

    pub fn copy(self: Status, mem: std.mem.Allocator) !Status {
        var result = self;
        result.configured = if (self.configured) |value| try mem.dupe(u8, value) else null;
        result.theme_base = if (self.theme_base) |value| try mem.dupe(u8, value) else null;
        result.requested = if (self.requested) |value| try mem.dupe(u8, value) else null;
        result.loaded = if (self.loaded) |value| try mem.dupe(u8, value) else null;
        return result;
    }
};

pub const Load = struct {
    status: Status = .{},
    image: ?wallpaper.Image = null,
};

fn configuredPath(status: *Status, mem: std.mem.Allocator, io: std.Io, env: std.process.Environ) ![]u8 {
    const path = try config.loader.resolvePath(env, mem);
    defer mem.free(path);
    // Read without generating or migrating a user's configuration.
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, mem, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => {
            status.configured = "";
            status.theme_base = "";
            return wallpapers.resolve(mem, io, "");
        },
        else => return err,
    };
    defer mem.free(bytes);
    var loaded = try config.loader.loadFromBytes(mem, bytes, path, env, io);
    defer loaded.deinit();
    status.configured = try mem.dupe(u8, loaded.compositor.wallpaper);
    status.theme_base = try mem.dupe(u8, loaded.theme_base);
    return selection.resolve(mem, io, &loaded);
}

pub fn load(mem: std.mem.Allocator, io: std.Io, env: std.process.Environ) Load {
    var out: Load = .{};
    const requested = configuredPath(&out.status, mem, io, env) catch |err| blk: {
        log.warn("could not resolve configured wallpaper: {t}", .{err});
        out.status.failed = true;
        break :blk null;
    };
    out.status.requested = requested;
    const fallback = wallpapers.resolve(mem, io, "") catch null;
    const bundled_dir = wallpapers.bundledDir(mem, io) catch null;
    defer if (bundled_dir) |path| mem.free(path);
    const bundled = if (bundled_dir) |dir| std.fs.path.join(mem, &.{ dir, wallpapers.default_name }) catch null else null;

    var attempted: [3][]const u8 = undefined;
    var count: usize = 0;
    candidates: for ([_]?[]const u8{ requested, fallback, bundled }, 0..) |candidate, index| {
        const path = candidate orelse continue;
        for (attempted[0..count]) |previous| {
            if (std.mem.eql(u8, previous, path)) break;
        } else {
            attempted[count] = path;
            count += 1;
            // Keep the shared decoder, including isolation of foreign files.
            out.image = wallpaper.load(mem, io, path, .fill) catch |err| {
                if (index == 0) out.status.failed = true;
                log.warn("wallpaper candidate {d} could not be decoded: {t}", .{ index + 1, err });
                continue :candidates;
            };
            out.status.loaded = path;
            return out;
        }
    }
    log.warn("no usable configured or default wallpaper", .{});
    out.status.failed = true;
    return out;
}
