//! Native still WebP decoding, reducing as it decodes. Animated files, and those
//! with an orientation or a profile (photo.zig reads them), are left to the caller.
const std = @import("std");

pub const Box = struct { w: i32, h: i32 };
pub const Raster = struct {
    pixels: []u32,
    w: i32,
    h: i32,
    src_w: i32,
    src_h: i32,

    pub fn deinit(self: Raster) void {
        std.heap.c_allocator.free(self.pixels);
    }
};

const Result = extern struct { pixels: ?[*]u32, w: c_int, h: c_int, src_w: c_int, src_h: c_int };
extern fn rediwm_image_webp_decode([*]const u8, usize, c_int, c_int, i64, *Result) c_int;

extern fn rediwm_image_webp_first_frame([*]const u8, usize, i64, *Result) c_int;

/// The first frame of an animation.
pub fn loadFirstFrame(bytes: []const u8, max_pixels: i64) !Raster {
    var decoded: Result = undefined;
    return switch (rediwm_image_webp_first_frame(bytes.ptr, bytes.len, max_pixels, &decoded)) {
        0 => .{
            .pixels = decoded.pixels.?[0 .. @as(usize, @intCast(decoded.w)) * @as(usize, @intCast(decoded.h))],
            .w = decoded.w,
            .h = decoded.h,
            .src_w = decoded.src_w,
            .src_h = decoded.src_h,
        },
        2, 4 => error.ImageTooLarge,
        else => error.InvalidImage,
    };
}

pub fn load(bytes: []const u8, box: ?Box, max_pixels: i64) !?Raster {
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..12], "WEBP")) return null;
    const w = if (box) |bounds| bounds.w else 0;
    const h = if (box) |bounds| bounds.h else 0;
    if (box != null and (w <= 0 or h <= 0)) return error.InvalidImage;
    var decoded: Result = undefined;
    switch (rediwm_image_webp_decode(bytes.ptr, bytes.len, w, h, max_pixels, &decoded)) {
        0 => {
            const len = @as(usize, @intCast(decoded.w)) * @as(usize, @intCast(decoded.h));
            return .{
                .pixels = decoded.pixels.?[0..len],
                .w = decoded.w,
                .h = decoded.h,
                .src_w = decoded.src_w,
                .src_h = decoded.src_h,
            };
        },
        1 => return null,
        2 => return error.ImageTooLarge,
        3 => return error.InvalidImage,
        4 => return error.OutOfMemory,
        else => unreachable,
    }
}

