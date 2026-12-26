// XDG positioners are copied at creation and reposition time. Popup trees
// inherit the parent's transform but commit independently of subsurfaces.
const std = @import("std");
const alloc = std.heap.c_allocator;
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const Server = c.struct_server;
const Surface = c.struct_surface;
const Box = c.struct_rediwm_snap;
const Rules = c.struct_positioner;
const Popup = c.struct_popup;
const R = wl.Resource;
const Client = wl.Client;

fn rules(r: R) *Rules {
    return wl.owner(Rules, r).?;
}
fn gone(r: R) callconv(.c) void {
    alloc.destroy(rules(r));
}
fn size(_: Client, r: R, w: i32, h: i32) callconv(.c) void {
    if (w <= 0 or h <= 0) return c.wl_resource_post_error(r, c.XDG_POSITIONER_ERROR_INVALID_INPUT, "empty popup size");
    const p = rules(r);
    p.width = w;
    p.height = h;
}
fn rect(_: Client, r: R, x: i32, y: i32, w: i32, h: i32) callconv(.c) void {
    if (w < 0 or h < 0) return c.wl_resource_post_error(r, c.XDG_POSITIONER_ERROR_INVALID_INPUT, "negative anchor");
    rules(r).anchor_rect = .{ .x = x, .y = y, .width = w, .height = h };
}
fn anchor(_: Client, r: R, value: u32) callconv(.c) void {
    if (value > c.XDG_POSITIONER_ANCHOR_BOTTOM_RIGHT) return c.wl_resource_post_error(r, c.XDG_POSITIONER_ERROR_INVALID_INPUT, "unknown anchor");
    rules(r).anchor = value;
}
fn gravity(_: Client, r: R, value: u32) callconv(.c) void {
    if (value > c.XDG_POSITIONER_GRAVITY_BOTTOM_RIGHT) return c.wl_resource_post_error(r, c.XDG_POSITIONER_ERROR_INVALID_INPUT, "unknown gravity");
    rules(r).gravity = value;
}
fn offset(_: Client, r: R, x: i32, y: i32) callconv(.c) void {
    const p = rules(r);
    p.dx = x;
    p.dy = y;
}
fn constraints(_: Client, r: R, value: u32) callconv(.c) void {
    rules(r).adjustments = value;
}
fn reactive(_: Client, r: R) callconv(.c) void {
    rules(r).reactive = true;
}
fn parentSize(_: Client, r: R, w: i32, h: i32) callconv(.c) void {
    const p = rules(r);
    p.parent_width = w;
    p.parent_height = h;
}
fn parentConfigure(_: Client, r: R, serial: u32) callconv(.c) void {
    rules(r).parent_serial = serial;
}
const positioners = c.struct_xdg_positioner_interface{ .destroy = wl.destroy_request, .set_size = size, .set_anchor_rect = rect, .set_anchor = anchor, .set_gravity = gravity, .set_offset = offset, .set_constraint_adjustment = constraints, .set_reactive = reactive, .set_parent_size = parentSize, .set_parent_configure = parentConfigure };
export fn create_positioner(client: Client, shell: R, id: u32) void {
    const p = alloc.create(Rules) catch return c.wl_client_post_no_memory(client);
    p.* = .{};
    if (wl.create_version(client, id, @intCast(c.wl_resource_get_version(shell)), &c.xdg_positioner_interface, &positioners, p, gone) == null) alloc.destroy(p);
}

