// Geometry controls density and input. Coverage only affects drawing and
// the choice of output that releases a presentation barrier.
const c = @import("native_scene");
const frame_clip = @import("native_frame_clip.zig");
const View = c.struct_scene_view;
const Head = c.struct_output_head;
const Draw = c.struct_scene_draw;

fn bit(index: c_uint) u32 {
    return @as(u32, 1) << @intCast(index);
}

pub export fn output_preferred_scale(heads: [*c]const Head, count: c_uint, mask: u32, requested: ?*const Head) u32 {
    var scale: u32 = c.SCALE_UNIT;
    if (count == 0) return scale;
    // Before the first buffer, prefer the requested fullscreen output.
    if (mask == 0) {
        const index = if (requested) |head| head.index else 0;
        return @max(scale, heads[if (index < count) index else 0].mode.scale);
    }
    for (heads[0..count], 0..) |head, i| {
        if (mask & bit(@intCast(i)) != 0) scale = @max(scale, head.mode.scale);
    }
    return scale;
}

pub export fn pacing_head(view: *const View) c_uint {
    if (view.visible_outputs == 0) return view.primary;
    if (view.visible_outputs & bit(view.primary) != 0) return view.primary;
    const first = @ctz(view.visible_outputs);
    return if (first < c.MAX_HEADS) first else view.primary;
}

// A client opaque-region hint cannot establish full coverage.
fn covers(view: *const View) bool {
    const content = &view.item.content;
    const box = content.src_box;
    return content.opacity == 1 and view.mask == null and
        c.pixman_image_get_format(view.buffer.*.image) == c.PIXMAN_x8r8g8b8 and
        content.transform == c.WL_OUTPUT_TRANSFORM_NORMAL and
        box.x == 0 and box.y == 0 and box.width == @as(f64, @floatFromInt(view.item.width)) and
        box.height == @as(f64, @floatFromInt(view.item.height));
}

pub export fn cull_covered(server: *c.struct_server) void {
    const count = server.draws.size / @sizeOf(Draw);
    if (count == 0) return;
    const draws: [*]Draw = @ptrCast(@alignCast(server.draws.data.?));
    var covered: c.pixman_region32_t = undefined;
    c.pixman_region32_init(&covered);
    defer c.pixman_region32_fini(&covered);
    var valid = true;
    var i = count;
    while (i != 0) {
        i -= 1;
        const draw = &draws[i];
        const box = draw.target;
        const rect: c.pixman_box32_t = .{ .x1 = box.x, .y1 = box.y, .x2 = box.x + box.width, .y2 = box.y + box.height };
        if (valid and c.pixman_region32_contains_rectangle(&covered, &rect) == c.PIXMAN_REGION_IN) {
            draw.view = null;
            continue;
        }
        draw.view.*.visible_outputs |= bit(draw.head);
        if (draw.view.*.preview_source) |source| source.*.preview_visible_outputs |= bit(draw.head);
        // If region allocation fails, draw every remaining lower layer.
        if (valid and covers(draw.view)) {
            const shape = draw.frame_clip;
            if (frame_clip.sector(shape) or frame_clip.polygon(shape)) continue; // no rectangular opaque core assumed
            if (!frame_clip.active(shape)) {
                valid = c.pixman_region32_union_rect(&covered, &covered, box.x, box.y, @intCast(box.width), @intCast(box.height)) != 0;
            } else {
                const clip = frame_clip.resolve(shape.box, shape.radius);
                var safe: [3]c.struct_rediwm_snap = undefined;
                const n = c.rediwm_clip_opaque(&clip, &safe);
                for (safe[0..@intCast(n)]) |core| {
                    const x = @max(box.x, core.x);
                    const y = @max(box.y, core.y);
                    const right = @min(@as(i64, box.x) + box.width, @as(i64, core.x) + core.width);
                    const bottom = @min(@as(i64, box.y) + box.height, @as(i64, core.y) + core.height);
                    if (right <= x or bottom <= y) continue;
                    if (c.pixman_region32_union_rect(&covered, &covered, x, y, @intCast(right - x), @intCast(bottom - y)) == 0) {
                        valid = false;
                        break;
                    }
                }
            }
        }
    }
    var kept: usize = 0;
    for (draws[0..count], 0..) |*draw, index| {
        if (draw.view == null) continue;
        if (kept != index) draws[kept] = draw.*;
        kept += 1;
    }
    server.draws.size = kept * @sizeOf(Draw);
}
