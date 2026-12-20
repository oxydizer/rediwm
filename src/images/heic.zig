//! Native HEVC still decoding. The C adapter allocates final ARGB pixels with
//! malloc; the existing image loader releases them with std.heap.c_allocator.
const Raw = extern struct {
    pixels: [*]u32,
    w: c_int,
    h: c_int,
    src_w: c_int,
    src_h: c_int,
};

extern fn rediwm_heic_enabled() c_int;
extern fn rediwm_heic_decode([*]const u8, usize, i64, c_int, c_int, *Raw) c_int;

pub const Image = struct {
    pixels: []u32,
    w: i32,
    h: i32,
    src_w: i32,
    src_h: i32,
};

pub fn decode(bytes: []const u8, max_pixels: i64, box_w: i32, box_h: i32) !?Image {
    var raw: Raw = undefined;
    return switch (rediwm_heic_decode(bytes.ptr, bytes.len, max_pixels, box_w, box_h, &raw)) {
        0 => null,
        1 => .{
            .pixels = raw.pixels[0..@intCast(@as(i64, raw.w) * raw.h)],
            .w = raw.w,
            .h = raw.h,
            .src_w = raw.src_w,
            .src_h = raw.src_h,
        },
        else => error.ImageTooLarge,
    };
}

test "native HEIC does not claim AVIF, generic HEIF or malformed input" {
    const std = @import("std");
    if (rediwm_heic_enabled() == 0) return error.SkipZigTest;
    for ([_][]const u8{
        "not an image",
        "\x00\x00\x00\x14ftypavif\x00\x00\x00\x00heic",
        "\x00\x00\x00\x14ftypmif1\x00\x00\x00\x00mif1",
        "\x00\x00\x00\x14ftypheic\x00\x00\x00\x00heic",
    }) |bytes| try std.testing.expect((try decode(bytes, 4096, 8, 8)) == null);
}

test "native HEIC decodes the oriented primary with alpha and a bounded thumbnail" {
    const std = @import("std");
    if (rediwm_heic_enabled() == 0) return error.SkipZigTest;
    // Synthetic red/blue 32x48 HEVC still with a half-transparent left side;
    // both the color and opacity items have a 90-degree CCW rotation.
    const bytes = @embedFile("heic_rotated_alpha.heic");
    for ([_]struct { box: i32, w: i32, h: i32 }{
        .{ .box = 0, .w = 48, .h = 32 },
        .{ .box = 12, .w = 12, .h = 8 },
    }) |case| {
        const image = (try decode(bytes, 4096, case.box, case.box)) orelse return error.ExpectedHeicImage;
        defer std.heap.c_allocator.free(image.pixels);
        try std.testing.expectEqual(@as(i32, 48), image.src_w);
        try std.testing.expectEqual(@as(i32, 32), image.src_h);
        try std.testing.expectEqual(case.w, image.w);
        try std.testing.expectEqual(case.h, image.h);

        const w: usize = @intCast(image.w);
        const h: usize = @intCast(image.h);
        const top_red = image.pixels[0];
        const bottom_blue = image.pixels[w * h - 1];
        try std.testing.expectEqual(@as(u32, 255), top_red >> 24);
        try std.testing.expectEqual(@as(u32, 128), bottom_blue >> 24);
        try std.testing.expectApproxEqAbs(@as(f32, 224), @as(f32, @floatFromInt((top_red >> 16) & 255)), 8);
        try std.testing.expectApproxEqAbs(@as(f32, 112), @as(f32, @floatFromInt(bottom_blue & 255)), 8);
    }
    // Even when a thumbnail would fit, source dimensions count against the budget.
    const over_budget = decode(bytes, 512, 12, 12) catch |err| {
        try std.testing.expectEqual(error.ImageTooLarge, err);
        return;
    };
    try std.testing.expect(over_budget == null);
}
