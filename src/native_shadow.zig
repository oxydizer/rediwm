//! A frame attachment owns the four passive leaves. Keep the empty middle
//! out of the texture allocation, including on large, translucent clients.
const std = @import("std");
const c = @import("native_scene");
const ui = @import("ui");
const chrome = ui.chrome_frame;
const Rect = ui.window_chrome.Rect;
const View = c.struct_scene_view;
const Memo = chrome.ShadowMemo;
const Plan = chrome.ShadowGeometry;

views: [4]View = @splat(.{}),
last: ?Memo = null,

fn regions(b: Rect, m: Memo, reach: f64) [4]Rect {
    // Only omit pixels fully inside the unshifted outline. Light may
    // displace the footprint on either axis, even past an entire edge.
    const inset: i32 = @intFromFloat(@ceil(reach + 1));
    const l = std.math.clamp(inset, b.x, b.x + b.w);
    const r = std.math.clamp(m.width - inset, l, b.x + b.w);
    const t = std.math.clamp(inset, b.y, b.y + b.h);
    const d = std.math.clamp(m.height - inset, t, b.y + b.h);
    return .{
        .{ .x = b.x, .y = b.y, .w = b.w, .h = t - b.y },
        .{ .x = b.x, .y = d, .w = b.w, .h = b.y + b.h - d },
        .{ .x = b.x, .y = t, .w = l - b.x, .h = d - t },
        .{ .x = r, .y = t, .w = b.x + b.w - r, .h = d - t },
    };
}

fn num(i: anytype) f64 {
    return @floatFromInt(i);
}

fn paint(v: *View, b: Rect, m: Memo, plan: Plan, clip: *const c.struct_rediwm_clip) bool {
    const w: i32 = @max(1, @as(i32, @intFromFloat(@round(num(b.w) * m.scale))));
    const h: i32 = @max(1, @as(i32, @intFromFloat(@round(num(b.h) * m.scale))));
    if (w > c.MAX_SIDE or h > c.MAX_SIDE or @as(i64, w) * h > 4 * 1024 * 1024) return false;
    const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, w, h, null, 0) orelse return false;
    defer _ = c.pixman_image_unref(image);
    const pixels = c.pixman_image_get_data(image);

    // Sample in the complete footprint's coordinate system. An identical
    // edge must quantize identically regardless of the strip partition.
    const origin_x = num(b.x - plan.bounds.x) * m.scale;
    const origin_y = num(b.y - plan.bounds.y) * m.scale;
    // Classic shaped.frag.glsl mode 2: smoothstep on the displaced SDF,
    // cut out the original shape at one physical pixel of coverage.
    for (0..@intCast(h)) |iy| {
        const y = num(plan.bounds.y) + (origin_y + (num(iy) + 0.5) * (num(b.h) * m.scale / num(h))) / m.scale;
        for (0..@intCast(w)) |ix| {
            const x = num(plan.bounds.x) + (origin_x + (num(ix) + 0.5) * (num(b.w) * m.scale / num(w))) / m.scale;
            const edge = c.rediwm_clip_distance(clip, x, y);
            const shifted = c.rediwm_clip_distance(clip, x - num(plan.offset_x), y - num(plan.offset_y));
            const t = std.math.clamp(1 - shifted / plan.softness, 0, 1);
            const a = t * t * (3 - 2 * t) * (1 - c.rediwm_coverage(edge * m.scale));
            var pixel: u32 = 0;
            inline for (plan.color, .{ 16, 8, 0, 24 }) |channel, shift| pixel |= @as(u32, @intFromFloat(@round(std.math.clamp(channel * a, 0, 1) * 255))) << shift;
            pixels[iy * @as(usize, @intCast(w)) + ix] = pixel;
        }
    }
    c.pixman_image_set_repeat(image, c.PIXMAN_REPEAT_PAD);
    _ = c.pixman_image_set_filter(image, c.PIXMAN_FILTER_BILINEAR, null, 0);
    c.replace_image(v, image);
    c.rediwm_buffer_set_source(v.buffer, .{ .width = num(w), .height = num(h) });
    c.rediwm_buffer_set_dest_size(v.buffer, b.w, b.h);
    c.rediwm_buffer_set_filter(v.buffer, c.REDIWM_FILTER_BILINEAR);
    return true;
}

pub fn hide(self: *@This()) void {
    self.last = null;
    for (&self.views) |*v| if (v.buffer != null) {
        c.rediwm_node_set_enabled(&v.buffer.*.node, false);
        c.replace_image(v, null);
    };
}

pub fn sync(self: *@This(), tree: *c.struct_rediwm_tree, box: c.struct_rediwm_snap, applied: *const c.struct_rediwm_clip, scale: f32, maximized: bool) void {
    const tokens = ui.theme.global;
    // Only use the outline already admitted for this frame, never a
    // pending shape from a theme reload. Keep the memo translation invariant.
    const clips = @import("native_frame_clip.zig");
    if (!clips.supported(applied) or applied.sector.radii[1] > 0 or
        chrome.shadowDisabled(tokens.window_shape.len == 0 or applied.poly_count > 0, maximized, tokens)) return self.hide();
    var local = applied.*;
    local.edges = .{ .x2 = num(box.width), .y2 = num(box.height) };
    const points = local.poly[0..@intCast(local.poly_count)];
    for (points) |*point| {
        point[0] -= applied.edges.x1;
        point[1] -= applied.edges.y1;
    }
    const key = if (points.len == 0) 0 else std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(points)) | 1;
    const m = Memo.capture(box.width, box.height, @floatCast(local.radii[0]), scale, false, key);
    const redraw = self.last == null or !self.last.?.eql(m);
    const plan = Plan.capture(box.width, box.height, tokens);
    for (&self.views, regions(plan.bounds, m, local.inset)) |*v, b| {
        if (b.w <= 0 or b.h <= 0) {
            if (v.buffer != null) c.rediwm_node_set_enabled(&v.buffer.*.node, false);
            continue;
        }
        const x = std.math.cast(i32, @as(i64, box.x) - tree.node.x + b.x) orelse return self.hide();
        const y = std.math.cast(i32, @as(i64, box.y) - tree.node.y + b.y) orelse return self.hide();
        if (v.buffer == null) {
            v.buffer = c.rediwm_buffer_create_bound(tree, null, null) orelse return self.hide();
            v.buffer.*.node.data = v;
            v.passive = true;
            v.physical_raster = true;
            c.rediwm_node_lower_to_bottom(&v.buffer.*.node);
        }
        if (redraw and !paint(v, b, m, plan, &local)) return self.hide();
        c.rediwm_node_set_position(&v.buffer.*.node, x, y);
        c.rediwm_node_set_enabled(&v.buffer.*.node, true);
    }
    self.last = m;
}
