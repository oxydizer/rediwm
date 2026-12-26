const std = @import("std");
const c = @import("c_gfx");
const decode = @import("thumb_decode.zig");
const thumbs = @import("thumbs.zig");
const Service = thumbs.Service;
const File = thumbs.File;
const Viewport = thumbs.Viewport;

fn writeTestPng(path: [:0]const u8, w: i32, h: i32, rgba: [4]f64) !void {
    const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, w, h);
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface);
    defer c.cairo_destroy(cr);
    c.cairo_set_source_rgba(cr, rgba[0], rgba[1], rgba[2], rgba[3]);
    c.cairo_paint(cr);
    try std.testing.expectEqual(@as(c_uint, c.CAIRO_STATUS_SUCCESS), c.cairo_surface_write_to_png(surface, path.ptr));
}

const TestDir = struct {
    path: [:0]u8,

    fn init() !TestDir {
        var template = "/tmp/rediwm-thumbs-XXXXXX".*;
        const made = c.mkdtemp(&template) orelse return error.TmpDirFailed;
        return .{ .path = try std.testing.allocator.dupeSentinel(u8, std.mem.span(made), 0) };
    }

    fn file(self: TestDir, name: []const u8) ![:0]u8 {
        return std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/{s}", .{ self.path, name }, 0);
    }

    fn deinit(self: TestDir) void {
        var cmd: [256]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&cmd, "rm -rf '{s}'", .{self.path}, 0) catch unreachable;
        _ = c.system(text.ptr);
        std.testing.allocator.free(self.path);
    }
};

fn waitDrain(service: *Service) ![]const u64 {
    var fd = c.struct_pollfd{ .fd = service.wakeFd(), .events = c.POLLIN, .revents = 0 };
    try std.testing.expect(c.poll(&fd, 1, 10_000) > 0);
    return service.drain();
}

fn statOf(path: [:0]const u8) !struct { mtime: i64, bytes: i64 } {
    var st: c.struct_stat = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.stat(path.ptr, &st));
    return .{ .mtime = st.st_mtim.tv_sec, .bytes = st.st_size };
}

test "visible windows share one background decode, keyed by file state" {
    const dir = try TestDir.init();
    defer dir.deinit();
    const image = try dir.file("wide.png");
    defer std.testing.allocator.free(image);
    try writeTestPng(image, 400, 200, .{ 1, 0, 0, 1 });
    const st = try statOf(image);
    const file: File = .{ .path = image, .mtime = st.mtime, .bytes = st.bytes };

    const service = try Service.start(null, 2, std.testing.io);
    defer service.deinit();
    var first: Viewport = .{};
    defer service.removeView(&first);
    var second: Viewport = .{};
    defer service.removeView(&second);
    try std.testing.expect(service.lookup(file) == null);

    try service.request(&first, &.{file}, 1, .compact);
    try service.request(&second, &.{file}, 1, .normal);
    _ = service.refresh();
    const arrived = try waitDrain(service);
    try std.testing.expectEqualSlices(u64, &.{file.hash()}, arrived);

    const thumb = service.lookup(file) orelse return error.MissingThumb;
    try std.testing.expectEqual(@as(i32, 128), thumb.w);
    try std.testing.expectEqual(@as(i32, 64), thumb.h);
    try std.testing.expectEqual(@as(u32, 0xffff0000), thumb.pixels[0]);
    try std.testing.expectEqual(@as(u32, 0xffff0000), thumb.pixels[thumb.pixels.len - 1]);
    var changed = file;
    changed.mtime += 1;
    try std.testing.expect(service.lookup(changed) == null);

    // Closing the 1× window keeps the common raster alive for the 2× window.
    service.removeView(&first);
    _ = service.refresh();
    try std.testing.expectEqual(thumb.pixels.ptr, service.lookup(file).?.pixels.ptr);
    // A 2× to 1× move replaces the large raster with the compact one.
    try service.request(&second, &.{file}, 1, .compact);
    _ = service.refresh();
    _ = try waitDrain(service);
    const compact = service.lookup(file) orelse return error.MissingThumb;
    try std.testing.expectEqual(@as(i32, 64), compact.w);
    try std.testing.expectEqual(thumb.pixels.len / 4, compact.pixels.len);
    // Leaving the image folder releases the last reference and its pixels.
    try service.request(&second, &.{}, 0, .compact);
    _ = service.refresh();
    try std.testing.expectEqual(@as(usize, 0), service.entries.count());
}

