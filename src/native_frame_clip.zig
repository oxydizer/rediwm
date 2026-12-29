//! Project the shared scene-graph rounded rectangle, polygon or sector into a native output.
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

/// Whether this renderer paints, clips and hits a polygon. A frame keeps the
/// theme's rounded corners where it does not.
pub const polygon_ready = !@hasDecl(c, "vulkan_start");

/// A frame's outline: `points`, from the top left of `box`.
pub fn resolvePolygon(box: Box, points: []const [2]f64) c.struct_rediwm_clip {
    var spec: c.struct_rediwm_clip_spec = .{ .width = box.width, .height = box.height, .poly_count = @intCast(points.len) };
    @memcpy(spec.poly[0..points.len], points);
    return c.rediwm_clip_resolve(.{ .scale = 1 }, number(box.x), number(box.y), &spec);
}

/// Whether a resolved clip cuts anything off its box.
pub fn shaped(clip: *const c.struct_rediwm_clip) bool {
    return clip.radii[0] > 0 or clip.poly_count > 0;
}

pub fn sector(shape: Shape) bool {
    return shape.sector.radii[1] > 0;
}

pub fn sectorUniforms(shape: Shape) [4][2]f32 {
    return .{ shape.sector.center, shape.sector.radii, shape.sector.axis, shape.sector.half_angle };
}

pub fn polygon(shape: Shape) bool {
    return shape.poly_count >= 3 and shape.poly_count <= c.REDIWM_POLY_MAX;
}

fn projectPolygon(clip: *const c.struct_rediwm_clip, logical_box: Box, box: Box) Shape {
    var result: Shape = .{ .box = box, .poly_count = clip.poly_count };
    const horizontal = [2]c_int{ 1, 0 };
    const vertical = [2]c_int{ 0, 1 };
    c.rediwm_device_points(&result.poly[0][0], &clip.poly[0][0], clip.poly_count, logical_box, number(box.width), number(box.height), &horizontal, &vertical);
    result.poly[@intCast(clip.poly_count)] = result.poly[0];
    return result;
}

pub fn active(shape: Shape) bool {
    return shape.radius > 0 or sector(shape) or polygon(shape);
}

// Common denominator for input, software fallback and non-GLES backends.
pub fn supported(clip: [*c]const c.struct_rediwm_clip) bool {
    if (clip == null) return true;
    if (clip.*.poly_count != 0) {
        if (!polygon_ready or clip.*.poly_count < 3 or clip.*.poly_count > c.REDIWM_POLY_MAX or
            clip.*.sector.radii[1] != 0 or clip.*.sector_texture_height != 0 or clip.*.border != 0 or clip.*.glow_radius != 0) return false;
        for (clip.*.poly[0..@intCast(clip.*.poly_count)]) |p| if (!std.math.isFinite(p[0]) or !std.math.isFinite(p[1])) return false;
        const box = c.rediwm_edges_snap(clip.*.edges);
        return box.width > 0 and box.height > 0;
    }
    if (clip.*.sector.radii[1] == 0) return clip.*.sector_texture_height == 0;
    return c.rediwm_sector_validate(&clip.*.sector) and clip.*.poly_count == 0 and
        clip.*.sector_texture_height == 0 and clip.*.border == 0 and clip.*.glow_radius == 0;
}

// Only retained, noninteractive GPU preview layers may use polar sampling.
// Existing flat sectors, client surfaces and capture paths keep their guards.
pub fn drawable(server: *const c.struct_server, view: *const c.struct_scene_view) bool {
    const clip = view.item.clip;
    if (supported(clip)) return true;
    if ((!@hasDecl(c, "gles_start") and !@hasDecl(c, "vulkan_start")) or server.graphics == null or !view.preview_layer or
        view.surface != null or view.preview_source == null or clip == null) return false;
    if (clip.*.sector.radii[1] <= 0 or !c.rediwm_sector_validate(&clip.*.sector) or clip.*.poly_count != 0 or clip.*.glow_radius != 0 or
        !(clip.*.sector_texture_height > 0) or !std.math.isFinite(clip.*.sector_texture_height) or
        clip.*.border < 0 or !std.math.isFinite(clip.*.border)) return false;
    const rect = view.item.content.sector_rect;
    for (rect) |v| if (!std.math.isFinite(v)) return false;
    for (clip.*.border_color) |v| if (!std.math.isFinite(v)) return false;
    return rect[2] >= 0 and rect[3] >= 0 and (rect[2] == 0 or rect[3] > 0);
}

fn projectedSector(clip: *const c.struct_rediwm_clip, box: Box, x: i32, y: i32, scale: f64, origin: [2]c_int) Shape {
    // Clint composes upright; the final DRM copy owns the connector's
    // rotation/reflection. Applying it here would rotate the sector twice.
    const view: c.struct_rediwm_sector_device_view = .{
        .logical_x = number(x),
        .logical_y = number(y),
        .scale = scale,
        .ex = .{ 1, 0 },
        .ey = .{ 0, 1 },
    };
    const projection = c.rediwm_sector_device_project(&clip.sector, clip.sector_texture_height, &origin, &view);
    // Match scene_output_draw.c: one device pixel minimum for a positive ring.
    const border: f32 = @floatCast(clip.border * scale);
    return .{
        .box = box,
        .sector = projection.sector,
        .sector_height = projection.texture_height,
        .sector_border = if (clip.border > 0) @max(1, @round(border)) else 0,
        .sector_color = if (clip.border > 0) clip.border_color else @splat(0),
    };
}

