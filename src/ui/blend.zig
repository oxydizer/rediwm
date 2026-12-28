//! Compositing for the per-pixel painters, which keep color types of their
//! own: structs with straight (not premultiplied) f32 `r`, `g`, `b`, `a`.

const std = @import("std");

/// Pack the same rounded, clamped ARGB32 representation used by Classic's
/// scene colors, so backend-neutral CPU rasters can use it without wlroots.
pub fn argbFromStraight(rgba: [4]f32) u32 {
    const alpha = std.math.clamp(rgba[3], 0, 1);
    return argbFromPremul(.{ rgba[0] * alpha, rgba[1] * alpha, rgba[2] * alpha, alpha });
}

pub fn argbFromPremul(rgba: [4]f32) u32 {
    return (byte(rgba[3]) << 24) | (byte(rgba[0]) << 16) | (byte(rgba[1]) << 8) | byte(rgba[2]);
}

fn byte(value: f32) u32 {
    return @intFromFloat(@round(std.math.clamp(value, 0, 1) * 255.0));
}

/// The method `source.over(destination)` for such a type, straight alpha in
/// and out: `pub const over = blend.sourceOver(Color);`.
pub fn sourceOver(comptime Color: type) fn (Color, Color) Color {
    return struct {
        fn over(source: Color, destination: Color) Color {
            const alpha = source.a + destination.a * (1 - source.a);
            if (alpha == 0) return .{ .r = 0, .g = 0, .b = 0, .a = 0 };
            return .{
                .r = (source.r * source.a + destination.r * destination.a * (1 - source.a)) / alpha,
                .g = (source.g * source.a + destination.g * destination.a * (1 - source.a)) / alpha,
                .b = (source.b * source.a + destination.b * destination.a * (1 - source.a)) / alpha,
                .a = alpha,
            };
        }
    }.over;
}

/// Unpacks a premultiplied 0xAARRGGBB pixel into straight RGBA for blending.
pub fn fromPremultiplied(comptime Color: type) fn (u32) Color {
    return struct {
        fn unpack(sample: u32) Color {
            const alpha: f32 = @as(f32, @floatFromInt((sample >> 24) & 0xff)) / 255.0;
            if (alpha == 0) return .{ .r = 0, .g = 0, .b = 0, .a = 0 };
            const r: f32 = @as(f32, @floatFromInt((sample >> 16) & 0xff)) / 255.0;
            const g: f32 = @as(f32, @floatFromInt((sample >> 8) & 0xff)) / 255.0;
            const b: f32 = @as(f32, @floatFromInt(sample & 0xff)) / 255.0;
            return .{ .r = r / alpha, .g = g / alpha, .b = b / alpha, .a = alpha };
        }
    }.unpack;
}

/// The shared ARGB32 premultiplied blend primitive. Glyph SIMD batches and
/// individual painter pixels use identical channel order and rounding.
pub inline fn argbInkChannels(rgba: [4]f32) @Vector(4, f32) {
    const little = @import("builtin").cpu.arch.endian() == .little;
    return if (little) .{ rgba[2], rgba[1], rgba[0], 1 } else .{ 1, rgba[0], rgba[1], rgba[2] };
}

pub inline fn argbBlendChannels(comptime lanes: usize, ink: @Vector(lanes, f32), pixels: @Vector(lanes, u8), a: @Vector(lanes, f32)) @Vector(lanes, u8) {
    const F = @Vector(lanes, f32);
    const dst: F = @floatFromInt(pixels);
    const unit: F = @splat(255);
    const result = ink * a + (dst / unit) * (@as(F, @splat(1)) - a);
    const bounded = @max(@as(F, @splat(0)), @min(result, @as(F, @splat(1))));
    return @intFromFloat(bounded * unit + @as(F, @splat(0.5)));
}

pub inline fn blendArgb(destination: *u32, rgba: [4]f32, coverage: f32) void {
    destination.* = @bitCast(argbBlendChannels(4, argbInkChannels(rgba), @bitCast(destination.*), @splat(rgba[3] * coverage)));
}
