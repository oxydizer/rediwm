//! A flattened theme and bounded, decoded wallpaper shared with the greeter.
//! No pack discovery, home access, image decoder or executable configuration.
const std = @import("std");
const theme = @import("ui").theme;
const png = @import("../png.zig");
const wallpapers = @import("../wallpapers.zig");
const output_config = @import("config").output_config;
const hdr_login = @import("../output/hdr_login.zig");
const c = @import("c");
pub const root = @import("../dm/appearance.zig").root;
const max_theme_bytes = 64 * 1024;
const max_edge = 1920;
const max_wallpaper_bytes = 12 + max_edge * max_edge * 4;
const legacy_hdr_header = "rediwm-hdr 2\n";
const hdr_header = "rediwm-hdr 3\n";
pub const max_hdr_outputs = 16;
const max_connector_bytes = 64;
// Connector, monitor hash, mode, white level, HDR flag and scale per line.
const max_hdr_bytes = hdr_header.len + max_hdr_outputs * (max_connector_bytes + 80);
var serial: std.atomic.Value(u64) = .init(0);

pub fn directory(a: std.mem.Allocator, base: []const u8, uid: u32) ![]u8 {
    return std.fmt.allocPrint(a, "{s}/{d}", .{ base, uid });
}

/// Only a real desktop session publishes, and only into a directory already
/// provisioned for it by rediwm-dm. Nested/headless compositors never call this.
pub fn writableDirectory(a: std.mem.Allocator) ?[]u8 {
    const path = directory(a, root, c.getuid()) catch return null;
    const fd = openDirectory(path, c.getuid()) catch {
        a.free(path);
        return null;
    };
    _ = c.close(fd);
    return path;
}

fn openDirectory(path: []const u8, uid: u32) !c_int {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_z = try std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0);
    const fd = c.open(path_z, c.O_RDONLY | c.O_DIRECTORY | c.O_NOFOLLOW | c.O_CLOEXEC);
    if (fd < 0) return error.OpenDirectoryFailed;
    errdefer _ = c.close(fd);
    var stat: c.struct_stat = undefined;
    if (c.fstat(fd, &stat) != 0 or stat.st_uid != uid or stat.st_mode & 0o022 != 0) return error.UnsafeDirectory;
    return fd;
}

pub fn themeBytes(a: std.mem.Allocator, chosen: theme.Theme) ![]u8 {
    var tokens = chosen;
    tokens.start_button_icon = ""; // No paths to private pack assets.
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(a);
    try theme.writeInto(a, &bytes, tokens);
    if (bytes.items.len > max_theme_bytes) return error.ThemeTooLarge;
    return bytes.toOwnedSlice(a);
}

pub fn saveThemeBytes(path: []const u8, bytes: []const u8) !void {
    try writeAtomic(path, "theme.toml", &.{bytes});
}

pub fn saveTheme(a: std.mem.Allocator, path: []const u8, chosen: theme.Theme) !void {
    const bytes = try themeBytes(a, chosen);
    defer a.free(bytes);
    try saveThemeBytes(path, bytes);
}

/// Called on the existing wallpaper decode worker, never on the UI thread.
/// Store little-endian premultiplied ARGB pixels; decoding at login needs only
/// fixed bounds checks. Keep aspect ratio and cap both dimensions at 1920.
pub fn saveWallpaper(a: std.mem.Allocator, path: []const u8, image: png.Image) !void {
    const scale = @min(1.0, @as(f64, max_edge) / @as(f64, @floatFromInt(@max(image.width, image.height))));
    const w: i32 = @max(1, @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(image.width)) * scale))));
    const h: i32 = @max(1, @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(image.height)) * scale))));
    const pixels = try wallpapers.thumbnail(a, image.pixels, image.width, image.height, w, h);
    defer a.free(pixels);
    for (pixels) |*pixel| pixel.* = std.mem.nativeToLittle(u32, pixel.*);
    var header: [12]u8 = undefined;
    @memcpy(header[0..4], "RWA1");
    std.mem.writeInt(u32, header[4..8], @intCast(w), .little);
    std.mem.writeInt(u32, header[8..12], @intCast(h), .little);
    try writeAtomic(path, "wallpaper.argb", &.{ &header, std.mem.sliceAsBytes(pixels) });
}

pub const LoginOutput = hdr_login.LoginOutput;

