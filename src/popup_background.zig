//! A taskbar panel's own background, and the tail that points at its button.
//! Both compositors paint panels with it. Projection, materials and blur stay
//! with the host.
const std = @import("std");
const ui = @import("ui");

const Renderer = ui.paint.Renderer;

/// The rounded body with its border, and under it the tail. `width` and
/// `height` are the whole panel, tail included; `tip` is where the tail
/// points. `top`: the taskbar is above, so the picture is flipped before
/// anything is drawn on it.
pub fn paint(renderer: *Renderer, width: f32, height: f32, tail: f32, tip: f32, top: bool) void {
    const palette = renderer.palette.?;
    var popup_bg = palette.popup_bg orelse palette.window_bg;
    if (palette.popup_bg == null) popup_bg[3] = 1;
    const border = palette.popup_border orelse palette.border_hover;
    // A glass panel uses one rounded footprint, matching the backdrop clip.
    renderer.fillRect(0, 0, width, height - (if (palette.popup_blur) @as(f32, 0) else tail), .{ .color = popup_bg, .radius = palette.popup_radius, .border_width = 1, .border_color = border });
    if (palette.popup_blur) {
        // Soft light along the inside edge gives the glass a little depth.
        renderer.fillRect(1, 1, width - 2, height - 2, .{ .color = .{ 0, 0, 0, 0 }, .radius = @max(0, palette.popup_radius - 1), .border_width = 1, .border_color = .{ border[0], border[1], border[2], border[3] * 0.18 } });
        return;
    }
    if (tail == 0) return;
    paintTail(renderer.pixels, renderer.width, renderer.height, renderer.scale, height, tail, tip, popup_bg, border, false);
    if (top) flipVertical(renderer);
}

/// The calendar in a theme without popup colors: its own fill and border,
/// with the pointer joining the bottom border.
pub fn paintCalendar(renderer: *Renderer, body_height: f32, tail: f32, tip: f32, top: bool) void {
    const tokens = renderer.palette.?;
    const fill = [4]f32{ tokens.window_bg[0], tokens.window_bg[1], tokens.window_bg[2], tokens.calendar_opacity };
    renderer.fillRect(0, 0, 368, body_height, .{ .color = fill, .radius = tokens.calendar_radius, .border_width = 1, .border_color = tokens.calendar_border });
    for (0..@intCast(renderer.height)) |iy| {
        const y = (@as(f32, @floatFromInt(iy)) + 0.5) / renderer.scale;
        if (y < body_height - 1) continue;
        for (0..@intCast(renderer.width)) |ix| {
            const x = (@as(f32, @floatFromInt(ix)) + 0.5) / renderer.scale;
            const distance = (@abs(x - tip) + y - body_height - tail) / @sqrt(@as(f32, 2));
            const coverage = std.math.clamp(0.5 - distance * renderer.scale, 0, 1);
            if (coverage == 0) continue;
            const inner = std.math.clamp((-distance - 1) * renderer.scale + 0.5, 0, 1);
            const border_mix = tokens.calendar_border[3] * (1 - inner);
            const alpha = (fill[3] + (1 - fill[3]) * border_mix) * coverage;
            var pixel: u32 = @as(u32, @intFromFloat(@round(alpha * 255))) << 24;
            for (0..3) |channel| {
                const value = fill[channel] + (tokens.calendar_border[channel] - fill[channel]) * border_mix;
                pixel |= @as(u32, @intFromFloat(@round(value * alpha * 255))) << @as(u5, @intCast(16 - channel * 8));
            }
            renderer.pixels[iy * @as(usize, @intCast(renderer.width)) + ix] = pixel;
        }
    }
    if (top) flipVertical(renderer);
}

/// A chevron pointing down to `tip` (logical x) at the bottom of a picture
/// `height` logical px tall, filling its last `tail` px (and one more, over
/// the panel's border). `up` points it up instead, to the top.
pub fn paintTail(pixels: []u32, pixel_width: i32, pixel_height: i32, scale: f32, height: f32, tail: f32, tip: f32, fill: [4]f32, border: [4]f32, up: bool) void {
    const rows: usize = @intCast(pixel_height);
    for (0..rows) |row| {
        // Pointing up is the same chevron, mirrored row for row.
        const iy = if (up) rows - 1 - row else row;
        const y = (@as(f32, @floatFromInt(iy)) + 0.5) / scale;
        if (y < height - tail - 1) continue;
        for (0..@intCast(pixel_width)) |ix| {
            const x = (@as(f32, @floatFromInt(ix)) + 0.5) / scale;
            const distance = (@abs(x - tip) + y - height) / @sqrt(@as(f32, 2));
            const coverage = std.math.clamp(0.5 - distance * scale, 0, 1);
            if (coverage == 0) continue;
            const mix = (1 - std.math.clamp((-distance - 1) * scale + 0.5, 0, 1)) * border[3];
            pixels[row * @as(usize, @intCast(pixel_width)) + ix] = ui.blend.argbFromStraight(.{
                fill[0] * (1 - mix) + border[0] * mix,
                fill[1] * (1 - mix) + border[1] * mix,
                fill[2] * (1 - mix) + border[2] * mix,
                coverage * fill[3],
            });
        }
    }
}

fn flipVertical(renderer: *Renderer) void {
    const width: usize = @intCast(renderer.width);
    const height: usize = @intCast(renderer.height);
    for (0..height / 2) |y| {
        for (0..width) |x| std.mem.swap(u32, &renderer.pixels[y * width + x], &renderer.pixels[(height - 1 - y) * width + x]);
    }
}
