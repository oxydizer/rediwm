// Positions and stacking are staged on the child and captured by the
// parent's next commit.
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const transaction = @import("native_transaction.zig");
const Client = wl.Client;
const Resource = wl.Resource;
const Surface = c.struct_surface;

fn gone(resource: Resource) callconv(.c) void {
    const surface = wl.owner(Surface, resource) orelse return;
    surface.subsurface = null;
    transaction.detach(surface);
    @import("native_repaint_origin.zig").emit(surface.server, .subsurface_gone);
    transaction.tree_resume(surface.server);
}

fn setPosition(_: Client, resource: Resource, x: i32, y: i32) callconv(.c) void {
    const surface = wl.owner(Surface, resource) orelse return;
    const parent: *Surface = surface.parent orelse return;
    if (surface.pending_x != x or surface.pending_y != y) parent.children_dirty = true;
    surface.pending_x = x;
    surface.pending_y = y;
}

// Children below the parent come first in its list, then those above it.
fn boundary(parent: *Surface) *c.struct_wl_list {
    var children = wl.Iterator(Surface, "pending_link").init(&parent.children);
    while (children.next()) |child| if (child.pending_above) return child.pending_link.prev;
    return parent.children.prev;
}

fn place(resource: Resource, reference: Resource, above: bool) void {
    const surface = wl.owner(Surface, resource) orelse return;
    const sibling = wl.owner(Surface, reference).?;
    const parent: *Surface = surface.parent orelse return;
    if (sibling == surface or (sibling != parent and sibling.parent != @as([*c]Surface, parent)))
        return c.wl_resource_post_error(resource, c.WL_SUBSURFACE_ERROR_BAD_SURFACE, "invalid sibling");
    parent.children_dirty = true;
    c.wl_list_remove(&surface.pending_link);
    if (sibling == parent) {
        surface.pending_above = above;
        c.wl_list_insert(boundary(parent), &surface.pending_link);
    } else {
        surface.pending_above = sibling.pending_above;
        c.wl_list_insert(if (above) &sibling.pending_link else sibling.pending_link.prev, &surface.pending_link);
    }
}

fn placeAbove(_: Client, resource: Resource, sibling: Resource) callconv(.c) void {
    place(resource, sibling, true);
}

fn placeBelow(_: Client, resource: Resource, sibling: Resource) callconv(.c) void {
    place(resource, sibling, false);
}

fn setSync(_: Client, resource: Resource) callconv(.c) void {
    if (wl.owner(Surface, resource)) |surface| surface.synchronized = true;
}

fn setDesync(_: Client, resource: Resource) callconv(.c) void {
    const surface = wl.owner(Surface, resource) orelse return;
    if (!surface.synchronized) return;
    surface.synchronized = false;
    if (transaction.synchronized(surface)) return;
    transaction.flushBranch(surface);
    transaction.tree_resume(surface.server);
}

const requests: c.struct_wl_subsurface_interface = .{
    .destroy = wl.destroy_request,
    .set_position = setPosition,
    .place_above = placeAbove,
    .place_below = placeBelow,
    .set_sync = setSync,
    .set_desync = setDesync,
};

fn hasRole(surface: *const Surface) bool {
    return surface.role != null or surface.lock_role or surface.cursor_role or surface.drag_role or
        surface.constructed or surface.subsurface != null;
}

fn get(client: Client, manager: Resource, id: u32, base: Resource, parent_base: Resource) callconv(.c) void {
    const surface = wl.owner(Surface, base).?;
    const parent = wl.owner(Surface, parent_base).?;
    if (hasRole(surface))
        return c.wl_resource_post_error(manager, c.WL_SUBCOMPOSITOR_ERROR_BAD_SURFACE, "surface already has role");
    var ancestor: ?*Surface = parent;
    while (ancestor) |current| : (ancestor = current.parent) {
        if (current == surface)
            return c.wl_resource_post_error(manager, c.WL_SUBCOMPOSITOR_ERROR_BAD_PARENT, "cycle in surface tree");
    }
    surface.subsurface = wl.create_resource(client, id, &c.wl_subsurface_interface, &requests, surface, gone);
    if (surface.subsurface == null) return;
    surface.parent = parent;
    parent.children_dirty = true;
    surface.was_child = true;
    surface.pending_x = 0;
    surface.pending_y = 0;
    surface.pending_above = true;
    surface.synchronized = true;
    c.wl_list_insert(parent.children.prev, &surface.pending_link);
}

const manager_requests: c.struct_wl_subcompositor_interface = .{ .destroy = wl.destroy_request, .get_subsurface = get };

fn bind(client: Client, _: ?*anyopaque, _: u32, id: u32) callconv(.c) void {
    _ = wl.create_resource(client, id, &c.wl_subcompositor_interface, &manager_requests, null, null);
}

export fn init_subcompositor(server: *c.struct_server) bool {
    return c.wl_global_create(server.display, &c.wl_subcompositor_interface, 1, server, bind) != null;
}
