//! Theme-driven pointer light along a rounded control's edges.
const std = @import("std");
const theme = @import("../theme.zig");
const paint_mod = @import("../paint.zig");
const Renderer = paint_mod.Renderer;
const Rect = paint_mod.ClipRect;

/// Smoothly fades an edge contribution by pointer distance.
fn glowNear(px: f32, py: f32, edge_x: f32, edge_y: f32, reach: f32) f32 {
    const distance = std.math.hypot(px - edge_x, py - edge_y);
    if (!(distance < reach)) return 0;
    const nearness = 1 - distance / reach;
    return nearness * nearness * (3 - 2 * nearness);
}

/// Whether `paintProximityGlowAt` can draw anything with theme `t`. Hosts
/// skip proximity sampling (and the repaints it causes) when it cannot.
pub fn proximityGlowVisible(tokens: theme.Theme) bool {
    return tokens.button_hover_glow_enabled and tokens.border_glow[3] > 0 and
        tokens.border_glow_reach > 0 and tokens.border_glow_length > 0 and tokens.border_glow_depth > 0;
}

/// Whether `paintProximityGlowAt` lights any edge of a `w`×`h` box for a
/// box-local pointer (the same edge anchors and falloff). Callers that paint
/// through an offscreen layer test this first and skip the layer otherwise.
pub fn proximityGlowLit(w: f32, h: f32, radius: f32, pointer_x: f32, pointer_y: f32, reach: f32) bool {
    if (w <= 0 or h <= 0) return false;
    const corner_radius = std.math.clamp(radius, 0, 0.5 * @min(w, h));
    const ax = std.math.clamp(pointer_x, corner_radius, w - corner_radius);
    const ay = std.math.clamp(pointer_y, corner_radius, h - corner_radius);
    return glowNear(pointer_x, pointer_y, ax, 0, reach) > 0 or
        glowNear(pointer_x, pointer_y, w, ay, reach) > 0 or
        glowNear(pointer_x, pointer_y, ax, h, reach) > 0 or
        glowNear(pointer_x, pointer_y, 0, ay, reach) > 0;
}

