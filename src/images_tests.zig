const std = @import("std");
const c = @import("c_gfx");
const loader = @import("images/loader.zig");
const decode = @import("images/decode.zig");
const png = @import("png.zig");
const budget = @import("images/budget.zig");
const edit = @import("images/edit.zig");
test {
    _ = @import("images/view.zig");
    _ = @import("images/app.zig");
    _ = @import("images/cache.zig");
}
test "decoder handles alpha and rejects corrupt images" {
    var path = "/tmp/rediwm-images-test-XXXXXX".*;
    const fd = c.mkstemp(&path);
    try std.testing.expect(fd >= 0);
    defer _ = c.close(fd);
    defer _ = c.unlink(&path);
    const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, 2, 3);
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface);
    defer c.cairo_destroy(cr);
    c.cairo_set_source_rgba(cr, 1, 0, 0, 0.5);
    c.cairo_paint(cr);
    try std.testing.expectEqual(@as(c_uint, c.CAIRO_STATUS_SUCCESS), c.cairo_surface_write_to_png(surface, &path));
    const image = try loader.load(std.mem.sliceTo(&path, 0), false);
    defer image.deinit();
    try std.testing.expectEqual(@as(i32, 2), image.w);
    try std.testing.expectEqual(@as(i32, 3), image.h);
    try std.testing.expectEqual(@as(u32, 0x80800000), image.pixels[0]);
    const reused = try loader.makeThumbnail(image);
    defer reused.deinit();
    try std.testing.expectEqual(@as(u32, 0x80800000), reused.pixels[0]);
    const thumb = try loader.load(std.mem.sliceTo(&path, 0), true);
    defer thumb.deinit();
    try std.testing.expect(thumb.w <= 240 and thumb.h <= 160);
    try std.testing.expectEqual(@as(c_int, 0), c.ftruncate(fd, 0));
    try std.testing.expectError(error.UnsupportedImage, loader.load(std.mem.sliceTo(&path, 0), false));
}

test "decoder worker replaces pending navigation and wakes without polling" {
    const paths = [_][:0]const u8{ "/nonexistent/rediwm-image-a", "/nonexistent/rediwm-image-b" };
    const worker = try loader.Loader.init(std.testing.io, &paths);
    defer worker.deinit();
    _ = worker.request(&.{.{ .index = 0 }});
    const generation = worker.request(&.{.{ .index = 1 }});
    var found = false;
    // At most one old result can already have been published when replaced.
    for (0..2) |_| {
        var fd = c.struct_pollfd{ .fd = worker.fds[0], .events = c.POLLIN, .revents = 0 };
        try std.testing.expect(c.poll(&fd, 1, 5000) > 0);
        const result = worker.take() orelse return error.MissingResult;
        if (result.image) |image| image.deinit();
        if (result.generation != generation) continue;
        try std.testing.expectEqual(@as(usize, 1), result.job.index);
        try std.testing.expect(result.err != null);
        found = true;
        break;
    }
    try std.testing.expect(found);
}

test "streaming decoder enforces dimensions before full raster allocation" {
    var path = "/tmp/rediwm-images-size-XXXXXX".*;
    const fd = c.mkstemp(&path);
    try std.testing.expect(fd >= 0);
    defer _ = c.close(fd);
    defer _ = c.unlink(&path);
    // PPM exposes dimensions in its header, before any pixel data arrives. Some
    // gdk-pixbuf builds ship without the PNM loader (FreeBSD's port): a 1x1
    // picture that cannot load there means the test has nothing to measure.
    {
        var probe = "/tmp/rediwm-images-probe-XXXXXX".*;
        const probe_fd = c.mkstemp(&probe);
        try std.testing.expect(probe_fd >= 0);
        defer _ = c.close(probe_fd);
        defer _ = c.unlink(&probe);
        const tiny = "P6\n1 1\n255\n\x00\x00\x00";
        try std.testing.expectEqual(@as(isize, tiny.len), c.write(probe_fd, tiny.ptr, tiny.len));
        _ = loader.load(std.mem.sliceTo(&probe, 0), false) catch return error.SkipZigTest;
    }
    const header = "P6\n32769 1\n255\n";
    try std.testing.expectEqual(@as(isize, header.len), c.write(fd, header.ptr, header.len));
    const raster = @as([32769 * 3]u8, @splat(0));
    try std.testing.expectEqual(@as(isize, raster.len), c.write(fd, &raster, raster.len));
    try std.testing.expectError(error.ImageTooLarge, loader.load(std.mem.sliceTo(&path, 0), false));
}

