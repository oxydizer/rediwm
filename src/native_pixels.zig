const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const Client = wl.Client;
const Resource = wl.Resource;
const Surface = c.struct_surface;
const allocator = std.heap.c_allocator;
const full = std.math.maxInt(u32);

// Identity of this table distinguishes our pixels from SHM resources.
// Its address identifies our buffers. Identical constants may be merged, and
// every wl_buffer table looks the same, so this one has to be a variable.
var pixel_requests: c.struct_wl_buffer_interface = .{ .destroy = wl.destroy_request };

fn pixelGone(resource: Resource) callconv(.c) void {
    allocator.destroy(wl.owner(u32, resource).?);
}

fn channel(comptime T: type, value: u32) T {
    return @intCast((@as(u64, value) * std.math.maxInt(T) + full / 2) / full);
}

fn createPixel(client: Client, _: Resource, id: u32, r: u32, g: u32, b: u32, a: u32) callconv(.c) void {
    const pixel = allocator.create(u32) catch return c.wl_client_post_no_memory(client);
    // Protocol channels are already premultiplied.
    pixel.* = @as(u32, channel(u8, a)) << 24 | @as(u32, channel(u8, r)) << 16 |
        @as(u32, channel(u8, g)) << 8 | channel(u8, b);
    if (wl.create_resource(client, id, &c.wl_buffer_interface, &pixel_requests, pixel, pixelGone) == null)
        allocator.destroy(pixel);
}

const manager_requests = c.struct_wp_single_pixel_buffer_manager_v1_interface{
    .destroy = wl.destroy_request,
    .create_u32_rgba_buffer = createPixel,
};
fn bindPixels(client: Client, _: ?*anyopaque, _: u32, id: u32) callconv(.c) void {
    _ = wl.create_resource(client, id, &c.wp_single_pixel_buffer_manager_v1_interface, &manager_requests, null, null);
}

fn setMultiplier(_: Client, resource: Resource, opacity: u32) callconv(.c) void {
    const surface = wl.owner(Surface, resource) orelse
        return c.wl_resource_post_error(resource, c.WP_ALPHA_MODIFIER_SURFACE_V1_ERROR_NO_SURFACE, "surface destroyed");
    surface.pending_opacity = opacity;
}

fn modifierGone(resource: Resource) callconv(.c) void {
    const surface = wl.owner(Surface, resource) orelse return;
    surface.alpha_modifier = null;
    surface.pending_opacity = full;
}

const modifiers: c.struct_wp_alpha_modifier_surface_v1_interface = .{
    .destroy = wl.destroy_request,
    .set_multiplier = setMultiplier,
};

fn getModifier(client: Client, manager: Resource, id: u32, base: Resource) callconv(.c) void {
    const surface = wl.owner(Surface, base).?;
    if (surface.alpha_modifier != null)
        return c.wl_resource_post_error(manager, c.WP_ALPHA_MODIFIER_V1_ERROR_ALREADY_CONSTRUCTED, "duplicate modifier");
    surface.alpha_modifier = wl.create_resource(client, id, &c.wp_alpha_modifier_surface_v1_interface, &modifiers, surface, modifierGone);
}

const alpha_requests: c.struct_wp_alpha_modifier_v1_interface = .{
    .destroy = wl.destroy_request,
    .get_surface = getModifier,
};

fn bindAlpha(client: Client, _: ?*anyopaque, _: u32, id: u32) callconv(.c) void {
    _ = wl.create_resource(client, id, &c.wp_alpha_modifier_v1_interface, &alpha_requests, null, null);
}

pub export fn init_pixels(server: *c.struct_server) bool {
    return c.wl_global_create(server.display, &c.wp_single_pixel_buffer_manager_v1_interface, 1, server, bindPixels) != null and
        c.wl_global_create(server.display, &c.wp_alpha_modifier_v1_interface, 1, server, bindAlpha) != null;
}

pub export fn apply_opacity(surface: *Surface, opacity: u32) void {
    if (surface.opacity == opacity) return;
    const alpha = channel(u16, opacity);
    var mask: ?*c.pixman_image_t = null;
    if (opacity != 0 and opacity != full) {
        const color: c.pixman_color_t = .{ .alpha = alpha };
        mask = c.pixman_image_create_solid_fill(&color) orelse return c.wl_resource_post_no_memory(surface.base);
    }
    if (surface.visual.mask) |old| _ = c.pixman_image_unref(old);
    surface.visual.mask = mask;
    surface.opacity = opacity;
    // Match Pixman's eight-bit blend mask.
    c.rediwm_buffer_set_alpha_multiplier(surface.visual.buffer, @as(f32, @floatFromInt(alpha >> 8)) / 255);
}

// Copy only the pixel bytes. SHM offsets and row padding may be unaligned.
pub export fn snapshot(client: Client, resource: Resource) ?*c.pixman_image_t {
    if (c.wl_resource_instance_of(resource, &c.wl_buffer_interface, &pixel_requests) != 0) {
        const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 1, 1, null, 0) orelse {
            c.wl_client_post_no_memory(client);
            return null;
        };
        c.pixman_image_get_data(image)[0] = wl.owner(u32, resource).?.*;
        return image;
    }
    const buffer = c.wl_shm_buffer_get(resource) orelse {
        c.wl_client_post_implementation_error(client, "expected an SHM or single-pixel buffer");
        return null;
    };
    const width = c.wl_shm_buffer_get_width(buffer);
    const height = c.wl_shm_buffer_get_height(buffer);
    const stride = c.wl_shm_buffer_get_stride(buffer);
    const format = c.wl_shm_buffer_get_format(buffer);
    if (width <= 0 or height <= 0 or width > c.MAX_SIDE or height > c.MAX_SIDE or stride < width * 4 or
        (format != c.WL_SHM_FORMAT_XRGB8888 and format != c.WL_SHM_FORMAT_ARGB8888))
    {
        c.wl_client_post_implementation_error(client, "unsupported SHM dimensions, stride or format");
        return null;
    }
    const layout: c.pixman_format_code_t = if (format == c.WL_SHM_FORMAT_XRGB8888) c.PIXMAN_x8r8g8b8 else c.PIXMAN_a8r8g8b8;
    const image = c.pixman_image_create_bits(layout, width, height, null, 0) orelse {
        c.wl_client_post_no_memory(client);
        return null;
    };
    c.wl_shm_buffer_begin_access(buffer);
    defer c.wl_shm_buffer_end_access(buffer);
    const source: [*]const u8 = @ptrCast(c.wl_shm_buffer_get_data(buffer).?);
    const dest: [*]u8 = @ptrCast(c.pixman_image_get_data(image));
    const bytes: usize = @intCast(width * 4);
    for (0..@intCast(height)) |y| {
        const offset = y * @as(usize, @intCast(stride));
        @memcpy(dest[y * bytes ..][0..bytes], source[offset..][0..bytes]);
    }
    return image;
}
