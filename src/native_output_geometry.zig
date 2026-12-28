// Logical output geometry is shared by scene composition and input routing.
// Packed scanout coordinates are relative to each head's pixel rectangle.
const c = @import("native_scene");
const Server = c.struct_server;
const Head = c.struct_output_head;
const Box = c.struct_rediwm_snap;
const Image = ?*c.pixman_image_t;

fn overlap(a: i64, length: i64, b: i64, size: i64) u64 {
    return @intCast(@max(0, @min(a + length, b + size) - @max(a, b)));
}

export fn output_intersections(server: *Server, view: *c.struct_scene_view) u32 {
    // Retain the last physical anchor while every head is disconnected.
    if (server.head_count == 0) return 0;
    const strip_head = if (view.surface != null and view.surface.*.root != null)
        @import("native_auto_layout.zig").stripHead(server, view.surface.*.root)
    else null;
    const box = view.box;
    var largest: u64 = 0;
    var mask: u32 = 0;
    view.primary = @intCast(strip_head orelse 0);
    for (server.heads[0..server.head_count], 0..) |*head, i| {
        if (strip_head) |owner| if (i != owner) continue;
        const h = head.box;
        const area = overlap(box.x, box.width, h.x, h.width) * overlap(box.y, box.height, h.y, h.height);
        if (area == 0) continue;
        mask |= @as(u32, 1) << @intCast(i);
        if (area > largest) {
            largest = area;
            view.primary = @intCast(i);
        }
    }
    return mask;
}

export fn output_area(surface: *c.struct_surface, whole: bool) Box {
    const server: *Server = surface.server;
    const root: *c.struct_surface = if (surface.root != null) surface.root else surface;
    if (whole and root.fullscreen_head != null) return root.fullscreen_head.*.box;
    const index = root.visual.primary;
    const head = &server.heads[if (index < server.head_count) index else 0];
    return if (whole) head.box else usableArea(server, head);
}

pub fn usableArea(server: *const Server, head: *const Head) Box {
    if (head.usable.width > 0 and head.usable.height > 0) return head.usable;
    if (head.index == 0 and server.work_area.width > 0 and server.work_area.height > 0) return server.work_area;
    return head.box;
}

fn float(value: i32) f64 {
    return @floatFromInt(value);
}

export fn output_pixels(head: *const Head, logical: Box) Box {
    const dx = float(head.pixels.width) / float(head.box.width);
    const dy = float(head.pixels.height) / float(head.box.height);
    const x = float(logical.x) - float(head.box.x);
    const y = float(logical.y) - float(head.box.y);
    // Round shared edges once so adjacent rectangles meet at fractional scale.
    var box = c.rediwm_edges_snap(.{ .x1 = x * dx, .y1 = y * dy, .x2 = (x + float(logical.width)) * dx, .y2 = (y + float(logical.height)) * dy });
    box.x = c.rediwm_node_coordinate(@as(i64, box.x) + head.pixels.x);
    box.y = c.rediwm_node_coordinate(@as(i64, box.y) + head.pixels.y);
    return box;
}

export fn output_blit(image: Image, mask: Image, target: Image, base: [*c]const c.pixman_transform_t, source: Box, destination: Box) bool {
    return blitMapped(image, mask, target, base, .{ .x = float(source.x), .y = float(source.y), .width = float(source.width), .height = float(source.height) }, destination);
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

export fn output_contains(server: *const Server, x: f64, y: f64) bool {
    for (server.heads[0..server.head_count]) |*head| if (c.rediwm_snap_contains(head.box, x, y)) return true;
    return false;
}

fn clampAxis(value: f64, start: i32, size: i32) f64 {
    const end = float(start) + float(size);
    if (value >= end) return end - 1;
    return if (value < float(start)) float(start) else value;
}

export fn output_clamp(server: *Server, x: *f64, y: *f64) void {
    if (output_contains(server, x.*, y.*)) return;
    const original_x = x.*;
    const original_y = y.*;
    var distance: f64 = -1;
    for (server.heads[0..server.head_count]) |*head| {
        const box = head.box;
        const px = clampAxis(original_x, box.x, box.width);
        const py = clampAxis(original_y, box.y, box.height);
        const dx = px - original_x;
        const dy = py - original_y;
        const squared = dx * dx + dy * dy;
        if (distance < 0 or squared < distance) {
            distance = squared;
            x.* = px;
            y.* = py;
        }
    }
}
