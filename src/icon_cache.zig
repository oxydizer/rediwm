// Rasterizes real app icons found via icon_theme.zig. Synchronous callers
// borrow from this process-wide cache. IconService decodes its own rasters
// through lookup and manages their lifetime independently.
//
// SVGs use the shared resvg rasterizer. PNGs use png.zig, then area filtering to
// fit the requested device-pixel size. A file that an app names goes to the
// isolated image worker instead when the compositor asks (`Paths`).
const std = @import("std");
const Io = std.Io;

// `pub`: icon_service.zig frees rasters it evicts with this same allocator,
// since that's what actually produced the pixel buffers below.
pub const gpa = std.heap.c_allocator;
const ui = @import("ui");
const png = @import("png.zig");
const icon_theme = @import("icon_theme.zig");
const icon_file = @import("icon_file.zig");

const log = std.log.scoped(.icon);

/// Far above any real icon, so an odd file cannot fill the memory.
const max_png_bytes = 4 << 20;
const max_png_pixels = 2048 * 2048;
const max_svg_bytes = 4 << 20;

/// Where an icon given as a path is decoded. Apps read their own files, so a bad
/// one costs only that app; the compositor must not.
const Paths = enum { here, isolated };

pub const Entry = struct {
    pixels: []const u32, // premultiplied ARGB8888, size*size, row-major
    size: i32,
};

const pthread = std.posix.system;
var cache_mutex: pthread.pthread_mutex_t = pthread.PTHREAD_MUTEX_INITIALIZER;
const Cache = std.StringHashMapUnmanaged(?Entry);
var cache: Cache = .empty;

/// Pixels are borrowed from the cache and remain valid until deinit.
///
/// Generation, lookup scope and raster size are part of the key: a pack-only
/// miss must not hide an installed icon, or a small sidebar raster replace a
/// larger desktop one. Missing icons are cached too, avoiding filesystem work
/// on every repaint.
pub fn get(cfg: icon_theme.Config, io: Io, icon_name: []const u8, size_px: i32) ?Entry {
    return getScoped(cfg, io, icon_name, size_px, false, .here);
}

/// `get` for the compositor's worker threads, where the name may come from an
/// app or a launcher. See `icon_file.zig`.
pub fn getIsolated(cfg: icon_theme.Config, io: Io, icon_name: []const u8, size_px: i32) ?Entry {
    return getScoped(cfg, io, icon_name, size_px, false, .isolated);
}

/// Borrowed pack artwork for places that otherwise use built-in glyphs.
pub fn getPack(cfg: icon_theme.Config, io: Io, icon_name: []const u8, size_px: i32) ?Entry {
    if (cfg.override_root.len == 0) return null;
    return getScoped(cfg, io, icon_name, size_px, true, .here);
}

fn getScoped(cfg: icon_theme.Config, io: Io, icon_name: []const u8, size_px: i32, pack_only: bool, paths: Paths) ?Entry {
    _ = pthread.pthread_mutex_lock(&cache_mutex);
    defer _ = pthread.pthread_mutex_unlock(&cache_mutex);
    return getCached(&cache, gpa, cfg, io, icon_name, size_px, pack_only, paths);
}

fn getCached(memo: *Cache, allocator: std.mem.Allocator, cfg: icon_theme.Config, io: Io, icon_name: []const u8, size_px: i32, pack_only: bool, paths: Paths) ?Entry {
    if (icon_name.len == 0) return null;
    const format = "{d}:{}:{d}:{s}";
    const args = .{ cfg.generation, pack_only, size_px, icon_name };
    var key_buf: [512]u8 = undefined;
    var owned_key: ?[]u8 = null;
    defer if (owned_key) |key| allocator.free(key);
    const key = std.fmt.bufPrint(&key_buf, format, args) catch blk: {
        owned_key = std.fmt.allocPrint(allocator, format, args) catch return null;
        break :blk owned_key.?;
    };
    if (memo.get(key)) |entry| return entry;

    if (owned_key == null) owned_key = allocator.dupe(u8, key) catch return null;
    memo.ensureUnusedCapacity(allocator, 1) catch return null;
    const entry = lookupScoped(cfg, io, icon_name, size_px, pack_only, paths) catch |err| {
        log.warn("get: icon lookup failed for '{s}': {}", .{ icon_name, err });
        return null;
    };
    memo.putAssumeCapacityNoClobber(owned_key.?, entry);
    owned_key = null;
    return entry;
}

