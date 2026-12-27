// Unlike a subsurface, a transient has its own scene tree and can outlive
// its owner. X11 and xdg toplevels share the same ownership rules.
const c = @import("native_scene");
const isWindow = @import("native_surface_role.zig").isWindow;
const workspace = @import("native_workspace.zig");
const rules = @import("native_window_rules.zig");
const wl = @import("native_resource.zig");
const Surface = c.struct_surface;
const Server = c.struct_server;
const Resource = wl.Resource;

pub export fn window_owner(surface: *Surface) *Surface {
    var root = surface;
    while (root.owner != null) root = root.owner;
    return root;
}

pub export fn window_visible(surface: ?*Surface) bool {
    if (surface) |member| if (!workspace.visible(member)) return false;
    var cursor = surface;
    while (cursor) |s| : (cursor = s.owner) {
        if (s.minimized or s.base == null or !isWindow(s) or s.visual.buffer.*.image == null) return false;
    }
    return true;
}

pub export fn window_modal(surface: *Surface) *Surface {
    var parent = surface;
    while (true) {
        var latest: ?*Surface = null;
        var children = wl.Surfaces.init(&parent.server.*.surfaces);
        while (children.next()) |child| {
            if (child.owner != parent or !child.modal or child.map_id == 0 or !window_visible(child)) continue;
            // Classic's focus list prefers the sibling focused last. Map ID
            // preserves deterministic ordering when the focus ranks are equal.
            if (latest == null or child.focus_order > latest.?.focus_order or
                (child.focus_order == latest.?.focus_order and child.map_id > latest.?.map_id)) latest = child;
        }
        parent = latest orelse return parent;
    }
}

pub export fn window_refresh(server: *Server) void {
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (surface.x_unmanaged) {
            c.map_content(surface);
            continue;
        }
        if (!isWindow(surface) or surface.map_id == 0) continue;
        const visible = window_visible(surface);
        if (!visible) c.popup_close_children(surface);
        c.rediwm_node_set_enabled(&surface.tree.*.node, visible);
    }
    c.desktop_windows_changed(server);
}

// Start with the moved node and keep each ancestor beneath its lowest child.
fn orderOwners(surface: *Surface) void {
    var child = surface;
    while (child.owner != null) : (child = child.owner) {
        const node = &child.tree.*.node;
        const owner = &child.owner.*.tree.*.node;
        var link = node.link.prev;
        while (link != &node.parent.*.children and link != &owner.link) link = link.*.prev;
        if (link == &owner.link) break;
        c.rediwm_node_place_below(owner, node);
    }
}

pub export fn window_raise(surface: *Surface) void {
    const root = window_owner(surface);
    c.rediwm_node_raise_to_top(&root.tree.*.node);
    var items = wl.Surfaces.init(&surface.server.*.surfaces);
    while (items.next()) |item| {
        if (item.owner != null and window_owner(item) == root) c.rediwm_node_raise_to_top(&item.tree.*.node);
    }
    if (surface != root) c.rediwm_node_raise_to_top(&surface.tree.*.node);
    items = wl.Surfaces.init(&surface.server.*.surfaces);
    while (items.next()) |item| {
        if (item.owner != null and window_owner(item) == root) orderOwners(item);
    }
    rules.reconcile(surface.server);
}

pub export fn window_set_owner(surface: *Surface, requested: ?*Surface) bool {
    var cursor = requested;
    while (cursor) |ancestor| : (cursor = ancestor.owner) {
        if (ancestor == surface) return false;
    }
    surface.foreign_parent = null; // The latest request decides who may undo it.
    const owner = if (requested != null and requested.?.map_id != 0) requested else null;
    if (surface.owner == owner) return true;
    const old_workspace = workspace.slot(surface);
    surface.owner = owner;
    surface.workspace_id = if (owner) |parent| workspace.slot(parent) else old_workspace;
    if (surface.map_id != 0) {
        if (surface.server.*.focused_window == surface.map_id) window_owner(surface).last_active = surface.map_id;
        orderOwners(surface);
        _ = rules.update(surface);
        rules.reconcile(surface.server);
        window_refresh(surface.server);
    }
    return true;
}

