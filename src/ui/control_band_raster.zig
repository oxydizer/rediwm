//! Shared logical-frame strip geometry and control-band raster. Classic's
//! existing SDF mask (including polygons) is the reference; presenters own
//! allocation, retained scene buffers, input and repaint scheduling.
const std = @import("std");
const chrome = @import("window_chrome.zig");
const window_shape = @import("window_shape.zig");
const sdf = @import("sdf.zig");
const band_ink = @import("control_band_ink.zig");
const frame_ring = @import("frame_ring.zig");
const Rect = chrome.Rect;
const Slot = chrome.Slot;

pub const Edge = enum { top, bottom, left, right };
pub const edges = [_]Edge{ .top, .bottom, .left, .right };

/// The segments a strip shows, in order along it.
pub fn stripSlots(edge: Edge) [3]Slot {
    return switch (edge) {
        .top => .{ .top_left, .top, .top_right },
        .bottom => .{ .bottom_left, .bottom, .bottom_right },
        .left => .{ .top_left, .left, .bottom_left },
        .right => .{ .top_right, .right, .bottom_right },
    };
}

const SlotSet = std.EnumSet(Slot);

/// What a strip's pixels depend on. Per strip, so a hover change repaints
/// only the strips that show that segment.
pub const Memo = struct {
    width: i32,
    height: i32,
    scale: f32,
    radius: f32,
    shape: u64,
    ring: i32,
    border: i32,
    fill: [4]f32,
    hover_color: [4]f32,
    active_color: [4]f32,
    rest_relief: band_ink.Relief,
    hover_relief: band_ink.Relief,
    relief_depth: f32,
    light_angle: f32,
    relief_dark: [4]f32,
    relief_light: [4]f32,
    hover: ?Slot,
    pressed: ?Slot,
    active: ?Slot,
    /// The hovered or pressed segment when it can do nothing for this window
    /// now: it shows as unavailable instead of lighting up.
    disabled: ?Slot,
    disabled_color: [4]f32,

    /// This memo as one strip sees it: segment states off that strip drop out.
    /// Fills the content corners outside the inner curve.
    backing: ?[4]f32 = null,

    pub fn forEdge(memo: Memo, edge: Edge) Memo {
        var seen = memo;
        const shown = SlotSet.initMany(&stripSlots(edge));
        inline for (.{ "hover", "pressed", "active", "disabled" }) |field| {
            if (@field(seen, field)) |slot| {
                if (!shown.contains(slot)) @field(seen, field) = null;
            }
        }
        return seen;
    }
};

/// Top and bottom run the full width; the sides fill in between. Each is as
/// deep as the frame border plus the corner's curve or cut, so every part of
/// the band lies in one strip (the same reach as `inner_border.zig`).
pub fn strips(memo: Memo, polygon: ?window_shape.Resolved) [4]Rect {
    return frame_ring.strips(Rect, memo.width, memo.height, memo.radius, memo.border, polygon);
}

/// Client radius is configured in client coordinates. The added rim has
/// the same curve centers, not the same radius around a larger box.
pub fn concentricRadius(client_width: i32, client_height: i32, depth: i32, client_radius: f32) f32 {
    if (client_radius <= 0) return 0;
    return @min(client_radius, @as(f32, @floatFromInt(@min(client_width, client_height))) / 2) + @as(f32, @floatFromInt(depth));
}