/// Publish mode and signal together so the greeter never combines evidence
/// from different monitors. Keep the original filename across upgrades.
pub fn saveOutputs(a: std.mem.Allocator, path: []const u8, outputs: []const LoginOutput) !void {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    try bytes.appendSlice(a, hdr_header);
    var count: usize = 0;
    for (outputs) |output| {
        if (!validEntry(output)) continue;
        if (count == max_hdr_outputs) break;
        count += 1;
        try bytes.print(a, "{s} {x:0>16} {d} {d} {d} {d:.0} {s} ", .{ output.name, output.identity, output.width, output.height, output.refresh_mhz, @round(output.sdr_white), if (output.hdr) "on" else "off" });
        if (output.scale) |scale| try bytes.print(a, "{d}\n", .{scale}) else try bytes.appendSlice(a, "-\n");
    }
    try writeAtomic(path, "hdr", &.{bytes.items});
}

fn validConnector(name: []const u8) bool {
    if (name.len == 0 or name.len > max_connector_bytes) return false;
    for (name) |byte| switch (byte) {
        'A'...'Z', 'a'...'z', '0'...'9', '-', '_', '.', ':' => {},
        else => return false,
    };
    return true;
}

fn validEntry(entry: LoginOutput) bool {
    if (entry.scale) |scale| {
        if (entry.refresh_mhz <= 0) return false;
        (output_config.Patch{ .scale = scale }).validate() catch return false;
    }
    const white = entry.sdr_white;
    return validConnector(entry.name) and entry.width > 0 and entry.width <= 32768 and
        entry.height > 0 and entry.height <= 32768 and entry.refresh_mhz >= 0 and entry.refresh_mhz <= 1_000_000 and
        std.math.isFinite(white) and white >= output_config.sdr_white_min and white <= output_config.sdr_white_max;
}

/// Strict: anything unexpected rejects the whole file, and the greeter then
/// keeps its own output settings.
fn parseOutputs(a: std.mem.Allocator, bytes: []const u8) ![]LoginOutput {
    const legacy = std.mem.startsWith(u8, bytes, legacy_hdr_header);
    if (!legacy and !std.mem.startsWith(u8, bytes, hdr_header)) return error.InvalidHdr;
    var list: std.ArrayList(LoginOutput) = .empty;
    var lines = std.mem.splitScalar(u8, bytes[hdr_header.len..], '\n');
    while (lines.next()) |line| {
        if (line.len == 0) {
            if (lines.rest().len != 0) return error.InvalidHdr;
            break;
        }
        var fields = std.mem.splitScalar(u8, line, ' ');
        var parts: [6][]const u8 = undefined;
        for (&parts) |*part| part.* = fields.next() orelse return error.InvalidHdr;
        const signal = if (legacy) "on" else fields.next() orelse return error.InvalidHdr;
        const scale = if (legacy) "-" else fields.next() orelse return error.InvalidHdr;
        if (fields.next() != null or parts[1].len != 16) return error.InvalidHdr;
        const entry: LoginOutput = .{
            .name = parts[0],
            .identity = std.fmt.parseUnsigned(u64, parts[1], 16) catch return error.InvalidHdr,
            .width = std.fmt.parseInt(i32, parts[2], 10) catch return error.InvalidHdr,
            .height = std.fmt.parseInt(i32, parts[3], 10) catch return error.InvalidHdr,
            .refresh_mhz = std.fmt.parseInt(i32, parts[4], 10) catch return error.InvalidHdr,
            .hdr = (std.meta.stringToEnum(output_config.Hdr, signal) orelse return error.InvalidHdr) == .on,
            .scale = if (std.mem.eql(u8, scale, "-")) null else std.fmt.parseFloat(f32, scale) catch return error.InvalidHdr,
            .sdr_white = std.fmt.parseFloat(f32, parts[5]) catch return error.InvalidHdr,
        };
        if (!validEntry(entry) or list.items.len == max_hdr_outputs) return error.InvalidHdr;
        for (list.items) |seen| if (std.mem.eql(u8, seen.name, entry.name)) return error.InvalidHdr;
        try list.append(a, entry);
    }
    return list.toOwnedSlice(a);
}

fn readOutputs(a: std.mem.Allocator, dir: c_int, uid: u32) ?[]LoginOutput {
    const raw = readFile(a, dir, uid, "hdr", max_hdr_bytes) catch return null;
    return parseOutputs(a, raw) catch null;
}

/// The session's own previous publication, carried for connectors it has
/// no evidence for yet. Null when there is none (or it is invalid).
pub const OutputList = struct {
    arena: std.heap.ArenaAllocator,
    entries: []const LoginOutput,

    pub fn deinit(self: *OutputList) void {
        self.arena.deinit();
    }
};

