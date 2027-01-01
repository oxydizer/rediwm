// wl_surface state and its xdg role. One allocation backs the wl_surface,
// xdg_surface and toplevel or popup, and lives until all are destroyed.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const callbacks = @import("native_callbacks.zig");
const opaque_state = @import("native_opaque.zig");
const alloc = std.heap.c_allocator;
const Client = wl.Client;
const Resource = wl.Resource;
const Server = c.struct_server;
const Surface = c.struct_surface;
const Region = c.pixman_region32_t;

fn from(resource: Resource) *Surface {
    return wl.owner(Surface, resource).?;
}

fn versionOf(resource: Resource) u32 {
    return @intCast(c.wl_resource_get_version(resource));
}

fn resetRole(surface: *Surface) void {
    @import("native_surface_role.zig").windowSound(surface, .unmap);
    const server = surface.server;
    if (surface.tab_group != null) server.*.tab_host.*.unmapped.?(surface);
    if (server.*.forget_grab) |forget| forget(server.*.seat, surface);
    c.popup_close_children(surface);
    c.window_unparent(surface);
    c.wl_array_release(&surface.serials);
    c.wl_array_init(&surface.serials);
    surface.phase = c.INITIAL;
    surface.decoration_mode = 0;
    surface.pending_window = .{};
    surface.window = .{};
    surface.debug_configure_serial = 0;
    surface.debug_applied_ack_serial = 0;
    surface.restore = .{};
    surface.drag_restore = .{};
    surface.manual_snap_output = 0;
    surface.manual_half = .{};
    surface.fullscreen_head = null;
    surface.maximized = false;
    surface.tile = 0;
    surface.maximize_tile = 0;
    surface.automatic_box = .{};
    surface.automatic_edges = 0;
    surface.automatic_output = 0;
    surface.strip_return = .{};
    surface.strip_output = 0;
    surface.automatic_floating = false;
    surface.automatic_override = false;
    surface.window_rules = 0;
    surface.always_on_top = 0;
    surface.open_focus_rule = 0;
    surface.open_rules = .{};
    surface.fullscreen = false;
    surface.minimized = false;
    surface.desktop_hidden = false;
    surface.desktop_focus = false;
    if (surface.map_id != 0) c.desktop_windows_changed(surface.server);
    surface.map_id = 0;
    surface.tile_key = 0;
    surface.workspace_id = 0;
    surface.last_active = 0;
    // The Xwayland window manager still allocates these with strdup.
    std.c.free(surface.title);
    surface.title = null;
    std.c.free(surface.app_id);
    surface.app_id = null;
}

fn dropLatest(surface: *Surface) void {
    if (surface.latest) |image| _ = c.pixman_image_unref(image);
    surface.latest = null;
}

fn unmap(surface: *Surface) void {
    resetRole(surface);
    surface.visual.box = .{};
    dropLatest(surface);
    if (surface.visual.buffer.*.image == null) return;
    c.rediwm_node_set_enabled(&surface.tree.*.node, false);
    c.rediwm_node_set_position(&surface.tree.*.node, 0, 0);
    c.rediwm_buffer_set_image(surface.visual.buffer, null);
    @import("native_repaint_origin.zig").emit(surface.server, .surface_unmap);
}

fn clearPending(surface: *Surface) void {
    if (surface.pending != null) c.wl_list_remove(&surface.buffer_destroy.link);
    surface.pending = null;
    surface.attached = false;
}

fn bufferGone(listener: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    const destroyed: *c.struct_wl_listener = listener;
    clearPending(@fieldParentPtr("buffer_destroy", destroyed));
}

fn attach(_: Client, resource: Resource, buffer: Resource, x: i32, y: i32) callconv(.c) void {
    const surface = from(resource);
    clearPending(surface);
    surface.attached = true;
    surface.dx = x;
    surface.dy = y;
    surface.pending = buffer;
    if (buffer != null) c.wl_resource_add_destroy_listener(buffer, &surface.buffer_destroy);
}

fn setScale(_: Client, resource: Resource, scale: i32) callconv(.c) void {
    const surface = from(resource);
    if (scale <= 0) return c.wl_resource_post_error(resource, c.WL_SURFACE_ERROR_INVALID_SCALE, "nonpositive scale");
    if (surface.pending_scale != scale) surface.geometry_dirty = true;
    surface.pending_scale = scale;
}