test "service shares thumbnails through the freedesktop cache" {
    const dir = try TestDir.init();
    defer dir.deinit();
    const image = try dir.file("photo.png");
    defer std.testing.allocator.free(image);
    try writeTestPng(image, 512, 512, .{ 0, 0, 1, 1 });
    const st = try statOf(image);
    const cache = try dir.file("cache");
    defer std.testing.allocator.free(cache);

    const file: File = .{ .path = image, .mtime = st.mtime, .bytes = st.bytes };
    {
        const first = try Service.start(cache, 2, std.testing.io);
        defer first.deinit();
        var view: Viewport = .{};
        defer first.removeView(&view);
        try first.request(&view, &.{file}, 1, .compact);
        _ = first.refresh();
        _ = try waitDrain(first);
        try std.testing.expectEqual(@as(i32, 64), first.lookup(file).?.w);
    } // deinit joins the worker, so the write-back has finished.

    var uri: std.ArrayList(u8) = .empty;
    defer uri.deinit(std.testing.allocator);
    try decode.fileUri(&uri, std.testing.allocator, image);
    const entry = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/thumbnails/normal/{s}.png", .{ cache, &decode.uriHash(uri.items) }, 0);
    defer std.testing.allocator.free(entry);
    var entry_stat: c.struct_stat = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.stat(entry.ptr, &entry_stat));
    try std.testing.expectEqual(@as(c.mode_t, 0o600), entry_stat.st_mode & 0o777);

    // A second process (or a later visit) reads it back instead of decoding.
    const hit = decode.generate(.{ .cache_dir = cache }, image, st.mtime, st.bytes, false, decode.box);
    defer switch (hit) {
        .ok => |d| d.deinit(),
        else => {},
    };
    try std.testing.expect(hit == .ok);
    try std.testing.expect(hit.ok.from_shared);
    try std.testing.expectEqual(@as(i32, 128), hit.ok.w);
    try std.testing.expectEqual(@as(u32, 0xff0000ff), hit.ok.pixels[0]);
    // An entry written for an older version of the file is ignored.
    const older: c.struct_timespec = .{ .tv_sec = @intCast(st.mtime - 100), .tv_nsec = 0 };
    try std.testing.expectEqual(@as(c_int, 0), c.utimensat(c.AT_FDCWD, image.ptr, &[2]c.struct_timespec{ older, older }, 0));
    const changed = try statOf(image);
    const stale = decode.generate(.{ .cache_dir = cache, .io = std.testing.io }, image, changed.mtime, changed.bytes, false, decode.box);
    defer switch (stale) {
        .ok => |d| d.deinit(),
        else => {},
    };
    try std.testing.expect(stale == .ok);
    try std.testing.expect(!stale.ok.from_shared);
}

test "service remembers failures and ignores files that changed since listing" {
    const dir = try TestDir.init();
    defer dir.deinit();
    const bad = try dir.file("broken.png");
    defer std.testing.allocator.free(bad);
    const f = c.fopen(bad.ptr, "w") orelse return error.OpenFailed;
    _ = c.fputs("not really a png at all", f);
    _ = c.fclose(f);
    const st = try statOf(bad);

    const service = try Service.start(null, 2, std.testing.io);
    defer service.deinit();
    var view: Viewport = .{};
    defer service.removeView(&view);
    const file: File = .{ .path = bad, .mtime = st.mtime, .bytes = st.bytes };
    try service.request(&view, &.{file}, 1, .compact);
    _ = service.refresh();
    try std.testing.expectEqual(@as(usize, 0), (try waitDrain(service)).len);
    try std.testing.expect(service.lookup(file) == null);
    try std.testing.expect(service.entries.contains(file));
    try service.request(&view, &.{file}, 1, .compact);
    _ = service.refresh();
    try std.testing.expectEqual(@as(usize, 0), service.queue.items.len);

    // The listing is out of date: the worker drops the result.
    const other = try dir.file("later.png");
    defer std.testing.allocator.free(other);
    try writeTestPng(other, 300, 300, .{ 0, 1, 0, 1 });
    const other_st = try statOf(other);
    const stale: File = .{ .path = other, .mtime = other_st.mtime - 5, .bytes = other_st.bytes };
    try service.request(&view, &.{stale}, 1, .compact);
    _ = service.refresh();
    var fd = c.struct_pollfd{ .fd = service.wakeFd(), .events = c.POLLIN, .revents = 0 };
    try std.testing.expectEqual(@as(c_int, 0), c.poll(&fd, 1, 300));
    try std.testing.expect(service.entries.get(stale) == null);
}

