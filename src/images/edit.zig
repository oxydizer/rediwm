//! Pixel edits and background file operations. Originals are never overwritten.
const std = @import("std");
const platform = @import("platform");
const c = @import("c_gfx");
const Image = @import("loader.zig").Image;
const budget = @import("budget.zig");
const Stamp = @import("cache.zig").Stamp;
const a = std.heap.c_allocator;

pub fn crop(image: Image, x: i32, y: i32, w: i32, h: i32) !Image {
    if (x < 0 or y < 0 or w <= 0 or h <= 0 or x + w > image.w or y + h > image.h) return error.InvalidCrop;
    const count: usize = @intCast(@as(i64, w) * h);
    try budget.ensureAdditionalRaster(count, platform.system.availableMemory());
    const pixels = try a.alloc(u32, count);
    for (0..@intCast(h)) |row| {
        const src = (row + @as(usize, @intCast(y))) * @as(usize, @intCast(image.w)) + @as(usize, @intCast(x));
        const dst = row * @as(usize, @intCast(w));
        @memcpy(pixels[dst..][0..@intCast(w)], image.pixels[src..][0..@intCast(w)]);
    }
    return .{ .pixels = pixels, .w = w, .h = h };
}
pub fn rotate(image: Image) !Image {
    try budget.ensureAdditionalRaster(image.pixels.len, platform.system.availableMemory());
    const pixels = try a.alloc(u32, image.pixels.len);
    const w: usize = @intCast(image.w);
    const h: usize = @intCast(image.h);
    for (0..h) |y| for (0..w) |x| {
        pixels[x * h + h - 1 - y] = image.pixels[y * w + x];
    };
    return .{ .pixels = pixels, .w = image.h, .h = image.w };
}
fn writePng(context: ?*anyopaque, data: [*c]const u8, len: c_uint) callconv(.c) c.cairo_status_t {
    const fd: *const c_int = @ptrCast(@alignCast(context.?));
    var offset: usize = 0;
    while (offset < len) {
        const wrote = c.write(fd.*, data + offset, len - offset);
        if (wrote < 0 and std.posix.errno(wrote) == .INTR) continue;
        if (wrote <= 0) return c.CAIRO_STATUS_WRITE_ERROR;
        offset += @intCast(wrote);
    }
    return c.CAIRO_STATUS_SUCCESS;
}
fn save(image: Image, path: [:0]const u8) !void {
    const parent = std.fs.path.dirname(path) orelse return error.InvalidPath;
    const temp = try std.fmt.allocPrintSentinel(a, "{s}/.rediwm-images-XXXXXX", .{parent}, 0);
    defer a.free(temp);
    var fd = c.mkostemp(temp, c.O_CLOEXEC);
    if (fd < 0) return error.CreateFailed;
    defer _ = c.close(fd);
    defer _ = c.unlink(temp);
    const surface = c.cairo_image_surface_create_for_data(@ptrCast(image.pixels.ptr), c.CAIRO_FORMAT_ARGB32, image.w, image.h, image.w * 4);
    defer c.cairo_surface_destroy(surface);
    if (c.cairo_surface_status(surface) != c.CAIRO_STATUS_SUCCESS or c.cairo_surface_write_to_png_stream(surface, writePng, &fd) != c.CAIRO_STATUS_SUCCESS) return error.WriteFailed;
    if (c.fsync(fd) != 0) return error.WriteFailed;
    // Publish only a complete file, and never replace an existing destination.
    platform.fs.renameNoReplace(temp, path) catch |err| return if (err == error.PathAlreadyExists) error.PathAlreadyExists else error.PublishFailed;
}

pub const Operation = struct {
    pub const Kind = enum { save, trash, delete };
    kind: Kind,
    path: [:0]const u8,
    image: ?Image = null,
    stamp: ?Stamp = null,
    io: std.Io,
    fds: [2]c_int = undefined,
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),
    err: ?anyerror = null,

    pub fn start(kind: Kind, io: std.Io, path: []const u8, decoded: ?Image, stamp: ?Stamp) !*Operation {
        const self = try a.create(Operation);
        errdefer a.destroy(self);
        self.* = .{ .kind = kind, .path = try a.dupeSentinel(u8, path, 0), .io = io, .stamp = stamp };
        errdefer a.free(self.path);
        if (decoded) |image| {
            try budget.ensureAdditionalRaster(image.pixels.len, platform.system.availableMemory());
            self.image = .{ .pixels = try a.dupe(u32, image.pixels), .w = image.w, .h = image.h };
        }
        errdefer if (self.image) |image| image.deinit();
        if (c.pipe2(&self.fds, c.O_CLOEXEC | c.O_NONBLOCK) != 0) return error.PipeFailed;
        errdefer {
            _ = c.close(self.fds[0]);
            _ = c.close(self.fds[1]);
        }
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }
    pub fn deinit(self: *Operation) void {
        self.thread.?.join();
        if (self.image) |image| image.deinit();
        a.free(self.path);
        _ = c.close(self.fds[0]);
        _ = c.close(self.fds[1]);
        a.destroy(self);
    }
    fn run(self: *Operation) void {
        self.execute() catch |err| {
            self.err = err;
        };
        self.done.store(true, .release);
        _ = c.write(self.fds[1], "x", 1);
    }
    fn execute(self: *Operation) !void {
        switch (self.kind) {
            .save => try save(self.image.?, self.path),
            .trash, .delete => {
                if (self.stamp == null or !std.meta.eql(self.stamp, Stamp.read(self.path))) return error.FileChanged;
                if (self.kind == .delete) {
                    try @import("../files/ops.zig").deleteItems(self.io, &.{self.path});
                } else {
                    const trash_put = @import("../files/trash_put.zig");
                    const home_files = try trash_put.processFilesPath(a) orelse return error.NoTrash;
                    defer a.free(home_files);
                    try trash_put.put(a, home_files, self.path);
                }
            },
        }
    }
};