fn setTransform(_: Client, resource: Resource, transform: i32) callconv(.c) void {
    const surface = from(resource);
    if (transform < c.WL_OUTPUT_TRANSFORM_NORMAL or transform > c.WL_OUTPUT_TRANSFORM_FLIPPED_270)
        return c.wl_resource_post_error(resource, c.WL_SURFACE_ERROR_INVALID_TRANSFORM, "invalid transform");
    if (surface.pending_transform != transform) surface.geometry_dirty = true;
    surface.pending_transform = transform;
}

fn takeImage(client: Client, surface: *Surface) ?*c.pixman_image_t {
    if (@hasDecl(c, "dma_acquire")) {
        if (c.dma_resource(surface.pending)) return c.dma_acquire(client, surface);
    }
    const image = c.snapshot(client, surface.pending) orelse return null;
    c.wl_buffer_send_release(surface.pending);
    return image;
}

// False once the client has been told about an error.
fn commitBuffer(client: Client, surface: *Surface) bool {
    if (surface.pending != null) {
        if (surface.role != null and surface.phase != c.ACKED) {
            c.wl_resource_post_error(surface.role, c.XDG_SURFACE_ERROR_UNCONFIGURED_BUFFER, "configure first");
            return false;
        }
        const image = takeImage(client, surface) orelse return false;
        dropLatest(surface);
        surface.latest = image;
        return true;
    }
    if ((surface.top != null or surface.popup.resource != null) and surface.latest != null) {
        c.popup_detach(surface);
        resetRole(surface);
    }
    dropLatest(surface);
    return true;
}

fn commit(client: Client, resource: Resource) callconv(.c) void {
    const surface = from(resource);
    if (surface.popup.resource != null and surface.popup.parent == null and !surface.committed)
        return c.wl_resource_post_error(surface.shell, c.XDG_WM_BASE_ERROR_INVALID_POPUP_PARENT, "missing popup parent");
    if (!c.layer_commit(surface)) return;
    surface.committed = true;
    if (surface.role != null and surface.top == null and surface.popup.resource == null)
        return c.wl_resource_post_error(surface.role, c.XDG_SURFACE_ERROR_NOT_CONSTRUCTED, "missing role");
    if (@hasDecl(c, "timeline_validate")) {
        if (!c.timeline_validate(surface)) return;
    }
    const limits = &surface.pending_window.limits;
    if (surface.top != null and ((limits.max_width != 0 and limits.max_width < limits.min_width) or
        (limits.max_height != 0 and limits.max_height < limits.min_height)))
        return c.wl_resource_post_error(surface.top, c.XDG_TOPLEVEL_ERROR_INVALID_SIZE, "inconsistent size constraints");
    const dirty = surface.attached or surface.geometry_dirty;
    if (surface.attached) {
        if (!commitBuffer(client, surface)) return;
    } else if ((surface.top != null or surface.popup.parent != null) and surface.phase == c.INITIAL) {
        if (surface.top != null) {
            @import("native_window_rules.zig").captureMapFocus(surface);
            @import("native_placement.zig").open(surface);
        }
        c.window_configure(surface);
    }
    c.tree_commit(surface, dirty);
    clearPending(surface);
}

// Objects that extend a surface may outlive it. They go inert.
fn orphan(resource: Resource) void {
    if (resource != null) c.wl_resource_set_user_data(resource, null);
}

fn baseGone(surface: *Surface) void {
    if (surface.ime_popup_gone) |gone| gone(surface);
    if (@hasDecl(c, "xwm_forget")) {
        if (surface.xwayland) c.xwm_forget(surface);
    }
    if (surface.titlebar_tabs != null) surface.server.*.tab_host.*.orphan.?(surface);
    orphan(surface.kde_decoration);
    surface.kde_decoration = null;
    orphan(surface.fifo);
    orphan(surface.commit_timer);
    orphan(surface.fractional);
    c.color_forget(surface);
    c.layer_forget(surface);
    c.lock_forget(surface);
    if (surface.server.*.drag_icon == surface) surface.server.*.drag_icon = null;
    orphan(surface.alpha_modifier);
    orphan(surface.tearing_control);
    orphan(surface.content_type);
    if (surface.visual.mask) |mask| _ = c.pixman_image_unref(mask);
    surface.visual.mask = null;
    orphan(surface.viewport);
    surface.viewport = null;
    surface.base = null;
    clearPending(surface);
    c.discard_frames(&surface.frames);
    c.discard_frames(&surface.committed_frames);
    c.discard_frames(&surface.submitted_frames);
    c.tree_destroy(surface);
}