// Anchor and gravity use the same direction values.
fn direction(value: u32, vertical: bool) i32 {
    return switch (value) {
        c.XDG_POSITIONER_ANCHOR_TOP => if (vertical) -1 else 0,
        c.XDG_POSITIONER_ANCHOR_BOTTOM => if (vertical) 1 else 0,
        c.XDG_POSITIONER_ANCHOR_LEFT => if (vertical) 0 else -1,
        c.XDG_POSITIONER_ANCHOR_RIGHT => if (vertical) 0 else 1,
        c.XDG_POSITIONER_ANCHOR_TOP_LEFT => -1,
        c.XDG_POSITIONER_ANCHOR_TOP_RIGHT => if (vertical) -1 else 1,
        c.XDG_POSITIONER_ANCHOR_BOTTOM_LEFT => if (vertical) 1 else -1,
        c.XDG_POSITIONER_ANCHOR_BOTTOM_RIGHT => 1,
        else => 0,
    };
}
fn point(edge: i32, length: i64) i64 {
    return if (edge < 0) 0 else if (edge > 0) length else @divTrunc(length, 2);
}
fn axis(p: *const Rules, vertical: bool, origin: i64, start: i64, end: i64, extent: *i32) i32 {
    const a = p.anchor_rect;
    const base = origin + (if (vertical) a.y else a.x) + (if (vertical) p.dy else p.dx);
    const length = if (vertical) a.height else a.width;
    const side = direction(p.anchor, vertical);
    const pull = direction(p.gravity, vertical);
    var pos = base + point(side, length) - point(-pull, extent.*);
    const flags = if (vertical) p.adjustments >> 1 else p.adjustments;
    if ((pos < start or pos + extent.* > end) and flags & c.XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_FLIP_X != 0) {
        const flipped = base + point(-side, length) - point(pull, extent.*);
        if (flipped >= start and flipped + extent.* <= end) pos = flipped;
    }
    if (flags & c.XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_SLIDE_X != 0) {
        pos = if (extent.* > end - start) (if (pull < 0) end - extent.* else start) else std.math.clamp(pos, start, end - extent.*);
    }
    if (flags & c.XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_RESIZE_X != 0) {
        const far = @min(pos + extent.*, end);
        pos = @min(@max(pos, start), end - 1);
        extent.* = @intCast(@max(1, far - pos));
    }
    return c.rediwm_node_coordinate(pos - origin);
}

