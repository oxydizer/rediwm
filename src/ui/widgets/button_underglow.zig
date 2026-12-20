//! Stationary light at the foot of a shared control. The host's renderer
//! supplies clipping, palette, and device scale. Nothing owns a timer.
const std = @import("std");
const theme = @import("../theme.zig");
const paint_mod = @import("../paint.zig");
const Renderer = paint_mod.Renderer;
const Rect = paint_mod.ClipRect;

/// Logical pixels outside the control; also used for retained paint damage.
pub const reach: f32 = 8;
const inner_reach: f32 = 3;

fn taper(value: f32) f32 {
    const t = std.math.clamp(value, 0, 1);
    return t * t * (3 - 2 * t);
}

fn profile(distance: f32) f32 {
    if (distance < 0) return 0.52 * taper(1 + distance / inner_reach);
    const core = taper(1 - distance / 2.25);
    const bloom = taper(1 - distance / reach);
    return 0.34 * core + 0.49 * bloom;
}

fn color(palette: *const theme.Theme, style: theme.ButtonUnderglowStyle, t: f32) [4]f32 {
    return switch (style) {
        .theme_accent => palette.accent,
        .warm => palette.button_underglow_warm,
        .cool => palette.button_underglow_cool,
        .soft_white => palette.button_underglow_white,
        .rainbow => blk: {
            const stops = [_][4]f32{ palette.danger, palette.button_underglow_warm, palette.button_underglow_green, palette.button_underglow_cool, palette.button_underglow_violet };
            const index = std.math.clamp(t, 0, 1) * @as(f32, @floatFromInt(stops.len - 1));
            const before: usize = @intFromFloat(index);
            const after = @min(before + 1, stops.len - 1);
            break :blk paint_mod.lerp4(stops[before], stops[after], index - @as(f32, @floatFromInt(before)));
        },
    };
}

pub const Interaction = struct {
    disabled: bool = false,
    hovered: bool = false,
    pressed: bool = false,
    focused: bool = false,
};

pub fn paintInteractive(renderer: *Renderer, box: Rect, radius: f32, palette: *const theme.Theme, state: Interaction) void {
    const preference = theme.button_underglow;
    if (!preference.enabled or state.disabled or
        !(state.hovered or state.pressed or (state.focused and renderer.keyboard_focus_active))) return;
    const strength: f32 = if (state.pressed) 0.72 else if (state.hovered) 1 else 0.8;
    paint(renderer, box, radius, palette, preference.style, strength);
}

pub fn paint(renderer: *Renderer, box: Rect, radius: f32, palette: *const theme.Theme, style: theme.ButtonUnderglowStyle, strength: f32) void {
    if (strength <= 0 or box.w <= 0 or box.h <= 0 or renderer.scale <= 0) return;
    const inset = @min(inner_reach, box.h);
    const bottom = box.y + box.h;
    const scale = renderer.scale;
    // Sample only the small lit band and respect both the scroll viewport
    // and partial damage. The inner strip also works in tight Cairo layers.
    const band: Rect = .{ .x = box.x, .y = bottom - inset, .w = box.w, .h = inset + reach };
    const visible = if (renderer.effectiveClip()) |clip| paint_mod.intersectClip(band, clip) else band;
    if (visible.w <= 0 or visible.h <= 0) return;
    const x0: i32 = @intFromFloat(@floor(@max(0, visible.x * scale)));
    const y0: i32 = @intFromFloat(@floor(@max(0, visible.y * scale)));
    const x1: i32 = @intFromFloat(@ceil(@min(@as(f32, @floatFromInt(renderer.width)), (visible.x + visible.w) * scale)));
    const y1: i32 = @intFromFloat(@ceil(@min(@as(f32, @floatFromInt(renderer.height)), (visible.y + visible.h) * scale)));
    if (x1 <= x0 or y1 <= y0) return;

    const peak = box.x + box.w * 0.5;
    const radius_px = @min(radius, @min(box.w, box.h) * 0.5) * scale;
    renderer.clean = false;
    var col = x0;
    while (col < x1) : (col += 1) {
        const cx = @as(f32, @floatFromInt(col)) + 0.5;
        const x = cx / scale;
        if (x < visible.x or x >= visible.x + visible.w) continue;
        const t = (x - box.x) / box.w;
        const taper_x = taper((1 - @abs(x - peak) / (box.w * 0.5)) * 1.3);
        if (taper_x <= 0) continue;
        const tone = color(palette, style, t);
        const tint = paint_mod.toColor(tone);
        if (tint.a <= 0) continue;
        // A primary button may already be filled with the exact accent.
        // Brighten only the inner rim so it remains visible in a tight layer.
        var rim_tone = paint_mod.lerp4(tone, palette.button_underglow_white, 0.45 * palette.button_underglow_white[3]);
        rim_tone[3] = tone[3];
        const rim_tint = paint_mod.toColor(rim_tone);
        var row = y0;
        while (row < y1) : (row += 1) {
            const cy = @as(f32, @floatFromInt(row)) + 0.5;
            const y = cy / scale;
            if (y < visible.y or y >= visible.y + visible.h) continue;
            const distance = y - bottom;
            var alpha = profile(distance) * taper_x * strength;
            if (distance < 0) {
                // Do not fill the transparent corners of rounded buttons.
                alpha *= paint_mod.sdf.coverage(paint_mod.sdf.sdRoundedBox(cx, cy, box.x * scale, box.y * scale, box.w * scale, box.h * scale, radius_px));
            }
            const ink = if (distance < 0) rim_tint else tint;
            paint_mod.blendPixel(&renderer.pixels[@intCast(row * renderer.width + col)], ink, alpha);
        }
    }
}