/// Separate the rectangular exterior from the rounded client cutout.
/// The four straight bands end exactly at the client allocation edges;
/// their bilinear source must never sample transparent interior texels.
/// Only four small disjoint corner patches extend into the client box.
pub fn nativeRimStrips(width: i32, height: i32, depth: i32, radius: f32) [8]Rect {
    const outside = frame_ring.partition(Rect, width, height, depth, 1);
    const cw = @max(0, width - 2 * depth);
    const ch = @max(0, height - 2 * depth);
    const reach: i32 = if (radius > 0) @max(0, @as(i32, @intFromFloat(@ceil(radius + 1))) - depth) else 0;
    const left = @min(reach, @divTrunc(cw + 1, 2));
    const right = @min(reach, cw - left);
    const top = @min(reach, @divTrunc(ch + 1, 2));
    const bottom = @min(reach, ch - top);
    return outside ++ [4]Rect{
        .{ .x = depth, .y = depth, .w = left, .h = top },
        .{ .x = width - depth - right, .y = depth, .w = right, .h = top },
        .{ .x = depth, .y = height - depth - bottom, .w = left, .h = bottom },
        .{ .x = width - depth - right, .y = height - depth - bottom, .w = right, .h = bottom },
    };
}

/// As `nativeRimStrips` round a polygon. Its outline can run anywhere inside
/// the frame, so four strips inside the client box, `ring` deep past its
/// furthest cut, take the place of the corner patches.
pub fn nativePolygonStrips(width: i32, height: i32, depth: i32, ring: i32, polygon: window_shape.Resolved) [8]Rect {
    const outside = frame_ring.partition(Rect, width, height, depth, 1);
    const reach = @max(0, frame_ring.reach(width, height, 0, ring, polygon) - depth);
    var inside = frame_ring.partition(Rect, @max(0, width - 2 * depth), @max(0, height - 2 * depth), reach, 0);
    for (&inside) |*box| {
        box.x += depth;
        box.y += depth;
    }
    return outside ++ inside;
}

fn outsideClient(memo: Memo, box: Rect) bool {
    const d = memo.border;
    return box.x + box.w <= d or box.x >= memo.width - d or
        box.y + box.h <= d or box.y >= memo.height - d;
}

/// `pixels` is `width` × `height` device pixels covering `box`. With a backing
/// the band also curves round the content's corners, which it covers.
pub fn paintPixels(pixels: []u32, width: usize, height: usize, memo: Memo, polygon: ?window_shape.Resolved, box: Rect) void {
    paintWithCorners(pixels, width, height, memo, polygon, box, memo.backing != null);
}

