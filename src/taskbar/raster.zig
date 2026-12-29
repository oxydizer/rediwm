//! Data-only taskbar rasters shared by the desktop hosts.
const std = @import("std");
const ui = @import("ui");
const ui_theme = ui.theme;
const model = @import("geometry_model.zig");
const appearance = @import("paint_util.zig");
const start_button = @import("start_button.zig");
const chip_button = @import("chip_button.zig");
const Color = appearance.Color;
const tileSize = model.tileSize;
const chipSize = model.chipSize;
const chipPad = model.chipPad;
const tile_radius = model.tile_radius;
const tileStyle = appearance.tileStyle;
const edgeCoverage = appearance.edgeCoverage;
const gradientColor = appearance.gradientColor;
const glyphSd = appearance.glyphSd;
const icon_scale = model.icon_scale;
const buttonSize = model.buttonSize;
const startIconSize = model.startIconSize;
pub const Layers = enum { all, body, glyph };

/// Bilinear sample of an icon raster. `x`/`y` are logical offsets from the
/// icon's top-left and `logical` its logical size, so a raster made at the
/// output's device size lands exactly on its texels when the placement is
/// aligned, and is filtered (not snapped) when fractional scales shift it.
/// Texels outside the raster are transparent, which keeps the edge smooth.
pub fn sampleIcon(icon: anytype, x: f32, y: f32, logical: f32) Color {
    const ratio = @as(f32, @floatFromInt(icon.size)) / logical;
    const fx = x * ratio - 0.5;
    const fy = y * ratio - 0.5;
    const x0: i32 = @intFromFloat(@floor(fx));
    const y0: i32 = @intFromFloat(@floor(fy));
    const tx = fx - @as(f32, @floatFromInt(x0));
    const ty = fy - @as(f32, @floatFromInt(y0));
    var sum = [4]f32{ 0, 0, 0, 0 };
    inline for (.{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 }, .{ 1, 1 } }) |corner| {
        const cx = x0 + corner[0];
        const cy = y0 + corner[1];
        if (cx >= 0 and cx < icon.size and cy >= 0 and cy < icon.size) {
            const weight = (if (corner[0] == 1) tx else 1 - tx) * (if (corner[1] == 1) ty else 1 - ty);
            const texel = icon.pixels[@intCast(cy * icon.size + cx)];
            sum[0] += weight * @as(f32, @floatFromInt((texel >> 16) & 0xff));
            sum[1] += weight * @as(f32, @floatFromInt((texel >> 8) & 0xff));
            sum[2] += weight * @as(f32, @floatFromInt(texel & 0xff));
            sum[3] += weight * @as(f32, @floatFromInt((texel >> 24) & 0xff));
        }
    }
    const alpha = sum[3] / 255.0;
    if (alpha <= 0) return .{ .r = 0, .g = 0, .b = 0, .a = 0 };
    return .{ .r = sum[0] / 255.0 / alpha, .g = sum[1] / 255.0 / alpha, .b = sum[2] / 255.0 / alpha, .a = alpha };
}

pub fn paintStartPixel(start_x: i32, logo: anytype, sampled_start: start_button.Paint, band_h: i32, px: f32, py: f32, scale: f32, layers: Layers) Color {
    const btn_size = buttonSize();
    var color = Color{ .r = 0, .g = 0, .b = 0, .a = 0 };
    if (layers != .glyph) {
        if (start_button.paintPixel(sampled_start, px, py, band_h, scale, start_x, btn_size)) |sample| {
            color = (Color{ .r = sample.r, .g = sample.g, .b = sample.b, .a = sample.a }).over(color);
        }
    }
    if (layers != .body) if (logo) |icon| {
        const mapped = start_button.mapPoint(sampled_start, px, py, band_h, start_x, btn_size);
        const pad: f32 = @floatFromInt(@divTrunc(btn_size - startIconSize(), 2));
        const logical: f32 = @floatFromInt(startIconSize());
        const ix = mapped.x - (mapped.box_x + pad);
        const iy = mapped.y - (mapped.box_y + pad);
        if (ix > -1 and iy > -1 and ix < logical + 1 and iy < logical + 1) {
            var sample = sampleIcon(icon, ix, iy, logical);
            if (ui_theme.global.start_button_icon.len == 0) {
                if (ui_theme.taskbar(.start_button_logo_color)) |tint| sample = Color.fromRgba(tint).scaled(sample.a);
            }
            color = sample.over(color);
        }
    };
    return color;
}

