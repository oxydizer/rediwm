//! A frame attachment owns the passive leaves. Keep the empty middle out of
//! the texture allocation, including on large, translucent clients.
//!
//! A shadow has the same corners at every size of its window, and along the
//! edges between them every line of it is like the next. So four corners and
//! one line of each edge are painted once, and the lines are stretched: while a
//! window is resized, and a held seam gives two of them a new size with every
//! motion of the pointer, nothing is painted. A frame too small for that, or
//! with an outline that has no straight edge to stretch, gets four whole strips
//! for each size.
const std = @import("std");
const c = @import("native_scene");
const ui = @import("ui");
const chrome = ui.chrome_frame;
const Rect = ui.window_chrome.Rect;
const View = c.struct_scene_view;
const Memo = chrome.ShadowMemo;
const Plan = chrome.ShadowGeometry;

views: [8]View = @splat(.{}),
last: ?Look = null,
/// How many leaves were painted, for the test.
painted: usize = 0,

const Look = union(enum) { whole: Memo, sliced: Sliced };

/// What the corners and lines depend on: everything but the frame's size.
const Sliced = struct {
    memo: Memo,
    x: Cut,
    y: Cut,
    /// The outline's points, each from the end of the frame it is near.
    points: u64,
};

/// Where a frame can be stretched along one axis.
const Cut = struct {
    /// Logical px from either end of the frame to the stretched part.
    first: i32,
    last: i32,
    /// How far in from either side the outline runs there.
    near: i32,
    far: i32,
};

/// Corners end on whole device pixels at every quarter of a scale.
fn whole(value: f64) i32 {
    return @intFromFloat(@ceil(value / 4) * 4);
}

/// The longest stretch of `size` that no point of the outline is near, if the
/// outline runs straight through it on both sides, `across` being the size the
/// other way. `reach`: how far a point changes the shadow.
fn cut(points: []const [2]f64, axis: usize, size: i32, across: i32, corner: f64, reach: f64) ?Cut {
    var from = corner;
    var to = num(size) - corner;
    var near: f64 = 0;
    var far: f64 = 0;
    if (points.len != 0) {
        from = 0;
        to = 0;
        for (points) |point| {
            var next = std.math.inf(f64);
            for (points) |other| {
                if (other[axis] > point[axis]) next = @min(next, other[axis]);
            }
            if (next != std.math.inf(f64) and next - point[axis] > to - from) {
                from = point[axis];
                to = next;
            }
        }
        var lines: [2]f64 = undefined;
        var count: usize = 0;
        for (points, 0..) |a, i| {
            const b = points[(i + 1) % points.len];
            if (@min(a[axis], b[axis]) > from or @max(a[axis], b[axis]) < to) continue;
            if (count == 2 or a[1 - axis] != b[1 - axis]) return null;
            lines[count] = a[1 - axis];
            count += 1;
        }
        if (count != 2) return null;
        near = @min(lines[0], lines[1]);
        far = num(across) - @max(lines[0], lines[1]);
    }
    const result: Cut = .{ .first = whole(from + reach), .last = whole(num(size) - to + reach), .near = whole(near + 1), .far = whole(far + 1) };
    return if (result.first + result.last < size and result.near + result.far < across) result else null;
}

fn slice(m: Memo, plan: Plan, points: []const [2]f64) ?Sliced {
    const reach = plan.softness + @max(@abs(num(plan.offset_x)), @abs(num(plan.offset_y))) + 2;
    const x = cut(points, 0, m.width, m.height, m.radius, reach) orelse return null;
    const y = cut(points, 1, m.height, m.width, m.radius, reach) orelse return null;
    var hash = std.hash.Wyhash.init(points.len);
    for (points) |point| for ([_]f64{ num(m.width), num(m.height) }, [_]Cut{ x, y }, point) |size, part, at| {
        const last = at > num(part.first);
        hash.update(&.{@intFromBool(last)});
        hash.update(std.mem.asBytes(&(if (last) size - at else at)));
    };
    var memo = m;
    memo.width = 0;
    memo.height = 0;
    memo.shape = 0;
    return .{ .memo = memo, .x = x, .y = y, .points = hash.final() };
}