// Both desktops' rims include small client corner patches. A preview card
// keeps the logical band slots. Clint's rim paints its own backing.
fn paintWithCorners(pixels: []u32, width: usize, height: usize, memo: Memo, polygon: ?window_shape.Resolved, box: Rect, extend_corner: bool) void {
    @memset(pixels, 0);
    const scale = memo.scale;
    const ring: f32 = @floatFromInt(memo.ring);
    const border: f32 = @floatFromInt(memo.border);
    // The band's own ring, a pixel clear of the outer ring and of the client
    // so the two read as concentric rings.
    const middle = (ring + border) / 2;
    const half = @max(0.75, (border - ring) / 2 - 1);
    const ink: band_ink.Ink = .{
        .fill = memo.fill,
        .hover = memo.hover_color,
        .pressed = band_ink.pressedColor(memo.hover_color),
        .active = memo.active_color,
        .disabled = memo.disabled_color,
    };
    const lighting: band_ink.Lighting = .{
        .rest = memo.rest_relief,
        .hover = memo.hover_relief,
        .depth = memo.relief_depth,
        .angle = memo.light_angle,
        .dark = memo.relief_dark,
        .light = memo.relief_light,
    };
    const bevel = lighting.prepare();
    const outline = struct {
        fn at(shape: ?window_shape.Resolved, m: Memo, x: f32, y: f32) f32 {
            if (shape) |polygon_shape| return @floatCast(window_shape.sdPolygon(polygon_shape, x, y));
            return sdf.sdRoundedBox(x, y, 0, 0, @floatFromInt(m.width), @floatFromInt(m.height), m.radius);
        }
    }.at;
    for (0..height) |dy| {
        const py = (@as(f32, @floatFromInt(dy)) + 0.5) / scale + @as(f32, @floatFromInt(box.y));
        for (0..width) |dx| {
            const px = (@as(f32, @floatFromInt(dx)) + 0.5) / scale + @as(f32, @floatFromInt(box.x));
            const distance = outline(polygon, memo, px, py);
            const depth = -distance;
            if (memo.backing) |backing| if (polygon == null and px >= border and py >= border and
                px < @as(f32, @floatFromInt(memo.width)) - border and py < @as(f32, @floatFromInt(memo.height)) - border)
            {
                const covered = 1 - sdf.coverage((distance + border) * scale);
                if (covered > 0) band_ink.blend(&pixels[dy * width + dx], backing, covered);
            };
            const coverage = sdf.coverage((@abs(depth - middle) - half) * scale);
            if (coverage <= 0) continue;
            const slot = chrome.bandSlotAt(memo.width, memo.height, memo.border, px, py) orelse
                if (extend_corner and polygon == null and memo.radius > 0)
                    chrome.bandSlotAt(memo.width, memo.height, memo.border + @as(i32, @intFromFloat(@ceil(memo.radius))), px, py) orelse continue
                else
                    continue;
            const pixel = &pixels[dy * width + dx];
            const state: band_ink.State = .{
                .disabled = memo.disabled == slot,
                .active = memo.active == slot,
                .hovered = memo.hover == slot,
                .pressed = memo.pressed == slot,
            };
            ink.paint(pixel, coverage, state, true);
            if (bevel.mode(state) == .flat) continue;
            // The outline's outward normal, from the distance field.
            const step = 0.5 / scale;
            var nx = outline(polygon, memo, px + step, py) - outline(polygon, memo, px - step, py);
            var ny = outline(polygon, memo, px, py + step) - outline(polygon, memo, px, py - step);
            const length = @sqrt(nx * nx + ny * ny);
            if (length <= 0) continue;
            nx /= length;
            ny /= length;
            const across = std.math.clamp((depth - middle) / half, -1, 1);
            bevel.paint(pixel, state, across, nx, ny, coverage);
        }
    }
}

/// Same ring distance as Classic's separate inner-border overlay.
pub const innerRingDistance = frame_ring.innerRingDistance;

/// Composite two ARGB32 premultiplied pixels with integer rounding.
fn over(dst: u32, src: u32) u32 {
    const inv = 255 - (src >> 24);
    const rb = (dst & 0x00FF00FF) * inv + 0x00800080;
    const ag = ((dst >> 8) & 0x00FF00FF) * inv + 0x00800080;
    const rb_done = ((rb + ((rb >> 8) & 0x00FF00FF)) >> 8) & 0x00FF00FF;
    const ag_done = (ag + ((ag >> 8) & 0x00FF00FF)) & 0xFF00FF00;
    return src +% (rb_done | ag_done);
}

const glow = @import("border_glow");
pub const RimPaint = struct {
    backing: u32,
    outer: i32,
    inner: i32,
    outer_color: [4]f32,
    inner_color: [4]f32,
    light: glow.Light = .{},
    probe: ?glow.Probe = null,
    /// The frame's outline instead of `Memo.radius`.
    polygon: ?window_shape.Resolved = null,
};

