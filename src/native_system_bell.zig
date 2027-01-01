//! xdg-system-bell-v1: an app asks for the user's attention. The desktop
//! decides whether that is heard; a surface makes no difference to a sound.
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const Resource = wl.Resource;
const Server = c.struct_server;

fn ring(_: wl.Client, resource: Resource, _: Resource) callconv(.c) void {
    const server = wl.owner(Server, resource) orelse return;
    const host = server.desktop_input;
    if (server.locker != null or host == null) return;
    if (host.*.system_bell) |heard| heard(host.*.context);
}

const requests: c.struct_xdg_system_bell_v1_interface = .{ .destroy = wl.destroy_request, .ring = ring };

fn bind(client: wl.Client, data: ?*anyopaque, _: u32, id: u32) callconv(.c) void {
    _ = wl.create_resource(client, id, &c.xdg_system_bell_v1_interface, &requests, data, null);
}

pub export fn init_system_bell(server: *Server) bool {
    return c.wl_global_create(server.display, &c.xdg_system_bell_v1_interface, 1, server, bind) != null;
}
