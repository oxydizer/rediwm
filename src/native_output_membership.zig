const c = @import("native_scene");
const wl = @import("native_resource.zig");
const Head = c.struct_output_head;

fn bit(head: *const Head) u32 {
    return @as(u32, 1) << @intCast(head.index);
}

export fn output_membership(view: *c.struct_scene_view, mask: u32) void {
    const changed = view.outputs ^ mask;
    view.outputs = mask;
    c.scale_membership(view.surface, mask);
    if (view.surface == null or view.surface.*.base == null) return;
    const surface: *c.struct_surface = view.surface;
    c.color_membership(surface);
    if (changed == 0) return;
    // Membership settles after the shell looked at this frame.
    if (surface.server.*.docks != null) c.desktop_changed(surface.server);

    const bindings = &surface.server.*.output_bindings;
    var link = bindings.next;
    while (link != bindings) : (link = link.*.next) {
        const resource = c.wl_resource_from_link(link);
        const head = wl.owner(Head, resource) orelse continue;
        if (changed & bit(head) == 0 or c.wl_resource_get_client(resource) != c.wl_resource_get_client(surface.base)) continue;
        if (mask & bit(head) != 0) {
            c.wl_surface_send_enter(surface.base, resource);
        } else {
            c.wl_surface_send_leave(surface.base, resource);
        }
    }
}

export fn output_remove_head(head: *Head) void {
    const server: *c.struct_server = head.server;
    c.logical_outputs_remove(head);
    c.color_output_gone(head);
    c.layer_output_gone(head);
    c.lock_output_gone(head);
    var it = wl.Surfaces.init(&server.surfaces);
    while (it.next()) |surface| {
        output_membership(&surface.visual, surface.visual.outputs & ~bit(head));
        if (surface.fullscreen_head == head) surface.fullscreen_head = null;
    }

    if (server.docks) |docks| docks.*.output_gone.?(head);
    if (server.virtual_output_gone) |forget| forget(head);

    // Deliver leave before invalidating retained bindings. Reusing this
    // head slot must never associate old resources with a new monitor.
    const bindings = &server.output_bindings;
    var link = bindings.next;
    while (link != bindings) : (link = link.*.next) {
        const resource = c.wl_resource_from_link(link);
        if (wl.owner(Head, resource) == head) c.wl_resource_set_user_data(resource, null);
    }
    c.wl_global_destroy(head.global);
    head.global = null;
}