pub fn loadOutputs(a: std.mem.Allocator, path: []const u8) ?OutputList {
    var arena = std.heap.ArenaAllocator.init(a);
    const dir = openDirectory(path, c.getuid()) catch {
        arena.deinit();
        return null;
    };
    defer _ = c.close(dir);
    const entries = readOutputs(arena.allocator(), dir, c.getuid()) orelse {
        arena.deinit();
        return null;
    };
    return .{ .arena = arena, .entries = entries };
}

fn writeAtomic(path: []const u8, name: [:0]const u8, parts: []const []const u8) !void {
    const dir = try openDirectory(path, c.getuid());
    defer _ = c.close(dir);
    var buf: [100]u8 = undefined;
    const temp = try std.fmt.bufPrintSentinel(&buf, ".{s}.{d}.{d}", .{ name, c.getpid(), serial.fetchAdd(1, .monotonic) }, 0);
    const fd = c.openat(dir, temp, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC | c.O_NOFOLLOW, @as(c_uint, 0o600));
    if (fd < 0) return error.CreateFileFailed;
    defer _ = c.close(fd);
    defer _ = c.unlinkat(dir, temp, 0);
    for (parts) |bytes| {
        var offset: usize = 0;
        while (offset < bytes.len) {
            const wrote = c.write(fd, bytes.ptr + offset, bytes.len - offset);
            if (wrote < 0 and std.posix.errno(wrote) == .INTR) continue;
            if (wrote <= 0) return error.WriteFailed;
            offset += @intCast(wrote);
        }
    }
    // The snapshot is deliberately readable by the greeter regardless of umask.
    if (c.fchmod(fd, 0o644) != 0 or c.fsync(fd) != 0) return error.WriteFailed;
    if (c.renameat(dir, temp, dir, name) != 0) return error.RenameFailed;
}

fn readFile(a: std.mem.Allocator, dir: c_int, uid: u32, name: [:0]const u8, limit: usize) ![]u8 {
    // NONBLOCK prevents a substituted FIFO from hanging the login screen.
    const fd = c.openat(dir, name, c.O_RDONLY | c.O_NOFOLLOW | c.O_NONBLOCK | c.O_CLOEXEC);
    if (fd < 0) return error.OpenFileFailed;
    defer _ = c.close(fd);
    var stat: c.struct_stat = undefined;
    if (c.fstat(fd, &stat) != 0 or stat.st_mode & c.S_IFMT != c.S_IFREG or stat.st_uid != uid or stat.st_mode & 0o022 != 0) return error.UnsafeFile;
    if (stat.st_size < 0 or stat.st_size > limit) return error.FileTooLarge;
    const bytes = try a.alloc(u8, @intCast(stat.st_size));
    errdefer a.free(bytes);
    var offset: usize = 0;
    while (offset < bytes.len) {
        const got = c.read(fd, bytes.ptr + offset, bytes.len - offset);
        if (got < 0 and std.posix.errno(got) == .INTR) continue;
        if (got <= 0) return error.ReadFailed;
        offset += @intCast(got);
    }
    return bytes;
}

pub const Saved = struct {
    arena: std.heap.ArenaAllocator,
    tokens: theme.Theme,
    wallpaper: ?png.Image,
    /// Null when the account's session published no output settings (or a bad
    /// file): the greeter then follows its own configuration.
    outputs: ?[]const LoginOutput = null,

    pub fn deinit(self: *Saved, a: std.mem.Allocator) void {
        if (self.wallpaper) |image| image.deinit(a);
        self.arena.deinit();
    }
};

pub fn load(a: std.mem.Allocator, base: []const u8, uid: u32) !Saved {
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const temporary = arena.allocator();
    const path = try directory(temporary, base, uid);
    const dir = try openDirectory(path, uid);
    defer _ = c.close(dir);
    const bytes = try readFile(temporary, dir, uid, "theme.toml", max_theme_bytes);
    if (!std.mem.startsWith(u8, bytes, "[theme]\n")) return error.InvalidTheme;
    var tokens = try theme.parse(temporary, bytes);
    tokens.start_button_icon = "";
    // A bad image cannot prevent the colors or the login screen from loading.
    const image = blk: {
        const raster = readFile(a, dir, uid, "wallpaper.argb", max_wallpaper_bytes) catch break :blk null;
        defer a.free(raster);
        break :blk decodeWallpaper(a, raster) catch null;
    };
    const outputs = readOutputs(temporary, dir, uid);
    return .{ .arena = arena, .tokens = tokens, .wallpaper = image, .outputs = outputs };
}