/// Use Classic's actual band raster as a transparent overlay on native's
/// retained rim. Corner-reaching strips own the annulus, not the client interior. Their ink follows
/// the shared frame outline; the scene applies the single outer coverage to
/// every leaf. Do not paint opaque backing across client content.
pub fn paintNativeRim(pixels: []u32, width: usize, height: usize, memo: Memo, box: Rect, style: RimPaint) void {
    if (memo.border > memo.ring) paintWithCorners(pixels, width, height, memo, style.polygon, box, true) else @memset(pixels, 0);
    const outer: f32 = @floatFromInt(style.outer);
    const inner: f32 = @floatFromInt(style.inner);
    // The scene independently snaps adjoining logical edges. A straight
    // exterior strip has no interior pixels; cutting that strip again in
    // its rounded texel grid creates a one-pixel transparent join.
    const inside = !outsideClient(memo, box);
    const cutout = style.polygon == null and memo.radius > 0 and inside;
    // Classic's outline cuts the client; its rings lie on top, with no fill.
    const overlay = style.polygon != null and inside;
    const deepest = outer + inner + (if (style.probe != null) style.light.depth else 0) + 1;
    for (0..height) |dy| {
        // Match the exact Classic panel-raster sampling grid.
        const py = (@as(f32, @floatFromInt(dy)) + 0.5) / memo.scale + @as(f32, @floatFromInt(box.y));
        var dx: usize = 0;
        while (dx < width) : (dx += 1) {
            const px = (@as(f32, @floatFromInt(dx)) + 0.5) / memo.scale + @as(f32, @floatFromInt(box.x));
            const distance: f32 = if (style.polygon) |polygon| @floatCast(window_shape.sdPolygon(polygon, px, py)) else sdf.sdRoundedBox(px, py, 0, 0, @floatFromInt(memo.width), @floatFromInt(memo.height), memo.radius);
            // Nothing is painted this deep until the outline comes near again.
            if (overlay and -distance > deepest) {
                dx += @intFromFloat((-distance - deepest) * memo.scale);
                continue;
            }
            var pixel = if (overlay) 0 else style.backing;
            // Classic shape shader: the outer ring lies on top of the fill.
            const outer_coverage = if (outer > 0) 1 - sdf.coverage((distance + outer) * memo.scale) else 0;
            if (outer_coverage > 0) band_ink.blend(&pixel, style.outer_color, outer_coverage);
            if (inner > 0) {
                const coverage = sdf.coverage(innerRingDistance(distance, outer, inner, memo.scale));
                if (coverage > 0) band_ink.blend(&pixel, style.inner_color, coverage);
            }
            const out = &pixels[dy * width + dx];
            // Classic paints the band into its own transparent buffer.
            pixel = over(pixel, out.*);
            if (style.probe) |probe_point| {
                const coverage = style.light.coverage(probe_point, px, py, -distance, outer);
                if (coverage > 0) band_ink.blend(&pixel, style.light.color, coverage);
            }
            // Inset by depth along the very same distance field, so the
            // inner curve is concentric with the outer one. Do not paint the
            // transparent client interior even though strips span its corners.
            if (cutout) {
                const mask = 1 - sdf.coverage((distance + @as(f32, @floatFromInt(memo.border))) * memo.scale);
                const channels: @Vector(4, u8) = @bitCast(pixel);
                const values: @Vector(4, f32) = @floatFromInt(channels);
                out.* = @bitCast(@as(@Vector(4, u8), @intFromFloat(@round(values * @as(@Vector(4, f32), @splat(mask))))));
            } else out.* = pixel;
        }
    }
}

test "Classic band raster paints directional raised and inset edges" {
    const w = 64;
    const h = 32;
    var pixels: [w * h]u32 = undefined;
    var memo: Memo = .{
        .width = w,
        .height = h,
        .scale = 1,
        .radius = 0,
        .shape = 0,
        .ring = 1,
        .border = 9,
        .fill = .{ 0.5, 0.5, 0.5, 1 },
        .hover_color = @splat(0),
        .active_color = @splat(0),
        .rest_relief = .flat,
        .hover_relief = .inset,
        .relief_depth = 1,
        .light_angle = 0,
        .relief_dark = .{ 0, 0, 0, 0.6 },
        .relief_light = .{ 1, 1, 1, 0.15 },
        .hover = null,
        .pressed = null,
        .active = null,
        .disabled = null,
        .disabled_color = @splat(0),
    };
    const box: Rect = .{ .x = 0, .y = 0, .w = w, .h = h };
    paintPixels(&pixels, w, h, memo, null, box);
    const baseline = pixels[(h / 2) * w + 3];
    try std.testing.expectEqual(@as(u32, 0xff808080), baseline);
    memo.rest_relief = .raised;
    paintPixels(&pixels, w, h, memo, null, box);
    try std.testing.expect((pixels[(h / 2) * w + 3] & 255) < (baseline & 255));
    try std.testing.expect((pixels[(h / 2) * w + 6] & 255) > (baseline & 255));
    try std.testing.expectEqual(@as(u32, 0), pixels[(h / 2) * w + w / 2]);
    memo.hover = .left;
    paintPixels(&pixels, w, h, memo, null, box);
    try std.testing.expect((pixels[(h / 2) * w + 3] & 255) > (baseline & 255));
}