// On disconnect libwayland may destroy the three resources in any order.
export fn resource_gone(resource: Resource) void {
    const surface = from(resource);
    // Preserve role and visibility before libwayland destroys either first.
    @import("native_surface_role.zig").windowSound(surface, .unmap);
    if (resource == surface.base) baseGone(surface);
    if (resource == surface.popup.resource) {
        if (surface.popup.dismiss) |dismiss| _ = c.wl_event_source_remove(dismiss);
        c.tree_cancel(surface);
        c.popup_detach(surface);
        surface.popup = .{};
    }
    if (resource == surface.top) {
        orphan(surface.decoration);
        @import("native_decoration.zig").forget(surface);
        orphan(surface.dialog);
        surface.dialog = null;
        surface.modal = false;
        c.tree_cancel(surface);
        surface.top = null;
    }
    if (resource == surface.role) {
        surface.role = null;
        surface.shell = null;
    }
    unmap(surface);
    if (surface.base != null or surface.role != null or surface.top != null or surface.popup.resource != null) return;
    c.wl_list_remove(&surface.link);
    c.rediwm_node_destroy(&surface.tree.*.node);
    c.pixman_region32_fini(&surface.input);
    c.pixman_region32_fini(&surface.pending_input);
    opaque_state.drop(surface.opaque_region);
    opaque_state.drop(surface.pending_opaque_region);
    @import("native_inactive.zig").retire(surface);
    alloc.destroy(surface);
}

fn destroySurface(client: Client, resource: Resource) callconv(.c) void {
    const surface = from(resource);
    if ((resource == surface.base and (surface.role != null or surface.ime_popup != null)) or
        (resource == surface.role and (surface.top != null or surface.popup.resource != null)))
        return c.wl_client_post_implementation_error(client, "destroy role objects first");
    c.wl_resource_destroy(resource);
}

// Derive damage from the committed images, independently of client hints.
fn ignoreDamage(_: Client, _: Resource, _: i32, _: i32, _: i32, _: i32) callconv(.c) void {}
fn setOpaque(client: Client, resource: Resource, region: Resource) callconv(.c) void {
    const surface = from(resource);
    const requested = if (region != null) wl.owner(Region, region) else null;
    const owned = opaque_state.clone(requested) catch return c.wl_client_post_no_memory(client);
    _ = opaque_state.replace(&surface.pending_opaque_region, owned);
}

fn setInput(client: Client, resource: Resource, region: Resource) callconv(.c) void {
    const surface = from(resource);
    surface.pending_limited = region != null;
    if (region != null and c.pixman_region32_copy(&surface.pending_input, wl.owner(Region, region)) == 0) c.wl_client_post_no_memory(client);
}

fn regionAdd(client: Client, resource: Resource, x: i32, y: i32, width: i32, height: i32) callconv(.c) void {
    if (width <= 0 or height <= 0) return;
    const region = wl.owner(Region, resource).?;
    if (c.pixman_region32_union_rect(region, region, x, y, @intCast(width), @intCast(height)) == 0) c.wl_client_post_no_memory(client);
}

fn regionSubtract(client: Client, resource: Resource, x: i32, y: i32, width: i32, height: i32) callconv(.c) void {
    if (width <= 0 or height <= 0) return;
    const region = wl.owner(Region, resource).?;
    var cut: Region = undefined;
    c.pixman_region32_init_rect(&cut, x, y, @intCast(width), @intCast(height));
    defer c.pixman_region32_fini(&cut);
    if (c.pixman_region32_subtract(region, region, &cut) == 0) c.wl_client_post_no_memory(client);
}

fn regionGone(resource: Resource) callconv(.c) void {
    const region = wl.owner(Region, resource).?;
    c.pixman_region32_fini(region);
    alloc.destroy(region);
}

const region_requests: c.struct_wl_region_interface = .{ .destroy = wl.destroy_request, .add = regionAdd, .subtract = regionSubtract };

fn createRegion(client: Client, _: Resource, id: u32) callconv(.c) void {
    const region = alloc.create(Region) catch return c.wl_client_post_no_memory(client);
    c.pixman_region32_init(region);
    if (wl.create_resource(client, id, &c.wl_region_interface, &region_requests, region, regionGone) == null) alloc.destroy(region);
}

