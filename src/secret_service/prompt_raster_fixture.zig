//! Noninstalled synthetic mask shared by the CPU and two-head fixtures.
const std = @import("std");
const mask = @import("prompt_mask.zig");

pub const side = 64;
pub const Pixels = [side * side]u32;
pub const clean: u32 = 0xff000000;

// Use the same signed-distance primitive as compositor chrome. The
// fixture uses hard edges for exact scale-one ARGB comparisons.
pub fn draw(comptime sdf: type, pixels: []u32, visible: bool) void {
    std.debug.assert(pixels.len == side * side);
    if (!visible) return @memset(pixels, clean);
    drawMask(sdf, pixels, mask.text(4));
}

// Only the empty field and the exact checked fixture mask are renderable.
pub fn drawMask(comptime sdf: type, pixels: []u32, glyphs: []const u8) void {
    std.debug.assert(pixels.len == side * side);
    std.debug.assert(glyphs.len == 0 or std.mem.eql(u8, glyphs, mask.text(4)));
    const count = std.unicode.utf8CountCodepoints(glyphs) catch unreachable;
    for (pixels, 0..) |*pixel, index| {
        const x = @as(f32, @floatFromInt(index % side)) + 0.5;
        const y = @as(f32, @floatFromInt(index / side)) + 0.5;
        pixel.* = clean;
        if (sdf.sdRoundedBox(x, y, 4, 12, 56, 40, 6) <= 0) pixel.* = 0xffff00ff;
        if (sdf.sdRoundedBox(x, y, 8, 20, 48, 24, 3) <= 0) pixel.* = clean;
        for (0..count) |i| {
            const left: f32 = @floatFromInt(11 + 12 * i);
            if (sdf.sdRoundedBox(x, y, left, 29, 6, 6, 3) <= 0) pixel.* = 0xffffffff;
        }
    }
}

pub fn matches(pixels: *const Pixels, visible: bool) bool {
    if (!visible) return std.mem.allEqual(u32, pixels, clean);
    if (pixels[16 * side + 32] != 0xffff00ff or pixels[0] != clean) return false;
    for (0..4) |i| {
        if (pixels[32 * side + 14 + i * 12] != 0xffffffff or pixels[32 * side + 18 + i * 12] != clean) return false;
    }
    return true;
}
