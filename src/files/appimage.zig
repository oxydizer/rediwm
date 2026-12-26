//! Desktop integration for type-2 AppImages. Read metadata with unsquashfs;
//! never execute the image or its AppRun while adding it to the applications.
const std = @import("std");
const tr = @import("i18n").tr;
const c = @import("c_gfx");
const Allocator = std.mem.Allocator;
const key_file = @import("key_file");
const DesktopEntry = key_file.DesktopEntry;

const mime_handlers = @import("../mime_handlers.zig");
const launch = @import("../start_menu/exec.zig");

pub const Notice = struct { message: []const u8, failed: bool = false };

pub fn candidate(name: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(name, ".AppImage");
}

pub fn message(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => tr("Install squashfs-tools to add AppImages to applications"),
        error.UnsupportedAppImage => tr("Only type-2 AppImages are supported"),
        error.InvalidDesktopEntry, error.MissingDesktopEntry => tr("The AppImage has no usable application launcher"),
        error.AmbiguousDesktopEntry => tr("The AppImage contains more than one application launcher"),
        error.InvalidAppImage, error.ReadFailed, error.MetadataFailed => tr("Could not read the AppImage's application details"),
        error.AssociationFailed => tr("Application added, but some file or link associations could not be registered"),
        else => tr("Could not add the AppImage to applications"),
    };
}

fn readAt(fd: c_int, bytes: []u8, offset: u64) !void {
    var length: usize = 0;
    while (length < bytes.len) {
        const got = c.pread(fd, bytes[length..].ptr, bytes.len - length, @intCast(offset + length));
        if (got < 0 and std.posix.errno(got) == .INTR) continue;
        if (got <= 0) return error.ReadFailed;
        length += @intCast(got);
    }
}

/// AppImage's filesystem starts after the ELF's last on-disk section/table.
/// Computing this avoids mistaking the runtime's embedded "hsqs" for a superblock.
fn filesystemOffset(fd: c_int, size: u64) !u64 {
    var header: [64]u8 = undefined;
    try readAt(fd, &header, 0);
    if (!std.mem.eql(u8, header[0..4], "\x7fELF") or !std.mem.eql(u8, header[8..11], "AI\x02")) return error.UnsupportedAppImage;
    if (header[5] != 1 or (header[4] != 1 and header[4] != 2)) return error.UnsupportedAppImage;
    const wide = header[4] == 2;
    const table = if (wide) std.mem.readInt(u64, header[40..48], .little) else std.mem.readInt(u32, header[32..36], .little);
    const stride = std.mem.readInt(u16, if (wide) header[58..60] else header[46..48], .little);
    const count = std.mem.readInt(u16, if (wide) header[60..62] else header[48..50], .little);
    if (count == 0 or count > 4096 or stride != @as(u16, if (wide) 64 else 40) or table > size or @as(u64, stride) * count > size - table) return error.InvalidAppImage;
    var offset = table + @as(u64, stride) * count;
    for (0..count) |i| {
        var section: [64]u8 = undefined;
        try readAt(fd, section[0..stride], table + i * stride);
        const kind = std.mem.readInt(u32, section[4..8], .little);
        if (kind == 8) continue; // SHT_NOBITS has no bytes on disk.
        const start = if (wide) std.mem.readInt(u64, section[24..32], .little) else std.mem.readInt(u32, section[16..20], .little);
        const length = if (wide) std.mem.readInt(u64, section[32..40], .little) else std.mem.readInt(u32, section[20..24], .little);
        if (start > size or length > size - start) return error.InvalidAppImage;
        offset = @max(offset, start + length);
    }
    var super: [96]u8 = undefined;
    if (offset > size or size - offset < super.len) return error.InvalidAppImage;
    try readAt(fd, &super, offset);
    const used = std.mem.readInt(u64, super[40..48], .little);
    if (!std.mem.eql(u8, super[0..4], "hsqs") or std.mem.readInt(u16, super[28..30], .little) != 4 or used < super.len or used > size - offset) return error.InvalidAppImage;
    return offset;
}