pub fn logical(clip: [*c]const c.struct_rediwm_clip) Shape {
    if (clip == null) return .{};
    const box = c.rediwm_edges_snap(clip.*.edges);
    if (clip.*.sector.radii[1] > 0)
        return projectedSector(clip, box, 0, 0, 1, .{ box.x, box.y });
    if (clip.*.poly_count != 0 and supported(clip)) return projectPolygon(clip, box, box);
    if (clip.*.radii[0] <= 0) return .{};
    return .{ .box = box, .radius = radius(@floatCast(clip.*.radii[0]), box) };
}

pub fn physical(clip: [*c]const c.struct_rediwm_clip, head: *const c.struct_output_head) Shape {
    const model = logical(clip);
    if (!active(model) or head.box.width <= 0 or head.box.height <= 0) return .{};
    const box = c.output_pixels(head, model.box);
    if (polygon(model)) return projectPolygon(clip, model.box, box);
    const scale = @min(number(head.pixels.width) / number(head.box.width), number(head.pixels.height) / number(head.box.height));
    if (sector(model)) {
        const origin: [2]c_int = .{
            c.rediwm_node_coordinate(@as(i64, box.x) - head.pixels.x),
            c.rediwm_node_coordinate(@as(i64, box.y) - head.pixels.y),
        };
        return projectedSector(clip, box, head.box.x, head.box.y, scale, origin);
    }
    return .{ .box = box, .radius = radius(@floatCast(scale * model.radius), box) };
}

pub fn translate(shape: Shape, x: i32, y: i32) Shape {
    if (!active(shape)) return .{};
    var result = shape;
    result.box.x = c.rediwm_node_coordinate(@as(i64, shape.box.x) - x);
    result.box.y = c.rediwm_node_coordinate(@as(i64, shape.box.y) - y);
    return result;
}

fn asPolygon(shape: Shape) c.struct_rediwm_clip {
    var clip: c.struct_rediwm_clip = .{ .poly_count = shape.poly_count };
    for (shape.poly[0..@intCast(shape.poly_count)], 0..) |p, i| {
        clip.poly[i] = .{ number(shape.box.x) + p[0], number(shape.box.y) + p[1] };
    }
    return clip;
}

pub fn distance(shape: Shape, x: f64, y: f64) f64 {
    if (polygon(shape)) return c.rediwm_clip_distance(&asPolygon(shape), x, y);
    const b = shape.box;
    if (sector(shape)) {
        const projected: c.struct_rediwm_sector = .{
            .center = .{ shape.sector.center[0], shape.sector.center[1] },
            .radii = .{ shape.sector.radii[0], shape.sector.radii[1] },
            .axis = .{ shape.sector.axis[0], shape.sector.axis[1] },
            .half_angle = .{ shape.sector.half_angle[0], shape.sector.half_angle[1] },
        };
        return c.rediwm_sd_sector(x - number(b.x), y - number(b.y), &projected);
    }
    const radii: [4]f64 = @splat(@floatCast(shape.radius));
    return c.rediwm_sd_rounded_box(x, y, number(b.x), number(b.y), number(b.width), number(b.height), &radii);
}

pub fn filled(shape: Shape, destination: Box) bool {
    if (!active(shape) or destination.width <= 0 or destination.height <= 0) return true;
    // Four corners cannot prove coverage of a nonconvex outline.
    if (sector(shape) or polygon(shape)) return false;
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
    @memset(data[0 .. stride * height], 0);
    const alpha = @as(u8, @intFromFloat(@round(255 * std.math.clamp(opacity, 0, 1))));
    if (sector(shape) or polygon(shape)) {
        const poly = if (polygon(shape)) asPolygon(shape) else null;
        // Like the shader and rediwm_clip_distance, use the analytic
        // sector across the leaf's draw quad. Do not additionally cut its
        // AA coverage at the independently rounded origin box.
        for (0..height) |y| {
            const row = data + y * stride;
            for (0..@as(usize, @intCast(destination.width))) |x| {
                const px = number(destination.x) + @as(f64, @floatFromInt(x)) + 0.5;
                const py = number(destination.y) + @as(f64, @floatFromInt(y)) + 0.5;
                const cov = c.rediwm_coverage(if (poly) |*p| c.rediwm_clip_distance(p, px, py) else distance(shape, px, py));
                row[x] = @intFromFloat(@round(@as(f64, @floatFromInt(alpha)) * cov));
            }
        }
        return image;
    }
    const left = @max(@as(i64, destination.x), shape.box.x);
    const right = @min(@as(i64, destination.x) + destination.width, @as(i64, shape.box.x) + shape.box.width);
    const top = @max(@as(i64, destination.y), shape.box.y);
    const bottom = @min(@as(i64, destination.y) + destination.height, @as(i64, shape.box.y) + shape.box.height);
    if (left >= right or top >= bottom) return image;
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