test "native rectangular border uses Classic overlay and inner ring, including Buttons and 125 percent" {
    const t = std.testing;
    const allocator = t.allocator;
    const style: RimPaint = .{
        .backing = 0xff303030,
        .outer = 1,
        .inner = 2,
        .outer_color = .{ 1, 0, 0, 1 },
        .inner_color = .{ 0, 0, 1, 1 },
    };
    var memo: Memo = .{
        .width = 64,
        .height = 40,
        .scale = 1,
        .radius = 0,
        .shape = 0,
        .ring = 3,
        .border = 11,
        .fill = .{ 0.2, 0.8, 0.3, 0.8 },
        .hover_color = .{ 0.8, 0.8, 0.5, 0.4 },
        .active_color = .{ 0.4, 0.2, 0.7, 0.7 },
        .rest_relief = .raised,
        .hover_relief = .inset,
        .relief_depth = 1,
        .light_angle = 0,
        .relief_dark = .{ 0, 0, 0, 0.6 },
        .relief_light = .{ 1, 1, 1, 0.15 },
        .hover = null,
        .pressed = null,
        .active = null,
        .disabled = null,
        .disabled_color = @splat(0),
    };
    const box: Rect = .{ .x = 0, .y = 12, .w = 11, .h = 12 };
    for ([_]f32{ 1, 1.25 }) |scale| {
        memo.scale = scale;
        const width: usize = @intFromFloat(@round(@as(f32, @floatFromInt(box.w)) * scale));
        const height: usize = @intFromFloat(@round(@as(f32, @floatFromInt(box.h)) * scale));
        const native = try allocator.alloc(u32, width * height);
        defer allocator.free(native);
        const classic = try allocator.alloc(u32, width * height);
        defer allocator.free(classic);
        for ([_]?Slot{ null, .left }) |hover| {
            memo.hover = hover;
            paintPixels(classic, width, height, memo, null, box);
            paintNativeRim(native, width, height, memo, box, style);
            // Compare the entire band region against Classic's actual raster.
            var compared: usize = 0;
            for (0..height) |y| for (0..width) |x| {
                const inward = (@as(f32, @floatFromInt(x)) + 0.5) / scale;
                if (inward > 4 and inward < 10) {
                    try t.expectEqual(over(style.backing, classic[y * width + x]), native[y * width + x]);
                    compared += 1;
                }
            };
            try t.expect(compared > 0);
            // Old native painted the band immediately after outer; the
            // Classic inner ring must be blue here before the band begins.
            const row = height / 2 * width;
            const inner_sample: usize = @intFromFloat(@floor(2 * scale));
            try t.expectEqual(@as(u32, 0xff0000ff), native[row + inner_sample]);
            try t.expectEqual(@as(u32, 0xffff0000), native[row]);
        }
        // Buttons keeps both ordinary rings without painting a control band.
        memo.border = memo.ring;
        const buttons_box: Rect = .{ .x = 0, .y = box.y, .w = memo.ring, .h = box.h };
        const btn_width: usize = @intFromFloat(@round(@as(f32, @floatFromInt(buttons_box.w)) * scale));
        var button_pixels: [256]u32 = undefined;
        const sample = button_pixels[0 .. btn_width * height];
        paintNativeRim(sample, btn_width, height, memo, buttons_box, style);
        try t.expectEqual(@as(u32, 0xffff0000), sample[height / 2 * btn_width]);
        try t.expectEqual(@as(u32, 0xff0000ff), sample[height / 2 * btn_width + @as(usize, @intFromFloat(@floor(2 * scale)))]);
        memo.border = 11;

        // The same radial edge falloff works at both densities.
        var lit = style;
        lit.light = .{ .reach = 20, .radius = 10, .depth = 3, .color = .{ 1, 1, 1, 0.75 } };
        lit.probe = .{ .near = 1, .x = 0, .y = 18 };
        paintNativeRim(native, width, height, memo, box, lit);
        try t.expect((native[height / 2 * width] & 255) > (native[0] & 255));
    }
}

