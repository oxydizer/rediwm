// Read and decode the wallpaper file on a managed worker thread. The worker
// never touches wlroots or GPU objects — it produces owned CPU pixels (and the
// Appearance page's preview) that the compositor thread wraps in ImageBuffer
// after the eventfd wake.
const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform");
const Allocator = std.mem.Allocator;
const posix = std.posix;
const c = std.posix.system;

const png = @import("png.zig");
const isolated = @import("images/full_client.zig");
const startup = @import("startup.zig");
const stats = @import("ipc/stats.zig");
const wallpapers = @import("wallpapers.zig");

const log = std.log.scoped(.wallpaper);

/// Larger files are not wallpapers; this also bounds the read.
const max_file_bytes = 256 << 20;

/// Twice the Appearance page's preview, so it stays sharp at 2x.
pub const thumb_width = 320;
pub const thumb_height = 180;

pub const Thumb = struct {
    pixels: []u32,

    pub fn deinit(thumb: Thumb, allocator: Allocator) void {
        allocator.free(thumb.pixels);
    }
};

pub const Result = struct {
    path_index: usize = 0,
    image: png.Image,
    thumb: ?Thumb,
};

pub const Loader = struct {
    allocator: Allocator,
    io: std.Io,
    /// Tried in order; the first that decodes wins.
    paths: []const []const u8,
    delay_ns: u64,
    eventfd: posix.fd_t = -1,
    mutex: c.pthread_mutex_t = c.PTHREAD_MUTEX_INITIALIZER,
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),
    thread: ?std.Thread = null,
    result: ?Result = null,
    failed: bool = false,
    decode_ns: u64 = 0,
    /// Borrowed until deinit joins this worker; never set for the greeter.
    login_appearance_dir: ?[]const u8 = null,

    make_thumbnail: bool,

    pub const Options = struct {
        delay_ns: u64 = 0,
        login_appearance_dir: ?[]const u8 = null,
        make_thumbnail: bool = true,
    };

    pub fn start(allocator: Allocator, io: std.Io, candidates: []const []const u8, options: Options) !*Loader {
        const self = try allocator.create(Loader);
        errdefer allocator.destroy(self);

        const paths = try allocator.alloc([]const u8, candidates.len);
        var owned: usize = 0;
        errdefer {
            for (paths[0..owned]) |path| allocator.free(path);
            allocator.free(paths);
        }
        for (candidates) |path| {
            paths[owned] = try allocator.dupe(u8, path);
            owned += 1;
        }

        const efd = platform.wake.create() orelse return error.EventFdFailed;
        errdefer _ = c.close(efd);

        self.* = .{
            .allocator = allocator,
            .io = io,
            .paths = paths,
            .delay_ns = options.delay_ns,
            .eventfd = efd,
            .login_appearance_dir = options.login_appearance_dir,
            .make_thumbnail = options.make_thumbnail,
        };
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }

    pub fn wakeFd(self: *const Loader) posix.fd_t {
        return self.eventfd;
    }

    /// Joins the worker: a decode in progress finishes first.
    pub fn deinit(self: *Loader) void {
        self.running.store(false, .seq_cst);
        if (self.thread) |thread| thread.join();
        if (self.result) |result| freeResult(self.allocator, result);
        if (self.eventfd >= 0) _ = c.close(self.eventfd);
        for (self.paths) |path| self.allocator.free(path);
        self.allocator.free(self.paths);
        self.allocator.destroy(self);
    }

    /// Compositor thread. Takes ownership of the decoded pixels, if any.
    pub fn take(self: *Loader) ?Result {
        var discard: [8]u8 = undefined;
        _ = c.read(self.eventfd, &discard, discard.len);
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        const result = self.result;
        self.result = null;
        return result;
    }

    pub fn takeFailed(self: *Loader) bool {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        return self.failed;
    }

    fn run(self: *Loader) void {
        startup.interruptibleSleep(&self.running, self.delay_ns);
        if (!self.running.load(.seq_cst)) return;

        const started = stats.nowNs();
        var decoded: ?Result = null;
        for (self.paths, 0..) |path, path_index| {
            if (!self.running.load(.seq_cst)) break;
            const image = decodeFile(self.allocator, self.io, path) catch |err| {
                log.warn("wallpaper '{s}': {}", .{ path, err });
                continue;
            };
            const thumb: ?Thumb = if (!self.make_thumbnail) null else if (wallpapers.thumbnail(self.allocator, image.pixels, image.width, image.height, thumb_width, thumb_height)) |pixels|
                .{ .pixels = pixels }
            else |_|
                null;
            decoded = .{ .image = image, .thumb = thumb, .path_index = path_index };
            break;
        }
        const decode_ns = stats.nowNs() -% started;

        if (self.running.load(.seq_cst)) if (self.login_appearance_dir) |dir| {
            if (decoded) |result| @import("session/login_appearance.zig").saveWallpaper(self.allocator, dir, result.image) catch |err| {
                log.warn("could not save login wallpaper: {s}", .{@errorName(err)});
            };
        };

        _ = c.pthread_mutex_lock(&self.mutex);
        if (!self.running.load(.seq_cst)) {
            if (decoded) |result| freeResult(self.allocator, result);
            _ = c.pthread_mutex_unlock(&self.mutex);
            return;
        }
        if (decoded) |result| {
            self.result = result;
            self.decode_ns = decode_ns;
        } else {
            self.failed = true;
        }
        _ = c.pthread_mutex_unlock(&self.mutex);

        const val: u64 = 1;
        _ = c.write(self.eventfd, std.mem.asBytes(&val), @sizeOf(u64));
    }
};

pub fn freeResult(allocator: Allocator, result: Result) void {
    result.image.deinit(allocator);
    if (result.thumb) |thumb| thumb.deinit(allocator);
}

/// RediWM's own images decode here, by png.zig, so login starts no extra
/// process. Every other file goes to the isolated image worker: a theme pack or
/// a download must not reach a C decoder in the compositor. FreeBSD has no
/// worker yet and uses the native codec for them (never GdkPixbuf).
pub fn decodeFile(allocator: Allocator, io: std.Io, path: []const u8) !png.Image {
    if (isBundled(allocator, io, path)) {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_file_bytes));
        defer allocator.free(bytes);
        if (png.decode(allocator, bytes)) |image| return image else |err| switch (err) {
            error.UnsupportedPng, error.InvalidPng => {},
            else => return err,
        }
    }
    if (builtin.os.tag == .linux) {
        const file = try std.Io.Dir.cwd().openFile(io, path, .{});
        defer file.close(io);
        const stat = try file.stat(io);
        if (stat.kind != .file) return error.UnsupportedImage;
        if (stat.size > max_file_bytes) return error.ImageTooLarge;
        return isolated.decode(allocator, io, file.handle, isolated.max_pixels);
    }
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_file_bytes));
    defer allocator.free(bytes);
    return @import("wallpaper_codec.zig").decode(allocator, bytes);
}

fn isBundled(allocator: Allocator, io: std.Io, path: []const u8) bool {
    const dir = wallpapers.bundledDir(allocator, io) catch return false;
    defer allocator.free(dir);
    return std.mem.eql(u8, std.fs.path.dirname(path) orelse return false, dir);
}
