const std = @import("std");

// Every PNG kind, for icons, avatars, cursor images and bundled wallpapers. These
// files are read inside the compositor, so nothing here is C. Color profiles are
// ignored; the isolated image worker handles them for photos.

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
    return decodeLimited(allocator, bytes, 32 * 1024 * 1024);
}

/// Refuses a larger picture before it allocates any pixels.
pub fn decodeLimited(allocator: std.mem.Allocator, bytes: []const u8, max_pixels: usize) !Image {
    if (bytes.len < signature.len or !std.mem.eql(u8, bytes[0..signature.len], &signature))
        return error.InvalidPng;

    var width: u32 = 0;
    var height: u32 = 0;
    var format: ?Format = null;
    var interlaced = false;
    // Entries a file leaves out are black, as in libpng.
    var palette: [256]u32 = @splat(0xff00_0000);
    var has_palette = false;
    var transparency: []const u8 = &.{};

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
            format = try Format.init(body[9], body[8]);
            interlaced = switch (body[12]) {
                0 => false,
                1 => true,
                else => return error.UnsupportedPng,
            };
        } else if (std.mem.eql(u8, kind, "PLTE")) {
            if (body.len == 0 or body.len % 3 != 0 or body.len / 3 > 256) return error.InvalidPng;
            for (palette[0 .. body.len / 3], 0..) |*entry, index| {
                const rgb = body[index * 3 ..][0..3];
                entry.* = premultiply(rgb[0], rgb[1], rgb[2], 255);
            }
            has_palette = true;
        } else if (std.mem.eql(u8, kind, "tRNS")) {
            transparency = body;
        } else if (std.mem.eql(u8, kind, "IDAT")) {
            try compressed.appendSlice(allocator, body);
        } else if (std.mem.eql(u8, kind, "IEND")) {
            break;
        }

        offset = body_end + 4; // Past the chunk's CRC.
    }

    const kind = format orelse return error.InvalidPng;
    if (width == 0 or height == 0) return error.InvalidPng;
    if (width > 32768 or height > 32768 or @as(u64, width) * height > max_pixels) return error.ImageTooLarge;

    var key: ?[3]u16 = null;
    var has_alpha = kind.color == .rgba or kind.color == .gray_alpha;
    switch (kind.color) {
        .indexed => {
            if (!has_palette or transparency.len > 256) return error.InvalidPng;
            for (transparency, palette[0..transparency.len]) |alpha, *entry| {
                const rgb = entry.*;
                entry.* = premultiply(@truncate(rgb >> 16), @truncate(rgb >> 8), @truncate(rgb), alpha);
            }
            has_alpha = transparency.len > 0;
        },
        .gray => if (transparency.len >= 2) {
            key = @splat(std.mem.readInt(u16, transparency[0..2], .big));
        },
        .rgb => if (transparency.len >= 6) {
            var color: [3]u16 = undefined;
            for (&color, 0..) |*value, index| value.* = std.mem.readInt(u16, transparency[index * 2 ..][0..2], .big);
            key = color;
        },
        .gray_alpha, .rgba => {},
    }
    const row_format: Row = .{ .format = kind, .palette = &palette, .key = key };

    const pixels = try allocator.alloc(u32, @as(usize, width) * height);
    errdefer allocator.free(pixels);

    // Each scanline is filtered against the one above it, so two are kept.
    const scanlines = try allocator.alloc(u8, kind.rowBytes(width) * 2);
    defer allocator.free(scanlines);

    var input: std.Io.Reader = .fixed(compressed.items);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var inflate: std.compress.flate.Decompress = .init(&input, .zlib, &window);
    const reader = &inflate.reader;

    for (passes(interlaced)) |pass| {
        // A pass with no pixels has no bytes either, not even filter types.
        if (width <= pass.x or height <= pass.y) continue;
        const columns = std.math.divCeil(u32, width - pass.x, pass.dx) catch unreachable;
        const stride = kind.rowBytes(columns);
        var previous = scanlines[0..stride];
        var current = scanlines[stride..][0..stride];
        @memset(previous, 0);

        var y: usize = pass.y;
        while (y < height) : (y += pass.dy) {
            const filter = reader.takeByte() catch return error.InvalidPng;
            reader.readSliceAll(current) catch return error.InvalidPng;
            try unfilter(filter, current, previous, kind.filterDistance());
            const row = pixels[y * width ..][0..width];
            if (interlaced) row_format.put(current, row[pass.x..], pass.dx) else row_format.put(current, row, 1);
            std.mem.swap([]u8, &previous, &current);
        }
    }

    return .{
        .width = @intCast(width),
        .height = @intCast(height),
        .pixels = pixels,
        .has_alpha = has_alpha or key != null,
    };
}