test "rounded rim at 125 percent leaves no corner wedge and never paints client interior" {
    const t = std.testing;
    const style: RimPaint = .{
        .backing = 0xff303030,
        .outer = 1,
        .inner = 1,
        .outer_color = .{ 1, 0, 0, 1 },
        .inner_color = .{ 0, 0, 1, 1 },
    };
    const scale: f32 = 1.25;
    for ([_]i32{ 6, 11 }, [_]f32{ 14, 8 }) |depth, inner_radius| {
        const memo: Memo = .{
            .width = 80,
            .height = 64,
            .scale = scale,
            .radius = inner_radius + @as(f32, @floatFromInt(depth)),
            .shape = 0,
            .ring = 2,
            .border = depth,
            .fill = .{ 0.2, 0.8, 0.3, 0.8 },
            .hover_color = @splat(0),
            .active_color = @splat(0),
            .rest_relief = .flat,
            .hover_relief = .flat,
            .relief_depth = 0,
            .light_angle = 0,
            .relief_dark = @splat(0),
            .relief_light = @splat(0),
            .hover = null,
            .pressed = null,
            .active = null,
            .disabled = null,
            .disabled_color = @splat(0),
        };
        const box: Rect = .{ .x = 0, .y = 0, .w = 80, .h = 32 };
        var pixels: [100 * 40]u32 = undefined;
        paintNativeRim(&pixels, 100, 40, memo, box, style);
        // Within the rectangular client but outside its rounded contour;
        // old shallow native strips never supplied this wedge pixel.
        const near: usize = @intFromFloat(@floor((@as(f32, @floatFromInt(depth)) + 0.8) * scale));
        const p: f32 = (@as(f32, @floatFromInt(near)) + 0.5) / scale;
        const distance = sdf.sdRoundedBox(p, p, 0, 0, 80, 64, memo.radius);
        try t.expect(distance < -0.5 / scale and distance + @as(f32, @floatFromInt(depth)) > 0.5 / scale);
        try t.expectEqual(@as(u32, 255), pixels[near * 100 + near] >> 24);
        // Deep inside client, even though included by the corner-reaching
        // raster, a genuine alpha hole must remain transparent.
        try t.expectEqual(@as(u32, 0), pixels[25 * 100 + 50]);
    }
}

