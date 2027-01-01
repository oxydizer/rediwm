//! Encode Paint's premultiplied ARGB pixels as lossless RGB or RGBA PNG.
const std = @import("std");
const model = @import("model.zig");

const signature = "\x89PNG\r\n\x1a\n";
const max_block: usize = 65535;

/// Stored DEFLATE blocks keep export self-contained. The caller owns the
/// resulting PNG bytes and is responsible for writing them to disk.
pub fn encode(a: std.mem.Allocator, width: u32, height: u32, pixels: []const u32) ![]u8 {
    const count = try model.pixelCount(width, height);
    if (pixels.len != count) return error.InvalidPixelCount;
    const has_alpha = for (pixels) |pixel| {
        if (pixel >> 24 != 255) break true;
    } else false;
    const channels: usize = if (has_alpha) 4 else 3;
    const stride = @as(usize, width) * channels + 1;
    const raw = try a.alloc(u8, stride * height);
    defer a.free(raw);
    for (0..height) |y| {
        const scanline = raw[y * stride ..][0..stride];
        scanline[0] = 0; // PNG filter method None.
        for (pixels[y * width ..][0..width], 0..) |p, x| {
            const dst = scanline[1 + x * channels ..][0..channels];
            const alpha: u8 = @truncate(p >> 24);
            dst[0] = unpremultiply(@truncate(p >> 16), alpha);
            dst[1] = unpremultiply(@truncate(p >> 8), alpha);
            dst[2] = unpremultiply(@truncate(p), alpha);
            if (has_alpha) dst[3] = alpha;
        }
    }
    const num_blocks = (raw.len + max_block - 1) / max_block;
    const compressed_len = 2 + raw.len + num_blocks * 5 + 4;
    // Signature, three chunk envelopes, IHDR payload, IDAT payload.
    const png = try a.alloc(u8, signature.len + 3 * 12 + 13 + compressed_len);
    @memcpy(png[0..signature.len], signature);

    var cursor: usize = signature.len;
    var header: [13]u8 = @splat(0);
    writeBe32(header[0..4], width);
    writeBe32(header[4..8], height);
    header[8] = 8; // Bits per channel.
    header[9] = if (has_alpha) 6 else 2; // RGBA or RGB truecolor.
    cursor += writeChunk(png[cursor..], "IHDR", &header);

    const zlib = png[cursor + 8 ..][0..compressed_len];
    zlib[0] = 0x78; // DEFLATE, 32 KiB window.
    zlib[1] = 0x01; // Fastest level; zlib header check bits.
    var raw_pos: usize = 0;
    var dst: usize = 2;
    while (raw_pos < raw.len) {
        const len: usize = @min(max_block, raw.len - raw_pos);
        const block_len: u16 = @intCast(len);
        const inverse = ~block_len;
        zlib[dst] = if (raw_pos + len == raw.len) 1 else 0; // BFINAL, BTYPE=stored.
        zlib[dst + 1] = @truncate(block_len);
        zlib[dst + 2] = @truncate(block_len >> 8);
        zlib[dst + 3] = @truncate(inverse);
        zlib[dst + 4] = @truncate(inverse >> 8);
        @memcpy(zlib[dst + 5 ..][0..len], raw[raw_pos..][0..len]);
        dst += 5 + len;
        raw_pos += len;
    }
    writeBe32(zlib[dst..][0..4], adler32(raw));
    cursor += finishChunk(png[cursor..], "IDAT", compressed_len);
    cursor += writeChunk(png[cursor..], "IEND", &.{});
    std.debug.assert(cursor == png.len);
    return png;
}

/// PNG stores straight color channels, never premultiplied channels. Round to
/// nearest so multiplying the exported color by alpha recovers each original
/// canonical premultiplied byte. Zero alpha has no defined color; write black.
fn unpremultiply(channel: u8, alpha: u8) u8 {
    if (alpha == 0) return 0;
    if (alpha == 255) return channel;
    const value = (@as(u32, channel) * 255 + @as(u32, alpha) / 2) / alpha;
    return @intCast(@min(value, 255));
}