/// Decode a raster that the caller owns. Free its pixels with gpa. A path goes to
/// the isolated worker.
pub fn lookup(cfg: icon_theme.Config, io: Io, icon_name: []const u8, size_px: i32) !?Entry {
    return lookupScoped(cfg, io, icon_name, size_px, false, .isolated);
}

fn lookupScoped(cfg: icon_theme.Config, io: Io, icon_name: []const u8, size_px: i32, pack_only: bool, paths: Paths) !?Entry {
    if (!pack_only and std.mem.eql(u8, icon_name, "builtin:redi-logo")) {
        if (size_px <= 0) return null;
        const pixels = ui.svg.rasterize(gpa, ui.shell_icons.redi_logo, @intCast(size_px)) catch return null;
        return .{ .pixels = pixels, .size = size_px };
    }
    if (!pack_only and std.mem.startsWith(u8, icon_name, "/")) {
        if (paths == .isolated and @import("builtin").os.tag == .linux) return isolatedPath(io, icon_name, size_px);
        const is_svg = std.mem.endsWith(u8, icon_name, ".svg");
        const is_png = std.mem.endsWith(u8, icon_name, ".png");
        if (is_svg) {
            const in_pack = cfg.override_root.len > 0 and std.mem.startsWith(u8, icon_name, cfg.override_root) and icon_name.len > cfg.override_root.len and icon_name[cfg.override_root.len] == '/';
            const pixels = rasterizeSvg(icon_name, io, size_px, in_pack) orelse return null;
            return Entry{ .pixels = pixels, .size = size_px };
        } else if (is_png) {
            const zpath = gpa.dupeSentinel(u8, icon_name, 0) catch return null;
            defer gpa.free(zpath);
            if (try loadPng(zpath, io, size_px)) |pixels| {
                return Entry{ .pixels = pixels, .size = size_px };
            }
            return null;
        } else {
            var buf: [512]u8 = undefined;
            if (std.fmt.bufPrint(&buf, "{s}.svg", .{icon_name})) |svg_path| {
                if (rasterizeSvg(svg_path, io, size_px, false)) |pixels| {
                    return Entry{ .pixels = pixels, .size = size_px };
                }
            } else |_| {}
            if (std.fmt.bufPrintSentinel(&buf, "{s}.png", .{icon_name}, 0)) |png_path| {
                if (try loadPng(png_path, io, size_px)) |pixels| {
                    return Entry{ .pixels = pixels, .size = size_px };
                }
            } else |_| {}
            return null;
        }
    }

    const found = (if (pack_only) try icon_theme.findPack(gpa, io, cfg, icon_name) else try icon_theme.find(gpa, io, cfg, icon_name, size_px)) orelse {
        if (!pack_only and std.mem.eql(u8, icon_name, ui.shell_icons.settings_icon_name)) return builtinPng(ui.shell_icons.settings_icon_png, size_px);
        if (!pack_only and std.mem.eql(u8, icon_name, ui.shell_icons.paint_icon_name)) {
            if (size_px <= 0) return null;
            const pixels = ui.svg.rasterize(gpa, ui.shell_icons.paint_icon_svg, @intCast(size_px)) catch return null;
            return .{ .pixels = pixels, .size = size_px };
        }
        return null;
    };
    defer gpa.free(found.path);

    if (found.svg) {
        const pixels = rasterizeSvg(found.path, io, size_px, found.pack) orelse return null;
        return Entry{ .pixels = pixels, .size = size_px };
    }

    if (try loadPng(found.path, io, size_px)) |pixels| {
        return Entry{ .pixels = pixels, .size = size_px };
    }
    return null;
}

/// The path itself, or else with an extension, as launchers may leave it out.
fn isolatedPath(io: Io, path: []const u8, size_px: i32) !?Entry {
    if (size_px <= 0 or size_px > 4096) return null;
    for ([_][]const u8{ "", ".svg", ".png" }) |extension| {
        const file = try std.fmt.allocPrintSentinel(gpa, "{s}{s}", .{ path, extension }, 0);
        defer gpa.free(file);
        const icon = try icon_file.load(io, file, @intCast(size_px)) orelse continue;
        defer gpa.free(icon.pixels);
        const raster = icon.header.raster;
        return .{ .pixels = try resample(icon.pixels, @intCast(raster.width), @intCast(raster.height), size_px), .size = size_px };
    }
    return null;
}

