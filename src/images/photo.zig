//! JPEG, PNG and still WebP for the isolated image worker: the codec library,
//! then the embedded profile and the EXIF orientation. Never link this into an app;
//! the point is that these libraries see foreign files only in the sandbox.
const std = @import("std");
const metadata = @import("metadata.zig");
const scale = @import("scale.zig");
const wire = @import("svg_protocol.zig");
const thumb = @import("c_thumb_codec");
const full = @import("c_wallpaper_codec");

extern fn rediwm_image_icc_to_srgb([*]u32, usize, usize, [*]const u8, usize) void;

pub const Photo = struct {
    pixels: []u32,
    /// The file's own size and the raster's, both as seen upright.
    source: wire.Size,
    raster: wire.Size,
};

/// `a` must be the C allocator: `thumb_codec.c` returns malloc'd pixels.
pub fn load(bytes: []const u8, box: ?wire.Size, limit: usize) !Photo {
    const a = std.heap.c_allocator;
    const info = metadata.read(a, bytes);
    defer info.deinit(a);
    const swap = metadata.swapsAxes(info.orientation);
    // Decode in the file's own direction, so turn the bounds, not the source.
    const bounds: ?wire.Size = if (box) |size| (if (swap) turned(size) else size) else null;

    var stored = try reduced(bytes, bounds, limit) orelse try whole(a, bytes, bounds, limit);
    errdefer a.free(stored.pixels);
    if (info.icc) |profile|
        rediwm_image_icc_to_srgb(stored.pixels.ptr, stored.raster.width, stored.raster.height, profile.ptr, profile.len);
    if (info.orientation != 1) {
        const upright = try metadata.orient(a, stored.pixels, @intCast(stored.raster.width), @intCast(stored.raster.height), info.orientation);
        a.free(stored.pixels);
        stored.pixels = upright.pixels;
        if (swap) {
            stored.source = turned(stored.source);
            stored.raster = turned(stored.raster);
        }
    }
    return stored;
}

fn turned(size: wire.Size) wire.Size {
    return .{ .width = size.height, .height = size.width };
}

/// Reduces while decoding, never holding the whole raster. Null when these
/// decoders cannot (interlaced PNG, CMYK JPEG) or no reduction is wanted.
fn reduced(bytes: []const u8, box: ?wire.Size, limit: usize) !?Photo {
    const bounds = box orelse return null;
    if (metadata.isWebp(bytes)) return null;
    var image: thumb.tc_image = undefined;
    const decode = if (metadata.isJpeg(bytes)) &thumb.tc_jpeg else &thumb.tc_png;
    switch (decode(bytes.ptr, bytes.len, @intCast(bounds.width), @intCast(bounds.height), @intCast(limit), &image)) {
        thumb.TC_OK => {},
        thumb.TC_UNSUPPORTED => return null,
        thumb.TC_TOO_LARGE, thumb.TC_NOMEM => return error.ImageTooLarge,
        else => return error.InvalidImage,
    }
    const raster: wire.Size = .{ .width = @intCast(image.w), .height = @intCast(image.h) };
    return .{
        .pixels = image.pixels[0..@intCast(raster.area())],
        .source = .{ .width = @intCast(image.src_w), .height = @intCast(image.src_h) },
        .raster = raster,
    };
}

fn whole(a: std.mem.Allocator, bytes: []const u8, box: ?wire.Size, limit: usize) !Photo {
    var size: full.wc_info = undefined;
    try check(full.wc_probe(bytes.ptr, bytes.len, &size));
    if (size.w <= 0 or size.h <= 0) return error.InvalidImage;
    const source: wire.Size = .{ .width = @intCast(size.w), .height = @intCast(size.h) };
    if (source.width > wire.max_edge or source.height > wire.max_edge or source.area() > limit) return error.ImageTooLarge;
    const count: usize = @intCast(source.area());
    const pixels = try a.alloc(u32, count);
    errdefer a.free(pixels);
    var has_alpha: c_int = 0;
    try check(full.wc_decode(bytes.ptr, bytes.len, pixels.ptr, size.w, size.h, &has_alpha));
    const raster = wire.fit(source, box);
    if (std.meta.eql(raster, source)) return .{ .pixels = pixels, .source = source, .raster = source };
    const small = try scale.average(a, pixels, source.width, source.height, raster.width, raster.height);
    a.free(pixels);
    return .{ .pixels = small, .source = source, .raster = raster };
}

fn check(status: c_int) !void {
    return switch (status) {
        full.WC_OK => {},
        full.WC_TOO_LARGE, full.WC_NOMEM => error.ImageTooLarge,
        full.WC_UNSUPPORTED => error.UnsupportedFormat,
        else => error.InvalidImage,
    };
}
