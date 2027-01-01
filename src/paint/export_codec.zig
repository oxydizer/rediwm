//! Lossy image export. JPEG composites onto white; WebP preserves alpha.
//! The pixels are Paint's canonical premultiplied ARGB.
const std = @import("std");
const model = @import("model.zig");

pub const Format = enum { jpeg, webp };

extern fn paint_encode_jpeg(rgb: [*]const u8, width: c_uint, height: c_uint, quality: c_uint, out: *?[*]u8) usize;
extern fn paint_encode_webp(rgba: [*]const u8, width: c_uint, height: c_uint, quality: c_uint, out: *?[*]u8) usize;
extern fn paint_free_jpeg(data: [*]u8) void;
extern fn paint_free_webp(data: [*]u8) void;

fn channel(pixel: u32, shift: u5) u8 {
    return @truncate(pixel >> shift);
}

fn straight(value: u8, alpha: u8) u8 {
    if (alpha == 0) return 0;
    return @intCast((@as(u32, value) * 255 + @as(u32, alpha) / 2) / alpha);
}

fn convertPixel(format: Format, pixel: u32, dest: []u8) !void {
    const alpha = channel(pixel, 24);
    for ([_]u5{ 16, 8, 0 }, 0..) |shift, i| {
        const value = channel(pixel, shift);
        if (value > alpha) return error.InvalidPremultipliedPixel;
        dest[i] = switch (format) {
            .jpeg => value + (255 - alpha),
            .webp => straight(value, alpha),
        };
    }
    if (format == .webp) dest[3] = alpha;
}

/// Quality ranges from 1 through 100 inclusive. RGB is lossy in both formats;
/// the WebP alpha channel is lossless. The caller owns the returned bytes.
pub fn encode(allocator: std.mem.Allocator, format: Format, width: u32, height: u32, pixels: []const u32, quality: u8) ![]u8 {
    if (quality < 1 or quality > 100) return error.InvalidQuality;
    const count = try model.pixelCount(width, height);
    if (pixels.len != count) return error.InvalidPixelCount;
    const channels: usize = if (format == .jpeg) 3 else 4;
    const raw = try allocator.alloc(u8, count * channels);
    defer allocator.free(raw);
    for (pixels, 0..) |pixel, i| try convertPixel(format, pixel, raw[i * channels ..][0..channels]);

    var output: ?[*]u8 = null;
    const size = switch (format) {
        .jpeg => paint_encode_jpeg(raw.ptr, width, height, quality, &output),
        .webp => paint_encode_webp(raw.ptr, width, height, quality, &output),
    };
    const data = output orelse return error.EncodeFailed;
    defer switch (format) {
        .jpeg => paint_free_jpeg(data),
        .webp => paint_free_webp(data),
    };
    if (size == 0) return error.EncodeFailed;
    return allocator.dupe(u8, data[0..size]);
}

test "channels composite for JPEG or retain straight alpha for WebP" {
    var rgb: [3]u8 = undefined;
    var rgba: [4]u8 = undefined;
    try convertPixel(.jpeg, 0x80804000, &rgb);
    try std.testing.expectEqualSlices(u8, &.{ 255, 191, 127 }, &rgb);
    try convertPixel(.webp, 0x80804000, &rgba);
    try std.testing.expectEqualSlices(u8, &.{ 255, 128, 0, 128 }, &rgba);
    try convertPixel(.jpeg, 0, &rgb);
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 255 }, &rgb);
    try convertPixel(.webp, 0, &rgba);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, &rgba);
    try std.testing.expectError(error.InvalidPremultipliedPixel, convertPixel(.jpeg, 0x00800000, &rgb));
}

test "exports actual JPEG and WebP data" {
    const allocator = std.testing.allocator;
    const pixels = [_]u32{ 0xffff0000, 0x80804000, 0, 0xff0080ff };
    const jpeg = try encode(allocator, .jpeg, 2, 2, &pixels, 90);
    defer allocator.free(jpeg);
    try std.testing.expect(std.mem.startsWith(u8, jpeg, "\xff\xd8"));
    try std.testing.expect(std.mem.endsWith(u8, jpeg, "\xff\xd9"));
    const webp = try encode(allocator, .webp, 2, 2, &pixels, 90);
    defer allocator.free(webp);
    try std.testing.expect(std.mem.startsWith(u8, webp, "RIFF"));
    try std.testing.expectEqualStrings("WEBP", webp[8..12]);
    try std.testing.expectEqual(@as(usize, std.mem.readInt(u32, webp[4..8], .little)) + 8, webp.len);
}

test "rejects invalid inputs" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.InvalidQuality, encode(allocator, .jpeg, 1, 1, &.{0}, 0));
    try std.testing.expectError(error.InvalidQuality, encode(allocator, .webp, 1, 1, &.{0}, 101));
    try std.testing.expectError(error.InvalidPixelCount, encode(allocator, .jpeg, 2, 2, &.{0}, 80));
    try std.testing.expectError(error.InvalidPremultipliedPixel, encode(allocator, .webp, 1, 1, &.{0x00010203}, 80));
}

fn allocationFailure(allocator: std.mem.Allocator) !void {
    const pixels = [_]u32{0x80804000};
    const jpeg = try encode(allocator, .jpeg, 1, 1, &pixels, 95);
    defer allocator.free(jpeg);
    const webp = try encode(allocator, .webp, 1, 1, &pixels, 95);
    defer allocator.free(webp);
}

test "allocator failure releases scratch and native output" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationFailure, .{});
}
