//! The light dial ("Dimple Knob"): a raised knob with a dimple at the light's
//! direction, ticks at the eight 45° detents around it. The knob is drawn
//! with the real relief (`ui.relief`) of the theme it previews, lit from the
//! angle it shows, so turning it shows the light moving. Angle maths, the
//! compass word and the painting; only depends on `ui`.
const std = @import("std");
const ui = @import("ui");
const i18n = @import("i18n");
const c = @import("c_gfx");
const material = @import("material.zig");
const relief = ui.relief;
const Theme = ui.theme.Theme;
const tr = i18n.tr;

/// Logical px.
pub const radius: f32 = 40;
const dimple_radius: f32 = 9;
/// The dimple's center, as a share of the knob's radius.
const dimple_at: f32 = 0.64;
const tick_gap: f32 = 7;
const tick_length: f32 = 5;
/// Within this many degrees of a 45° detent, the dial snaps to it.
pub const snap_degrees: f32 = 3;

/// The angle of a point `dx` right and `dy` down from the center, as
/// `relief_light_angle` (counter-clockwise from +x, y up): whole degrees,
/// snapped to a detent within `snap_degrees`. Null at the very center.
pub fn angleAt(dx: f32, dy: f32) ?f32 {
    if (dx * dx + dy * dy < 4) return null;
    var degrees = @round(std.math.radiansToDegrees(std.math.atan2(-dy, dx)));
    if (degrees < 0) degrees += 360;
    const detent = @round(degrees / 45) * 45;
    if (@abs(degrees - detent) <= snap_degrees) degrees = @mod(detent, 360);
    return degrees;
}

/// Where the light comes from in words, e.g. "North-West", or "Near
/// North-West" between detents.
pub fn compass(buf: []u8, degrees: f32) []const u8 {
    const normalized = @mod(degrees, 360);
    const index: usize = @intFromFloat(@mod(@round(normalized / 45), 8));
    const names = [_][]const u8{ tr("East"), tr("North-East"), tr("North"), tr("North-West"), tr("West"), tr("South-West"), tr("South"), tr("South-East") };
    if (@abs(normalized - @round(normalized / 45) * 45) < 0.5) return names[index];
    return std.fmt.bufPrint(buf, "{s} {s}", .{ tr("Near"), names[index] }) catch names[index];
}

/// The relief the knob is drawn with: the theme's, or for a flat theme the
/// depth and colors it would get as neumorphic, so the dial still reads.
pub fn spec(tokens: Theme, scale: f32) relief.Spec {
    var lit = tokens;
    if (!material.neumorphic(lit)) {
        lit.relief_depth = material.default_depth;
        if (lit.relief_softness <= 0) lit.relief_softness = material.default_softness;
    }
    if (lit.relief_light[3] <= 0 and lit.relief_dark[3] <= 0) {
        const pair = material.derive(material.surfaceOf(lit));
        lit.relief_light = pair.light;
        lit.relief_dark = pair.dark;
    }
    return relief.Spec.from(lit, scale);
}

/// The dimple's center for `degrees`, relative to the knob's center (y down).
pub fn dimpleOffset(degrees: f32) [2]f32 {
    const angle = std.math.degreesToRadians(degrees);
    return .{ radius * dimple_at * @cos(angle), -radius * dimple_at * @sin(angle) };
}