fn decodeWallpaper(a: std.mem.Allocator, bytes: []const u8) !png.Image {
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], "RWA1")) return error.InvalidWallpaper;
    const w = std.mem.readInt(u32, bytes[4..8], .little);
    const h = std.mem.readInt(u32, bytes[8..12], .little);
    if (w == 0 or h == 0 or w > max_edge or h > max_edge) return error.InvalidWallpaper;
    if (bytes.len != 12 + @as(usize, w) * h * 4) return error.InvalidWallpaper;
    const pixels = try a.alloc(u32, @as(usize, w) * h);
    for (pixels, 0..) |*pixel, i| {
        const argb = std.mem.readInt(u32, bytes[12 + i * 4 ..][0..4], .little);
        const alpha = argb >> 24;
        // Keep untrusted rasters premultiplied, even if hand-written.
        pixel.* = (alpha << 24) | (@min(alpha, (argb >> 16) & 255) << 16) | (@min(alpha, (argb >> 8) & 255) << 8) | @min(alpha, argb & 255);
    }
    return .{ .width = @intCast(w), .height = @intCast(h), .pixels = pixels, .has_alpha = true };
}

test "greeter appearance round trip, replacement and hostile files" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    const uid = c.getuid();
    const path = try directory(a, base, uid);
    defer a.free(path);
    try std.Io.Dir.cwd().createDir(io, path, .default_dir);
    const dir = try openDirectory(path, uid);
    defer _ = c.close(dir);
    var tokens: theme.Theme = .{};
    tokens.lock_bg = try theme.parseColor("#123456");
    tokens.font = "Test Font";
    tokens.start_button_icon = "/private/home/logo.svg";
    try saveTheme(a, path, tokens);
    var pixels = [_]u32{ 0xff123456, 0x80403020 };
    try saveWallpaper(a, path, .{ .width = 2, .height = 1, .pixels = &pixels, .has_alpha = true });
    var saved = try load(a, base, uid);
    defer saved.deinit(a);
    try std.testing.expectEqual(tokens.lock_bg, saved.tokens.lock_bg);
    try std.testing.expectEqualStrings("Test Font", saved.tokens.font);
    try std.testing.expectEqualStrings("", saved.tokens.start_button_icon);
    try std.testing.expectEqualSlices(u32, &pixels, saved.wallpaper.?.pixels);
    var stat: c.struct_stat = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.fstatat(dir, "theme.toml", &stat, c.AT_SYMLINK_NOFOLLOW));
    try std.testing.expectEqual(@as(c_uint, 0o644), stat.st_mode & 0o777);

    // Replacement is complete and clears old overrides, including fonts.
    try saveTheme(a, path, .{});
    var defaults = try load(a, base, uid);
    defer defaults.deinit(a);
    try std.testing.expectEqual((theme.Theme{}).lock_bg, defaults.tokens.lock_bg);
    try std.testing.expectEqualStrings((theme.Theme{}).font, defaults.tokens.font);
    try std.testing.expectError(error.OpenDirectoryFailed, load(a, base, uid + 1));
    // Neither read nor written in the name of another account.
    try std.testing.expectError(error.UnsafeDirectory, openDirectory(path, uid + 1));

    // No following symlinks, blocking on FIFOs, or trusting raster dimensions.
    try std.testing.expectEqual(@as(c_int, 0), c.unlinkat(dir, "wallpaper.argb", 0));
    try std.testing.expectEqual(@as(c_int, 0), c.symlinkat("theme.toml", dir, "wallpaper.argb"));
    var no_image = try load(a, base, uid);
    defer no_image.deinit(a);
    try std.testing.expect(no_image.wallpaper == null);
    try std.testing.expectEqual(@as(c_int, 0), c.unlinkat(dir, "theme.toml", 0));
    try std.testing.expectEqual(@as(c_int, 0), c.mkfifoat(dir, "theme.toml", 0o644));
    try std.testing.expectError(error.UnsafeFile, load(a, base, uid));
    try std.testing.expectEqual(@as(c_int, 0), c.unlinkat(dir, "theme.toml", 0));
    try writeAtomic(path, "theme.toml", &.{"[theme]\nlock_bg = \"broken\"\n"});
    if (load(a, base, uid)) |unexpected| {
        var value = unexpected;
        value.deinit(a);
        return error.AcceptedInvalidTheme;
    } else |_| {}
    try std.testing.expectError(error.InvalidWallpaper, decodeWallpaper(a, "RWA1\xff\xff\xff\xff\x01\x00\x00\x00"));
    try std.testing.expectError(error.InvalidWallpaper, decodeWallpaper(a, "RWA1\x01\x00\x00\x00\x01\x00\x00\x00"));
}

