// Translate the shared visible source and target geometry once for both
// graphics APIs. The vertex order matches the scene triangle strip.
const c = @import("native_scene");
const sampling = @import("native_client_sampling.zig");

const corners = [4][2]f64{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 }, .{ 1, 1 } };

pub const Mapping = struct { uv: [8]f32, dst: [4]f32, linear_client: bool };

pub fn map(draw: *const c.struct_scene_draw, inverted: bool) ?Mapping {
    const view: *const c.struct_scene_view = draw.view;
    const layout = &draw.source;
    const content = &view.item.content;
    const source = content.src_box;
    const inverse = c.surface_inverse(content.transform);
    const width: f64 = @floatFromInt(c.pixman_image_get_width(view.buffer.*.image));
    const height: f64 = @floatFromInt(c.pixman_image_get_height(view.buffer.*.image));
    var result: Mapping = undefined;
    const client = (view.surface != null or view.preview_source != null) and content.filter_mode == c.REDIWM_FILTER_BILINEAR;
    var edges: sampling.Edges = undefined;
    for (corners, 0..) |corner, i| {
        const x = (layout.x + corner[0] * layout.width) / float(view.item.width);
        const y = (layout.y + corner[1] * layout.height) / float(view.item.height);
        var u: f64 = undefined;
        var v: f64 = undefined;
        if (!c.surface_source_uv(inverse, x, y, &u, &v)) return null;
        const pixel_x = source.x + source.width * u;
        const pixel_y = source.y + source.height * v;
        if (client) edges[i] = .{ pixel_x, pixel_y };
        const sample_y = pixel_y / height;
        result.uv[2 * i] = @floatCast(pixel_x / width);
        result.uv[2 * i + 1] = @floatCast(if (inverted) 1 - sample_y else sample_y);
    }
    const target = &draw.target;
    result.dst = .{ @floatFromInt(target.x), @floatFromInt(target.y), @floatFromInt(target.width), @floatFromInt(target.height) };
    result.linear_client = client and sampling.resampled(edges, target.width, target.height);
    return result;
}

fn float(value: c_int) f64 {
    return @floatFromInt(value);
}

/// Polar UVs address the complete layer crop, even when an output shows
/// only a slice of the destination quad. Keep the regular mapping for dst.
/// This is deliberately separate from renderer admission.
pub fn sectorCoords(draw: *const c.struct_scene_draw, inverted: bool) ?[8]f32 {
    const view: *const c.struct_scene_view = draw.view orelse return null;
    if (view.item.width <= 0 or view.item.height <= 0) return null;
    var whole = draw.*;
    whole.source = .{ .width = float(view.item.width), .height = float(view.item.height) };
    return (map(&whole, inverted) orelse return null).uv;
}
