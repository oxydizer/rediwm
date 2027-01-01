const std = @import("std");
const platform = @import("platform");
const c = @import("c_gfx");
const mime = @import("../mime_db.zig");
const capture = @import("../capture/destination.zig");
const eq = @import("../utility.zig").eq;
const Rule = @import("rules.zig").Rule;
const a = std.heap.c_allocator;

pub fn userDir(io: std.Io, env: std.process.Environ, key: []const u8, fallback: []const u8) ![]const u8 {
    if (try platform.user_dirs.resolve(a, io, env, key)) |path| return path;
    const home = env.getPosix("HOME") orelse return error.NoHomeDirectory;
    return std.fs.path.join(a, &.{ home, fallback });
}

pub fn directory(io: std.Io, env: std.process.Environ, rule: Rule) ![]const u8 {
    if (rule.match.len > 0) return a.dupe(u8, rule.match);
    if (rule.trigger == .screenshot) return capture.prepareDirectory(a, io, env, capture.screenshot);
    const path = try userDir(io, env, "XDG_DOWNLOAD_DIR", "Downloads");
    errdefer a.free(path);
    if (eq(path, env.getPosix("HOME") orelse "")) return error.DownloadFolderDisabled;
    try std.Io.Dir.cwd().createDirPath(io, path);
    return path;
}

/// Downloads typically become visible by a rename. Skip browser staging
/// names and dotfiles, including our own atomic temporary files.
pub fn complete(name: []const u8, screenshot: bool) bool {
    if (name.len == 0 or name[0] == '.' or name[name.len - 1] == '~') return false;
    if (screenshot) return std.ascii.endsWithIgnoreCase(name, ".png");
    inline for (.{ ".part", ".partial", ".crdownload", ".download", ".tmp", ".temp", ".aria2" }) |suffix| {
        if (std.ascii.endsWithIgnoreCase(name, suffix)) return false;
    }
    return true;
}

fn category(name: []const u8) []const u8 {
    const kind = mime.guess(name);
    inline for (.{ .{ "image/", "Images" }, .{ "video/", "Videos" }, .{ "audio/", "Audio" }, .{ "font/", "Fonts" }, .{ "text/", "Documents" } }) |pair| {
        if (std.mem.startsWith(u8, kind, pair[0])) return pair[1];
    }
    inline for (.{ ".zip", ".7z", ".rar", ".tar", ".gz", ".bz2", ".xz", ".zst" }) |ext| {
        if (std.ascii.endsWithIgnoreCase(name, ext)) return "Archives";
    }
    inline for (.{ ".pdf", ".doc", ".docx", ".odt", ".txt", ".md", ".xlsx", ".ods", ".pptx", ".csv" }) |ext| {
        if (std.ascii.endsWithIgnoreCase(name, ext)) return "Documents";
    }
    return "Other";
}

pub fn organize(io: std.Io, path: []const u8, guard: anytype) !void {
    const parent = std.fs.path.dirname(path) orelse return error.InvalidDownload;
    const name = std.fs.path.basename(path);
    if (!complete(name, false)) return error.InvalidDownload;
    const dir = try std.Io.Dir.cwd().openDir(io, parent, .{});
    defer dir.close(io);
    if ((try dir.statFile(io, name, .{ .follow_symlinks = false })).kind != .file) return error.NotARegularFile;
    const subfolder = category(name);
    try guard.check();
    dir.createDir(io, subfolder, .default_dir) catch |err| if (err != error.PathAlreadyExists) return err;
    const target = try dir.openDir(io, subfolder, .{ .follow_symlinks = false });
    defer target.close(io);
    try guard.check();
    try dir.renamePreserve(name, target, name, io);
}

extern fn rediflow_webp(fd: c_int, length: *usize) ?[*]u8;
extern fn WebPFree(pointer: ?*anyopaque) void;

pub fn convert(io: std.Io, path: []const u8, guard: anytype) !void {
    if (!complete(std.fs.path.basename(path), true)) return error.ExpectedPng;
    const source = try a.dupeSentinel(u8, path, 0);
    defer a.free(source);
    const fd = c.open(source, c.O_RDONLY | c.O_CLOEXEC | c.O_NONBLOCK | c.O_NOFOLLOW);
    if (fd < 0) return error.CannotReadScreenshot;
    const file = std.Io.File{ .handle = fd, .flags = .{ .nonblocking = true } };
    defer file.close(io);
    const info = try file.stat(io);
    if (info.kind != .file or info.size > 256 * 1024 * 1024) return error.InvalidScreenshot;
    var length: usize = 0;
    const bytes = rediflow_webp(fd, &length) orelse return error.ConversionFailed;
    defer WebPFree(bytes);
    const target = try std.fmt.allocPrint(a, "{s}.webp", .{path[0 .. path.len - 4]});
    defer a.free(target);
    try guard.check();
    var out = try std.Io.Dir.cwd().createFileAtomic(io, target, .{ .replace = false, .permissions = .fromMode(0o600) });
    defer out.deinit(io);
    try out.file.writeStreamingAll(io, bytes[0..length]);
    try guard.check();
    try out.link(io);
}