test "native disjoint strips reach inside client corners without covering whole interior" {
    const t = std.testing;
    const r = concentricRadius(68, 52, 6, 14);
    try t.expectEqual(@as(f32, 20), r);
    const boxes = nativeRimStrips(80, 64, 6, r);
    try t.expect(boxes[4].contains(6.8, 6.8));
    try t.expect(!boxes[0].contains(6.8, 6.8));
    try t.expect(!boxes[0].contains(40, 40));
    var area: i32 = 0;
    for (boxes) |b| area += b.w * b.h;
    try t.expect(area < 80 * 64);
    // Every logical point belongs to at most one piece, including tiny
    // clamped clients and the unequal half partitions.
    for ([_][3]i32{ .{ 80, 64, 6 }, .{ 33, 17, 6 }, .{ 35, 19, 8 } }) |dims| {
        const pieces = nativeRimStrips(dims[0], dims[1], dims[2], concentricRadius(dims[0] - 2 * dims[2], dims[1] - 2 * dims[2], dims[2], 14));
        for (0..@intCast(dims[1])) |y| for (0..@intCast(dims[0])) |x| {
            var count: usize = 0;
            for (pieces) |piece| if (piece.contains(@as(f64, @floatFromInt(x)) + 0.5, @as(f64, @floatFromInt(y)) + 0.5)) {
                count += 1;
            };
            try t.expect(count <= 1);
            if (@as(i32, @intCast(x)) < dims[2] or @as(i32, @intCast(y)) < dims[2] or @as(i32, @intCast(x)) >= dims[0] - dims[2] or @as(i32, @intCast(y)) >= dims[1] - dims[2])
                try t.expectEqual(@as(usize, 1), count);
        };
    }
    const square = nativeRimStrips(80, 64, 6, 0);
    try t.expectEqual(@as(i32, 6), square[0].h);
    try t.expectEqual(@as(i32, 52), square[2].h);
    try t.expectEqual(@as(f32, 9), concentricRadius(6, 19, 6, 14));
}

test "rounded straight rim has no transparent sampling seam at fractional output phases" {
    const t = std.testing;
    const style: RimPaint = .{
        .backing = 0xff303030,
        .outer = 1,
        .inner = 1,
        .outer_color = .{ 1, 0, 0, 1 },
        .inner_color = .{ 0, 0, 1, 1 },
    };
    const sample = struct {
        fn at(pixels: []const u32, w: usize, h: usize, position: f32, horizontal: bool) f32 {
            // GL_CLAMP_TO_EDGE, normalized bilinear reconstruction of
            // a center line of the actual production ARGB raster.
            const extent = if (horizontal) w else h;
            const p = @min(@as(f32, @floatFromInt(extent - 1)), @max(0, position));
            const a: usize = @intFromFloat(@floor(p));
            const b = @min(a + 1, extent - 1);
            const mix = p - @floor(p);
            const first: f32 = @floatFromInt(pixels[if (horizontal) h / 2 * w + a else a * w + w / 2] >> 24);
            const second: f32 = @floatFromInt(pixels[if (horizontal) h / 2 * w + b else b * w + w / 2] >> 24);
            return first * (1 - mix) + second * mix;
        }
    }.at;
    for ([_]i32{ 6, 11 }, [_]f32{ 14, 8 }) |depth, r| {
        for ([_]f32{ 1, 1.25, 1.5 }) |scale| {
            const memo: Memo = .{
                .width = 77,
                .height = 63,
                .scale = scale,
                .radius = r + @as(f32, @floatFromInt(depth)),
                .shape = 0,
                .ring = 2,
                .border = depth,
                .fill = @splat(0),
                .hover_color = @splat(0),
                .active_color = @splat(0),
                .rest_relief = .flat,
                .hover_relief = .flat,
                .relief_depth = 0,
                .light_angle = 0,
                .relief_dark = @splat(0),
                .relief_light = @splat(0),
                .hover = null,
                .pressed = null,
                .active = null,
                .disabled = null,
                .disabled_color = @splat(0),
            };
            const pieces = nativeRimStrips(memo.width, memo.height, depth, memo.radius);
            for (pieces[0..4], 0..) |box, i| {
                const w: usize = @intFromFloat(@round(@as(f32, @floatFromInt(box.w)) * scale));
                const h: usize = @intFromFloat(@round(@as(f32, @floatFromInt(box.h)) * scale));
                var pixels: [160 * 120]u32 = undefined;
                paintNativeRim(pixels[0 .. w * h], w, h, memo, box, style);
                const horizontal = i >= 2;
                const near = i == 0 or i == 2;
                const span = if (horizontal) box.w else box.h;
                const offset = if (horizontal) box.x else box.y;
                const extent: f32 = @floatFromInt(if (horizontal) w else h);
                const frame_extent = if (horizontal) memo.width else memo.height;
                const client_edge = if (near) depth else frame_extent - depth;
                for (0..4) |phase| {
                    // output_pixels rounds endpoints independently; this
                    // is the last actual destination pixel outside client.
                    const origin: i32 = @intCast(phase);
                    const first = @round(@as(f32, @floatFromInt(origin + offset)) * scale);
                    const last = @round(@as(f32, @floatFromInt(origin + offset + span)) * scale);
                    const edge = @round(@as(f32, @floatFromInt(origin + client_edge)) * scale);
                    const device_pixel = edge + (if (near) @as(f32, -0.5) else 0.5);
                    const texture_pixel = (device_pixel - first) * extent / (last - first) - 0.5;
                    try t.expectApproxEqAbs(@as(f32, 255), sample(pixels[0 .. w * h], w, h, texture_pixel, horizontal), 0.01);
                    // Do not force opacity: when the configured backing is
                    // translucent, the same straight join keeps that alpha.
                    var translucent = style;
                    translucent.backing = 0x80402010;
                    paintNativeRim(pixels[0 .. w * h], w, h, memo, box, translucent);
                    try t.expectApproxEqAbs(@as(f32, 128), sample(pixels[0 .. w * h], w, h, texture_pixel, horizontal), 0.01);
                    paintNativeRim(pixels[0 .. w * h], w, h, memo, box, style);
                }
            }
        }
    }
}