/// Paints the knob centered on (`cx`, `cy`) (user space of `cr`) for the
/// theme `tokens`, its face in `face`. `active` marks a turn in progress.
pub fn paint(cr: *c.cairo_t, cx: f32, cy: f32, tokens: Theme, face: [4]f32, active: bool) void {
    const scale = ui.cairo.scaleOf(cr);
    const lit = spec(tokens, scale);
    const degrees = tokens.relief_light_angle;

    // Ticks at the detents; the one the light sits on in the accent.
    for (0..8) |i| {
        const tick_degrees: f32 = @floatFromInt(i * 45);
        const angle = std.math.degreesToRadians(tick_degrees);
        const inner = radius + tick_gap;
        const on = @abs(@mod(degrees, 360) - tick_degrees) < 0.5 or (i == 0 and @abs(@mod(degrees, 360) - 360) < 0.5);
        ui.cairo.setSource(cr, if (on) tokens.accent else tokens.window_dim);
        c.cairo_set_line_width(cr, if (on) 2.5 else 1.5);
        c.cairo_set_line_cap(cr, c.CAIRO_LINE_CAP_ROUND);
        c.cairo_move_to(cr, cx + inner * @cos(angle), cy - inner * @sin(angle));
        c.cairo_line_to(cr, cx + (inner + tick_length) * @cos(angle), cy - (inner + tick_length) * @sin(angle));
        c.cairo_stroke(cr);
    }

    // The knob and its dimple, rasterized at device resolution.
    const reach = lit.reach();
    const half = radius * scale + reach + 2;
    const size: i32 = @intFromFloat(@ceil(half * 2));
    const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, size, size) orelse return;
    defer c.cairo_surface_destroy(surface);
    const data = c.cairo_image_surface_get_data(surface) orelse return;
    const stride: usize = @intCast(c.cairo_image_surface_get_stride(surface));
    const knob_r = radius * scale;
    const knob: relief.Shape = .{ .x = half - knob_r, .y = half - knob_r, .w = knob_r * 2, .h = knob_r * 2, .radius = knob_r };
    const offset = dimpleOffset(degrees);
    const dimple_r = dimple_radius * scale;
    const dimple_x = half + offset[0] * scale;
    const dimple_y = half + offset[1] * scale;
    const dimple: relief.Shape = .{ .x = dimple_x - dimple_r, .y = dimple_y - dimple_r, .w = dimple_r * 2, .h = dimple_r * 2, .radius = dimple_r };
    const side: usize = @intCast(size);
    for (0..side) |row| {
        const pixels: [*]u32 = @ptrCast(@alignCast(data + row * stride));
        for (0..side) |column| {
            const px = @as(f32, @floatFromInt(column)) + 0.5;
            const py = @as(f32, @floatFromInt(row)) + 0.5;
            var out: [4]f32 = .{ 0, 0, 0, 0 };
            const cast = relief.raised(lit, knob, px, py);
            over(&out, lit.dark, cast.dark);
            over(&out, lit.light, cast.light);
            const covered = std.math.clamp(knob_r - std.math.hypot(px - half, py - half) + 0.5, 0, 1);
            if (covered > 0) {
                over(&out, face, covered);
                const sunk = relief.inset(lit, dimple, px, py);
                over(&out, lit.dark, sunk.dark * covered);
                over(&out, lit.light, sunk.light * covered);
            }
            pixels[column] = premultiplied(out);
        }
    }
    c.cairo_surface_mark_dirty(surface);
    c.cairo_save(cr);
    c.cairo_translate(cr, cx - half / scale, cy - half / scale);
    c.cairo_scale(cr, 1 / scale, 1 / scale);
    c.cairo_set_source_surface(cr, surface, 0, 0);
    c.cairo_paint(cr);
    c.cairo_restore(cr);

    // The light itself, in the dimple.
    c.cairo_new_path(cr);
    c.cairo_arc(cr, cx + offset[0], cy + offset[1], if (active) 4.5 else 3.5, 0, 2 * std.math.pi);
    ui.cairo.setSource(cr, tokens.accent);
    c.cairo_fill(cr);
}

/// `color` at `strength` over the premultiplied `out`.
fn over(out: *[4]f32, color: [4]f32, strength: f32) void {
    const alpha = std.math.clamp(color[3] * strength, 0, 1);
    if (alpha <= 0) return;
    for (0..3) |i| out[i] = color[i] * alpha + out[i] * (1 - alpha);
    out[3] = alpha + out[3] * (1 - alpha);
}

fn premultiplied(value: [4]f32) u32 {
    var channels: [4]u32 = undefined;
    for (&channels, value) |*channel, part| channel.* = @intFromFloat(@round(std.math.clamp(part, 0, 1) * 255));
    return (channels[3] << 24) | (channels[0] << 16) | (channels[1] << 8) | channels[2];
}

test "angles snap to detents and read as compass words" {
    try std.testing.expectEqual(@as(?f32, 90), angleAt(0, -20));
    try std.testing.expectEqual(@as(?f32, 135), angleAt(-20, -21.5));
    try std.testing.expectEqual(@as(?f32, 0), angleAt(20, 0.5));
    try std.testing.expectEqual(@as(?f32, 148), angleAt(-20, -12.5));
    try std.testing.expectEqual(@as(?f32, null), angleAt(0.5, 0.5));
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("South", compass(&buf, 270));
    try std.testing.expectEqualStrings("Near North-West", compass(&buf, 148));
    try std.testing.expectEqualStrings("East", compass(&buf, 359.8));
}

test "the knob is lit from the angle it shows" {
    const side = 140;
    var brightness: [2]f32 = undefined;
    for ([_]f32{ 90, 270 }, &brightness) |angle, *result| {
        const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, side, side).?;
        defer c.cairo_surface_destroy(surface);
        const cr = c.cairo_create(surface).?;
        defer c.cairo_destroy(cr);
        var tokens: Theme = .{};
        tokens.relief_light_angle = angle;
        paint(cr, side / 2, side / 2, tokens, .{ 0.5, 0.5, 0.5, 1 }, false);
        c.cairo_surface_flush(surface);
        // Just above the knob: the light side when lit from the north.
        const data = c.cairo_image_surface_get_data(surface).?;
        const stride: usize = @intCast(c.cairo_image_surface_get_stride(surface));
        const row = side / 2 - @as(usize, @intFromFloat(radius)) - 2;
        const pixel = @as([*]u32, @ptrCast(@alignCast(data + row * stride)))[side / 2 + 8];
        result.* = @floatFromInt((pixel >> 16) & 0xff);
    }
    try std.testing.expect(brightness[0] > brightness[1]);
}