pub fn builtinPng(bytes: []const u8, size_px: i32) ?Entry {
    const decoded = png.decode(gpa, bytes) catch return null;
    defer decoded.deinit(gpa);
    return Entry{ .pixels = resample(decoded.pixels, decoded.width, decoded.height, size_px) catch return null, .size = size_px };
}

// A missing icon file is a permanent, expected outcome (most app_ids simply
// have no themed icon) so it collapses to `null` same as a decode failure.
// Anything else reading the file failed for (permission, a transient device
// error, an allocator failure downstream) is propagated instead: the caller
// decides whether that's worth caching as a permanent miss. See
// icon_service.zig's `resolveOne`, which is the only caller that cares.
fn loadPng(path: [:0]const u8, io: Io, size_px: i32) !?[]u32 {
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_png_bytes)) catch |err| switch (err) {
        error.FileNotFound, error.StreamTooLong => return null,
        else => return err,
    };
    defer gpa.free(bytes);

    if (png.decodeLimited(gpa, bytes, max_png_pixels)) |decoded| {
        defer decoded.deinit(gpa);
        return resample(decoded.pixels, decoded.width, decoded.height, size_px) catch null;
    } else |err| {
        log.warn("lookup: failed to decode icon PNG {s}: {}", .{ path, err });
        return null;
    }
}

fn rasterizeSvg(path: []const u8, io: Io, size_px: i32, in_pack: bool) ?[]u32 {
    if (size_px <= 0) return null;
    const limit: usize = if (in_pack) 512 * 1024 else max_svg_bytes;
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(limit)) catch return null;
    defer gpa.free(bytes);
    return ui.svg.rasterize(gpa, bytes, @intCast(size_px)) catch null;
}

fn clampInt(value: i32, low: i32, high: i32) i32 {
    return @max(low, @min(high, value));
}

fn unpack(argb: u32) [4]f32 {
    return .{
        @floatFromInt((argb >> 24) & 0xff),
        @floatFromInt((argb >> 16) & 0xff),
        @floatFromInt((argb >> 8) & 0xff),
        @floatFromInt(argb & 0xff),
    };
}

fn lerpArgb(from: u32, to: u32, amount: f32) u32 {
    const from_channels = unpack(from);
    const to_channels = unpack(to);
    var out: [4]u32 = undefined;
    for (0..4) |i| {
        out[i] = @intFromFloat(@round(from_channels[i] + (to_channels[i] - from_channels[i]) * amount));
    }
    return (out[0] << 24) | (out[1] << 16) | (out[2] << 8) | out[3];
}