// The linked 125% transaction fixture places a six-logical-pixel rim at
// x=10, which snaps to physical [13,20). Its raster is eight pixels wide.
// Predict the actual composited colors independently of the scene adapter:
// bilinear samples at (x + .5) * 8/7 - .5, followed by OVER on black.
test "fractional rim reference preserves fully covered color and sampled edges" {
    const t = std.testing;
    const memo: Memo = .{
        .width = 20,
        .height = 20,
        .scale = 1.25,
        .radius = 0,
        .shape = 0,
        .ring = 2,
        .border = 6,
        .fill = .{ 0, 1, 0, 1 },
        .hover_color = @splat(0),
        .active_color = @splat(0),
        .rest_relief = .flat,
        .hover_relief = .flat,
        .relief_depth = 0,
        .light_angle = 0,
        .relief_dark = @splat(0),
        .relief_light = @splat(0),
        .hover = null,
        .pressed = null,
        .active = null,
        .disabled = null,
        .disabled_color = @splat(0),
    };
    const box = nativeRimStrips(20, 20, 6, 0)[2];
    var pixels: [8 * 10]u32 = undefined;
    paintNativeRim(&pixels, 8, 10, memo, box, .{
        .backing = 0,
        .outer = 1,
        .inner = 1,
        .outer_color = .{ 1, 0, 0, 1 },
        .inner_color = .{ 0, 0, 1, 1 },
    });
    const row = pixels[5 * 8 .. 6 * 8];
    const expected = [_]u32{ 0xffee000d, 0xff0c00b1, 0xff001653, 0xff009e00, 0xff00ff00, 0xff006900, 0xff000500 };
    for (expected, 0..) |want, i| {
        const pos = (@as(f32, @floatFromInt(i)) + 0.5) * (8.0 / 7.0) - 0.5;
        const left: usize = @intFromFloat(@floor(pos));
        const right = @min(left + 1, 7);
        const fraction = pos - @floor(pos);
        for ([_]u5{ 0, 8, 16 }) |shift| {
            const a: f32 = @floatFromInt((row[left] >> shift) & 255);
            const b: f32 = @floatFromInt((row[right] >> shift) & 255);
            const got: i32 = @intFromFloat(@round(a * (1 - fraction) + b * fraction));
            const reference: i32 = @intCast((want >> shift) & 255);
            try t.expect(@abs(got - reference) <= 2);
        }
    }
}