fn writeBe32(out: []u8, value: u32) void {
    out[0] = @truncate(value >> 24);
    out[1] = @truncate(value >> 16);
    out[2] = @truncate(value >> 8);
    out[3] = @truncate(value);
}

fn writeChunk(out: []u8, kind: *const [4]u8, data: []const u8) usize {
    @memcpy(out[8..][0..data.len], data);
    return finishChunk(out, kind, data.len);
}

fn finishChunk(out: []u8, kind: *const [4]u8, len: usize) usize {
    writeBe32(out[0..4], @intCast(len));
    @memcpy(out[4..8], kind);
    const check = std.hash.Crc32.hash(out[4 .. 8 + len]);
    writeBe32(out[8 + len ..][0..4], check);
    return len + 12;
}

fn adler32(bytes: []const u8) u32 {
    const mod = 65521;
    var s1: u32 = 1;
    var s2: u32 = 0;
    // At most 5552 bytes per run keeps both accumulators within u32.
    var start: usize = 0;
    while (start < bytes.len) {
        const end = @min(start + 5552, bytes.len);
        for (bytes[start..end]) |b| {
            s1 += b;
            s2 += s1;
        }
        s1 %= mod;
        s2 %= mod;
        start = end;
    }
    return (s2 << 16) | s1;
}

test "one ARGB pixel matches a complete PNG reference" {
    const t = std.testing;
    const png = try encode(t.allocator, 1, 1, &.{0xff123456});
    defer t.allocator.free(png);
    const reference = signature ++
        "\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90\x77\x53\xde" ++
        "\x00\x00\x00\x0fIDAT\x78\x01\x01\x04\x00\xfb\xff\x00\x12\x34\x56\x00\xf8\x00\x9d\xf8\xd7\x64\x8c" ++
        "\x00\x00\x00\x00IEND\xae\x42\x60\x82";
    try t.expectEqualSlices(u8, reference, png);
    try t.expectError(error.InvalidPixelCount, encode(t.allocator, 1, 1, &.{}));
}

test "larger exports split into multiple stored blocks" {
    const t = std.testing;
    const width = 400;
    const height = 100;
    const pixels = try t.allocator.alloc(u32, width * height);
    defer t.allocator.free(pixels);
    @memset(pixels, 0xff000000);
    const png = try encode(t.allocator, width, height, pixels);
    defer t.allocator.free(png);
    const first = 8 + 25 + 8 + 2; // After signature, IHDR, IDAT header and zlib header.
    try t.expectEqualSlices(u8, &.{ 0, 0xff, 0xff, 0, 0 }, png[first..][0..5]);
    const last = first + 5 + max_block;
    const remaining: u16 = (width * 3 + 1) * height - max_block;
    const complement = ~remaining;
    try t.expectEqualSlices(u8, &.{ 1, @truncate(remaining), @truncate(remaining >> 8), @truncate(complement), @truncate(complement >> 8) }, png[last..][0..5]);
}

test "transparent and partially transparent pixels use straight RGBA" {
    const t = std.testing;
    const png = try encode(t.allocator, 4, 1, &.{ 0x00123456, 0x80804001, 0x01000100, 0xff123456 });
    defer t.allocator.free(png);
    try t.expectEqual(@as(u8, 6), png[25]); // IHDR color type.
    const first = 8 + 25 + 8 + 2; // Stored block after the zlib header.
    try t.expectEqualSlices(u8, &.{ 1, 17, 0, 238, 255 }, png[first..][0..5]);
    try t.expectEqualSlices(u8, &.{
        0, // Filter.
        0,
        0,
        0,
        0,
        255,
        128,
        2,
        128,
        0,
        255,
        0,
        1,
        0x12,
        0x34,
        0x56,
        255,
    }, png[first + 5 ..][0..17]);
}

test "all canonical premultiplied bytes survive straight alpha conversion" {
    for (0..256) |alpha| {
        for (0..alpha + 1) |channel| {
            const straight = unpremultiply(@intCast(channel), @intCast(alpha));
            const roundtrip = (@as(u32, straight) * @as(u32, @intCast(alpha)) + 127) / 255;
            try std.testing.expectEqual(channel, roundtrip);
        }
    }
}