test "refresh prioritizes every window's visible rows and drops stale requests" {
    const service = try Service.start(null, 0, std.testing.io);
    defer service.deinit();
    var first: Viewport = .{};
    defer service.removeView(&first);
    var second: Viewport = .{};
    defer service.removeView(&second);
    const a: File = .{ .path = "/x/a.png", .mtime = 1, .bytes = 1 };
    const b: File = .{ .path = "/x/b.png", .mtime = 1, .bytes = 1 };
    const c_file: File = .{ .path = "/x/c.png", .mtime = 1, .bytes = 1 };
    const d: File = .{ .path = "/x/d.png", .mtime = 1, .bytes = 1 };

    try service.request(&first, &.{ a, b, d }, 1, .normal);
    try service.request(&second, &.{c_file}, 1, .compact);
    _ = service.refresh();
    try std.testing.expectEqual(@as(usize, 4), service.queue.items.len);
    try std.testing.expectEqualStrings(a.path, service.queue.items[3].file.path);
    try std.testing.expectEqualStrings(c_file.path, service.queue.items[2].file.path);
    // The first item is in flight when the first view scrolls away from it.
    service.active[0] = .{ .file = a, .size = .normal };
    try service.request(&first, &.{d}, 1, .normal);
    _ = service.refresh();
    try std.testing.expectEqual(@as(usize, 2), service.queue.items.len);
    try std.testing.expectEqualStrings(d.path, service.queue.items[1].file.path);
    try std.testing.expectEqualStrings(c_file.path, service.queue.items[0].file.path);

    // A late decode for the old viewport cannot repopulate the retained cache.
    try service.results.ensureUnusedCapacity(std.heap.c_allocator, 1);
    const pixels = try std.heap.page_allocator.alloc(u32, 1);
    const late_path = std.heap.c_allocator.dupeSentinel(u8, a.path, 0) catch |err| {
        std.heap.page_allocator.free(pixels);
        return err;
    };
    var job = service.active[0].?;
    job.file.path = late_path;
    service.results.appendAssumeCapacity(.{
        .job = job,
        .entry = .{ .size = .normal, .thumb = .{ .pixels = pixels, .w = 1, .h = 1 } },
    });
    service.active[0] = null;
    try std.testing.expectEqual(@as(usize, 0), service.drain().len);
    try std.testing.expect(!service.entries.contains(a));
}

test "all windows share the 12 MiB raster budget" {
    const service = try Service.start(null, 0, std.testing.io);
    defer service.deinit();
    var first: Viewport = .{};
    defer service.removeView(&first);
    var second: Viewport = .{};
    defer service.removeView(&second);
    var names: [300][32]u8 = undefined;
    var files: [names.len]File = undefined;
    for (&files, &names, 0..) |*file, *name, index| {
        file.* = .{ .path = try std.fmt.bufPrint(name, "/x/{d}.png", .{index}), .mtime = 1, .bytes = 1 };
    }
    try service.request(&first, files[0..150], 80, .normal);
    try service.request(&second, files[150..], 80, .normal);
    _ = service.refresh();

    // 192 square 128 px thumbnails use 12 MiB, including all 160 visible
    // files. Only the remaining slots may go to prefetch.
    try std.testing.expectEqual(@as(usize, 192), service.queue.items.len);
    for (service.queue.items[32..]) |job| {
        try std.testing.expect(service.demands.get(job.file).?.visible);
    }
}