test "greeter display settings round trip and accept legacy HDR evidence" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    const uid = c.getuid();
    const path = try directory(a, base, uid);
    defer a.free(path);
    try std.Io.Dir.cwd().createDir(io, path, .default_dir);
    try saveTheme(a, path, .{});

    // A session from before this file: the greeter keeps its own settings.
    var old = try load(a, base, uid);
    defer old.deinit(a);
    try std.testing.expect(old.outputs == null);
    try std.testing.expect(loadOutputs(a, path) == null);

    const monitor = hdr_login.identity("Dell Inc.", "AW3225QF", "ABC123");
    const outputs = [_]LoginOutput{
        .{ .name = "DP-1", .identity = monitor, .width = 3840, .height = 2160, .refresh_mhz = 239991, .hdr = true, .scale = 1.5, .sdr_white = 240 },
        .{ .name = "eDP-1", .identity = 17, .width = 2560, .height = 1600, .refresh_mhz = 60000, .scale = 1.55, .sdr_white = 203 },
        .{ .name = "bad name", .identity = 1, .width = 1, .height = 1, .refresh_mhz = 1, .sdr_white = 203 },
        .{ .name = "DP-2", .identity = 1, .width = 0, .height = 1, .refresh_mhz = 1, .sdr_white = 203 },
    };
    try saveOutputs(a, path, &outputs);
    var saved = try load(a, base, uid);
    defer saved.deinit(a);
    try std.testing.expectEqualDeep(outputs[0..2], saved.outputs.?);
    var own = loadOutputs(a, path).?;
    defer own.deinit();
    try std.testing.expectEqualDeep(outputs[0..2], own.entries);

    try writeAtomic(path, "hdr", &.{"rediwm-hdr 2\nDP-1 00000000000000ff 3840 2160 60000 203\n"});
    var legacy = try load(a, base, uid);
    defer legacy.deinit(a);
    try std.testing.expect(legacy.outputs.?[0].hdr);
    try std.testing.expect(legacy.outputs.?[0].scale == null);

    // All off is published too, and differs from no file.
    try saveOutputs(a, path, &.{});
    var none = try load(a, base, uid);
    defer none.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), none.outputs.?.len);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    for ([_][]const u8{
        "rediwm-hdr 3\neDP-1 00000000000000ff 2560 1600 60000 203\n",
        "rediwm-hdr 3\neDP-1 00000000000000ff 2560 1600 60000 203 none 1.55\n",
        "rediwm-hdr 3\neDP-1 00000000000000ff 2560 1600 60000 203 off nan\n",
        "rediwm-hdr 3\neDP-1 00000000000000ff 2560 1600 60000 203 off 4\n",
        "rediwm-hdr 3\neDP-1 00000000000000ff 2560 1600 0 203 off 1\n",
        "rediwm-hdr 1\nDP-1 203\n", // the unreleased first format
        "rediwm-hdr 2\nDP-1\n",
        "rediwm-hdr 2\nDP-1 00000000000000ff 3840 2160 60000\n",
        "rediwm-hdr 2\nDP-1 00000000000000ff 3840 2160 60000 203 extra\n",
        "rediwm-hdr 2\nDP-1 ff 3840 2160 60000 203\n",
        "rediwm-hdr 2\nDP-1 00000000000000ff 3840 2160 60000 5000\n",
        "rediwm-hdr 2\nDP-1 00000000000000ff 3840 2160 60000 nan\n",
        "rediwm-hdr 2\nDP-1 00000000000000ff -1 2160 60000 203\n",
        "rediwm-hdr 2\nDP-1 00000000000000ff 3840 2160 60000 203\nDP-1 00000000000000ff 3840 2160 60000 203\n",
        "rediwm-hdr 2\nDP/1 00000000000000ff 3840 2160 60000 203\n",
        "rediwm-hdr 2\nDP-1 00000000000000ff 3840 2160 60000 203\n\nDP-2 00000000000000ff 3840 2160 60000 203\n",
    }) |hostile| try std.testing.expectError(error.InvalidHdr, parseOutputs(arena.allocator(), hostile));
    try writeAtomic(path, "hdr", &.{"rediwm-hdr 2\nDP-1 00000000000000ff 3840 2160 60000 99999\n"});
    var broken = try load(a, base, uid);
    defer broken.deinit(a);
    try std.testing.expect(broken.outputs == null);
    try std.testing.expect(loadOutputs(a, path) == null);
}