const Pass = struct { x: u32 = 0, y: u32 = 0, dx: u32 = 1, dy: u32 = 1 };
const adam7 = [_]Pass{
    .{ .dx = 8, .dy = 8 },
    .{ .x = 4, .dx = 8, .dy = 8 },
    .{ .y = 4, .dx = 4, .dy = 8 },
    .{ .x = 2, .dx = 4, .dy = 4 },
    .{ .y = 2, .dx = 2, .dy = 4 },
    .{ .x = 1, .dx = 2, .dy = 2 },
    .{ .y = 1, .dy = 2 },
};

fn passes(interlaced: bool) []const Pass {
    return if (interlaced) &adam7 else &.{.{}};
}

const Format = struct {
    color: enum { gray, rgb, indexed, gray_alpha, rgba },
    /// Bits per sample.
    depth: u8,

    fn init(color: u8, depth: u8) Error!Format {
        const valid = switch (color) {
            0 => depth == 1 or depth == 2 or depth == 4 or depth == 8 or depth == 16,
            3 => depth == 1 or depth == 2 or depth == 4 or depth == 8,
            2, 4, 6 => depth == 8 or depth == 16,
            else => false,
        };
        if (!valid) return error.InvalidPng;
        return .{ .depth = depth, .color = switch (color) {
            0 => .gray,
            2 => .rgb,
            3 => .indexed,
            4 => .gray_alpha,
            else => .rgba,
        } };
    }

    fn samples(self: Format) usize {
        return switch (self.color) {
            .gray, .indexed => 1,
            .gray_alpha => 2,
            .rgb => 3,
            .rgba => 4,
        };
    }

    fn rowBytes(self: Format, columns: usize) usize {
        return (columns * self.samples() * self.depth + 7) / 8;
    }

    /// How far back a filter looks: a whole pixel, or a byte when pixels share one.
    fn filterDistance(self: Format) usize {
        return @max(1, self.samples() * self.depth / 8);
    }
};

