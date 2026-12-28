//! XDG decoration v1 transport. The global is deliberately dormant until
//! the host has a complete shared server-owned chrome presenter. Configure
//! entries carry the offer's object generation through ack and acquisition.
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const state = @import("native_decoration_state.zig");
const Surface = c.struct_surface;
const Server = c.struct_server;
const Resource = wl.Resource;
const Mode = state.Mode;

fn nextGeneration(surface: *Surface) void {
    surface.decoration_generation +%= 1;
    if (surface.decoration_generation == 0) surface.decoration_generation = 1;
}

fn desired(surface: *Surface) Mode {
    const choose = surface.server.*.decoration_offer orelse return .client;
    return if (choose(surface, surface.decoration_requested) == @intFromEnum(Mode.server)) .server else .client;
}

pub fn configure(surface: *Surface, entry: *c.struct_window_configure) void {
    const resource = surface.decoration;
    if (resource == null) return;
    const mode: u32 = @intFromEnum(desired(surface));
    if (surface.decoration_sent != mode) {
        c.zxdg_toplevel_decoration_v1_send_configure(resource, mode);
        surface.decoration_sent = mode;
    }
    entry.decoration_generation = surface.decoration_generation;
    entry.decoration_mode = mode;
}

pub fn capture(surface: *Surface, update: *c.struct_update) void {
    const active: ?u64 = if (surface.decoration != null) surface.decoration_generation else null;
    const mode = state.capture(active, surface.decoration_reset_pending, update.window.ack.decoration_generation, update.window.ack.decoration_mode) orelse return;
    update.decoration_changed = true;
    update.window.decoration_mode = @intFromEnum(mode);
    if (active == null) surface.decoration_reset_pending = false;
}

pub fn resetRole(surface: *Surface) void {
    nextGeneration(surface);
    surface.decoration_sent = 0;
    surface.decoration_reset_pending = false;
}

pub fn orphan(surface: *Surface) void {
    if (surface.decoration != null) c.wl_resource_set_user_data(surface.decoration, null);
    surface.decoration = null;
    surface.decoration_requested = 0;
    resetRole(surface);
}

pub fn destroyTop(_: wl.Client, top: Resource) callconv(.c) void {
    const surface = wl.owner(Surface, top) orelse return;
    if (surface.decoration != null)
        return c.wl_resource_post_error(surface.decoration, c.ZXDG_TOPLEVEL_DECORATION_V1_ERROR_ORPHANED, "destroy decoration before toplevel");
    c.wl_resource_destroy(top);
}

fn gone(resource: Resource) callconv(.c) void {
    const surface = wl.owner(Surface, resource) orelse return;
    if (surface.decoration != resource) return;
    surface.decoration = null;
    surface.decoration_requested = 0;
    nextGeneration(surface);
    surface.decoration_sent = 0;
    surface.decoration_reset_pending = true;
}

fn changePreference(surface: *Surface, requested: u32) void {
    if (surface.decoration_requested == requested) return;
    surface.decoration_requested = requested;
    if (surface.phase != c.INITIAL and surface.decoration_sent != @intFromEnum(desired(surface))) c.window_configure(surface);
}

fn setMode(client: wl.Client, resource: Resource, mode: u32) callconv(.c) void {
    const surface = wl.owner(Surface, resource) orelse return;
    if (mode != @intFromEnum(Mode.client) and mode != @intFromEnum(Mode.server))
        return c.wl_client_post_implementation_error(client, "invalid decoration mode");
    changePreference(surface, mode);
}

fn unsetMode(_: wl.Client, resource: Resource) callconv(.c) void {
    const surface = wl.owner(Surface, resource) orelse return;
    changePreference(surface, 0);
}

const decoration_requests: c.struct_zxdg_toplevel_decoration_v1_interface = .{
    .destroy = wl.destroy_request,
    .set_mode = setMode,
    .unset_mode = unsetMode,
};

fn getDecoration(client: wl.Client, manager: Resource, id: u32, top: Resource) callconv(.c) void {
    const surface = wl.owner(Surface, top) orelse return c.wl_client_post_implementation_error(client, "invalid xdg toplevel");
    if (surface.top != top or surface.base == null) return c.wl_client_post_implementation_error(client, "invalid xdg toplevel");
    const created = wl.create_resource(client, id, &c.zxdg_toplevel_decoration_v1_interface, &decoration_requests, null, gone);
    if (created == null) return;
    // Protocol version 1 requires negotiation before any buffer attachment.
    if (surface.decoration != null)
        return c.wl_resource_post_error(created, c.ZXDG_TOPLEVEL_DECORATION_V1_ERROR_ALREADY_CONSTRUCTED, "decoration already exists");
    if (surface.pending != null or surface.latest != null or surface.visual.buffer.*.image != null)
        return c.wl_resource_post_error(created, c.ZXDG_TOPLEVEL_DECORATION_V1_ERROR_UNCONFIGURED_BUFFER, "decoration must precede buffer");
    _ = manager;
    c.wl_resource_set_user_data(created, surface);
    surface.decoration = created;
    surface.decoration_requested = 0;
    nextGeneration(surface);
    surface.decoration_sent = 0;
    surface.decoration_reset_pending = false;
    if (surface.phase != c.INITIAL) c.window_configure(surface);
}

const manager_requests: c.struct_zxdg_decoration_manager_v1_interface = .{
    .destroy = wl.destroy_request,
    .get_toplevel_decoration = getDecoration,
};

fn bind(client: wl.Client, data: ?*anyopaque, _: u32, id: u32) callconv(.c) void {
    _ = wl.create_resource(client, id, &c.zxdg_decoration_manager_v1_interface, &manager_requests, data, null);
}

/// This export is not called by the installed desktop yet. Only a host with
/// the real common frame renderer can enable the advertised protocol.
pub export fn desktop_enable_decoration(server: *Server, choose: @FieldType(Server, "decoration_offer")) bool {
    if (choose == null or server.decoration_global != null) return false;
    const global = c.wl_global_create(server.display, &c.zxdg_decoration_manager_v1_interface, 1, server, bind) orelse return false;
    server.decoration_offer = choose;
    server.decoration_global = global;
    return true;
}

test {
    _ = state;
}