fn command(a: Allocator, io: std.Io, args: []const []const u8, limit: usize) ![]const u8 {
    const result = try std.process.run(a, io, .{
        .argv = args,
        .stdout_limit = .limited(limit),
        .stderr_limit = .limited(16384),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
    });
    defer a.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) {
        a.free(result.stdout);
        return error.MetadataFailed;
    }
    return result.stdout;
}

const Image = struct {
    path: []const u8,
    offset: []const u8,

    fn cat(self: Image, a: Allocator, io: std.Io, member: []const u8, limit: usize) ![]const u8 {
        return command(a, io, &.{ "unsquashfs", "-cat", "-no-wildcards", "-processors", "1", "-mem", "16M", "-offset", self.offset, self.path, member }, limit);
    }
};

/// Keep the bundled argument template, replacing only its executable. Desktop
/// actions, TryExec, Path and D-Bus activation must not refer into the image.
fn launcher(a: Allocator, content: []const u8, command_template: []const u8, path: []const u8, icon: []const u8) ![]const u8 {
    const exec = std.mem.trim(u8, command_template, " \t");
    var end: usize = 0;
    var quote = false;
    while (end < exec.len) : (end += 1) {
        const char = exec[end];
        if (char == '\\') {
            end += 1;
            if (end == exec.len) return error.InvalidDesktopEntry;
        } else if (char == '"') {
            quote = !quote;
        } else if (!quote and (char == ' ' or char == '\t')) break;
    }
    if (quote or end == 0) return error.InvalidDesktopEntry;
    const quoted = try DesktopEntry.quoteArgument(a, path);
    defer a.free(quoted);
    // External desktop-entry consumers may check argv[0] before expanding %%
    // field escapes. Put the path in env's argv so literal percent signs work.
    const new_exec = try std.fmt.allocPrint(a, "/usr/bin/env -- {s}{s}", .{ quoted, exec[end..] });
    defer a.free(new_exec);
    var target = key_file.Writer.init(a);
    defer target.deinit();
    try target.section(DesktopEntry.section);
    var pairs = key_file.entries(content, DesktopEntry.section);
    while (pairs.next()) |pair| {
        const key = DesktopEntry.Key.parse(pair.key) orelse continue;
        const keep = for ([_][]const u8{ "Name", "GenericName", "Comment", "Keywords", "Categories", "StartupWMClass", "Terminal", "MimeType", "PrefersNonDefaultGPU" }) |allowed| {
            if (std.mem.eql(u8, key.name, allowed)) break true;
        } else false;
        // Keep translations and list escapes exactly as written.
        if (keep) try target.put(pair.key, .{ .raw = pair.value });
    }
    try target.put("Type", .{ .raw = "Application" });
    try target.put("Exec", .{ .string = new_exec });
    try target.put("Icon", .{ .string = icon });
    try target.put("X-RediWM-AppImage", .{ .string = path });
    return target.toOwnedSlice();
}

/// Validate the final serialized command using the same parser as the
/// desktop launcher. No process is started, including the AppImage itself.
fn validateLauncher(a: Allocator, bytes: []const u8, image_path: []const u8) !void {
    const entry = try DesktopEntry.application(a, bytes, .{}) orelse return error.InvalidDesktopEntry;
    const exec = entry.exec orelse return error.InvalidDesktopEntry;
    // A malformed retained argument template must not make the image executable.
    var quoted = false;
    var escaped = false;
    for (exec) |char| {
        if (escaped) {
            escaped = false;
            continue;
        }
        if (char == '\\') escaped = true else if (char == '"') quoted = !quoted;
    }
    if (quoted or escaped) return error.InvalidDesktopEntry;
    const argv = launch.parseExec(a, exec, null) catch return error.InvalidDesktopEntry;
    if (argv.len < 3 or !std.mem.eql(u8, argv[0], "/usr/bin/env") or
        !std.mem.eql(u8, argv[1], "--") or !std.mem.eql(u8, argv[2], image_path))
        return error.InvalidDesktopEntry;
}

