// Layer state enters the same commit queue as window state.
const std = @import("std");
const alloc = std.heap.c_allocator;
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const layout = @import("layer_layout.zig");
const Server = c.struct_server;
const Surface = c.struct_surface;
const R = wl.Resource;
const Client = wl.Client;
const Layer = c.struct_layer;
const Request = c.struct_layer_request;
const north: u32 = c.ZWLR_LAYER_SURFACE_V1_ANCHOR_TOP;
const south: u32 = c.ZWLR_LAYER_SURFACE_V1_ANCHOR_BOTTOM;
const west: u32 = c.ZWLR_LAYER_SURFACE_V1_ANCHOR_LEFT;
const east: u32 = c.ZWLR_LAYER_SURFACE_V1_ANCHOR_RIGHT;
const top: u32 = c.ZWLR_LAYER_SHELL_V1_LAYER_TOP;
const overlay: u32 = c.ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY;

fn exclusive(request: Request) u32 {
    if (request.edge != 0) return request.edge;
    return switch (request.anchor) {
        north, north | west | east => north,
        south, south | west | east => south,
        west, west | north | south => west,
        east, east | north | south => east,
        else => 0,
    };
}
fn place(surface: *Surface, area: *c.struct_rediwm_snap) void {
    const layer: *Layer = surface.layer;
    const req = layer.current.request;
    const request = layout.Request{ .width = req.width, .height = req.height, .anchor = req.anchor, .edge = exclusive(req), .zone = req.zone, .top = req.top, .right = req.right, .bottom = req.bottom, .left = req.left };
    const box = layout.place(layer.head.*.box, area, request, surface.visual.buffer.*.image != null);
    c.rediwm_node_set_position(&surface.tree.*.node, box.x, box.y);
    if (layer.configured.width == box.width and layer.configured.height == box.height) return;
    const Entry = c.struct_window_configure;
    const slot = c.wl_array_add(&surface.serials, @sizeOf(Entry)) orelse return c.wl_resource_post_no_memory(layer.role);
    const entry: *Entry = @ptrCast(@alignCast(slot));
    layer.configured = box;
    entry.* = .{ .serial = c.wl_display_next_serial(surface.server.*.display), .box = box };
    c.zwlr_layer_surface_v1_send_configure(layer.role, entry.serial, @intCast(box.width), @intCast(box.height));
    if (surface.phase == c.INITIAL) surface.phase = c.CONFIGURED;
}
export fn layer_arrange(server: *Server, resizing: bool) void {
    if (server.publish == null) return;
    for (server.heads[0..server.head_count], 0..) |*head, i| {
        var usable = if (i == 0 and server.work_area.width != 0) server.work_area else head.box;
        // Reserve from overlay down in creation order. Place unreserved surfaces last.
        var level: i32 = overlay;
        while (level >= -1) : (level -= 1) {
            var it = wl.Surfaces.init(&server.surfaces);
            while (it.next()) |surface| {
                if (surface.layer == null) continue;
                const layer: *Layer = surface.layer;
                if (layer.head != head or !layer.current.initialized) continue;
                const request = layer.current.request;
                const pass: i32 = if (request.zone > 0 and exclusive(request) != 0) @intCast(layer.current.level) else -1;
                if (pass == level) place(surface, &usable);
            }
        }
        if (std.meta.eql(head.usable, usable)) continue;
        head.usable = usable;
        if (resizing) continue;
        var it = wl.Surfaces.init(&server.surfaces);
        while (it.next()) |s| {
            if (s.top != null and (s.maximized or s.tile != 0) and !s.fullscreen and s.phase != c.INITIAL and s.visual.primary == i) c.window_configure(s);
            if (@hasDecl(c, "xwm_reconfigure")) if (s.xwindow != null and s.visual.primary == i) c.xwm_reconfigure(s);
        }
    }
}
export fn layer_order(server: *Server) void {
    for ([_]u32{ c.ZWLR_LAYER_SHELL_V1_LAYER_BOTTOM, c.ZWLR_LAYER_SHELL_V1_LAYER_BACKGROUND }) |level| {
        var link = server.surfaces.prev;
        while (link != &server.surfaces) : (link = link.*.prev) {
            const ptr: *c.struct_wl_list = link;
            const s: *Surface = @fieldParentPtr("link", ptr);
            if (s.layer != null and s.layer.*.current.level == level) c.rediwm_node_lower_to_bottom(&s.tree.*.node);
        }
    }
    for ([_]u32{ top, overlay }) |level| {
        var it = wl.Surfaces.init(&server.surfaces);
        while (it.next()) |s| if (s.layer != null and s.layer.*.current.level == level) c.rediwm_node_raise_to_top(&s.tree.*.node);
    }
}
export fn layer_keyboard(server: *Server) ?*Surface {
    var link = server.stack.prev;
    while (link != &server.stack) : (link = link.*.prev) {
        const ptr: *c.struct_wl_list = link;
        const view: *c.struct_scene_view = @fieldParentPtr("link", ptr);
        if (view.surface == null) continue;
        const root = view.surface.*.root;
        if (root == null or root.*.layer == null) continue;
        const state = root.*.layer.*.current;
        if (state.level >= top and state.keyboard == c.ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_EXCLUSIVE) return root;
    }
    return null;
}
export fn layer_accepts_focus(surface: *Surface) bool {
    return surface.layer == null or surface.layer.*.current.keyboard != c.ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_NONE;
}
fn reset(s: *Surface) void {
    const layer: *Layer = s.layer;
    c.popup_close_children(s);
    layer.configured = .{};
    layer.pending = .{ .level = layer.initial_level };
    s.phase = c.INITIAL;
    c.wl_array_release(&s.serials);
    c.wl_array_init(&s.serials);
}
export fn layer_commit(s: *Surface) bool {
    if (s.layer == null or s.layer.*.head == null) return true;
    if (s.attached and s.pending == null and s.latest != null) {
        reset(s);
        return true;
    }
    const layer: *Layer = s.layer;
    const req = layer.pending.request;
    if ((req.width == 0 and req.anchor & (west | east) != (west | east)) or (req.height == 0 and req.anchor & (north | south) != (north | south))) {
        c.wl_resource_post_error(layer.role, c.ZWLR_LAYER_SURFACE_V1_ERROR_INVALID_SIZE, "missing stretch anchors");
        return false;
    }
    if (req.edge != 0 and req.edge & req.anchor == 0) {
        c.wl_resource_post_error(layer.role, c.ZWLR_LAYER_SURFACE_V1_ERROR_INVALID_EXCLUSIVE_EDGE, "edge is not anchored");
        return false;
    }
    if (s.pending != null and s.phase != c.ACKED) {
        c.wl_resource_post_error(layer.role, c.ZWLR_LAYER_SURFACE_V1_ERROR_INVALID_SURFACE_STATE, "configure first");
        return false;
    }
    layer.pending.initialized = true;
    return true;
}
export fn layer_apply(s: *Surface, update: *c.struct_update) void {
    s.layer.*.current = update.layer;
    layer_arrange(s.server, false);
}
export fn layer_forget(s: *Surface) void {
    if (s.layer == null) return;
    const layer: *Layer = s.layer;
    c.wl_resource_set_user_data(layer.role, null);
    s.server.*.layer_count -= 1;
    if (layer.namespace_name != null) alloc.free(layer.namespace_name[0..layer.namespace_len]);
    alloc.destroy(layer);
    s.layer = null;
    layer_arrange(s.server, false);
}
export fn layer_output_gone(head: *c.struct_output_head) void {
    var it = wl.Surfaces.init(&head.server.*.surfaces);
    while (it.next()) |s| {
        if (s.layer == null or s.layer.*.head != head) continue;
        s.layer.*.head = null;
        c.rediwm_node_set_enabled(&s.tree.*.node, false);
        c.popup_close_children(s);
        c.zwlr_layer_surface_v1_send_closed(s.layer.*.role);
    }
}
fn gone(r: R) callconv(.c) void {
    const s = wl.owner(Surface, r) orelse return;
    c.tree_cancel(s);
    reset(s);
    layer_forget(s);
    c.rediwm_node_set_enabled(&s.tree.*.node, false);
    @import("native_repaint_origin.zig").emit(s.server, .layer_gone);
}
fn pending(r: R) ?*c.struct_layer_state {
    const s = wl.owner(Surface, r) orelse return null;
    return if (s.layer.*.head != null) &s.layer.*.pending else null;
}
fn size(_: Client, r: R, w: u32, h: u32) callconv(.c) void {
    const state = pending(r) orelse return;
    if (w > std.math.maxInt(i32) or h > std.math.maxInt(i32)) return c.wl_resource_post_error(r, c.ZWLR_LAYER_SURFACE_V1_ERROR_INVALID_SIZE, "size is too large");
    state.request.width = w;
    state.request.height = h;
}
fn anchor(_: Client, r: R, value: u32) callconv(.c) void {
    if (value & ~(north | south | west | east) != 0) return c.wl_resource_post_error(r, c.ZWLR_LAYER_SURFACE_V1_ERROR_INVALID_ANCHOR, "invalid anchor");
    if (pending(r)) |state| state.request.anchor = value;
}
fn edge(_: Client, r: R, value: u32) callconv(.c) void {
    switch (value) {
        0, north, south, west, east => {},
        else => return c.wl_resource_post_error(r, c.ZWLR_LAYER_SURFACE_V1_ERROR_INVALID_EXCLUSIVE_EDGE, "invalid edge"),
    }
    if (pending(r)) |state| state.request.edge = value;
}
fn zone(_: Client, r: R, value: i32) callconv(.c) void {
    if (pending(r)) |state| state.request.zone = value;
}
fn margin(_: Client, r: R, t: i32, right: i32, bottom: i32, left: i32) callconv(.c) void {
    const state = pending(r) orelse return;
    state.request.top = t;
    state.request.right = right;
    state.request.bottom = bottom;
    state.request.left = left;
}
fn keyboard(_: Client, r: R, value: u32) callconv(.c) void {
    const demand = c.ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_ON_DEMAND;
    if (value > demand or (value == demand and c.wl_resource_get_version(r) < c.ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_ON_DEMAND_SINCE_VERSION)) return c.wl_resource_post_error(r, c.ZWLR_LAYER_SURFACE_V1_ERROR_INVALID_KEYBOARD_INTERACTIVITY, "invalid keyboard mode");
    if (pending(r)) |state| state.keyboard = value;
}
fn setLevel(_: Client, r: R, value: u32) callconv(.c) void {
    if (value > overlay) return c.wl_resource_post_error(r, c.ZWLR_LAYER_SHELL_V1_ERROR_INVALID_LAYER, "invalid layer");
    if (pending(r)) |state| state.level = value;
}
fn ack(_: Client, r: R, serial: u32) callconv(.c) void {
    if (pending(r) == null) return;
    if (!c.window_take_configure(wl.owner(Surface, r).?, serial)) c.wl_resource_post_error(r, c.ZWLR_LAYER_SURFACE_V1_ERROR_INVALID_SURFACE_STATE, "unknown configure");
}
fn popup(_: Client, r: R, resource: R) callconv(.c) void {
    if (pending(r) == null) return;
    const child = wl.owner(Surface, resource).?;
    if (child.popup.parent != null or child.committed) return c.wl_resource_post_error(r, c.ZWLR_LAYER_SURFACE_V1_ERROR_INVALID_SURFACE_STATE, "popup already assigned");
    c.popup_attach(child, wl.owner(Surface, r).?);
}
const requests = c.struct_zwlr_layer_surface_v1_interface{ .set_size = size, .set_anchor = anchor, .set_exclusive_zone = zone, .set_margin = margin, .set_keyboard_interactivity = keyboard, .get_popup = popup, .ack_configure = ack, .destroy = wl.destroy_request, .set_layer = setLevel, .set_exclusive_edge = edge };
fn getLayer(client: Client, shell: R, id: u32, base: R, output: R, level: u32, namespace: [*c]const u8) callconv(.c) void {
    const s = wl.owner(Surface, base).?;
    if (s.constructed or s.role != null or s.was_child or s.lock_role or s.cursor_role or s.drag_role) return c.wl_resource_post_error(shell, c.ZWLR_LAYER_SHELL_V1_ERROR_ROLE, "surface already has role");
    if (s.committed or s.attached) return c.wl_resource_post_error(shell, c.ZWLR_LAYER_SHELL_V1_ERROR_ALREADY_CONSTRUCTED, "initial commit required");
    if (level > overlay) return c.wl_resource_post_error(shell, c.ZWLR_LAYER_SHELL_V1_ERROR_INVALID_LAYER, "invalid layer");
    const layer = alloc.create(Layer) catch return c.wl_client_post_no_memory(client);
    // The Wayland request's string is borrowed only until this callback
    // returns. Keep the exact namespace for read-only inspection.
    const name = alloc.dupe(u8, if (namespace != null) std.mem.span(namespace) else "") catch {
        alloc.destroy(layer);
        return c.wl_client_post_no_memory(client);
    };
    layer.* = .{ .initial_level = level, .pending = .{ .level = level }, .namespace_name = name.ptr, .namespace_len = name.len };
    layer.role = wl.create_version(client, id, @intCast(c.wl_resource_get_version(shell)), &c.zwlr_layer_surface_v1_interface, &requests, s, gone);
    if (layer.role == null) {
        alloc.free(name);
        return alloc.destroy(layer);
    }
    const server: *Server = s.server;
    server.layer_count += 1;
    s.layer = layer;
    s.constructed = true;
    s.layer_role = true;
    layer.head = if (output != null) wl.owner(c.struct_output_head, output) else if (server.head_count != 0) &server.heads[0] else null;
    if (layer.head == null) c.zwlr_layer_surface_v1_send_closed(layer.role);
}
const managers = c.struct_zwlr_layer_shell_v1_interface{ .get_layer_surface = getLayer, .destroy = wl.destroy_request };
fn bind(client: Client, data: ?*anyopaque, version: u32, id: u32) callconv(.c) void {
    _ = wl.create_version(client, id, version, &c.zwlr_layer_shell_v1_interface, &managers, data, null);
}
export fn layer_init(server: *Server) bool {
    return c.wl_global_create(server.display, &c.zwlr_layer_shell_v1_interface, 5, server, bind) != null;
}
