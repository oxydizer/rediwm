//! Image decoding shared by the viewer and Files' thumbnails.
//! Pure functions over a path: no globals beyond the allocator, so any thread
//! may call them. On Linux every file goes to the isolated worker and nowhere
//! else; the libraries that parse pictures are not even linked here.
const std = @import("std");
const builtin = @import("builtin");
const c = @import("c_gfx");
const worker = @import("svg_client.zig");
const a = std.heap.c_allocator;
/// Bounds a decode. `box` makes the loader scale while it decodes (JPEG, WebP
/// and SVG decode straight to a fraction of their size; the rest are scaled
/// once decoded), so a thumbnail never holds the full raster for long.
pub const Options = struct {
    /// Process I/O for the isolated image decoder.
    io: std.Io,
    /// Fit inside this many pixels; null decodes at full size.
    box: ?Box = null,
    /// Pixel budget for formats that cannot scale while decoding.
    max_pixels: i64 = 32 * 1024 * 1024,
    /// Budget for JPEG and HEIC, which phones write at 48 and 50 megapixels. They
    /// rarely decode the whole raster for a small box.
    max_pixels_photo: i64 = 64 * 1024 * 1024,
    /// Receives facts about the file; see `Meta`.
    meta: ?*Meta = null,
};
pub const Box = struct { w: i32, h: i32 };
/// What decoding learned besides pixels.
pub const Meta = struct {
    /// Size of the file's own image, before any scaling.
    src_w: i32 = 0,
    src_h: i32 = 0,
};
pub const Image = struct {
    pixels: []u32,
    w: i32,
    h: i32,
    pub fn deinit(self: Image) void {
        a.free(self.pixels);
    }
};
/// The viewer's filmstrip tile fits this box.
pub const tile_box: Box = .{ .w = 240, .h = 160 };

pub fn load(io: std.Io, path: [:0]const u8, thumbnail: bool) !Image {
    return loadWith(path, .{ .io = io, .box = if (thumbnail) tile_box else null });
}

fn workerFormat(fd: c_int, path: []const u8) ?worker.Format {
    var header: [12]u8 = undefined;
    const count = c.pread(fd, &header, header.len, 0);
    if (count > 0) if (worker.Format.sniff(header[0..@intCast(count)])) |format| return format;
    return if (worker.isSvg(path)) .svg else null;
}

pub fn loadWith(path: [:0]const u8, options: Options) !Image {
    const fd = c.open(path, c.O_RDONLY | c.O_CLOEXEC | c.O_NONBLOCK);
    if (fd < 0) return error.UnsupportedImage;
    defer _ = c.close(fd);
    var stat: c.struct_stat = undefined;
    if (c.fstat(fd, &stat) != 0 or (stat.st_mode & c.S_IFMT) != c.S_IFREG) return error.UnsupportedImage;
    if (stat.st_size <= 0) return error.UnsupportedImage;
    if (builtin.os.tag == .linux) {
        const format = workerFormat(fd, path) orelse return error.UnsupportedImage;
        const box: ?worker.Size = if (options.box) |bounds| block: {
            if (bounds.w <= 0 or bounds.h <= 0) return error.InvalidImage;
            break :block .{ .width = @intCast(bounds.w), .height = @intCast(bounds.h) };
        } else null;
        const photo = format == .jpeg or format == .heif;
        const source_limit = format.sourceLimit(box != null);
        // A PNG for a small box is reduced row by row: its size costs time, not memory.
        const budget = if (format == .png and box != null) @as(i64, @intCast(source_limit)) else if (photo) options.max_pixels_photo else options.max_pixels;
        const limit: usize = @intCast(std.math.clamp(budget, 1, source_limit));
        const result = if (box == null)
            try worker.loadFull(a, options.io, fd, format, limit)
        else
            try worker.load(options.io, fd, format, box, limit);
        if (options.meta) |meta| meta.* = .{
            .src_w = @intCast(result.header.source.width),
            .src_h = @intCast(result.header.source.height),
        };
        return .{
            .pixels = result.pixels,
            .w = @intCast(result.header.raster.width),
            .h = @intCast(result.header.raster.height),
        };
    }
    return @import("pixbuf.zig").load(fd, @intCast(stat.st_size), options);
}
/// Reuse the main decode for its filmstrip tile; no second file read or decode.
pub fn makeThumbnail(image: Image) !Image {
    const scale = @min(1, @min(240.0 / @as(f64, @floatFromInt(image.w)), 160.0 / @as(f64, @floatFromInt(image.h))));
    const w: i32 = @max(1, @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(image.w)) * scale))));
    const h: i32 = @max(1, @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(image.h)) * scale))));
    const pixels = try a.alloc(u32, @intCast(w * h));
    errdefer a.free(pixels);
    if (w == image.w and h == image.h) {
        @memcpy(pixels, image.pixels);
        return .{ .pixels = pixels, .w = w, .h = h };
    }
    const src_w: usize = @intCast(image.w);
    const src_h: usize = @intCast(image.h);
    const dst_w: usize = @intCast(w);
    const dst_h: usize = @intCast(h);
    const x_ratio = (@as(u64, @intCast(image.w)) << 16) / @as(u64, dst_w);
    const y_ratio = (@as(u64, @intCast(image.h)) << 16) / @as(u64, dst_h);

    for (0..dst_h) |dy| {
        const sy_fp = @as(u64, @intCast(dy)) * y_ratio;
        const sy0 = @min(src_h - 1, @as(usize, @intCast(sy_fp >> 16)));
        const sy1 = @min(src_h - 1, sy0 + 1);
        const y_weight: u32 = @intCast((sy_fp >> 8) & 0xff);
        const row0 = image.pixels[sy0 * src_w ..][0..src_w];
        const row1 = image.pixels[sy1 * src_w ..][0..src_w];
        const dst_row = pixels[dy * dst_w ..][0..dst_w];

        for (0..dst_w) |dx| {
            const sx_fp = @as(u64, @intCast(dx)) * x_ratio;
            const sx0 = @min(src_w - 1, @as(usize, @intCast(sx_fp >> 16)));
            const sx1 = @min(src_w - 1, sx0 + 1);
            const x_weight: u32 = @intCast((sx_fp >> 8) & 0xff);

            const p00 = row0[sx0];
            const p10 = row0[sx1];
            const p01 = row1[sx0];
            const p11 = row1[sx1];

            const top = lerpPixel(p00, p10, x_weight);
            const bot = lerpPixel(p01, p11, x_weight);
            dst_row[dx] = lerpPixel(top, bot, y_weight);
        }
    }
    return .{ .pixels = pixels, .w = w, .h = h };
}
fn lerpPixel(first: u32, second: u32, w: u32) u32 {
    const inv_w = 256 - w;
    const a_val = (((first >> 24) & 0xff) * inv_w + ((second >> 24) & 0xff) * w + 128) >> 8;
    const r = (((first >> 16) & 0xff) * inv_w + ((second >> 16) & 0xff) * w + 128) >> 8;
    const g = (((first >> 8) & 0xff) * inv_w + ((second >> 8) & 0xff) * w + 128) >> 8;
    const b = ((first & 0xff) * inv_w + (second & 0xff) * w + 128) >> 8;
    return (@as(u32, @intCast(a_val)) << 24) | (@as(u32, @intCast(r)) << 16) | (@as(u32, @intCast(g)) << 8) | @as(u32, @intCast(b));
}