const Executable = struct { fd: c_int, path: [:0]const u8, mode: c.mode_t };

fn atomicWrite(a: Allocator, io: std.Io, path: []const u8, bytes: []const u8, executable: ?Executable) !void {
    const tmp = try std.fmt.allocPrintSentinel(a, "{s}.XXXXXX", .{path}, 0);
    defer a.free(tmp);
    const fd = c.mkstemp(tmp);
    if (fd < 0) return error.WriteFailed;
    defer _ = c.close(fd);
    defer _ = c.unlink(tmp);
    var sent: usize = 0;
    while (sent < bytes.len) {
        const wrote = c.write(fd, bytes[sent..].ptr, bytes.len - sent);
        if (wrote < 0 and std.posix.errno(wrote) == .INTR) continue;
        if (wrote <= 0) return error.WriteFailed;
        sent += @intCast(wrote);
    }
    if (executable) |image| {
        try validateLauncher(a, bytes, image.path);
        // Only a valid launcher may make the image executable. Leave an
        // already executable image in a read-only/shared location alone.
        if (c.access(image.path, c.X_OK) != 0 and c.fchmod(image.fd, (image.mode & 0o777) | 0o100) != 0) return error.WriteFailed;
    }
    try std.Io.Dir.rename(.cwd(), tmp, .cwd(), path, io);
}