test "the lower rim has a bright core and quiet outer falloff" {
    try std.testing.expect(profile(0) > profile(1));
    try std.testing.expect(profile(1) > profile(4));
    try std.testing.expect(profile(4) > profile(7));
    try std.testing.expectEqual(@as(f32, 0), profile(reach));
    try std.testing.expectEqual(@as(f32, 0), profile(-inner_reach));
}

test "style follows the palette, and rainbow is a stationary ramp" {
    var pal: theme.Theme = .{};
    pal.accent = .{ 0.3, 0.4, 0.5, 0.75 };
    try std.testing.expectEqual(pal.accent, color(&pal, .theme_accent, 0.5));
    try std.testing.expectEqual(pal.button_underglow_white, color(&pal, .soft_white, 0.5));
    try std.testing.expectEqual(pal.button_underglow_warm, color(&pal, .warm, 0.5));
    try std.testing.expectEqual(pal.button_underglow_cool, color(&pal, .cool, 0.5));
    try std.testing.expectEqual(pal.danger, color(&pal, .rainbow, 0));
    try std.testing.expectEqual(pal.button_underglow_green, color(&pal, .rainbow, 0.5));
    try std.testing.expectEqual(pal.button_underglow_violet, color(&pal, .rainbow, 1));
}

test "raster paints the lower edge at fractional scale without crossing its clip" {
    var pixels: [100 * 70]u32 = @splat(0);
    var renderer = Renderer.init(&pixels, 100, 70, 1.25);
    renderer.damage_clip = .{ .x = 16, .y = 1, .w = 32, .h = 35 };
    const box: Rect = .{ .x = 8, .y = 6, .w = 56, .h = 24 };
    var palette: theme.Theme = .{};
    palette.accent = .{ 0.2, 0.6, 0.8, 1 };
    paint(&renderer, box, 6, &palette, .theme_accent, 1);
    const center = 45;
    const inner_pixel = pixels[36 * 100 + center];
    const near_pixel = pixels[38 * 100 + center];
    const far_pixel = pixels[43 * 100 + center];
    try std.testing.expect(inner_pixel >> 24 > 0);
    // The inner rim is brighter than the accent, while the exterior keeps it.
    try std.testing.expect(((inner_pixel >> 16) & 0xff) * 100 > (inner_pixel >> 24) * 45);
    try std.testing.expect(((near_pixel >> 16) & 0xff) * 100 < (near_pixel >> 24) * 25);
    try std.testing.expect(near_pixel >> 24 > far_pixel >> 24);
    try std.testing.expect(far_pixel >> 24 > 0);
    try std.testing.expectEqual(@as(u32, 0), pixels[44 * 100 + 18]); // outside damage x
    try std.testing.expectEqual(@as(u32, 0), pixels[45 * 100 + center]); // outside damage y
    try std.testing.expectEqual(@as(u32, 0), pixels[25 * 100 + center]); // above both bands
}