// Resample a premultiplied-ARGB buffer into a square icon slot, centering
// rectangular artwork without stretching it. Each reduced pixel averages its
// entire source footprint; bilinear sampling alone aliases small app icons.
fn resample(src: []const u32, src_w: i32, src_h: i32, dst_size: i32) ![]u32 {
    const dst = try gpa.alloc(u32, @intCast(dst_size * dst_size));
    const side: usize = @intCast(dst_size);
    const sw: f32 = @floatFromInt(src_w);
    const sh: f32 = @floatFromInt(src_h);
    const dwf: f32 = @floatFromInt(dst_size);
    const longest = @max(sw, sh);
    const image_w = dwf * sw / longest;
    const image_h = dwf * sh / longest;
    const left = (dwf - image_w) / 2;
    const top = (dwf - image_h) / 2;

    if (longest > dwf) {
        const source_per_pixel = longest / dwf;
        for (0..side) |dy| {
            const y_start = (@as(f32, @floatFromInt(dy)) - top) * source_per_pixel;
            const y_end = y_start + source_per_pixel;
            for (0..side) |dx| {
                const x_start = (@as(f32, @floatFromInt(dx)) - left) * source_per_pixel;
                const x_end = x_start + source_per_pixel;
                var channels = [4]f32{ 0, 0, 0, 0 };
                const first_y: i32 = @intFromFloat(@floor(@max(0, y_start)));
                const last_y: i32 = @intFromFloat(@ceil(@min(sh, y_end)));
                const first_x: i32 = @intFromFloat(@floor(@max(0, x_start)));
                const last_x: i32 = @intFromFloat(@ceil(@min(sw, x_end)));
                var sy = first_y;
                while (sy < last_y) : (sy += 1) {
                    const row_start: f32 = @floatFromInt(sy);
                    const y_weight = @min(y_end, row_start + 1) - @max(y_start, row_start);
                    var sx = first_x;
                    while (sx < last_x) : (sx += 1) {
                        const column_start: f32 = @floatFromInt(sx);
                        const weight = y_weight * (@min(x_end, column_start + 1) - @max(x_start, column_start));
                        const pixel = src[@intCast(sy * src_w + sx)];
                        const sample = unpack(pixel);
                        for (0..4) |channel| channels[channel] += sample[channel] * weight;
                    }
                }
                const area = source_per_pixel * source_per_pixel;
                var result: u32 = 0;
                for (channels) |channel| {
                    result = (result << 8) | @as(u32, @intFromFloat(@round(channel / area)));
                }
                dst[dy * side + dx] = result;
            }
        }
        return dst;
    }

    var dy: usize = 0;
    while (dy < side) : (dy += 1) {
        const py = @as(f32, @floatFromInt(dy)) + 0.5;
        if (py < top or py >= top + image_h) {
            @memset(dst[dy * side ..][0..side], 0);
            continue;
        }
        const sy = (py - top) * sh / image_h - 0.5;
        const y0f = @floor(sy);
        const fy = sy - y0f;
        const y0 = clampInt(@intFromFloat(y0f), 0, src_h - 1);
        const y1 = clampInt(y0 + 1, 0, src_h - 1);

        var dx: usize = 0;
        while (dx < side) : (dx += 1) {
            const px = @as(f32, @floatFromInt(dx)) + 0.5;
            if (px < left or px >= left + image_w) {
                dst[dy * side + dx] = 0;
                continue;
            }
            const sx = (px - left) * sw / image_w - 0.5;
            const x0f = @floor(sx);
            const fx = sx - x0f;
            const x0 = clampInt(@intFromFloat(x0f), 0, src_w - 1);
            const x1 = clampInt(x0 + 1, 0, src_w - 1);

            const p00 = src[@intCast(y0 * src_w + x0)];
            const p10 = src[@intCast(y0 * src_w + x1)];
            const p01 = src[@intCast(y1 * src_w + x0)];
            const p11 = src[@intCast(y1 * src_w + x1)];

            dst[dy * side + dx] = lerpArgb(lerpArgb(p00, p10, fx), lerpArgb(p01, p11, fx), fy);
        }
    }
    return dst;
}

test "the built-in Settings icon decodes at any size" {
    for ([_]i32{ 36, 54, 96 }) |size| {
        const entry = builtinPng(ui.shell_icons.settings_icon_png, size) orelse return error.TestUnexpectedResult;
        defer gpa.free(entry.pixels);
        var opaque_pixels: usize = 0;
        for (entry.pixels) |pixel| opaque_pixels += @intFromBool(pixel >> 24 >= 0xf0);
        // A gear, not an empty or fully opaque square.
        try std.testing.expect(opaque_pixels > entry.pixels.len / 5 and opaque_pixels < entry.pixels.len * 9 / 10);
    }
}

test "rectangular PNG icons keep their proportions" {
    const src = [_]u32{ 0xffff0000, 0xff0000ff };
    const pixels = try resample(&src, 2, 1, 4);
    defer gpa.free(pixels);
    try std.testing.expectEqualSlices(u32, &.{ 0, 0, 0, 0 }, pixels[0..4]);
    try std.testing.expectEqualSlices(u32, &.{ 0, 0, 0, 0 }, pixels[12..16]);
    for (pixels[4..12]) |pixel| try std.testing.expectEqual(@as(u32, 0xff), pixel >> 24);
}

test "shrinking an icon preserves fine detail across each pixel footprint" {
    var src = @as([64]u32, @splat(0));
    src[0] = 0x80800000;
    const pixels = try resample(&src, 8, 8, 2);
    defer gpa.free(pixels);
    try std.testing.expectEqualSlices(u32, &.{ 0x08080000, 0, 0, 0 }, pixels);
}

pub fn deinit() void {
    freeCache(&cache, gpa);
    icon_theme.forgetParsedThemes(gpa);
}