/// Shared edge-light painter for buttons and other interactive surfaces.
/// Pointer coordinates are local to `box`.
pub fn paintProximityGlowAt(
    renderer: *Renderer,
    box: Rect,
    radius: f32,
    proximity_distance: f32,
    proximity_x: f32,
    proximity_y: f32,
) void {
    const palette = renderer.palette orelse theme.global;
    if (!proximityGlowVisible(palette) or proximity_distance >= std.math.inf(f32) or
        box.w <= 0 or box.h <= 0)
        return;

    const corner_radius = std.math.clamp(radius, 0, 0.5 * @min(box.w, box.h));
    const reach = palette.border_glow_reach;
    const pointer_x = proximity_x;
    const pointer_y = proximity_y;

    const Edge = struct {
        x: f32,
        y: f32,
        near: f32,
        /// The edge runs vertically, so its falloff is measured along y.
        vertical: bool,
        /// The edge is the left or top edge.
        negative: bool,
    };

    const edges = [_]Edge{
        .{
            .x = std.math.clamp(pointer_x, corner_radius, box.w - corner_radius),
            .y = 0,
            .near = glowNear(
                pointer_x,
                pointer_y,
                std.math.clamp(pointer_x, corner_radius, box.w - corner_radius),
                0,
                reach,
            ),
            .vertical = false,
            .negative = true,
        },
        .{
            .x = box.w,
            .y = std.math.clamp(pointer_y, corner_radius, box.h - corner_radius),
            .near = glowNear(
                pointer_x,
                pointer_y,
                box.w,
                std.math.clamp(pointer_y, corner_radius, box.h - corner_radius),
                reach,
            ),
            .vertical = true,
            .negative = false,
        },
        .{
            .x = std.math.clamp(pointer_x, corner_radius, box.w - corner_radius),
            .y = box.h,
            .near = glowNear(
                pointer_x,
                pointer_y,
                std.math.clamp(pointer_x, corner_radius, box.w - corner_radius),
                box.h,
                reach,
            ),
            .vertical = false,
            .negative = false,
        },
        .{
            .x = 0,
            .y = std.math.clamp(pointer_y, corner_radius, box.h - corner_radius),
            .near = glowNear(
                pointer_x,
                pointer_y,
                0,
                std.math.clamp(pointer_y, corner_radius, box.h - corner_radius),
                reach,
            ),
            .vertical = true,
            .negative = true,
        },
    };

    var active = false;
    for (edges) |edge| {
        if (edge.near > 0) {
            active = true;
            break;
        }
    }
    if (!active) return;

    const scale = renderer.scale;
    var dx0 = box.x * scale;
    var dy0 = box.y * scale;
    var dx1 = (box.x + box.w) * scale;
    var dy1 = (box.y + box.h) * scale;
    if (renderer.effectiveClip()) |clip| {
        dx0 = @max(dx0, clip.x * scale);
        dy0 = @max(dy0, clip.y * scale);
        dx1 = @min(dx1, (clip.x + clip.w) * scale);
        dy1 = @min(dy1, (clip.y + clip.h) * scale);
    }

    const x0: i32 = @intFromFloat(@floor(@max(0, dx0)));
    const y0: i32 = @intFromFloat(@floor(@max(0, dy0)));
    const x1: i32 = @intFromFloat(@ceil(@min(@as(f32, @floatFromInt(renderer.width)), dx1)));
    const y1: i32 = @intFromFloat(@ceil(@min(@as(f32, @floatFromInt(renderer.height)), dy1)));
    if (x0 >= x1 or y0 >= y1) return;

    const length = palette.border_glow_length;
    const depth = palette.border_glow_depth;
    const red = paint_mod.toColor(palette.border_glow);
    const dark = paint_mod.toColor(.{ 0, 0, 0, palette.border_glow[3] * 0.35 });
    const shape = .{
        .x = box.x * scale,
        .y = box.y * scale,
        .w = box.w * scale,
        .h = box.h * scale,
        .radius = radius * scale,
    };

    // Every edge term is (falloff along the edge) * (falloff by depth), each
    // a function of one axis only. The top and bottom edges share their
    // along-x falloff, left and right their along-y one, so a column needs
    // three exponentials and a row three, instead of eight per pixel. The
    // products keep the per-pixel order (near * along * depth * coverage),
    // so the result is bit-identical; an unlit edge contributes 0.
    const top = edges[0].near;
    const right = edges[1].near;
    const bottom = edges[2].near;
    const left = edges[3].near;
    const anchor_x = edges[0].x;
    const anchor_y = edges[1].y;
    const chunk = 256;
    var top_along: [chunk]f32 = undefined;
    var bottom_along: [chunk]f32 = undefined;
    var from_left: [chunk]f32 = undefined;
    var from_right: [chunk]f32 = undefined;

    // `blendPixel` moves a channel by at most alpha * a * max(channel, 1),
    // and rounds to bytes: below a quarter of a byte step nothing changes, so
    // skipping such faint blends (most of a large surface) is exact. Scaling
    // by coverage <= 1 is monotonic, so it is applied after the test.
    const near_min = 0.25 / (255 * red.a * @max(1, @max(red.r, @max(red.g, red.b))));
    const far_min = 0.25 / (255 * dark.a);

    renderer.clean = false;
    var cx0 = x0;
    while (cx0 < x1) : (cx0 += chunk) {
        const cx1 = @min(x1, cx0 + chunk);
        var max_top: f32 = 0;
        var max_bottom: f32 = 0;
        var max_left: f32 = 0;
        var max_right: f32 = 0;
        for (0..@intCast(cx1 - cx0)) |i| {
            const sx = @as(f32, @floatFromInt(cx0 + @as(i32, @intCast(i)))) + 0.5;
            const logical_x = sx / scale;
            const along_ratio = (logical_x - box.x - anchor_x) / length;
            const along_falloff = @exp(-2 * along_ratio * along_ratio);
            top_along[i] = top * along_falloff;
            bottom_along[i] = bottom * along_falloff;
            from_left[i] = @exp(-@max(0, logical_x - box.x) / depth);
            from_right[i] = @exp(-@max(0, box.x + box.w - logical_x) / depth);
            max_top = @max(max_top, top_along[i]);
            max_bottom = @max(max_bottom, bottom_along[i]);
            max_left = @max(max_left, from_left[i]);
            max_right = @max(max_right, from_right[i]);
        }

        var py = y0;
        while (py < y1) : (py += 1) {
            const sy = @as(f32, @floatFromInt(py)) + 0.5;
            const logical_y = sy / scale;
            const along_ratio = (logical_y - box.y - anchor_y) / length;
            const along_falloff = @exp(-2 * along_ratio * along_ratio);
            const right_along = right * along_falloff;
            const left_along = left * along_falloff;
            const from_top = @exp(-@max(0, logical_y - box.y) / depth);
            const from_bottom = @exp(-@max(0, box.y + box.h - logical_y) / depth);
            // Upper bounds of this row's alphas: skip it when both are faint.
            const row_near = @max(@max(max_top * from_top, right_along * max_right), @max(max_bottom * from_bottom, left_along * max_left));
            const row_far = @max(@max(max_top * from_bottom, right_along * max_left), @max(max_bottom * from_top, left_along * max_right));
            if (row_near < near_min and row_far < far_min) continue;
            const row: usize = @intCast(py * renderer.width);

            var px = cx0;
            while (px < cx1) : (px += 1) {
                const i: usize = @intCast(px - cx0);
                const near_raw = @max(
                    @max(top_along[i] * from_top, right_along * from_right[i]),
                    @max(bottom_along[i] * from_bottom, left_along * from_left[i]),
                );
                const far_raw = @max(
                    @max(top_along[i] * from_bottom, right_along * from_left[i]),
                    @max(bottom_along[i] * from_top, left_along * from_right[i]),
                );
                if (near_raw < near_min and far_raw < far_min) continue;

                const sx = @as(f32, @floatFromInt(px)) + 0.5;
                const coverage = paint_mod.sdf.coverage(paint_mod.sdf.sdRoundedBox(
                    sx,
                    sy,
                    shape.x,
                    shape.y,
                    shape.w,
                    shape.h,
                    shape.radius,
                ));
                if (coverage <= 0) continue;
                const near_alpha = near_raw * coverage;
                const far_alpha = far_raw * coverage;

                const index = row + @as(usize, @intCast(px));
                if (near_alpha >= near_min) paint_mod.blendPixel(&renderer.pixels[index], red, near_alpha);
                if (far_alpha >= far_min) paint_mod.blendPixel(&renderer.pixels[index], dark, far_alpha);
            }
        }
    }
}
