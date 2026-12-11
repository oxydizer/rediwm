const std = @import("std");

// PNG for wallpapers and cursor images: 8 bits per channel, truecolor with or
// without alpha, and indexed colour with an optional tRNS alpha table. No
// interlacing. Anything else is rejected rather than guessed at.

pub const Error = error{ InvalidPng, UnsupportedPng, ImageTooLarge };

pub const Image = struct {
    width: i32,
    height: i32,
    // Premultiplied 0xAARRGGBB, the layout wlroots expects for ARGB8888.
    pixels: []u32,
    has_alpha: bool,

    pub fn deinit(image: Image, allocator: std.mem.Allocator) void {
        allocator.free(image.pixels);
    }
};

const signature = [_]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n' };

pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) !Image {
    if (bytes.len < signature.len or !std.mem.eql(u8, bytes[0..signature.len], &signature))
        return error.InvalidPng;

    var width: u32 = 0;
    var height: u32 = 0;
    var channels: usize = 0;
    var indexed = false;
    var palette: [256][3]u8 = undefined;
    var palette_len: usize = 0;
    var palette_alpha: [256]u8 = @splat(255);
    var saw_trns = false;

    // The pixel data is one zlib stream cut across however many IDAT chunks the
    // encoder felt like emitting, so the pieces are stitched back together.
    var compressed: std.ArrayList(u8) = .empty;
    defer compressed.deinit(allocator);

    var offset: usize = signature.len;
    while (offset + 8 <= bytes.len) {
        const length = std.mem.readInt(u32, bytes[offset..][0..4], .big);
        const kind = bytes[offset + 4 ..][0..4];
        const body_start = offset + 8;
        const body_end = std.math.add(usize, body_start, length) catch return error.InvalidPng;
        if (body_end + 4 > bytes.len) return error.InvalidPng;
        const body = bytes[body_start..body_end];

        if (std.mem.eql(u8, kind, "IHDR")) {
            if (body.len < 13) return error.InvalidPng;
            width = std.mem.readInt(u32, body[0..4], .big);
            height = std.mem.readInt(u32, body[4..8], .big);
            if (body[8] != 8 or body[12] != 0) return error.UnsupportedPng;
            switch (body[9]) {
                2 => channels = 3,
                3 => {
                    channels = 1;
                    indexed = true;
                },
                6 => channels = 4,
                else => return error.UnsupportedPng,
            }
        } else if (std.mem.eql(u8, kind, "PLTE")) {
            if (body.len == 0 or body.len % 3 != 0 or body.len / 3 > 256) return error.InvalidPng;
            palette_len = body.len / 3;
            for (0..palette_len) |index| {
                const at = index * 3;
                palette[index] = .{ body[at], body[at + 1], body[at + 2] };
            }
        } else if (std.mem.eql(u8, kind, "tRNS")) {
            if (body.len == 0 or body.len > 256) return error.InvalidPng;
            @memcpy(palette_alpha[0..body.len], body);
            saw_trns = true;
        } else if (std.mem.eql(u8, kind, "IDAT")) {
            try compressed.appendSlice(allocator, body);
        } else if (std.mem.eql(u8, kind, "IEND")) {
            break;
        }

        offset = body_end + 4; // Past the chunk's CRC.
    }

    if (width == 0 or height == 0 or channels == 0) return error.InvalidPng;
    if (indexed and palette_len == 0) return error.InvalidPng;
    if (width > 32768 or height > 32768 or @as(u64, width) * height > 32 * 1024 * 1024) return error.ImageTooLarge;
    if (width > std.math.maxInt(i32) or height > std.math.maxInt(i32)) return error.UnsupportedPng;

    const stride = @as(usize, width) * channels;
    const pixels = try allocator.alloc(u32, @as(usize, width) * height);
    errdefer allocator.free(pixels);

    // Each scanline is filtered against the one above it, so two are kept.
    const scanlines = try allocator.alloc(u8, stride * 2);
    defer allocator.free(scanlines);
    @memset(scanlines, 0);
    var previous = scanlines[0..stride];
    var current = scanlines[stride..];

    var input: std.Io.Reader = .fixed(compressed.items);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var inflate: std.compress.flate.Decompress = .init(&input, .zlib, &window);
    const reader = &inflate.reader;

    for (0..height) |y| {
        const filter = reader.takeByte() catch return error.InvalidPng;
        reader.readSliceAll(current) catch return error.InvalidPng;
        try unfilter(filter, current, previous, channels);

        const row = pixels[y * width ..][0..width];
        for (row, 0..) |*pixel, x| {
            const sample = current[x * channels ..];
            if (indexed) {
                if (sample[0] >= palette_len) return error.InvalidPng;
                const rgb = palette[sample[0]];
                pixel.* = premultiply(rgb[0], rgb[1], rgb[2], palette_alpha[sample[0]]);
            } else if (channels == 4) {
                pixel.* = premultiply(sample[0], sample[1], sample[2], sample[3]);
            } else {
                pixel.* = 0xff00_0000 |
                    (@as(u32, sample[0]) << 16) |
                    (@as(u32, sample[1]) << 8) |
                    @as(u32, sample[2]);
            }
        }

        std.mem.swap([]u8, &previous, &current);
    }

    return .{
        .width = @intCast(width),
        .height = @intCast(height),
        .pixels = pixels,
        .has_alpha = channels == 4 or saw_trns,
    };
}

fn premultiply(r: u8, g: u8, b: u8, a: u8) u32 {
    if (a == 255) return 0xff00_0000 | (@as(u32, r) << 16) | (@as(u32, g) << 8) | @as(u32, b);
    if (a == 0) return 0;
    const alpha: u32 = a;
    const pr: u32 = (@as(u32, r) * alpha + 127) / 255;
    const pg: u32 = (@as(u32, g) * alpha + 127) / 255;
    const pb: u32 = (@as(u32, b) * alpha + 127) / 255;
    return (alpha << 24) | (pr << 16) | (pg << 8) | pb;
}

fn unfilter(filter: u8, row: []u8, previous: []const u8, bpp: usize) !void {
    switch (filter) {
        0 => {},
        1 => for (bpp..row.len) |i| {
            row[i] +%= row[i - bpp];
        },
        2 => for (row, previous) |*byte, above| {
            byte.* +%= above;
        },
        3 => for (0..row.len) |i| {
            const left: u16 = if (i >= bpp) row[i - bpp] else 0;
            row[i] +%= @intCast((left + previous[i]) / 2);
        },
        4 => for (0..row.len) |i| {
            const left: u8 = if (i >= bpp) row[i - bpp] else 0;
            const upper_left: u8 = if (i >= bpp) previous[i - bpp] else 0;
            row[i] +%= paeth(left, previous[i], upper_left);
        },
        else => return error.InvalidPng,
    }
}

fn paeth(left: u8, above: u8, upper_left: u8) u8 {
    const estimate = @as(i16, left) + @as(i16, above) - @as(i16, upper_left);
    const from_left = @abs(estimate - @as(i16, left));
    const from_above = @abs(estimate - @as(i16, above));
    const from_upper_left = @abs(estimate - @as(i16, upper_left));
    if (from_left <= from_above and from_left <= from_upper_left) return left;
    if (from_above <= from_upper_left) return above;
    return upper_left;
}
