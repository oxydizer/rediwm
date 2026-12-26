//! Windows bitmaps: every BMP header since OS/2 1.x, 1 to 32 bits per pixel,
//! bit masks and run-length encoding, and the same data inside ICO files.
const std = @import("std");
const Whole = @import("photo.zig").Whole;

pub fn load(a: std.mem.Allocator, bytes: []const u8, limit: usize) !Whole {
    if (bytes.len < 18 or !std.mem.startsWith(u8, bytes, "BM")) return error.InvalidImage;
    const offset = std.mem.readInt(u32, bytes[10..14], .little);
    if (offset < 14) return error.InvalidImage;
    return decode(a, bytes[14..], offset - 14, limit);
}

/// The bitmap of an ICO entry: no file header, twice the height, and a 1-bit
/// mask after the pixels.
pub fn loadIcon(a: std.mem.Allocator, dib: []const u8, limit: usize) !Whole {
    return decode(a, dib, null, limit);
}

fn decode(a: std.mem.Allocator, dib: []const u8, pixel_offset: ?usize, limit: usize) !Whole {
    const icon = pixel_offset == null;
    if (dib.len < 4) return error.InvalidImage;
    const header_len: usize = std.mem.readInt(u32, dib[0..4], .little);
    if (header_len != 12 and (header_len < 40 or header_len > 1024)) return error.UnsupportedFormat;
    if (dib.len < header_len) return error.InvalidImage;
    const old = header_len == 12;
    const width: i64 = if (old) std.mem.readInt(u16, dib[4..6], .little) else std.mem.readInt(i32, dib[4..8], .little);
    var height: i64 = if (old) std.mem.readInt(u16, dib[6..8], .little) else std.mem.readInt(i32, dib[8..12], .little);
    const depth = std.mem.readInt(u16, if (old) dib[10..12] else dib[14..16], .little);
    const compression: u32 = if (old) 0 else std.mem.readInt(u32, dib[16..20], .little);
    const top_down = height < 0;
    if (top_down) height = -height;
    if (icon) height = @divTrunc(height, 2);
    if (width <= 0 or height <= 0) return error.InvalidImage;
    if (width > 32768 or height > 32768 or width * height > limit) return error.ImageTooLarge;
    const w: usize = @intCast(width);
    const h: usize = @intCast(height);

    var red: u32 = 0;
    var green: u32 = 0;
    var blue: u32 = 0;
    var alpha: u32 = 0;
    var tables = header_len;
    const run_length = compression == 1 or compression == 2;
    switch (compression) {
        0 => switch (depth) {
            1, 4, 8, 24 => {},
            16 => {
                red = 0x7c00;
                green = 0x03e0;
                blue = 0x001f;
            },
            32 => {
                red = 0xff0000;
                green = 0xff00;
                blue = 0xff;
                // The fourth byte is unused in a BMP and is alpha in an icon.
                if (icon) alpha = 0xff000000;
            },
            else => return error.InvalidImage,
        },
        1 => if (depth != 8) return error.InvalidImage,
        2 => if (depth != 4) return error.InvalidImage,
        3, 6 => {
            if (depth != 16 and depth != 32) return error.InvalidImage;
            // A 40-byte header has the masks after it; a longer one, inside.
            const with_alpha = if (header_len == 40) compression == 6 else header_len >= 56;
            const masks_end: usize = if (with_alpha) 56 else 52;
            if (dib.len < masks_end) return error.InvalidImage;
            tables = @max(tables, masks_end);
            red = std.mem.readInt(u32, dib[40..44], .little);
            green = std.mem.readInt(u32, dib[44..48], .little);
            blue = std.mem.readInt(u32, dib[48..52], .little);
            if (with_alpha) alpha = std.mem.readInt(u32, dib[52..56], .little);
        },
        else => return error.UnsupportedFormat, // A JPEG or PNG for printers.
    }

    var palette: [256]u32 = @splat(0xff000000);
    if (depth <= 8) {
        const all = @as(usize, 1) << @intCast(depth);
        const used: usize = if (old) 0 else std.mem.readInt(u32, dib[32..36], .little);
        const count = if (used == 0 or used > all) all else used;
        const entry_len: usize = if (old) 3 else 4;
        const end = tables + count * entry_len;
        if (end > dib.len) return error.InvalidImage;
        for (0..count) |index| {
            const entry = dib[tables + index * entry_len ..];
            palette[index] = opaquePixel(entry[2], entry[1], entry[0]);
        }
        tables = end;
    }
    const start = pixel_offset orelse tables;
    if (start > dib.len) return error.InvalidImage;
    const data = dib[start..];

    const pixels = try a.alloc(u32, w * h);
    errdefer a.free(pixels);
    if (run_length) {
        if (top_down) return error.InvalidImage;
        @memset(pixels, palette[0]);
        runLength(data, depth == 4, pixels, w, h, &palette);
        return .{ .pixels = pixels, .w = w, .h = h };
    }
    const stride = (w * depth + 31) / 32 * 4;
    if (data.len / stride < h) return error.InvalidImage;
    var any_alpha = false;
    for (0..h) |y| {
        const row = data[(if (top_down) y else h - 1 - y) * stride ..][0..stride];
        const out = pixels[y * w ..][0..w];
        switch (depth) {
            1 => for (out, 0..) |*pixel, x| {
                pixel.* = palette[(row[x / 8] >> @intCast(7 - x % 8)) & 1];
            },
            4 => for (out, 0..) |*pixel, x| {
                pixel.* = palette[if (x % 2 == 0) row[x / 2] >> 4 else row[x / 2] & 15];
            },
            8 => for (out, row[0..w]) |*pixel, index| {
                pixel.* = palette[index];
            },
            24 => for (out, 0..) |*pixel, x| {
                pixel.* = opaquePixel(row[x * 3 + 2], row[x * 3 + 1], row[x * 3]);
            },
            else => for (out, 0..) |*pixel, x| {
                const value: u32 = if (depth == 16) std.mem.readInt(u16, row[x * 2 ..][0..2], .little) else std.mem.readInt(u32, row[x * 4 ..][0..4], .little);
                const a8: u32 = if (alpha == 0) 255 else channel(value, alpha);
                any_alpha = any_alpha or a8 != 0;
                pixel.* = a8 << 24 | channel(value, red) << 16 | channel(value, green) << 8 | channel(value, blue);
            },
        }
    }
    // Many writers declare an alpha channel and leave it zero.
    const real_alpha = alpha != 0 and any_alpha;
    if (alpha != 0) for (pixels) |*pixel| {
        pixel.* = if (real_alpha) premultiply(pixel.*) else pixel.* | 0xff000000;
    };
    if (icon and !real_alpha) {
        const mask_stride = (w + 31) / 32 * 4;
        const mask = data[stride * h ..];
        // Some files leave the mask out; then the icon is opaque.
        if (mask.len / mask_stride >= h) for (0..h) |y| {
            const row = mask[(if (top_down) y else h - 1 - y) * mask_stride ..][0..mask_stride];
            for (pixels[y * w ..][0..w], 0..) |*pixel, x| {
                if ((row[x / 8] >> @intCast(7 - x % 8)) & 1 != 0) pixel.* = 0;
            }
        };
    }
    return .{ .pixels = pixels, .w = w, .h = h };
}

