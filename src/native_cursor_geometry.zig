//! Cursor sprites have a fixed physical extent at each output scale.
//! Unlike adjacent scene rectangles, moving a sprite must not round its
//! two edges independently: that would change the image on fractional moves.
const std = @import("std");

pub const Axis = struct {
    origin: i32,
    size: i32,
};

fn number(value: i32) f64 {
    return @floatFromInt(value);
}

fn bounded(value: f64) i32 {
    return @intFromFloat(std.math.clamp(value, number(std.math.minInt(i32)), number(std.math.maxInt(i32))));
}

/// Return output-relative pixels. Snap the pointer anchor, hotspot offset and
/// image extent independently so the cursor BO key changes only with a new
/// image or output scale, not the pointer's position. The caller clips the
/// resulting rectangle against the output; keep negative origins intact.
pub fn axis(pointer: i32, output_origin: i32, logical_span: i32, pixel_span: i32, hotspot: i32, extent: i32) Axis {
    if (logical_span <= 0 or pixel_span <= 0 or extent <= 0) return .{ .origin = 0, .size = 0 };
    return axisAtDensity(pointer, output_origin, logical_span, pixel_span, hotspot, extent, number(pixel_span) / number(logical_span));
}

/// Theme images may already be authored at a different density than the
/// output. Keep the same pointer anchor but scale the sprite in its own grid.
pub fn axisAtDensity(pointer: i32, output_origin: i32, logical_span: i32, pixel_span: i32, hotspot: i32, extent: i32, image_density: f64) Axis {
    if (logical_span <= 0 or pixel_span <= 0 or extent <= 0 or !std.math.isFinite(image_density) or image_density <= 0) return .{ .origin = 0, .size = 0 };
    const output_scale = number(pixel_span) / number(logical_span);
    const anchor = @round((number(pointer) - number(output_origin)) * output_scale);
    const offset = @round(number(hotspot) * image_density);
    return .{
        .origin = bounded(anchor - offset),
        .size = @max(1, bounded(@round(number(extent) * image_density))),
    };
}

test "cropped cursor image and hotspot stay fixed across fractional pointer movement" {
    const sizes = [_]struct { pixels: i32, width: i32, height: i32, hotspot_x: i32, hotspot_y: i32 }{
        .{ .pixels = 400, .width = 31, .height = 19, .hotspot_x = 7, .hotspot_y = 3 },
        .{ .pixels = 500, .width = 39, .height = 24, .hotspot_x = 9, .hotspot_y = 4 },
        .{ .pixels = 600, .width = 47, .height = 29, .hotspot_x = 11, .hotspot_y = 5 },
        .{ .pixels = 800, .width = 62, .height = 38, .hotspot_x = 14, .hotspot_y = 6 },
    };
    for (sizes) |sample| {
        const scale = number(sample.pixels) / 400;
        // Exercise both axes, negative origins and negative clipped positions.
        for (0..433) |step| {
            const pointer: i32 = @as(i32, @intCast(step)) - 216;
            const x = axis(pointer, -200, 400, sample.pixels, 7, 31);
            const y = axis(pointer, -200, 400, sample.pixels, 3, 19);
            const pixel_anchor: i32 = @intFromFloat(@round(number(pointer + 200) * scale));
            try std.testing.expectEqual(sample.width, x.size);
            try std.testing.expectEqual(sample.height, y.size);
            try std.testing.expectEqual(pixel_anchor, x.origin + sample.hotspot_x);
            try std.testing.expectEqual(pixel_anchor, y.origin + sample.hotspot_y);
        }
    }
}

test "shared edge rounding would vary the cropped cursor allocation at 125 percent" {
    const scale: f64 = 1.25;
    const old_first = @round(31 * scale) - @round(0 * scale);
    const old_second = @round(33 * scale) - @round(2 * scale);
    try std.testing.expect(old_first != old_second);
    try std.testing.expectEqual(axis(0, 0, 400, 500, 0, 31).size, axis(2, 0, 400, 500, 0, 31).size);
}

test "clipping and actual odd output size ratios retain a fixed sprite" {
    const left = axis(-100, -100, 1537, 1920, 7, 31);
    const right = axis(1436, -100, 1537, 1920, 7, 31);
    try std.testing.expect(left.origin < 0 and left.origin + left.size > 0);
    try std.testing.expect(right.origin < 1920 and right.origin + right.size > 1920);
    try std.testing.expectEqual(left.size, right.size);
    try std.testing.expectEqual(@as(i32, 0), axis(0, 0, 0, 500, 7, 31).size);
}

test "theme density independent of output density retains the same cursor anchor" {
    for (0..433) |step| {
        const pointer: i32 = @as(i32, @intCast(step)) - 216;
        const rendered = axisAtDensity(pointer, -200, 400, 500, 14, 64, 0.625);
        const existing = axis(pointer, -200, 400, 500, 7, 32);
        try std.testing.expectEqual(existing, rendered);
    }
    try std.testing.expectEqual(@as(i32, 0), axisAtDensity(1, 0, 100, 125, 14, 64, 0).size);
}
