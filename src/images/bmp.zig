//! Bounded Windows 24-bit BI_RGB decoding. Other BMP variants remain with the
//! host's loader. Input rows contain BGR triples and are padded to four bytes.
const std = @import("std");

pub const Box = struct { w: i32, h: i32 };
pub const Raster = struct { pixels: []u32, w: i32, h: i32, src_w: i32, src_h: i32 };

pub fn load(a: std.mem.Allocator, bytes: []const u8, box: ?Box, max_pixels: i64) !?Raster {
    if (bytes.len < 2 or !std.mem.eql(u8, bytes[0..2], "BM")) return null;
    if (bytes.len < 18) return error.InvalidImage;
    // BITMAPINFOHEADER only: leave palettes, bit masks and color profiles on
    // the compatibility path rather than silently ignoring them.
    if (std.mem.readInt(u32, bytes[14..18], .little) != 40) return null;
    if (bytes.len < 54) return error.InvalidImage;
    if (std.mem.readInt(u16, bytes[28..30], .little) != 24 or std.mem.readInt(u32, bytes[30..34], .little) != 0) return null;
    if (std.mem.readInt(u16, bytes[26..28], .little) != 1) return error.InvalidImage;

    const width = std.mem.readInt(i32, bytes[18..22], .little);
    const height = std.mem.readInt(i32, bytes[22..26], .little);
    if (width <= 0 or height == 0) return error.InvalidImage;
    const abs_height: i64 = if (height < 0) -@as(i64, height) else height;
    if (width > 32768 or abs_height > 32768 or @as(i64, width) * abs_height > @min(max_pixels, 32 << 20)) return error.ImageTooLarge;

    const sw: usize = @intCast(width);
    const sh: usize = @intCast(abs_height);
    const stride = (sw * 3 + 3) & ~@as(usize, 3);
    const offset: usize = std.mem.readInt(u32, bytes[10..14], .little);
    if (offset < 54 or offset > bytes.len or sh > (bytes.len - offset) / stride) return error.InvalidImage;
    const data = bytes[offset..][0 .. stride * sh];

    var dw = sw;
    var dh = sh;
    if (box) |bounds| {
        if (bounds.w <= 0 or bounds.h <= 0) return error.InvalidImage;
        const bw = @min(sw, @as(usize, @intCast(bounds.w)));
        const bh = @min(sh, @as(usize, @intCast(bounds.h)));
        if (bw * sh <= bh * sw) {
            dw = bw;
            dh = @max(1, (sh * dw + sw / 2) / sw);
        } else {
            dh = bh;
            dw = @max(1, (sw * dh + sh / 2) / sh);
        }
    }

    const pixels = try a.alloc(u32, dw * dh);
    const result: Raster = .{ .pixels = pixels, .w = @intCast(dw), .h = @intCast(dh), .src_w = width, .src_h = @intCast(sh) };
    if (sw == dw and sh == dh) {
        for (0..sh) |y| {
            const row = (if (height < 0) y else sh - 1 - y) * stride;
            for (pixels[y * sw ..][0..sw], 0..) |*dest, x| {
                const p = row + x * 3;
                dest.* = 0xff000000 | (@as(u32, data[p + 2]) << 16) | (@as(u32, data[p + 1]) << 8) | data[p];
            }
        }
        return result;
    }
    // Read the mapped source rows directly. Only allocate the output raster,
    // and average each source pixel once for reduced sizes.
    for (0..dh) |y| {
        const first_y = edge(y, sh, dh);
        const last_y = edge(y + 1, sh, dh);
        for (0..dw) |x| {
            const first_x = edge(x, sw, dw);
            const last_x = edge(x + 1, sw, dw);
            var r: u64 = 0;
            var g: u64 = 0;
            var b: u64 = 0;
            for (first_y..last_y) |sy| {
                const row = (if (height < 0) sy else sh - 1 - sy) * stride;
                for (first_x..last_x) |sx| {
                    const p = row + sx * 3;
                    b += data[p];
                    g += data[p + 1];
                    r += data[p + 2];
                }
            }
            const count: u64 = (last_x - first_x) * (last_y - first_y);
            pixels[y * dw + x] = 0xff000000 | (channel(r, count) << 16) | (channel(g, count) << 8) | channel(b, count);
        }
    }
    return result;
}