/// Four corners, then the top, bottom, left and right edge.
fn slices(b: Rect, m: Memo, s: Sliced) [8]Rect {
    const left = s.x.first;
    const right = m.width - s.x.last;
    const top = s.y.first;
    const bottom = m.height - s.y.last;
    const end_x = b.x + b.w;
    const end_y = b.y + b.h;
    // Within the frame there is no shadow. With a large offset one of its
    // sides can lie there as a whole.
    const above = @max(b.y, s.x.near);
    const below = @min(end_y, m.height - s.x.far);
    const before = @max(b.x, s.y.near);
    const after = @min(end_x, m.width - s.y.far);
    return .{
        .{ .x = b.x, .y = b.y, .w = left - b.x, .h = top - b.y },
        .{ .x = right, .y = b.y, .w = end_x - right, .h = top - b.y },
        .{ .x = b.x, .y = bottom, .w = left - b.x, .h = end_y - bottom },
        .{ .x = right, .y = bottom, .w = end_x - right, .h = end_y - bottom },
        .{ .x = left, .y = b.y, .w = right - left, .h = above - b.y },
        .{ .x = left, .y = below, .w = right - left, .h = end_y - below },
        .{ .x = b.x, .y = top, .w = before - b.x, .h = bottom - top },
        .{ .x = after, .y = top, .w = end_x - after, .h = bottom - top },
    };
}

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

/// Which way one line stands for all.
const Stretch = enum { none, across, down };

fn paint(v: *View, b: Rect, m: Memo, plan: Plan, clip: *const c.struct_rediwm_clip, stretch: Stretch) bool {
    const w: i32 = if (stretch == .across) 1 else @max(1, @as(i32, @intFromFloat(@round(num(b.w) * m.scale))));
    const h: i32 = if (stretch == .down) 1 else @max(1, @as(i32, @intFromFloat(@round(num(b.h) * m.scale))));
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
    c.rediwm_buffer_set_filter(v.buffer, c.REDIWM_FILTER_BILINEAR);
    return true;
}

fn drop(v: *View) void {
    if (v.buffer == null) return;
    c.rediwm_node_set_enabled(&v.buffer.*.node, false);
    c.replace_image(v, null);
}

pub fn hide(self: *@This()) void {
    self.last = null;
    for (&self.views) |*v| drop(v);
}

pub fn sync(self: *@This(), tree: *c.struct_rediwm_tree, box: c.struct_rediwm_snap, applied: *const c.struct_rediwm_clip, scale: f32, maximized: bool) void {
    const tokens = ui.theme.global;
    // Only use the outline already admitted for this frame, never a
    // pending shape from a theme reload. Keep the memo translation invariant.
    const clips = @import("native_frame_clip.zig");
    if (!clips.supported(applied) or applied.sector.radii[1] > 0 or
        chrome.shadowDisabled(true, maximized, tokens)) return self.hide();
    var local = applied.*;
    local.edges = .{ .x2 = num(box.width), .y2 = num(box.height) };
    const points = local.poly[0..@intCast(local.poly_count)];
    for (points) |*point| {
        point[0] -= applied.edges.x1;
        point[1] -= applied.edges.y1;
    }
    const key = if (points.len == 0) 0 else std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(points)) | 1;
    const m = Memo.capture(box.width, box.height, @floatCast(local.radii[0]), scale, false, key);
    const plan = Plan.capture(box.width, box.height, tokens);
    const sliced = slice(m, plan, points);
    const look: Look = if (sliced) |s| .{ .sliced = s } else .{ .whole = m };
    const redraw = if (self.last) |last| switch (last) {
        .whole => |old| look != .whole or !old.eql(m),
        .sliced => |old| look != .sliced or !std.meta.eql(old, look.sliced),
    } else true;
    const empty: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    const parts = if (sliced) |s| slices(plan.bounds, m, s) else regions(plan.bounds, m, local.inset) ++ @as([4]Rect, @splat(empty));
    for (&self.views, parts, 0..) |*v, b, i| {
        if (b.w <= 0 or b.h <= 0) {
            drop(v);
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
        if (redraw or v.buffer.*.image == null) {
            const stretch: Stretch = if (sliced == null or i < 4) .none else if (i < 6) .across else .down;
            if (!paint(v, b, m, plan, &local, stretch)) return self.hide();
            self.painted +|= 1;
        }
        c.rediwm_buffer_set_dest_size(v.buffer, b.w, b.h);
        c.rediwm_node_set_position(&v.buffer.*.node, x, y);
        c.rediwm_node_set_enabled(&v.buffer.*.node, true);
    }
    self.last = look;
}
