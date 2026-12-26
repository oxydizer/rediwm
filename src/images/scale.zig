//! Area-averaging reduction of premultiplied ARGB32 pixels.
const std = @import("std");

/// Averages `sw`x`sh` pixels into `dw`x`dh`, neither larger than the source.
pub fn average(a: std.mem.Allocator, pixels: []const u32, sw: usize, sh: usize, dw: usize, dh: usize) ![]u32 {
    const out = try a.alloc(u32, dw * dh);
    for (0..dh) |y| {
        const y0 = (y * sh + dh - 1) / dh;
        const y1 = ((y + 1) * sh + dh - 1) / dh;
        for (0..dw) |x| {
            const x0 = (x * sw + dw - 1) / dw;
            const x1 = ((x + 1) * sw + dw - 1) / dw;
            var sum: @Vector(4, u64) = @splat(0);
            for (y0..y1) |row_index| {
                for (pixels[row_index * sw + x0 .. row_index * sw + x1]) |pixel| {
                    const channels: @Vector(4, u8) = @bitCast(pixel);
                    sum += @as(@Vector(4, u64), channels);
                }
            }
            const count: @Vector(4, u64) = @splat((x1 - x0) * (y1 - y0));
            const mean: @Vector(4, u8) = @intCast((sum + count / @as(@Vector(4, u64), @splat(2))) / count);
            out[y * dw + x] = @bitCast(mean);
        }
    }
    return out;
}
