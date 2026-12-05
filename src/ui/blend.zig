//! Compositing for the per-pixel painters, which keep colour types of their
//! own: structs with straight (not premultiplied) f32 `r`, `g`, `b`, `a`.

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