pub export fn window_parent(_: wl.Client, resource: Resource, parent: Resource) void {
    const surface = wl.owner(Surface, resource).?;
    const owner = if (parent == null) null else wl.owner(Surface, parent);
    const previous = surface.owner;
    if (!window_set_owner(surface, owner))
        return c.wl_resource_post_error(resource, c.XDG_TOPLEVEL_ERROR_INVALID_PARENT, "cyclic window owner");
    if (surface.map_id != 0 and previous != surface.owner) @import("native_repaint_origin.zig").emit(surface.server, .dialog_window_parent);
}

pub export fn window_unparent(surface: *Surface) void {
    if (surface.map_id == 0 and surface.owner == null) return;
    const server: *Server = surface.server;
    if (surface.map_id != 0 and surface.owner != null and server.focused_window == surface.map_id)
        @import("native_pending_focus.zig").grant(server, surface.owner.*.map_id);
    const slot = workspace.slot(surface);
    var children = wl.Surfaces.init(&server.surfaces);
    while (children.next()) |child| {
        if (child.owner == surface) {
            child.workspace_id = slot;
            child.owner = surface.owner;
            child.foreign_parent = null;
            _ = rules.update(child);
        }
    }
    surface.workspace_id = slot;
    surface.owner = null;
    surface.foreign_parent = null;
    _ = rules.update(surface);
    rules.reconcile(server);
    window_refresh(server);
}

fn center(origin: i32, extent: i32, size: i32, start: i32, available: i32) i64 {
    const at = @as(i64, origin) + @divTrunc(@as(i64, extent) - size, 2);
    const last = @as(i64, start) + available - size;
    return c.rediwm_node_coordinate(@max(start, @min(at, last)));
}

pub export fn window_place_dialog(surface: *Surface) void {
    const owner: *Surface = surface.owner;
    // X11 clients position transients in X root coordinates.
    if (surface.xwindow == null and !surface.fullscreen and !surface.maximized and surface.tile == 0) {
        const parent = c.window_bounds(owner);
        const box = c.window_bounds(surface);
        const area = c.output_area(owner, c.window_fullscreen(owner));
        const x = center(parent.x, parent.width, box.width, area.x, area.width);
        const y = center(parent.y, parent.height, box.height, area.y, area.height);
        c.rediwm_node_set_position(&surface.tree.*.node, c.rediwm_node_coordinate(x - surface.window.geometry.x), c.rediwm_node_coordinate(y - surface.window.geometry.y));
    }
    orderOwners(surface);
    if (surface.server.*.focused_window == owner.map_id) @import("native_pending_focus.zig").grant(surface.server, surface.map_id);
}

fn setModal(_: wl.Client, resource: Resource) callconv(.c) void {
    const surface = wl.owner(Surface, resource) orelse return;
    surface.modal = true;
    if (surface.map_id != 0 and surface.owner != null) @import("native_repaint_origin.zig").emit(surface.server, .dialog_set_modal);
}
fn unsetModal(_: wl.Client, resource: Resource) callconv(.c) void {
    if (wl.owner(Surface, resource)) |surface| surface.modal = false;
}
fn gone(resource: Resource) callconv(.c) void {
    const surface = wl.owner(Surface, resource) orelse return;
    surface.modal = false;
    surface.dialog = null;
}

const dialog: c.struct_xdg_dialog_v1_interface = .{ .destroy = wl.destroy_request, .set_modal = setModal, .unset_modal = unsetModal };
fn getDialog(client: wl.Client, manager: Resource, id: u32, top: Resource) callconv(.c) void {
    const surface = wl.owner(Surface, top).?;
    if (surface.dialog != null)
        return c.wl_resource_post_error(manager, c.XDG_WM_DIALOG_V1_ERROR_ALREADY_USED, "dialog already exists");
    surface.dialog = wl.create_resource(client, id, &c.xdg_dialog_v1_interface, &dialog, surface, gone);
}

const requests: c.struct_xdg_wm_dialog_v1_interface = .{ .destroy = wl.destroy_request, .get_xdg_dialog = getDialog };
fn bind(client: wl.Client, data: ?*anyopaque, _: u32, id: u32) callconv(.c) void {
    _ = wl.create_resource(client, id, &c.xdg_wm_dialog_v1_interface, &requests, data, null);
}

pub export fn init_dialogs(server: *Server) bool {
    return c.wl_global_create(server.display, &c.xdg_wm_dialog_v1_interface, 1, server, bind) != null;
}