test "large native PNG keeps full resolution under the selected byte budget" {
    const allocator = std.testing.allocator;
    const bytes = try @import("image_test_fixtures.zig").largePngFixture();
    defer allocator.free(bytes);
    try std.testing.expectError(error.ImageTooLarge, png.decode(allocator, bytes));
    const raster_bytes = 8640 * 4320 * @sizeOf(u32);
    try std.testing.expectError(error.ImageMemoryBudget, png.decodeWithBudget(allocator, bytes, .{
        .raster_bytes = raster_bytes - 1,
        .peak_bytes = raster_bytes * 3,
        .raster_copies = 3,
    }));

    var path = "/tmp/rediwm-images-large-XXXXXX".*;
    const fd = c.mkstemp(&path);
    try std.testing.expect(fd >= 0);
    defer _ = c.close(fd);
    defer _ = c.unlink(&path);
    try @import("platform").fs.writeAll(fd, bytes);
    {
        const image = try decode.loadWith(std.mem.sliceTo(&path, 0), .{ .png_budget = budget.selectedPng(4 * 1024 * 1024 * 1024).? });
        defer image.deinit();
        try std.testing.expectEqual(@as(i32, 8640), image.w);
        try std.testing.expectEqual(@as(i32, 4320), image.h);
        try std.testing.expectEqual(@as(u32, 0xff125cc9), image.pixels[0]);
        try std.testing.expectEqual(@as(u32, 0xffd35721), image.pixels[image.pixels.len - 1]);
        const thumb = try loader.makeThumbnail(image);
        defer thumb.deinit();
        try std.testing.expectEqual(@as(i32, 240), thumb.w);
        try std.testing.expectEqual(@as(i32, 120), thumb.h);
        const rotated = try edit.rotate(image);
        defer rotated.deinit();
        try std.testing.expectEqual(@as(i32, 4320), rotated.w);
        try std.testing.expectEqual(@as(i32, 8640), rotated.h);
        try std.testing.expectEqual(@as(u32, 0xff125cc9), rotated.pixels[0]);
        try std.testing.expectEqual(@as(u32, 0xffd35721), rotated.pixels[rotated.pixels.len - 1]);
    }

    // The speculative loader must not allocate the full large raster.
    const paths = [_][:0]const u8{std.mem.sliceTo(&path, 0)};
    const worker = try loader.Loader.init(std.testing.io, &paths);
    defer worker.deinit();
    const speculative = worker.request(&.{.{ .index = 0, .speculative_raster_bytes = 24 << 20 }});
    var wake = c.struct_pollfd{ .fd = worker.fds[0], .events = c.POLLIN, .revents = 0 };
    try std.testing.expect(c.poll(&wake, 1, 10000) > 0);
    const refused = worker.take() orelse return error.MissingResult;
    defer if (refused.image) |image| image.deinit();
    try std.testing.expectEqual(speculative, refused.generation);
    try std.testing.expect(refused.image == null);
    try std.testing.expectEqual(@as(?anyerror, error.ImageMemoryBudget), refused.err);

    // The platform can decline a large load under genuine memory pressure.
    if (budget.selectedPng(@import("platform").system.availableMemory())) |limits| {
        if (limits.raster_bytes >= raster_bytes and limits.peak_bytes >= raster_bytes * 3) {
            const selected = worker.request(&.{.{ .index = 0, .selected = true }});
            wake.revents = 0;
            try std.testing.expect(c.poll(&wake, 1, 10000) > 0);
            const result = worker.take() orelse return error.MissingResult;
            try std.testing.expectEqual(selected, result.generation);
            if (result.image) |image| {
                defer image.deinit();
                try std.testing.expectEqual(@as(i32, 8640), image.w);
                try std.testing.expectEqual(@as(i32, 4320), image.h);
            } else return result.err orelse error.MissingResult;
        }
    }
}