/// A chip's pixels without its title: the shared button background
/// (`chip_button.paintBody`), then the icon tile over it. Full and title-only
/// repaints both start from this, so they cannot disagree.
pub fn paintChip(paint: anytype, pixels: []u32, width: i32, height: i32, origin_x: i32, origin_y: i32, scale: f32) void {
    chip_button.paintBody(pixels, width, height, scale, model.chipBox(paint.width, paint.x, paint.bar_height, origin_x, origin_y), paint.palette, paint.sample);
    // Only the tile's own device pixels (and a pixel of feather) pay for its
    // distance field and icon sampling; the button painter already took the
    // flat interior in runs.
    const ox: f32 = @floatFromInt(origin_x);
    const oy: f32 = @floatFromInt(origin_y);
    const chip_y: f32 = @floatFromInt(@divTrunc(paint.bar_height - chipSize(), 2));
    const tile_x = model.tileX(paint.width, paint.x, paint.icons_only);
    const tile_y = chip_y + @as(f32, @floatFromInt(chipPad()));
    const tile: f32 = @floatFromInt(tileSize());
    const x0: usize = @intFromFloat(std.math.clamp(@floor((tile_x - 1 - ox) * scale), 0, @as(f32, @floatFromInt(width))));
    const x1: usize = @intFromFloat(std.math.clamp(@ceil((tile_x + tile + 1 - ox) * scale), 0, @as(f32, @floatFromInt(width))));
    const y0: usize = @intFromFloat(std.math.clamp(@floor((tile_y - 1 - oy) * scale), 0, @as(f32, @floatFromInt(height))));
    const y1: usize = @intFromFloat(std.math.clamp(@ceil((tile_y + tile + 1 - oy) * scale), 0, @as(f32, @floatFromInt(height))));
    const stride: usize = @intCast(width);
    for (y0..y1) |dy| {
        const py = oy + (@as(f32, @floatFromInt(dy)) + 0.5) / scale;
        for (x0..x1) |dx| {
            const px = ox + (@as(f32, @floatFromInt(dx)) + 0.5) / scale;
            const index = dy * stride + dx;
            if (tileOver(paint, px, py, scale, pixels[index])) |color| pixels[index] = color.argb();
        }
    }
}

/// The icon tile over the premultiplied pixel `under` at (`px`, `py`), or null
/// where the tile does not reach.
fn tileOver(paint: anytype, px: f32, py: f32, scale: f32, under: u32) ?Color {
    const chip_y: f32 = @floatFromInt(@divTrunc(paint.bar_height - chipSize(), 2));
    const tile_x = model.tileX(paint.width, paint.x, paint.icons_only);
    const tile_y = chip_y + @as(f32, @floatFromInt(chipPad()));
    const tile: f32 = @floatFromInt(tileSize());
    const tile_cov = edgeCoverage(ui.sdf.sdRoundedBox(px, py, tile_x, tile_y, tile, tile, tile_radius), scale);
    if (tile_cov == 0) return null;
    var color = Color.fromPremultiplied(under);
    if (paint.icon) |icon| {
        return sampleIcon(icon, px - tile_x, py - tile_y, tile).scaled(tile_cov).over(color);
    }
    const style = tileStyle(paint.kind);
    const fill = switch (style.fill) {
        .solid => |solid| solid,
        .gradient => |gradient| gradientColor(gradient.a, gradient.b, px, py, tile_x, tile_y, tile, tile),
    };
    color = fill.scaled(tile_cov).over(color);
    if (style.hairline) {
        const stroke = edgeCoverage(@abs(ui.sdf.sdRoundedBox(px, py, tile_x, tile_y, tile, tile, tile_radius)) - 0.6, scale);
        if (stroke > 0) color = Color.hairline().scaled(stroke).over(color);
    }
    if (glyphSd(paint.kind, (px - tile_x - tile / 2) / icon_scale, (py - tile_y - tile / 2) / icon_scale)) |distance| {
        const glyph_cov = edgeCoverage(distance * icon_scale, scale);
        if (glyph_cov > 0) color = Color.glyph.scaled(glyph_cov).over(color);
    }
    return color;
}
