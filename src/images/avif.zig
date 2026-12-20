//! Bounded still AVIF codec for the isolated image worker. Do not link it into apps.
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
extern fn rediwm_avif_decode([*]const u8, usize, c_int, c_int, i64, *Result) c_int;

pub fn load(bytes: []const u8, box: ?Box, max_pixels: i64) !?Raster {
    const w = if (box) |bounds| bounds.w else 0;
    const h = if (box) |bounds| bounds.h else 0;
    if (box != null and (w <= 0 or h <= 0)) return error.InvalidImage;
    var raster: Result = undefined;
    return switch (rediwm_avif_decode(bytes.ptr, bytes.len, w, h, max_pixels, &raster)) {
        0 => .{
            .pixels = raster.pixels.?[0 .. @as(usize, @intCast(raster.w)) * @as(usize, @intCast(raster.h))],
            .w = raster.w,
            .h = raster.h,
            .src_w = raster.src_w,
            .src_h = raster.src_h,
        },
        1 => null,
        2 => error.OutOfMemory,
        3 => error.InvalidImage,
        4 => error.ImageTooLarge,
        else => unreachable,
    };
}
