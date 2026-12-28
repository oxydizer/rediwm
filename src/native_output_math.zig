// Pure geometry and fractional sampling: usable in isolated server/seat
// replays without introducing the production output C ABI.
const c = @import("native_scene");
const Server = c.struct_server;
const Head = c.struct_output_head;
const Box = c.struct_rediwm_snap;
const Image = ?*c.pixman_image_t;

fn float(value: i32) f64 {
    return @floatFromInt(value);
}

pub fn usableArea(server: *const Server, head: *const Head) Box {
    if (head.usable.width > 0 and head.usable.height > 0) return head.usable;
    if (head.index == 0 and server.work_area.width > 0 and server.work_area.height > 0) return server.work_area;
    return head.box;
}

/// The visible destination can be a rounded, clipped camera projection of
/// a larger source. Preserve fractional crop edges when sampling it.
pub fn blitMapped(image: Image, mask: Image, target: Image, base: [*c]const c.pixman_transform_t, source: c.struct_surface_layout, destination: Box) bool {
    if (destination.width <= 0 or destination.height <= 0) return true;
    const scaled = source.width != float(destination.width) or source.height != float(destination.height) or
        source.x != @trunc(source.x) or source.y != @trunc(source.y);
    if (scaled) {
        // A stretched viewport may have a large logical crop origin. Compose
        // in floating point before converting the resulting matrix to fixed.
        var mapping: c.pixman_f_transform_t = undefined;
        c.pixman_f_transform_init_scale(&mapping, source.width / float(destination.width), source.height / float(destination.height));
        mapping.m[0][2] = source.x;
        mapping.m[1][2] = source.y;
        var combined: c.pixman_f_transform_t = undefined;
        if (base != null) {
            var original: c.pixman_f_transform_t = undefined;
            c.pixman_f_transform_from_pixman_transform(&original, base);
            c.pixman_f_transform_multiply(&combined, &original, &mapping);
        }
        var transform: c.pixman_transform_t = undefined;
        if (c.pixman_transform_from_pixman_f_transform(&transform, if (base != null) &combined else &mapping) == 0 or c.pixman_image_set_transform(image, &transform) == 0) return false;
    }
    c.pixman_image_composite32(c.PIXMAN_OP_OVER, image, mask, target, if (scaled) 0 else @intFromFloat(source.x), if (scaled) 0 else @intFromFloat(source.y), 0, 0, destination.x, destination.y, destination.width, destination.height);
    return !scaled or c.pixman_image_set_transform(image, base) != 0;
}
