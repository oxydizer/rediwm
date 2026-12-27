//! Project the shared scene-graph rounded rectangle into a native output.
//! This is shape coverage, never an inferred client alpha or opaque fill.
const std = @import("std");
const c = @import("native_scene");
const Box = c.struct_rediwm_snap;
pub const Shape = c.struct_native_frame_clip;

fn number(i: i32) f64 {
    return @floatFromInt(i);
}

pub fn radius(wanted: f32, box: Box) f32 {
    if (!std.math.isFinite(wanted) or wanted <= 0 or box.width <= 0 or box.height <= 0) return 0;
    return @min(wanted, @as(f32, @floatFromInt(@min(box.width, box.height))) / 2);
}

pub fn resolve(box: Box, r: f32) c.struct_rediwm_clip {
    const spec: c.struct_rediwm_clip_spec = .{
        .width = box.width,
        .height = box.height,
        .radii = @splat(@floatCast(radius(r, box))),
    };
    return c.rediwm_clip_resolve(.{ .scale = 1 }, number(box.x), number(box.y), &spec);
}

pub fn logical(clip: [*c]const c.struct_rediwm_clip) Shape {
    if (clip == null or clip.*.radii[0] <= 0) return .{};
    const box = c.rediwm_edges_snap(clip.*.edges);
    return .{ .box = box, .radius = radius(@floatCast(clip.*.radii[0]), box) };
}

pub fn physical(clip: [*c]const c.struct_rediwm_clip, head: *const c.struct_output_head) Shape {
    const model = logical(clip);
    if (model.radius == 0 or head.box.width <= 0 or head.box.height <= 0) return .{};
    const box = c.output_pixels(head, model.box);
    const scale = @min(number(head.pixels.width) / number(head.box.width), number(head.pixels.height) / number(head.box.height));
    return .{ .box = box, .radius = radius(@floatCast(scale * model.radius), box) };
}

pub fn translate(shape: Shape, x: i32, y: i32) Shape {
    if (shape.radius == 0) return .{};
    var result = shape;
    result.box.x = c.rediwm_node_coordinate(@as(i64, shape.box.x) - x);
    result.box.y = c.rediwm_node_coordinate(@as(i64, shape.box.y) - y);
    return result;
}

pub fn distance(shape: Shape, x: f64, y: f64) f64 {
    const b = shape.box;
    const radii: [4]f64 = @splat(@floatCast(shape.radius));
    return c.rediwm_sd_rounded_box(x, y, number(b.x), number(b.y), number(b.width), number(b.height), &radii);
}

pub fn filled(shape: Shape, destination: Box) bool {
    if (shape.radius <= 0 or destination.width <= 0 or destination.height <= 0) return true;
    const x1 = number(destination.x) + 0.5;
    const y1 = number(destination.y) + 0.5;
    const x2 = x1 + number(destination.width) - 1;
    const y2 = y1 + number(destination.height) - 1;
    // A rounded rectangle is convex: its fully covered inner contour can
    // enclose all four corners without needing a software mask.
    return distance(shape, x1, y1) <= -0.5 and distance(shape, x1, y2) <= -0.5 and
        distance(shape, x2, y1) <= -0.5 and distance(shape, x2, y2) <= -0.5;
}

pub fn newMask(shape: Shape, destination: Box, opacity: f32) ?*c.pixman_image_t {
    if (destination.width <= 0 or destination.height <= 0) return null;
    const image = c.pixman_image_create_bits(c.PIXMAN_a8, destination.width, destination.height, null, 0) orelse return null;
    const data: [*]u8 = @ptrCast(c.pixman_image_get_data(image));
    const stride: usize = @intCast(c.pixman_image_get_stride(image));
    const height: usize = @intCast(destination.height);
    const left = @max(@as(i64, destination.x), shape.box.x);
    const right = @min(@as(i64, destination.x) + destination.width, @as(i64, shape.box.x) + shape.box.width);
    const top = @max(@as(i64, destination.y), shape.box.y);
    const bottom = @min(@as(i64, destination.y) + destination.height, @as(i64, shape.box.y) + shape.box.height);
    @memset(data[0 .. stride * height], 0);
    if (left >= right or top >= bottom) return image;
    const alpha = @as(u8, @intFromFloat(@round(255 * std.math.clamp(opacity, 0, 1))));
    const x0: usize = @intCast(left - destination.x);
    const x1: usize = @intCast(right - destination.x);
    const r = @as(f64, shape.radius) + 1;
    const b = shape.box;
    const cut_left = @min(right, @max(left, @as(i64, b.x) + @as(i64, @intFromFloat(@ceil(r)))));
    const cut_right = @max(cut_left, @min(right, @as(i64, b.x) + b.width - @as(i64, @intFromFloat(@ceil(r)))));
    var y = top;
    while (y < bottom) : (y += 1) {
        const row = data + @as(usize, @intCast(y - destination.y)) * stride;
        @memset(row[x0..x1], alpha);
        if (@as(f64, @floatFromInt(y - b.y)) >= r and @as(f64, @floatFromInt(@as(i64, b.y) + b.height - 1 - y)) >= r) continue;
        // Only the corners need SDF evaluation. Interior scanlines stay a
        // memset. Match the exact one-device-pixel ramp of SHADER_SHAPED.
        var x = left;
        while (x < right) : (x += 1) {
            if (x >= cut_left and x < cut_right) {
                x = cut_right - 1;
                continue;
            }
            const cov = c.rediwm_coverage(distance(shape, @as(f64, @floatFromInt(x)) + 0.5, @as(f64, @floatFromInt(y)) + 0.5));
            row[@intCast(x - destination.x)] = @intFromFloat(@round(@as(f64, @floatFromInt(alpha)) * cov));
        }
    }
    return image;
}