fn edge(index: usize, source: usize, dest: usize) usize {
    return (index * source + dest - 1) / dest;
}

fn channel(sum: u64, count: u64) u32 {
    return @intCast((sum + count / 2) / count);
}

/// A 3x2 BI_RGB image with three padding bytes per stored row.
pub fn testFixture(top_down: bool) [78]u8 {
    var bytes: [78]u8 = @splat(0);
    bytes[0..2].* = "BM".*;
    std.mem.writeInt(u32, bytes[2..6], bytes.len, .little);
    std.mem.writeInt(u32, bytes[10..14], 54, .little);
    std.mem.writeInt(u32, bytes[14..18], 40, .little);
    std.mem.writeInt(i32, bytes[18..22], 3, .little);
    std.mem.writeInt(i32, bytes[22..26], if (top_down) -2 else 2, .little);
    std.mem.writeInt(u16, bytes[26..28], 1, .little);
    std.mem.writeInt(u16, bytes[28..30], 24, .little);
    const top = [12]u8{ 0, 0, 255, 0, 255, 0, 255, 0, 0, 11, 22, 33 };
    const bottom = [12]u8{ 0, 0, 0, 255, 255, 255, 0, 255, 255, 33, 22, 11 };
    bytes[54..66].* = if (top_down) top else bottom;
    bytes[66..78].* = if (top_down) bottom else top;
    return bytes;
}

test "24-bit BMP handles padded bottom-up and top-down rows" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |top_down| {
        const bytes = testFixture(top_down);
        const full = (try load(a, &bytes, .{ .w = 8, .h = 8 }, 6)).?;
        defer a.free(full.pixels);
        try std.testing.expectEqual(@as(i32, 3), full.w);
        try std.testing.expectEqual(@as(i32, 2), full.h);
        try std.testing.expectEqualSlices(u32, &.{ 0xffff0000, 0xff00ff00, 0xff0000ff, 0xff000000, 0xffffffff, 0xffffff00 }, full.pixels);
    }
}

test "BMP thumbnail scales once, keeps source dimensions and averages the pixels" {
    const a = std.testing.allocator;
    const bytes = testFixture(false);
    const scaled = (try load(a, &bytes, .{ .w = 2, .h = 1 }, 6)).?;
    defer a.free(scaled.pixels);
    try std.testing.expectEqual(@as(i32, 3), scaled.src_w);
    try std.testing.expectEqual(@as(i32, 2), scaled.src_h);
    try std.testing.expectEqual(@as(i32, 2), scaled.w);
    try std.testing.expectEqual(@as(i32, 1), scaled.h);
    try std.testing.expectEqualSlices(u32, &.{ 0xff808040, 0xff808080 }, scaled.pixels);
}

test "BMP checks the supported header, source budget and complete padded rows" {
    const a = std.testing.allocator;
    var bytes = testFixture(false);
    try std.testing.expectEqual(null, try load(a, "PNG", null, 6));
    try std.testing.expectError(error.ImageTooLarge, load(a, &bytes, .{ .w = 1, .h = 1 }, 5));
    try std.testing.expectError(error.InvalidImage, load(a, bytes[0 .. bytes.len - 1], null, 6));
    std.mem.writeInt(u32, bytes[10..14], 53, .little);
    try std.testing.expectError(error.InvalidImage, load(a, &bytes, null, 6));
    std.mem.writeInt(u32, bytes[10..14], 54, .little);
    std.mem.writeInt(i32, bytes[22..26], std.math.minInt(i32), .little);
    try std.testing.expectError(error.ImageTooLarge, load(a, &bytes, null, 6));
}

test "other BMP variants are left for the legacy loader" {
    const a = std.testing.allocator;
    var bytes = testFixture(false);
    std.mem.writeInt(u16, bytes[28..30], 32, .little);
    try std.testing.expectEqual(null, try load(a, &bytes, null, 6));
    std.mem.writeInt(u16, bytes[28..30], 24, .little);
    std.mem.writeInt(u32, bytes[30..34], 3, .little);
    try std.testing.expectEqual(null, try load(a, &bytes, null, 6));
    std.mem.writeInt(u32, bytes[30..34], 0, .little);
    std.mem.writeInt(u32, bytes[14..18], 124, .little);
    try std.testing.expectEqual(null, try load(a, &bytes, null, 6));
}