/// Turns unfiltered scanlines into pixels.
const Row = struct {
    format: Format,
    palette: *const [256]u32,
    /// The one color that is transparent, in the file's own depth.
    key: ?[3]u16,

    /// Writes every `step`th pixel of `out`.
    fn put(self: Row, line: []const u8, out: []u32, step: usize) void {
        var x: usize = 0;
        var i: usize = 0;
        // The common kinds first, without a decision for each pixel.
        if (self.format.depth == 8 and self.key == null) switch (self.format.color) {
            .rgb => while (x < out.len) : ({
                x += step;
                i += 3;
            }) {
                const rgb = line[i..][0..3];
                out[x] = premultiply(rgb[0], rgb[1], rgb[2], 255);
            },
            .rgba => while (x < out.len) : ({
                x += step;
                i += 4;
            }) {
                const rgba = line[i..][0..4];
                out[x] = premultiply(rgba[0], rgba[1], rgba[2], rgba[3]);
            },
            .indexed => while (x < out.len) : ({
                x += step;
                i += 1;
            }) {
                out[x] = self.palette[line[i]];
            },
            else => {},
        };
        while (x < out.len) : ({
            x += step;
            i += 1;
        }) out[x] = self.pixel(line, i);
    }

    fn pixel(self: Row, line: []const u8, index: usize) u32 {
        const first = index * self.format.samples();
        const value = self.sample(line, first);
        switch (self.format.color) {
            .indexed => return self.palette[value],
            .gray, .gray_alpha => {
                if (self.key) |key| if (value == key[0]) return 0;
                const gray = self.byte(value);
                const alpha = if (self.format.color == .gray_alpha) self.byte(self.sample(line, first + 1)) else 255;
                return premultiply(gray, gray, gray, alpha);
            },
            .rgb, .rgba => {
                const g = self.sample(line, first + 1);
                const b = self.sample(line, first + 2);
                if (self.key) |key| if (value == key[0] and g == key[1] and b == key[2]) return 0;
                const alpha = if (self.format.color == .rgba) self.byte(self.sample(line, first + 3)) else 255;
                return premultiply(self.byte(value), self.byte(g), self.byte(b), alpha);
            },
        }
    }

    fn sample(self: Row, line: []const u8, index: usize) u16 {
        return switch (self.format.depth) {
            16 => std.mem.readInt(u16, line[index * 2 ..][0..2], .big),
            8 => line[index],
            // Small samples fill a byte from its high end.
            else => |depth| block: {
                const bit = index * depth;
                const shift: u3 = @intCast(8 - depth - bit % 8);
                break :block (line[bit / 8] >> shift) & (@as(u8, 0xff) >> @intCast(8 - depth));
            },
        };
    }

    fn byte(self: Row, value: u16) u8 {
        return switch (self.format.depth) {
            16 => @intCast((@as(u32, value) * 255 + 32895) >> 16),
            8 => @intCast(value),
            // 1, 2 and 4 bits: the largest value becomes 255.
            else => |depth| @intCast(value * (255 / ((@as(u16, 1) << @intCast(depth)) - 1))),
        };
    }
};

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

test "every PNG kind decodes, plain and interlaced" {
    const cases = [_]struct { color: u8, depth: u8, trns: []const u8 = "" }{
        .{ .color = 0, .depth = 1 },  .{ .color = 0, .depth = 2, .trns = "\x00\x01" },
        .{ .color = 0, .depth = 4 },  .{ .color = 0, .depth = 8, .trns = "\x00\x15" },
        .{ .color = 0, .depth = 16 }, .{ .color = 2, .depth = 8, .trns = "\x00\x15\x00\x16\x00\x17" },
        .{ .color = 2, .depth = 16 }, .{ .color = 2, .depth = 8 },
        .{ .color = 3, .depth = 1 },  .{ .color = 3, .depth = 2, .trns = "\x00\x80" },
        .{ .color = 3, .depth = 4 },  .{ .color = 3, .depth = 8, .trns = "\x10\x20\x30" },
        .{ .color = 4, .depth = 8 },  .{ .color = 4, .depth = 16 },
        .{ .color = 6, .depth = 8 },  .{ .color = 6, .depth = 16 },
    };
    const a = std.testing.allocator;
    // 1 to 9 on a side: some interlacing passes are empty, and rows end mid-byte.
    for (cases) |case| for (1..10) |size| {
        const w: u32 = @intCast(size);
        const h: u32 = @intCast(10 - size);
        const format = try Format.init(case.color, case.depth);
        var expected: [81]u32 = undefined;
        for ([_]bool{ false, true }) |interlaced| {
            const bytes = try testPng(a, format, case.color, w, h, interlaced, case.trns);
            defer a.free(bytes);
            const image = try decode(a, bytes);
            defer image.deinit(a);
            try std.testing.expectEqual(@as(i32, @intCast(w)), image.width);
            if (interlaced) {
                try std.testing.expectEqualSlices(u32, expected[0 .. w * h], image.pixels);
            } else @memcpy(expected[0 .. w * h], image.pixels);
            // Cut anywhere, a file is refused or has lost only its end chunk.
            for (0..bytes.len) |len| {
                const cut = decode(a, bytes[0..len]) catch continue;
                cut.deinit(a);
                try std.testing.expect(len >= bytes.len - 12);
            }
        }
    };
}

