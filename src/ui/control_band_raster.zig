//! Shared logical-frame strip geometry and control-band raster. Classic's
//! existing SDF mask (including polygons) is the reference; presenters own
//! allocation, retained scene buffers, input and repaint scheduling.
const std = @import("std");
const chrome = @import("window_chrome.zig");
const window_shape = @import("window_shape.zig");
const sdf = @import("sdf.zig");
const band_ink = @import("control_band_ink.zig");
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
    const w: f64 = @floatFromInt(memo.width);
    const h: f64 = @floatFromInt(memo.height);
    var reach: f64 = @min(memo.radius, @min(w, h) / 2);
    if (polygon) |shape| {
        reach = 0;
        for (shape.points[0..shape.count], 0..) |from, i| {
            const to = shape.points[(i + 1) % shape.count];
            const edge_reach = @min(@max(from[0], to[0]), @max(w - from[0], w - to[0]), @max(from[1], to[1]), @max(h - from[1], h - to[1]));
            reach = @max(reach, edge_reach);
        }
    }
    const depth: i32 = @intFromFloat(@ceil(reach + @as(f64, @floatFromInt(memo.border)) + 1));
    const sy = @min(depth, @divTrunc(memo.height + 1, 2));
    const sx = @min(depth, @divTrunc(memo.width + 1, 2));
    const bottom = @min(depth, memo.height - sy);
    const right = @min(depth, memo.width - sx);
    return .{
        .{ .x = 0, .y = 0, .w = memo.width, .h = sy },
        .{ .x = 0, .y = memo.height - bottom, .w = memo.width, .h = bottom },
        .{ .x = 0, .y = sy, .w = sx, .h = memo.height - sy - bottom },
        .{ .x = memo.width - right, .y = sy, .w = right, .h = memo.height - sy - bottom },
    };
}

/// `pixels` is `width` × `height` device pixels covering `box`.
pub fn paintPixels(pixels: []u32, width: usize, height: usize, memo: Memo, polygon: ?window_shape.Resolved, box: Rect) void {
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
            const coverage = sdf.coverage((@abs(depth - middle) - half) * scale);
            if (coverage <= 0) continue;
            const slot = chrome.bandSlotAt(memo.width, memo.height, memo.border, px, py) orelse continue;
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