fn freeCache(memo: *Cache, allocator: std.mem.Allocator) void {
    var iterator = memo.iterator();
    while (iterator.next()) |entry| {
        if (entry.value_ptr.*) |value| gpa.free(value.pixels);
        allocator.free(entry.key_ptr.*);
    }
    memo.deinit(allocator);
    memo.* = .empty;
}

test "icon lifecycle owns long absolute paths and returns the cached raster" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const name: [190]u8 = @splat('a');
    const directory = name ++ "/" ++ name ++ "/" ++ name;
    const file = directory ++ "/icon.png";
    try tmp.dir.createDirPath(io, directory);
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = ui.shell_icons.settings_icon_png });
    const path = try tmp.dir.realPathFileAlloc(io, file, a);
    defer a.free(path);
    try std.testing.expect(path.len > 512);

    var memo: Cache = .empty;
    defer freeCache(&memo, a);
    const cfg: icon_theme.Config = .{ .theme_name = "", .base_dirs = &.{} };
    const first = getCached(&memo, a, cfg, io, path, 32, false, .here) orelse return error.MissingIcon;
    const second = getCached(&memo, a, cfg, io, path, 32, false, .here) orelse return error.MissingIcon;
    try std.testing.expectEqual(first.pixels.ptr, second.pixels.ptr);
    try std.testing.expectEqual(@as(usize, 1), memo.count());
}

test "a named file is decoded in isolation, whatever it claims to be" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    if (std.c.getenv("REDIWM_TEST_IMAGE_DECODE") == null) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const small_svg = "<svg xmlns='http://www.w3.org/2000/svg' width='2' height='2'><rect width='2' height='2' fill='red'/></svg>";
    try tmp.dir.writeFile(io, .{ .sub_path = "gear.png", .data = ui.shell_icons.settings_icon_png });
    try tmp.dir.writeFile(io, .{ .sub_path = "small.svg", .data = small_svg });
    try tmp.dir.writeFile(io, .{ .sub_path = "broken.png", .data = "\x89PNG\r\n\x1a\nnothing" });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const pipe = try std.fmt.allocPrintSentinel(a, "{s}/pipe.png", .{dir}, 0);
    defer a.free(pipe);
    try std.testing.expectEqual(@as(usize, 0), std.os.linux.mknodat(std.os.linux.AT.FDCWD, pipe, std.os.linux.S.IFIFO | 0o600, 0));

    const cfg: icon_theme.Config = .{ .theme_name = "", .base_dirs = &.{} };
    // With and without its extension, and an SVG grows to the size asked for.
    for ([_][]const u8{ "gear.png", "gear", "small.svg", "small" }) |name| {
        const path = try std.fs.path.join(a, &.{ dir, name });
        defer a.free(path);
        const entry = try lookup(cfg, io, path, 48) orelse return error.MissingIcon;
        defer gpa.free(entry.pixels);
        try std.testing.expectEqual(@as(usize, 48 * 48), entry.pixels.len);
        if (name[0] == 's') for (entry.pixels) |pixel| try std.testing.expectEqual(@as(u32, 0xffff0000), pixel);
    }
    for ([_][]const u8{ "broken.png", "pipe.png", "none" }) |name| {
        const path = try std.fs.path.join(a, &.{ dir, name });
        defer a.free(path);
        try std.testing.expect(try lookup(cfg, io, path, 48) == null);
    }
    // A name never becomes a path.
    const sneaky = try std.fmt.allocPrint(a, "../../..{s}/gear", .{dir});
    defer a.free(sneaky);
    try std.testing.expect(try lookup(cfg, io, sneaky, 48) == null);
}

test "icon lifecycle never returns a borrowed raster without key and map capacity" {
    for (0..2) |fail_index| {
        var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = fail_index });
        const a = failing.allocator();
        var memo: Cache = .empty;
        defer freeCache(&memo, a);
        const cfg: icon_theme.Config = .{ .theme_name = "", .base_dirs = &.{} };
        try std.testing.expect(getCached(&memo, a, cfg, std.testing.io, "builtin:redi-logo", 32, false, .here) == null);
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(@as(usize, 0), memo.count());

        failing.fail_index = std.math.maxInt(usize);
        try std.testing.expect(getCached(&memo, a, cfg, std.testing.io, "builtin:redi-logo", 32, false, .here) != null);
        try std.testing.expectEqual(@as(usize, 1), memo.count());
    }
}
