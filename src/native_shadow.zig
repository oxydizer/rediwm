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

fn regions(b: Rect, m: Memo) [4]Rect {
    // Only omit pixels fully inside the unshifted outline. Light may
    // displace the footprint on either axis, even past an entire edge.
    const inset: i32 = @intFromFloat(@ceil(m.radius + 1));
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

fn paint(v: *View, b: Rect, m: Memo, plan: Plan) bool {
    const w: i32 = @max(1, @as(i32, @intFromFloat(@round(num(b.w) * m.scale))));
    const h: i32 = @max(1, @as(i32, @intFromFloat(@round(num(b.h) * m.scale))));
    if (w > c.MAX_SIDE or h > c.MAX_SIDE or @as(i64, w) * h > 4 * 1024 * 1024) return false;
    const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, w, h, null, 0) orelse return false;
    defer _ = c.pixman_image_unref(image);
    const pixels = c.pixman_image_get_data(image);
    const radii = chrome.Outline.init(m.radius, null).radii;
    // Classic shaped.frag.glsl mode 2: smoothstep on the displaced SDF,
    // cut out the original shape at one physical pixel of coverage.
    for (0..@intCast(h)) |iy| {
        const y = num(b.y) + (num(iy) + 0.5) * num(b.h) / num(h);
        for (0..@intCast(w)) |ix| {
            const x = num(b.x) + (num(ix) + 0.5) * num(b.w) / num(w);
            const edge = c.rediwm_sd_rounded_box(x, y, 0, 0, num(m.width), num(m.height), &radii);
            const shifted = c.rediwm_sd_rounded_box(x, y, num(plan.offset_x), num(plan.offset_y), num(m.width), num(m.height), &radii);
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

pub fn sync(self: *@This(), tree: *c.struct_rediwm_tree, box: c.struct_rediwm_snap, radius: f32, scale: f32, maximized: bool) void {
    const tokens = ui.theme.global;
    if (chrome.shadowDisabled(tokens.window_shape.len == 0, maximized, tokens)) return self.hide();
    const m = Memo.capture(box.width, box.height, radius, scale, false, 0);
    const redraw = self.last == null or !self.last.?.eql(m);
    const plan = Plan.capture(box.width, box.height, tokens);
    for (&self.views, regions(plan.bounds, m)) |*v, b| {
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
        if (redraw and !paint(v, b, m, plan)) return self.hide();
        c.rediwm_node_set_position(&v.buffer.*.node, x, y);
        c.rediwm_node_set_enabled(&v.buffer.*.node, true);
    }
    self.last = m;
}
