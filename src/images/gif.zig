//! First GIF frame on the logical canvas, without decoding later frames.
const std = @import("std");
const Raster = extern struct { pixels: ?[*]u32, w: c_int, h: c_int, src_w: c_int, src_h: c_int };
extern fn rediwm_gif_decode([*]const u8, usize, c_int, c_int, i64, *Raster) c_int;

pub const Image = struct { pixels: []u32, w: i32, h: i32, src_w: i32, src_h: i32 };
pub fn load(bytes: []const u8, box_w: i32, box_h: i32, max_pixels: i64) !?Image {
    var raster: Raster = undefined;
    return switch (rediwm_gif_decode(bytes.ptr, bytes.len, box_w, box_h, @min(max_pixels, 32 << 20), &raster)) {
        0 => .{
            .pixels = raster.pixels.?[0 .. @as(usize, @intCast(raster.w)) * @as(usize, @intCast(raster.h))],
            .w = raster.w,
            .h = raster.h,
            .src_w = raster.src_w,
            .src_h = raster.src_h,
        },
        1 => null,
        2 => error.ImageTooLarge,
        3 => error.InvalidImage,
        4 => error.OutOfMemory,
        else => unreachable,
    };
}
