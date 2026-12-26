//! JPEG, PNG and WebP for the isolated image worker: the codec library, then the
//! embedded profile and the EXIF orientation. The other decoders share the last
//! part (`Whole`, `reduce`). Never link this into an app;
//! the point is that these libraries see foreign files only in the sandbox.
const std = @import("std");
const metadata = @import("metadata.zig");
const scale = @import("scale.zig");
const webp = @import("webp.zig");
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

/// A decoded picture before any reduction, in the file's own direction.
/// Premultiplied ARGB32. The C allocator owns both slices.
pub const Whole = struct {
    pixels: []u32,
    w: usize,
    h: usize,
    /// EXIF orientation 1..8.
    orientation: u8 = 1,
    icc: ?[]u8 = null,
};

const a = std.heap.c_allocator;

pub fn load(bytes: []const u8, box: ?wire.Size, limit: usize) !Photo {
    const info = metadata.read(a, bytes);
    if (box) |size| {
        errdefer info.deinit(a);
        // Decode in the file's own direction, so turn the bounds, not the source.
        const bounds = if (metadata.swapsAxes(info.orientation)) turned(size) else size;
        if (try reduced(bytes, bounds, limit)) |photo| {
            defer info.deinit(a);
            return finish(photo, info.orientation, info.icc);
        }
    }
    // A box allows a larger source because it is reduced row by row. An interlaced
    // PNG has to be whole first.
    const whole = if (box != null and metadata.isPng(bytes)) @min(limit, wire.max_pixels) else limit;
    var picture = decodeWhole(bytes, whole) catch |err| {
        info.deinit(a);
        return err;
    };
    picture.orientation = info.orientation;
    picture.icc = info.icc;
    return reduce(picture, box, null);
}

/// Fits a whole picture into the box and finishes it. Takes ownership. A
/// picture decoded from a smaller preview passes the real size as `source`.
pub fn reduce(picture: Whole, box: ?wire.Size, source: ?wire.Size) !Photo {
    defer if (picture.icc) |profile| a.free(profile);
    const stored: wire.Size = .{ .width = @intCast(picture.w), .height = @intCast(picture.h) };
    const original = source orelse stored;
    const bounds: ?wire.Size = if (box) |size| (if (metadata.swapsAxes(picture.orientation)) turned(size) else size) else null;
    const raster = wire.fit(original, bounds);
    if (std.meta.eql(raster, stored))
        return finish(.{ .pixels = picture.pixels, .source = original, .raster = stored }, picture.orientation, picture.icc);
    defer a.free(picture.pixels);
    if (raster.width > stored.width or raster.height > stored.height) return error.InvalidImage;
    const small = try scale.average(a, picture.pixels, picture.w, picture.h, raster.width, raster.height);
    return finish(.{ .pixels = small, .source = original, .raster = raster }, picture.orientation, picture.icc);
}

/// Color first, then direction. Takes ownership of the pixels.
fn finish(photo: Photo, orientation: u8, icc: ?[]const u8) !Photo {
    var result = photo;
    errdefer a.free(result.pixels);
    if (icc) |profile|
        rediwm_image_icc_to_srgb(result.pixels.ptr, result.raster.width, result.raster.height, profile.ptr, profile.len);
    if (orientation != 1) {
        const upright = try metadata.orient(a, result.pixels, @intCast(result.raster.width), @intCast(result.raster.height), orientation);
        a.free(result.pixels);
        result.pixels = upright.pixels;
        if (metadata.swapsAxes(orientation)) {
            result.source = turned(result.source);
            result.raster = turned(result.raster);
        }
    }
    return result;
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

fn decodeWhole(bytes: []const u8, limit: usize) !Whole {
    var size: full.wc_info = undefined;
    check(full.wc_probe(bytes.ptr, bytes.len, &size)) catch |err| {
        // The codec reads stills only.
        if (err != error.UnsupportedFormat or !metadata.isWebp(bytes)) return err;
        const frame = try webp.loadFirstFrame(bytes, @intCast(limit));
        return .{ .pixels = frame.pixels, .w = @intCast(frame.w), .h = @intCast(frame.h) };
    };
    if (size.w <= 0 or size.h <= 0) return error.InvalidImage;
    const w: usize = @intCast(size.w);
    const h: usize = @intCast(size.h);
    if (w > wire.max_edge or h > wire.max_edge or w * h > limit) return error.ImageTooLarge;
    const pixels = try a.alloc(u32, w * h);
    errdefer a.free(pixels);
    var has_alpha: c_int = 0;
    try check(full.wc_decode(bytes.ptr, bytes.len, pixels.ptr, size.w, size.h, &has_alpha));
    return .{ .pixels = pixels, .w = w, .h = h };
}

fn check(status: c_int) !void {
    return switch (status) {
        full.WC_OK => {},
        full.WC_TOO_LARGE, full.WC_NOMEM => error.ImageTooLarge,
        full.WC_UNSUPPORTED => error.UnsupportedFormat,
        else => error.InvalidImage,
    };
}
