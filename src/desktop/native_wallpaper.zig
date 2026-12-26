//! Native desktop wallpaper selection. All file access and decoding run on the
//! desktop filesystem worker. Unlike the embedded classic desktop, this is the
//! compositor background, not the optional desktop-local wallpaper layer.
const std = @import("std");
const config = @import("config");
const selection = @import("../wallpaper_selection.zig");
const wallpapers = @import("../wallpapers.zig");
const wallpaper = @import("wallpaper.zig");
const log = std.log.scoped(.native_wallpaper);

fn configuredPath(mem: std.mem.Allocator, io: std.Io, env: std.process.Environ) ![]u8 {
    const path = try config.loader.resolvePath(env, mem);
    defer mem.free(path);
    // Read without generating or migrating a user's configuration.
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, mem, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => return wallpapers.resolve(mem, io, ""),
        else => return err,
    };
    defer mem.free(bytes);
    var loaded = try config.loader.loadFromBytes(mem, bytes, path, env, io);
    defer loaded.deinit();
    return selection.resolve(mem, io, &loaded);
}

pub fn load(mem: std.mem.Allocator, io: std.Io, env: std.process.Environ) ?wallpaper.Image {
    const requested = configuredPath(mem, io, env) catch |err| blk: {
        log.warn("could not resolve configured wallpaper: {t}", .{err});
        break :blk null;
    };
    defer if (requested) |path| mem.free(path);
    const fallback = wallpapers.resolve(mem, io, "") catch null;
    defer if (fallback) |path| mem.free(path);
    const bundled_dir = wallpapers.bundledDir(mem, io) catch null;
    defer if (bundled_dir) |path| mem.free(path);
    const bundled = if (bundled_dir) |dir| std.fs.path.join(mem, &.{ dir, wallpapers.default_name }) catch null else null;
    defer if (bundled) |path| mem.free(path);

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
            return wallpaper.load(mem, io, path, .fill) catch |err| {
                log.warn("wallpaper candidate {d} could not be decoded: {t}", .{ index + 1, err });
                continue :candidates;
            };
        }
    }
    log.warn("no usable configured or default wallpaper", .{});
    return null;
}
