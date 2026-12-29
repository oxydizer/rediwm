//! The xdg-decoration host. Clients say who should draw their decorations.
//! `native_band.decorationOffer` answers with the shared policy; the answer
//! is part of an xdg configure, and the frame follows the client's commit.
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const band = @import("native_band.zig");
const Surface = c.struct_surface;
const Resource = wl.Resource;

const client_side = c.ZXDG_TOPLEVEL_DECORATION_V1_MODE_CLIENT_SIDE;
const server_side = c.ZXDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE;

/// Called for each configure of a toplevel, before `xdg_surface.configure`.
/// Returns what the configure entry carries until the client's commit.
pub fn announce(surface: *Surface) u32 {
    if (surface.decoration == null) return c.DECORATION_NONE;
    const offer = band.decorationOffer(surface);
    const mode: u32 = if (offer.server) server_side else client_side;
    if (surface.decoration_mode != mode) c.zxdg_toplevel_decoration_v1_send_configure(surface.decoration, mode);
    surface.decoration_mode = mode;
    surface.decoration_offered = if (offer.frame) c.DECORATION_FRAME else c.DECORATION_CLIENT;
    return surface.decoration_offered;
}

/// The configuration, a window rule or the title changed the answer.
pub fn outdated(surface: *Surface) bool {
    if (surface.decoration == null or surface.phase == c.INITIAL) return false;
    const offer = band.decorationOffer(surface);
    return (surface.decoration_mode == server_side) != offer.server or
        (surface.decoration_offered == c.DECORATION_FRAME) != offer.frame;
}

fn request(surface: *Surface, mode: u32) void {
    surface.decoration_request = mode;
    // The first commit asks for the initial configure, which has the answer.
    if (surface.phase != c.INITIAL) c.window_reconfigure(surface);
}

fn setMode(_: wl.Client, resource: Resource, mode: u32) callconv(.c) void {
    if (mode != client_side and mode != server_side)
        return c.wl_resource_post_error(resource, c.ZXDG_TOPLEVEL_DECORATION_V1_ERROR_INVALID_MODE, "invalid mode");
    if (wl.owner(Surface, resource)) |surface| request(surface, mode);
}

fn unsetMode(_: wl.Client, resource: Resource) callconv(.c) void {
    if (wl.owner(Surface, resource)) |surface| request(surface, 0);
}

fn gone(resource: Resource) callconv(.c) void {
    const surface = wl.owner(Surface, resource) orelse return;
    forget(surface);
    if (surface.map_id != 0) @import("native_repaint_origin.zig").emit(surface.server, .window_rules_changed);
}

pub fn forget(surface: *Surface) void {
    surface.decoration = null;
    surface.decoration_request = 0;
    surface.decoration_mode = 0;
    surface.decoration_offered = c.DECORATION_NONE;
}

const decoration: c.struct_zxdg_toplevel_decoration_v1_interface = .{ .destroy = wl.destroy_request, .set_mode = setMode, .unset_mode = unsetMode };

fn getDecoration(client: wl.Client, manager: Resource, id: u32, top: Resource) callconv(.c) void {
    const surface = wl.owner(Surface, top).?;
    if (surface.latest != null)
        return c.wl_resource_post_error(manager, c.ZXDG_TOPLEVEL_DECORATION_V1_ERROR_UNCONFIGURED_BUFFER, "toplevel already has a buffer");
    if (surface.decoration != null)
        return c.wl_resource_post_error(manager, c.ZXDG_TOPLEVEL_DECORATION_V1_ERROR_ALREADY_CONSTRUCTED, "decoration already exists");
    surface.decoration = wl.create_resource(client, id, &c.zxdg_toplevel_decoration_v1_interface, &decoration, surface, gone);
    if (surface.decoration != null) request(surface, 0);
}

const requests: c.struct_zxdg_decoration_manager_v1_interface = .{ .destroy = wl.destroy_request, .get_toplevel_decoration = getDecoration };
fn bind(client: wl.Client, data: ?*anyopaque, _: u32, id: u32) callconv(.c) void {
    _ = wl.create_resource(client, id, &c.zxdg_decoration_manager_v1_interface, &requests, data, null);
}

pub export fn init_decorations(server: *c.struct_server) bool {
    return c.wl_global_create(server.display, &c.zxdg_decoration_manager_v1_interface, 1, server, bind) != null;
}