// Small Pillow-generated lossless fixtures; the full format matrix is in tests/raster_fixtures.py.
pub const test_still = [_]u8{
    0x52, 0x49, 0x46, 0x46, 0x2a, 0x00, 0x00, 0x00, 0x57, 0x45, 0x42, 0x50,
    0x56, 0x50, 0x38, 0x4c, 0x1e, 0x00, 0x00, 0x00, 0x2f, 0x03, 0x40, 0x00,
    0x10, 0x17, 0x30, 0x5a, 0x42, 0x82, 0x84, 0xe8, 0xff, 0xc3, 0xce, 0xb8,
    0x80, 0xa0, 0xe8, 0x39, 0xd3, 0x03, 0xec, 0x0d, 0xaf, 0x0a, 0x8b, 0xe8,
    0x7f, 0x04,
};
const test_animation = [_]u8{
    0x52, 0x49, 0x46, 0x46, 0x92, 0x00, 0x00, 0x00, 0x57, 0x45, 0x42, 0x50,
    0x56, 0x50, 0x38, 0x58, 0x0a, 0x00, 0x00, 0x00, 0x12, 0x00, 0x00, 0x00,
    0x03, 0x00, 0x00, 0x01, 0x00, 0x00, 0x41, 0x4e, 0x49, 0x4d, 0x06, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x41, 0x4e, 0x4d, 0x46,
    0x36, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03, 0x00,
    0x00, 0x01, 0x00, 0x00, 0xfa, 0x00, 0x00, 0x02, 0x56, 0x50, 0x38, 0x4c,
    0x1e, 0x00, 0x00, 0x00, 0x2f, 0x03, 0x40, 0x00, 0x10, 0x17, 0x30, 0x5a,
    0x42, 0x82, 0x84, 0xe8, 0xff, 0xc3, 0xce, 0xb8, 0x80, 0xa0, 0xe8, 0x39,
    0xd3, 0x03, 0xec, 0x0d, 0xaf, 0x0a, 0x8b, 0xe8, 0x7f, 0x04, 0x41, 0x4e,
    0x4d, 0x46, 0x28, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x03, 0x00, 0x00, 0x01, 0x00, 0x00, 0xfa, 0x00, 0x00, 0x00, 0x56, 0x50,
    0x38, 0x4c, 0x0f, 0x00, 0x00, 0x00, 0x2f, 0x03, 0x40, 0x00, 0x00, 0x07,
    0x10, 0xd1, 0xff, 0xfe, 0x07, 0x22, 0xa2, 0xff, 0x01, 0x00,
};
const test_orientation = [_]u8{
    0x52, 0x49, 0x46, 0x46, 0x5e, 0x00, 0x00, 0x00, 0x57, 0x45, 0x42, 0x50,
    0x56, 0x50, 0x38, 0x58, 0x0a, 0x00, 0x00, 0x00, 0x18, 0x00, 0x00, 0x00,
    0x03, 0x00, 0x00, 0x01, 0x00, 0x00, 0x56, 0x50, 0x38, 0x4c, 0x1e, 0x00,
    0x00, 0x00, 0x2f, 0x03, 0x40, 0x00, 0x10, 0x17, 0x30, 0x5a, 0x42, 0x82,
    0x84, 0xe8, 0xff, 0xc3, 0xce, 0xb8, 0x80, 0xa0, 0xe8, 0x39, 0xd3, 0x03,
    0xec, 0x0d, 0xaf, 0x0a, 0x8b, 0xe8, 0x7f, 0x04, 0x45, 0x58, 0x49, 0x46,
    0x1a, 0x00, 0x00, 0x00, 0x4d, 0x4d, 0x00, 0x2a, 0x00, 0x00, 0x00, 0x08,
    0x00, 0x01, 0x01, 0x12, 0x00, 0x03, 0x00, 0x00, 0x00, 0x01, 0x00, 0x06,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
};

test "still WebP preserves alpha and source dimensions, with optional bounded scaling" {
    const full = (try load(&test_still, null, 8)).?;
    defer full.deinit();
    try std.testing.expectEqual(@as(i32, 4), full.w);
    try std.testing.expectEqual(@as(i32, 2), full.h);
    try std.testing.expectEqual(@as(u32, 0x80800000), full.pixels[0]);
    try std.testing.expectEqual(@as(u32, 0), full.pixels[1]);
    try std.testing.expectEqual(@as(u32, 0xff075ae3), full.pixels[2]);

    const tile = (try load(&test_still, .{ .w = 2, .h = 3 }, 8)).?;
    defer tile.deinit();
    try std.testing.expectEqual(@as(i32, 2), tile.w);
    try std.testing.expectEqual(@as(i32, 1), tile.h);
    try std.testing.expectEqual(@as(i32, 4), tile.src_w);
    try std.testing.expectEqual(@as(i32, 2), tile.src_h);

    const small = (try load(&test_still, .{ .w = 128, .h = 128 }, 8)).?;
    defer small.deinit();
    try std.testing.expectEqual(@as(i32, 4), small.w);
    try std.testing.expectEqual(@as(i32, 2), small.h);
}

test "still WebP enforces the source pixel budget even for a scaled thumbnail" {
    try std.testing.expectError(error.ImageTooLarge, load(&test_still, .{ .w = 1, .h = 1 }, 7));
    try std.testing.expectError(error.InvalidImage, load(&test_still, .{ .w = 0, .h = 1 }, 8));
    try std.testing.expectError(error.InvalidImage, load(test_still[0..12], null, 8));
}

test "animated WebP and metadata are left to the caller, which reads the first frame" {
    try std.testing.expectEqual(null, try load(&test_animation, null, 8));
    try std.testing.expectEqual(null, try load(&test_orientation, null, 8));
    const frame = try loadFirstFrame(&test_animation, 8);
    defer frame.deinit();
    try std.testing.expectEqual(@as(u32, 0x80800000), frame.pixels[0]);
    try std.testing.expectError(error.ImageTooLarge, loadFirstFrame(&test_animation, 7));
    try std.testing.expectEqual(null, try load("not an image", null, 8));
}