/// Fills what the runs cover; the rest stays as it is. Damaged data stops it.
fn runLength(data: []const u8, nibbles: bool, pixels: []u32, w: usize, h: usize, palette: *const [256]u32) void {
    var x: usize = 0;
    var y: usize = 0; // From the bottom.
    var at: usize = 0;
    while (at + 2 <= data.len and y < h) {
        const count: usize = data[at];
        const value = data[at + 1];
        at += 2;
        const row = pixels[(h - 1 - y) * w ..][0..w];
        if (count > 0) {
            for (0..count) |i| {
                if (x == w) break;
                row[x] = palette[if (!nibbles) value else if (i % 2 == 0) value >> 4 else value & 15];
                x += 1;
            }
            continue;
        }
        switch (value) {
            0 => {
                x = 0;
                y += 1;
            },
            1 => return,
            2 => {
                if (at + 2 > data.len) return;
                x = @min(w, x + data[at]);
                y += data[at + 1];
                at += 2;
            },
            else => {
                const literal: usize = value;
                const len = if (nibbles) (literal + 1) / 2 else literal;
                if (at + len > data.len) return;
                for (0..literal) |i| {
                    if (x == w) break;
                    const byte = data[at + if (nibbles) i / 2 else i];
                    row[x] = palette[if (!nibbles) byte else if (i % 2 == 0) byte >> 4 else byte & 15];
                    x += 1;
                }
                at += len + len % 2;
            },
        }
    }
}

fn opaquePixel(r: u8, g: u8, b: u8) u32 {
    return 0xff000000 | @as(u32, r) << 16 | @as(u32, g) << 8 | b;
}

fn channel(value: u32, mask: u32) u32 {
    if (mask == 0) return 0;
    const shift: u5 = @intCast(@ctz(mask));
    const max: u64 = mask >> shift;
    return @intCast((@as(u64, (value & mask) >> shift) * 255 + max / 2) / max);
}

pub fn premultiply(pixel: u32) u32 {
    const alpha = pixel >> 24;
    if (alpha == 255) return pixel;
    const r = (((pixel >> 16) & 0xff) * alpha + 127) / 255;
    const g = (((pixel >> 8) & 0xff) * alpha + 127) / 255;
    const b = ((pixel & 0xff) * alpha + 127) / 255;
    return alpha << 24 | r << 16 | g << 8 | b;
}
