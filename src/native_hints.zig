//! What a client says about a surface's content: wp_content_type_v1 (video,
//! game) and wp_tearing_control_v1 (new frames at once, even if they tear).
//! Both count from the next commit. `native_kms_output.zig` acts on tearing;
//! nothing uses the content type yet.
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const Client = wl.Client;
const Resource = wl.Resource;
const Surface = c.struct_surface;

fn setHint(_: Client, resource: Resource, hint: u32) callconv(.c) void {
    // Inert once the surface is gone; the client may not know it yet.
    const surface = wl.owner(Surface, resource) orelse return;
    surface.pending_hints.tearing = hint == c.WP_TEARING_CONTROL_V1_PRESENTATION_HINT_ASYNC;
}

fn tearingGone(resource: Resource) callconv(.c) void {
    const surface = wl.owner(Surface, resource) orelse return;
    surface.tearing_control = null;
    surface.pending_hints.tearing = false;
}

const tearing: c.struct_wp_tearing_control_v1_interface = .{ .set_presentation_hint = setHint, .destroy = wl.destroy_request };

fn getTearing(client: Client, manager: Resource, id: u32, base: Resource) callconv(.c) void {
    const surface = wl.owner(Surface, base).?;
    if (surface.tearing_control != null)
        return c.wl_resource_post_error(manager, c.WP_TEARING_CONTROL_MANAGER_V1_ERROR_TEARING_CONTROL_EXISTS, "duplicate tearing control");
    surface.tearing_control = wl.create_resource(client, id, &c.wp_tearing_control_v1_interface, &tearing, surface, tearingGone);
}

fn setContent(_: Client, resource: Resource, kind: u32) callconv(.c) void {
    const surface = wl.owner(Surface, resource) orelse return;
    surface.pending_hints.content = kind;
}

fn contentGone(resource: Resource) callconv(.c) void {
    const surface = wl.owner(Surface, resource) orelse return;
    surface.content_type = null;
    surface.pending_hints.content = c.WP_CONTENT_TYPE_V1_TYPE_NONE;
}

const content: c.struct_wp_content_type_v1_interface = .{ .destroy = wl.destroy_request, .set_content_type = setContent };

fn getContent(client: Client, manager: Resource, id: u32, base: Resource) callconv(.c) void {
    const surface = wl.owner(Surface, base).?;
    if (surface.content_type != null)
        return c.wl_resource_post_error(manager, c.WP_CONTENT_TYPE_MANAGER_V1_ERROR_ALREADY_CONSTRUCTED, "duplicate content type");
    surface.content_type = wl.create_resource(client, id, &c.wp_content_type_v1_interface, &content, surface, contentGone);
}

const tearing_manager: c.struct_wp_tearing_control_manager_v1_interface = .{ .destroy = wl.destroy_request, .get_tearing_control = getTearing };
const content_manager: c.struct_wp_content_type_manager_v1_interface = .{ .destroy = wl.destroy_request, .get_surface_content_type = getContent };

fn bindTearing(client: Client, _: ?*anyopaque, _: u32, id: u32) callconv(.c) void {
    _ = wl.create_resource(client, id, &c.wp_tearing_control_manager_v1_interface, &tearing_manager, null, null);
}
fn bindContent(client: Client, _: ?*anyopaque, _: u32, id: u32) callconv(.c) void {
    _ = wl.create_resource(client, id, &c.wp_content_type_manager_v1_interface, &content_manager, null, null);
}

pub export fn init_hints(server: *c.struct_server) bool {
    return c.wl_global_create(server.display, &c.wp_tearing_control_manager_v1_interface, 1, server, bindTearing) != null and
        c.wl_global_create(server.display, &c.wp_content_type_manager_v1_interface, 1, server, bindContent) != null;
}