const surface_requests: c.struct_wl_surface_interface = .{
    .destroy = destroySurface,
    .attach = attach,
    .damage = ignoreDamage,
    .frame = callbacks.request,
    .set_buffer_scale = setScale,
    .set_buffer_transform = setTransform,
    .damage_buffer = ignoreDamage,
    .set_opaque_region = setOpaque,
    .set_input_region = setInput,
    .commit = commit,
};

fn createSurface(client: Client, resource: Resource, id: u32) callconv(.c) void {
    const surface = alloc.create(Surface) catch return c.wl_client_post_no_memory(client);
    surface.* = .{
        .opacity = std.math.maxInt(u32),
        .pending_opacity = std.math.maxInt(u32),
        .pending_scale = 1,
        .committed_buffer_scale = 1,
        .server = wl.owner(Server, resource).?,
    };
    if (!c.tree_init(surface)) {
        alloc.destroy(surface);
        return c.wl_client_post_no_memory(client);
    }
    surface.base = wl.create_version(client, id, versionOf(resource), &c.wl_surface_interface, &surface_requests, surface, resource_gone);
    if (surface.base == null) {
        c.rediwm_node_destroy(&surface.tree.*.node);
        return alloc.destroy(surface);
    }
    c.pixman_region32_init(&surface.input);
    c.pixman_region32_init(&surface.pending_input);
    surface.buffer_destroy.notify = bufferGone;
    c.wl_array_init(&surface.serials);
    c.wl_list_init(&surface.frames);
    c.wl_list_insert(surface.server.*.surfaces.prev, &surface.link);
}

const compositor_requests: c.struct_wl_compositor_interface = .{ .create_surface = createSurface, .create_region = createRegion };

fn bindCompositor(client: Client, data: ?*anyopaque, version: u32, id: u32) callconv(.c) void {
    _ = wl.create_version(client, id, version, &c.wl_compositor_interface, &compositor_requests, data, null);
}

fn getToplevel(client: Client, resource: Resource, id: u32) callconv(.c) void {
    const surface = from(resource);
    if (surface.constructed)
        return c.wl_resource_post_error(resource, c.XDG_SURFACE_ERROR_ALREADY_CONSTRUCTED, "already constructed");
    surface.top = wl.create_version(client, id, versionOf(resource), &c.xdg_toplevel_interface, &c.window_requests, surface, resource_gone);
    surface.constructed = true;
}

const role_requests: c.struct_xdg_surface_interface = .{
    .destroy = destroySurface,
    .get_toplevel = getToplevel,
    .get_popup = c.get_popup,
    .set_window_geometry = c.window_geometry,
    .ack_configure = c.window_ack,
};

fn inUse(surface: *const Surface) bool {
    return surface.layer_role or surface.xwayland or surface.role != null or surface.lock_role or surface.cursor_role or
        surface.drag_role or surface.ime_role or surface.was_child or surface.visual.buffer.*.image != null or surface.pending != null;
}

fn getRole(client: Client, resource: Resource, id: u32, base: Resource) callconv(.c) void {
    const surface = from(base);
    if (inUse(surface)) return c.wl_resource_post_error(resource, c.XDG_WM_BASE_ERROR_ROLE, "surface already in use");
    surface.role = wl.create_version(client, id, versionOf(resource), &c.xdg_surface_interface, &role_requests, surface, resource_gone);
    surface.shell = resource;
    surface.constructed = false;
}

fn destroyShell(_: Client, resource: Resource) callconv(.c) void {
    const server = wl.owner(Server, resource).?;
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (surface.shell == resource) return c.wl_resource_post_error(resource, c.XDG_WM_BASE_ERROR_DEFUNCT_SURFACES, "live xdg_surface");
    }
    c.wl_resource_destroy(resource);
}

fn pong(_: Client, _: Resource, _: u32) callconv(.c) void {}

const shell_requests: c.struct_xdg_wm_base_interface = .{
    .destroy = destroyShell,
    .get_xdg_surface = getRole,
    .create_positioner = c.create_positioner,
    .pong = pong,
};

fn bindShell(client: Client, data: ?*anyopaque, version: u32, id: u32) callconv(.c) void {
    _ = wl.create_version(client, id, version, &c.xdg_wm_base_interface, &shell_requests, data, null);
}

pub fn init(server: *Server) bool {
    return c.wl_global_create(server.display, &c.wl_compositor_interface, 4, server, bindCompositor) != null and
        c.wl_global_create(server.display, &c.xdg_wm_base_interface, 6, server, bindShell) != null;
}