/// The caller owns an arena. No files are extracted from the image to disk;
/// only bounded launcher/icon bytes are published to the user's XDG data dir.
pub fn install(a: Allocator, io: std.Io, environ: std.process.Environ, path: []const u8) !void {
    const zpath = try a.dupeSentinel(u8, path, 0);
    const canonical = c.realpath(zpath, null) orelse return error.ReadFailed;
    defer c.free(canonical);
    const image_path = std.mem.span(canonical);
    const fd = c.open(canonical, c.O_RDONLY | c.O_NONBLOCK | c.O_CLOEXEC);
    if (fd < 0) return error.ReadFailed;
    defer _ = c.close(fd);
    var stat: c.struct_stat = undefined;
    if (c.fstat(fd, &stat) != 0 or stat.st_mode & c.S_IFMT != c.S_IFREG or stat.st_size < 64) return error.InvalidAppImage;
    const offset = try filesystemOffset(fd, @intCast(stat.st_size));
    const image: Image = .{ .path = image_path, .offset = try std.fmt.allocPrint(a, "{d}", .{offset}) };
    const listing = try command(a, io, &.{ "unsquashfs", "-ls", "-offset", image.offset, image.path, "*.desktop" }, 256 * 1024);
    var desktop: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, listing, '\n');
    while (lines.next()) |line| {
        const prefix = "squashfs-root/";
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        const member = line[prefix.len..];
        if (std.mem.indexOfAny(u8, member, "/\\\r\x00") != null or !std.mem.endsWith(u8, member, ".desktop")) continue;
        if (desktop != null) return error.AmbiguousDesktopEntry;
        desktop = member;
    }
    const data = try image.cat(a, io, desktop orelse return error.MissingDesktopEntry, 64 * 1024);
    const source = try DesktopEntry.application(a, data, .{}) orelse return error.InvalidDesktopEntry;
    const exec = source.exec orelse return error.InvalidDesktopEntry;

    const home = environ.getPosix("HOME") orelse return error.NoHome;
    const data_home = if (environ.getPosix("XDG_DATA_HOME")) |dir| (if (std.fs.path.isAbsolute(dir)) dir else null) else null;
    const base = data_home orelse try std.fs.path.join(a, &.{ home, ".local/share" });
    // Path-derived IDs make repeated adds idempotent and avoid overwriting a
    // packaged launcher or another AppImage with the same embedded filename.
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(image_path, &digest, .{});
    const id = try std.fmt.allocPrint(a, "rediwm-appimage-{s}", .{std.fmt.bytesToHex(digest[0..16], .lower)});
    const applications = try std.fs.path.join(a, &.{ base, "applications" });
    const icon_dir = try std.fs.path.join(a, &.{ base, "icons/hicolor/256x256/apps" });
    const desktop_path = try std.fmt.allocPrintSentinel(a, "{s}/{s}.desktop", .{ applications, id }, 0);

    var icon_bytes: ?[]const u8 = image.cat(a, io, ".DirIcon", 4 * 1024 * 1024) catch null;
    if (icon_bytes == null) {
        if (source.icon) |name| {
            if (name.len > 0 and std.mem.indexOfAny(u8, name, "/\\\n\r") == null) {
                for ([_][]const u8{ "", ".png", ".svg", ".xpm" }) |extension| {
                    icon_bytes = image.cat(a, io, try std.fmt.allocPrint(a, "{s}{s}", .{ name, extension }), 4 * 1024 * 1024) catch continue;
                    break;
                }
            }
        }
    }
    var icon_path: []const u8 = "application-x-executable";
    if (icon_bytes) |bytes| {
        const extension: ?[]const u8 = if (std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) "png" else if (std.mem.indexOf(u8, bytes[0..@min(bytes.len, 4096)], "<svg") != null) "svg" else if (std.mem.startsWith(u8, bytes, "/* XPM */")) "xpm" else null;
        if (extension) |ext| {
            try std.Io.Dir.cwd().createDirPath(io, icon_dir);
            icon_path = try std.fmt.allocPrint(a, "{s}/{s}.{s}", .{ icon_dir, id, ext });
            try atomicWrite(a, io, icon_path, bytes, null);
        }
    }
    const output = try launcher(a, data, exec, image_path, icon_path);
    try std.Io.Dir.cwd().createDirPath(io, applications);
    try atomicWrite(a, io, desktop_path, output, .{ .fd = fd, .path = image_path, .mode = stat.st_mode });
    const desktop_id = try std.fmt.allocPrint(a, "{s}.desktop", .{id});
    var kinds: std.ArrayList([]const u8) = .empty;
    var entries = source.mime_types;
    while (try entries.next(a)) |entry| {
        if (entry.len > 255 or std.mem.indexOfScalar(u8, entry, '/') == null or std.mem.indexOfAny(u8, entry, " \t\r\n\\;=[]") != null) continue;
        try kinds.append(a, entry);
    }
    mime_handlers.registerIn(io, environ, desktop_id, kinds.items) catch return error.AssociationFailed;
}

test "serialized AppImage launch command preserves literal path and rejects invalid trailing syntax" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const image = "/tmp/Hub $`\"\\100%.AppImage";
    const source = "[Desktop Entry]\nType=Application\nName=Fixture\n";
    const valid = try launcher(a, source, "AppRun --fixture %U", image, "application-x-executable");
    try validateLauncher(a, valid, image);
    const invalid = try launcher(a, source, "AppRun \"broken", image, "application-x-executable");
    try std.testing.expectError(error.InvalidDesktopEntry, validateLauncher(a, invalid, image));
    try std.testing.expectError(error.InvalidDesktopEntry, validateLauncher(a, valid, "/tmp/another.AppImage"));
}

test "native installer rejects a nonexistent image before publishing anything" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const directory = try tmp.dir.realPathFileAlloc(io, ".", a);
    const absent = try std.fs.path.join(a, &.{ directory, "missing.AppImage" });
    const env: std.process.Environ = .{ .block = .{ .slice = &.{null} } };
    try std.testing.expectError(error.ReadFailed, install(a, io, env, absent));
}