test "small and deep PNG samples scale to the full range, and keys are transparent" {
    const palette: [256]u32 = @splat(0);
    var row: Row = .{ .format = try Format.init(0, 2), .palette = &palette, .key = null };
    try std.testing.expectEqual(@as(u32, 0xff000000), row.pixel(&.{0b00_01_10_11}, 0));
    try std.testing.expectEqual(@as(u32, 0xff555555), row.pixel(&.{0b00_01_10_11}, 1));
    try std.testing.expectEqual(@as(u32, 0xffffffff), row.pixel(&.{0b00_01_10_11}, 3));
    row.key = @splat(1);
    try std.testing.expectEqual(@as(u32, 0), row.pixel(&.{0b00_01_10_11}, 1));
    row = .{ .format = try Format.init(2, 16), .palette = &palette, .key = .{ 0xffff, 0x8000, 1 } };
    try std.testing.expectEqual(@as(u32, 0), row.pixel("\xff\xff\x80\x00\x00\x01", 0));
    try std.testing.expectEqual(@as(u32, 0xffff8000), row.pixel("\xff\xff\x80\x00\x00\x02", 0));
    try std.testing.expectError(error.InvalidPng, Format.init(2, 4));
}

/// A PNG whose sample at (x, y) depends only on the place, in stored blocks.
fn testPng(a: std.mem.Allocator, format: Format, color: u8, w: u32, h: u32, interlaced: bool, trns: []const u8) ![]u8 {
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(a);
    for (passes(interlaced)) |pass| {
        if (w <= pass.x or h <= pass.y) continue;
        var y = pass.y;
        while (y < h) : (y += pass.dy) {
            try raw.append(a, 0);
            const start = raw.items.len;
            try raw.appendNTimes(a, 0, format.rowBytes(try std.math.divCeil(u32, w - pass.x, pass.dx)));
            var bit: usize = 0;
            var x = pass.x;
            while (x < w) : (x += pass.dx) for (0..format.samples()) |channel| {
                const value: u16 = @truncate(x * 7 + y * 7 + channel * 257 + 0x15);
                for (0..format.depth) |n| {
                    const set = (value >> @intCast(format.depth - 1 - n)) & 1;
                    raw.items[start + bit / 8] |= @as(u8, @intCast(set)) << @intCast(7 - bit % 8);
                    bit += 1;
                }
            };
        }
    }
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(a);
    const len: u16 = @intCast(raw.items.len);
    try stream.appendSlice(a, &.{ 0x78, 0x01, 0x01 });
    try stream.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, len)));
    try stream.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, ~len)));
    try stream.appendSlice(a, raw.items);
    try stream.appendSlice(a, &std.mem.toBytes(std.mem.nativeToBig(u32, std.hash.Adler32.hash(raw.items))));

    var header: [13]u8 = @splat(0);
    std.mem.writeInt(u32, header[0..4], w, .big);
    std.mem.writeInt(u32, header[4..8], h, .big);
    header[8] = format.depth;
    header[9] = color;
    header[12] = @intFromBool(interlaced);
    var file: std.ArrayList(u8) = .empty;
    errdefer file.deinit(a);
    try file.appendSlice(a, &signature);
    const colors = "\x01\x02\x03\x40\x50\x60\xff\x00\x80\x90\xa0\xb0";
    for ([_]struct { *const [4]u8, []const u8 }{
        .{ "IHDR", &header }, .{ "PLTE", colors }, .{ "tRNS", trns }, .{ "IDAT", stream.items }, .{ "IEND", "" },
    }) |chunk| {
        try file.appendSlice(a, &std.mem.toBytes(std.mem.nativeToBig(u32, @intCast(chunk[1].len))));
        try file.appendSlice(a, chunk[0]);
        try file.appendSlice(a, chunk[1]);
        try file.appendSlice(a, "\x00\x00\x00\x00"); // Checksums are not read.
    }
    return file.toOwnedSlice(a);
}
