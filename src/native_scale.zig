// Physical mode, logical geometry and preferred buffer scale are distinct.
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const Client = wl.Client;
const Resource = wl.Resource;
const Surface = c.struct_surface;
const Head = c.struct_output_head;

fn preferred(surface: *Surface, mask: u32) void {
    if (surface.fractional == null) return;
    const server: *c.struct_server = surface.server;
    const scale = c.output_preferred_scale(&server.heads, server.head_count, mask, if (surface.fullscreen) surface.fullscreen_head else null);
    if (scale == surface.preferred_scale) return;
    surface.preferred_scale = scale;
    c.wp_fractional_scale_v1_send_preferred_scale(surface.fractional, scale);
}

pub export fn scale_membership(surface: ?*Surface, mask: u32) void {
    const s = surface orelse return;
    if (s.base != null) preferred(s, mask);
}

fn fractionalGone(resource: Resource) callconv(.c) void {
    const surface = wl.owner(Surface, resource) orelse return;
    surface.fractional = null;
    surface.preferred_scale = 0;
}

const fractional: c.struct_wp_fractional_scale_v1_interface = .{ .destroy = wl.destroy_request };
fn getFractional(client: Client, manager: Resource, id: u32, base: Resource) callconv(.c) void {
    const surface = wl.owner(Surface, base).?;
    if (surface.fractional != null)
        return c.wl_resource_post_error(manager, c.WP_FRACTIONAL_SCALE_MANAGER_V1_ERROR_FRACTIONAL_SCALE_EXISTS, "surface already has a fractional scale object");
    surface.fractional = wl.create_resource(client, id, &c.wp_fractional_scale_v1_interface, &fractional, surface, fractionalGone);
    preferred(surface, surface.visual.outputs);
}

const fractional_manager: c.struct_wp_fractional_scale_manager_v1_interface = .{ .destroy = wl.destroy_request, .get_fractional_scale = getFractional };
fn bindFractional(client: Client, data: ?*anyopaque, _: u32, id: u32) callconv(.c) void {
    _ = wl.create_resource(client, id, &c.wp_fractional_scale_manager_v1_interface, &fractional_manager, data, null);
}

fn logicalGone(resource: Resource) callconv(.c) void {
    c.wl_list_remove(c.wl_resource_get_link(resource));
}

fn sendLogical(head: *Head, resource: Resource) void {
    const server: *c.struct_server = head.server;
    var box = head.box;
    if (server.xwayland != null and c.wl_resource_get_client(resource) == server.xwayland) {
        box = @import("xwayland_scale.zig").outputBox(box, @floatFromInt(server.logical.x), @floatFromInt(server.logical.y), server.x11_scale);
    }
    c.zxdg_output_v1_send_logical_position(resource, box.x, box.y);
    c.zxdg_output_v1_send_logical_size(resource, box.width, box.height);
    if (c.wl_resource_get_version(resource) < 3) c.zxdg_output_v1_send_done(resource);
}

pub export fn logical_outputs_update(head: *Head) void {
    var link = head.logical_outputs.next;
    while (link != &head.logical_outputs) : (link = link.*.next)
        sendLogical(head, c.wl_resource_from_link(link));
}

pub export fn logical_outputs_remove(head: *Head) void {
    while (head.logical_outputs.next != &head.logical_outputs) {
        const link = head.logical_outputs.next;
        const resource = c.wl_resource_from_link(link);
        c.wl_list_remove(link);
        c.wl_list_init(link);
        c.wl_resource_set_user_data(resource, null);
    }
}

const logical: c.struct_zxdg_output_v1_interface = .{ .destroy = wl.destroy_request };
fn getLogical(client: Client, manager: Resource, id: u32, output: Resource) callconv(.c) void {
    const head = wl.owner(Head, output);
    const version = c.wl_resource_get_version(manager);
    const resource = wl.create_version(client, id, @intCast(version), &c.zxdg_output_v1_interface, &logical, head, logicalGone);
    if (resource == null) return;
    const link = c.wl_resource_get_link(resource);
    const h = head orelse return c.wl_list_init(link);
    c.wl_list_insert(&h.logical_outputs, link);
    if (version >= c.ZXDG_OUTPUT_V1_NAME_SINCE_VERSION) {
        c.zxdg_output_v1_send_name(resource, &h.mode.name);
        const backend = h.server.*.backend;
        c.zxdg_output_v1_send_description(resource, if (backend != null) backend.*.description else "RediWM virtual output");
    }
    sendLogical(h, resource);
    if (version >= 3 and c.wl_resource_get_version(output) >= c.WL_OUTPUT_DONE_SINCE_VERSION) c.wl_output_send_done(output);
}

const logical_manager: c.struct_zxdg_output_manager_v1_interface = .{ .destroy = wl.destroy_request, .get_xdg_output = getLogical };
fn bindLogical(client: Client, data: ?*anyopaque, version: u32, id: u32) callconv(.c) void {
    _ = wl.create_version(client, id, version, &c.zxdg_output_manager_v1_interface, &logical_manager, data, null);
}

pub export fn scale_init(server: *c.struct_server) bool {
    return c.wl_global_create(server.display, &c.wp_fractional_scale_manager_v1_interface, 1, server, bindFractional) != null and
        c.wl_global_create(server.display, &c.zxdg_output_manager_v1_interface, 3, server, bindLogical) != null;
}