fn parentOrigin(parent: *Surface, p: *const Rules) Box {
    var origin = parent.window.geometry;
    var x: i32 = undefined;
    var y: i32 = undefined;
    _ = c.rediwm_node_coords(&parent.tree.*.node, &x, &y);
    origin.x = c.rediwm_node_coordinate(@as(i64, x) + origin.x);
    origin.y = c.rediwm_node_coordinate(@as(i64, y) + origin.y);
    if (p.parent_serial == 0 or parent.top == null) return origin;
    // The client may reference a configure before its new buffer commits.
    var ack = parent.pending_window.ack;
    if (parent.serials.data) |data| {
        const Entry = c.struct_window_configure;
        const queued: [*]const Entry = @ptrCast(@alignCast(data));
        for (queued[0 .. parent.serials.size / @sizeOf(Entry)]) |entry| {
            if (entry.serial == p.parent_serial) ack = entry;
        }
    }
    if (ack.serial != p.parent_serial or ack.box.width == 0) return origin;
    origin = ack.box;
    if (p.parent_width > 0 and ack.edges & c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT != 0) origin.x = c.rediwm_node_coordinate(@as(i64, origin.x) + origin.width - p.parent_width);
    if (p.parent_height > 0 and ack.edges & c.XDG_TOPLEVEL_RESIZE_EDGE_TOP != 0) origin.y = c.rediwm_node_coordinate(@as(i64, origin.y) + origin.height - p.parent_height);
    return origin;
}
export fn popup_placement(s: *Surface) Box {
    const parent: *Surface = s.popup.parent;
    const area = c.output_area(parent, parent.root != null and c.window_fullscreen(parent.root));
    const p = &s.popup.rules;
    const origin = parentOrigin(parent, p);
    var box = Box{ .width = p.width, .height = p.height };
    box.x = axis(p, false, origin.x, area.x, @as(i64, area.x) + area.width, &box.width);
    box.y = axis(p, true, origin.y, area.y, @as(i64, area.y) + area.height, &box.height);
    return box;
}
export fn popup_refresh(server: *Server) void {
    var link = server.popups.prev;
    while (link != &server.popups) : (link = link.*.prev) {
        const ptr: *c.struct_wl_list = link;
        const popup: *Popup = @fieldParentPtr("link", ptr);
        const s = wl.owner(Surface, popup.resource).?;
        if (s.phase == c.INITIAL or !popup.rules.reactive) continue;
        if (!std.meta.eql(popup_placement(s), popup.configured)) c.window_configure(s);
    }
}
export fn popup_detach(s: *Surface) void {
    if (s.popup.parent == null) return;
    c.wl_list_remove(&s.popup.link);
    s.popup.parent = null;
    c.rediwm_node_set_enabled(&s.tree.*.node, false);
    c.rediwm_node_reparent(&s.tree.*.node, &s.server.*.scene.*.tree);
}
fn sendDone(data: ?*anyopaque) callconv(.c) void {
    const popup: *Popup = @ptrCast(@alignCast(data.?));
    popup.dismiss = null;
    c.xdg_popup_send_popup_done(popup.resource);
}
fn done(s: *Surface) void {
    // Let repaint resolve pointer and keyboard leave before popup_done.
    popup_detach(s);
    const loop = c.wl_display_get_event_loop(s.server.*.display);
    s.popup.dismiss = c.wl_event_loop_add_idle(loop, sendDone, &s.popup);
    if (s.popup.dismiss == null) c.wl_resource_post_no_memory(s.popup.resource);
}
const Popups = wl.Iterator(Popup, "link");
export fn popup_close_children(s: *Surface) void {
    var it = Popups.init(&s.server.*.popups);
    while (it.next()) |popup| {
        var ancestor = popup.parent;
        while (ancestor != null) : (ancestor = ancestor.*.popup.parent) {
            if (ancestor != s) continue;
            done(wl.owner(Surface, popup.resource).?);
            break;
        }
    }
}
export fn popup_dismiss(s: *Surface) void {
    popup_close_children(s);
    done(s);
    @import("native_repaint_origin.zig").emit(s.server, .popup_popup_dismiss);
}
export fn popup_grab(server: *Server) ?*Surface {
    var it = Popups.init(&server.popups);
    while (it.next()) |popup| if (popup.grabbed) return wl.owner(Surface, popup.resource);
    return null;
}
fn grab(_: Client, r: R, binding: R, serial: u32) callconv(.c) void {
    const s = wl.owner(Surface, r).?;
    const parent = s.popup.parent;
    if (parent == null) return;
    if (s.phase != c.INITIAL or s.popup.grabbed) return c.wl_resource_post_error(r, c.XDG_POPUP_ERROR_INVALID_GRAB, "popup already committed or grabbed");
    const server: *Server = s.server;
    const current = popup_grab(server);
    if ((current != null and current.? != parent) or (current == null and parent.*.top == null and parent.*.layer == null)) return c.wl_resource_post_error(s.shell, c.XDG_WM_BASE_ERROR_NOT_THE_TOPMOST_POPUP, "invalid popup stack");
    const allow = server.allow_popup orelse return popup_dismiss(s);
    if (!allow(s, binding, serial)) return popup_dismiss(s);
    s.popup.grabbed = true;
}
fn valid(s: *Surface, p: *const Rules) bool {
    if (p.width != 0 and p.anchor_rect.width != 0 and p.anchor_rect.height != 0) return true;
    c.wl_resource_post_error(s.shell, c.XDG_WM_BASE_ERROR_INVALID_POSITIONER, "incomplete positioner");
    return false;
}
fn reposition(_: Client, r: R, positioner: R, token: u32) callconv(.c) void {
    const s = wl.owner(Surface, r).?;
    const p = rules(positioner);
    if (s.popup.parent == null or !valid(s, p)) return;
    s.popup.rules = p.*;
    c.xdg_popup_send_repositioned(r, token);
    c.window_configure(s);
}
const requests = c.struct_xdg_popup_interface{ .destroy = wl.destroy_request, .grab = grab, .reposition = reposition };
export fn get_popup(client: Client, role: R, id: u32, parent_role: R, positioner: R) void {
    const s = wl.owner(Surface, role).?;
    const parent = if (parent_role != null) wl.owner(Surface, parent_role) else null;
    const p = rules(positioner);
    if (s.constructed) return c.wl_resource_post_error(role, c.XDG_SURFACE_ERROR_ALREADY_CONSTRUCTED, "already constructed");
    if (parent) |ancestor| {
        if (ancestor.top == null and ancestor.popup.parent == null) return c.wl_resource_post_error(s.shell, c.XDG_WM_BASE_ERROR_INVALID_POPUP_PARENT, "missing popup parent");
    }
    if (!valid(s, p)) return;
    s.popup.resource = wl.create_version(client, id, @intCast(c.wl_resource_get_version(role)), &c.xdg_popup_interface, &requests, s, c.resource_gone);
    if (s.popup.resource == null) return;
    s.constructed = true;
    s.popup.rules = p.*;
    if (parent) |ancestor| popup_attach(s, ancestor);
}
export fn popup_attach(s: *Surface, parent: *Surface) void {
    s.popup.parent = parent;
    c.wl_list_insert(&s.server.*.popups, &s.popup.link);
    c.rediwm_node_reparent(&s.tree.*.node, parent.tree);
}
