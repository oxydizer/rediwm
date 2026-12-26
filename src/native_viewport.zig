// wp_viewport uses transformed, scale-adjusted coordinates. Resolve the
// pending crop against each commit, leaving retained client pixels intact.
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const Client = wl.Client;
const Resource = wl.Resource;
const Surface = c.struct_surface;
const Box = c.struct_rediwm_source_box;

fn owner(resource: Resource) ?*Surface {
    const surface = wl.owner(Surface, resource);
    if (surface == null) c.wl_resource_post_error(resource, c.WP_VIEWPORT_ERROR_NO_SURFACE, "surface destroyed");
    return surface;
}

fn number(value: i32) f64 {
    return @floatFromInt(value);
}

fn source(_: Client, resource: Resource, x: i32, y: i32, width: i32, height: i32) callconv(.c) void {
    const surface = owner(resource) orelse return;
    const unset = x == -256 and y == x and width == x and height == x;
    if (!unset and (x < 0 or y < 0 or width <= 0 or height <= 0))
        return c.wl_resource_post_error(resource, c.WP_VIEWPORT_ERROR_BAD_VALUE, "invalid viewport source");
    surface.view.x = if (unset) 0 else number(x) / 256;
    surface.view.y = if (unset) 0 else number(y) / 256;
    surface.view.width = if (unset) 0 else number(width) / 256;
    surface.view.height = if (unset) 0 else number(height) / 256;
    surface.geometry_dirty = true;
}

fn destination(_: Client, resource: Resource, width: i32, height: i32) callconv(.c) void {
    const surface = owner(resource) orelse return;
    const unset = width == -1 and height == -1;
    if (!unset and (width <= 0 or height <= 0))
        return c.wl_resource_post_error(resource, c.WP_VIEWPORT_ERROR_BAD_VALUE, "invalid viewport destination");
    surface.view.dest_width = if (unset) 0 else width;
    surface.view.dest_height = if (unset) 0 else height;
    surface.geometry_dirty = true;
}

fn gone(resource: Resource) callconv(.c) void {
    const surface = wl.owner(Surface, resource) orelse return;
    surface.viewport = null;
    surface.view = .{};
    surface.geometry_dirty = true;
}

const viewport: c.struct_wp_viewport_interface = .{
    .destroy = wl.destroy_request,
    .set_source = source,
    .set_destination = destination,
};
fn getViewport(client: Client, manager: Resource, id: u32, base: Resource) callconv(.c) void {
    const surface = wl.owner(Surface, base).?;
    if (surface.viewport != null)
        return c.wl_resource_post_error(manager, c.WP_VIEWPORTER_ERROR_VIEWPORT_EXISTS, "duplicate viewport");
    surface.viewport = wl.create_resource(client, id, &c.wp_viewport_interface, &viewport, surface, gone);
}

const viewporter: c.struct_wp_viewporter_interface = .{ .destroy = wl.destroy_request, .get_viewport = getViewport };
fn bind(client: Client, _: ?*anyopaque, _: u32, id: u32) callconv(.c) void {
    _ = wl.create_resource(client, id, &c.wp_viewporter_interface, &viewporter, null, null);
}

pub export fn init_viewporter(server: *c.struct_server) bool {
    return c.wl_global_create(server.display, &c.wp_viewporter_interface, 1, server, bind) != null;
}

pub export fn resolve_geometry(surface: *Surface, update: *c.struct_update) bool {
    var view = surface.view;
    if (view.dest_width == 0 and (view.width != @trunc(view.width) or view.height != @trunc(view.height))) {
        c.wl_resource_post_error(surface.viewport, c.WP_VIEWPORT_ERROR_BAD_SIZE, "fractional surface size");
        return false;
    }
    surface.geometry_dirty = false;
    const image = update.image orelse return true;
    const width = c.pixman_image_get_width(image);
    const height = c.pixman_image_get_height(image);
    const scale = surface.pending_scale;
    if (scale <= 0 or @rem(width, scale) != 0 or @rem(height, scale) != 0) {
        c.wl_resource_post_error(surface.base, c.WL_SURFACE_ERROR_INVALID_SIZE, "buffer is not divisible by scale");
        return false;
    }
    const swap = surface.pending_transform & 1 != 0;
    const logical_width = number(if (swap) height else width) / number(scale);
    const logical_height = number(if (swap) width else height) / number(scale);
    if (view.width == 0) {
        view.width = logical_width;
        view.height = logical_height;
    }
    if (view.x + view.width > logical_width or view.y + view.height > logical_height) {
        c.wl_resource_post_error(surface.viewport, c.WP_VIEWPORT_ERROR_OUT_OF_BUFFER, "source outside buffer");
        return false;
    }
    update.client_width = if (view.dest_width != 0) view.dest_width else @intFromFloat(view.width);
    update.client_height = if (view.dest_height != 0) view.dest_height else @intFromFloat(view.height);
    update.width = update.client_width;
    update.height = update.client_height;
    if (surface.xwayland) {
        const scaling = @import("xwayland_scale.zig");
        const factor = surface.server.*.x11_scale;
        update.width = scaling.worldLength(update.width, factor);
        update.height = scaling.worldLength(update.height, factor);
    }
    update.transform = @bitCast(surface.pending_transform);
    const factor = number(scale);
    const pixels: Box = .{ .x = view.x * factor, .y = view.y * factor, .width = view.width * factor, .height = view.height * factor };
    if (pixel_mapping(c.surface_inverse(update.transform), width, height, pixels, update.width, update.height, &update.matrix, &update.source)) return true;
    c.wl_resource_post_error(surface.base, c.WL_SURFACE_ERROR_INVALID_TRANSFORM, "invalid transform");
    return false;
}

fn fixed(value: f64) i32 {
    return @intFromFloat(value * 65536);
}

// Clients undo their transform. Scanout uses the configured output transform.
pub export fn pixel_mapping(transform: c.enum_wl_output_transform, width: i32, height: i32, view: Box, dest_width: i32, dest_height: i32, matrix: *c.pixman_transform_t, crop: ?*Box) bool {
    const dx = view.width / number(dest_width);
    const dy = view.height / number(dest_height);
    var u: f64 = undefined;
    var v: f64 = undefined;
    var ux: f64 = undefined;
    var vx: f64 = undefined;
    var uy: f64 = undefined;
    var vy: f64 = undefined;
    if (!c.surface_source_uv(transform, 0, 0, &u, &v) or
        !c.surface_source_uv(transform, 1, 0, &ux, &vx) or
        !c.surface_source_uv(transform, 0, 1, &uy, &vy)) return false;
    const x = u * number(width) + (ux - u) * view.x + (uy - u) * view.y;
    const y = v * number(height) + (vx - v) * view.x + (vy - v) * view.y;
    if (crop) |box| {
        const sx = (ux - u) * view.width + (uy - u) * view.height;
        const sy = (vx - v) * view.width + (vy - v) * view.height;
        box.* = .{ .x = x + @min(0, sx), .y = y + @min(0, sy), .width = @abs(sx), .height = @abs(sy) };
    }
    matrix.matrix = .{
        .{ fixed((ux - u) * dx), fixed((uy - u) * dy), fixed(x) },
        .{ fixed((vx - v) * dx), fixed((vy - v) * dy), fixed(y) },
        .{ 0, 0, 65536 },
    };
    return true;
}
