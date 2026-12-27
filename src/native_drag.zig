// The seat owns routing until release. A dropped offer can outlive the grab.
const std = @import("std");
const alloc = std.heap.c_allocator;
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const Client = wl.Client;
const R = wl.Resource;
const Seat = c.struct_seat;
const Source = c.struct_data_source;
const Surface = c.struct_surface;
const copy: u32 = c.WL_DATA_DEVICE_MANAGER_DND_ACTION_COPY;
const move: u32 = c.WL_DATA_DEVICE_MANAGER_DND_ACTION_MOVE;
const ask: u32 = c.WL_DATA_DEVICE_MANAGER_DND_ACTION_ASK;

const Drag = struct {
    seat: *Seat,
    origin: ?*Surface,
    target: ?*Surface = null,
    origin_gone: c.struct_wl_listener = .{ .notify = originGone },
    source: ?*Source,
    device: R = null,
    offer: R = null,
    action: u32 = 0,
    serial: u32 = 0,
    accepted: bool = false,
    dropped: bool = false,

    fn choose(self: *Drag, supported: u32, preferred: u32) void {
        const common = self.source.?.actions & supported;
        const action = if (common & preferred != 0) preferred else if (common & copy != 0) copy else common & move;
        if (self.action == action) return;
        self.action = action;
        const source = self.source.?.resource;
        if (c.wl_resource_get_version(source) >= c.WL_DATA_SOURCE_ACTION_SINCE_VERSION) c.wl_data_source_send_action(source, action);
        if (self.offer != null and c.wl_resource_get_version(self.offer) >= c.WL_DATA_OFFER_ACTION_SINCE_VERSION) c.wl_data_offer_send_action(self.offer, action);
    }
    fn invalidate(self: *Drag) void {
        if (self.offer != null) c.wl_resource_set_user_data(self.offer, null);
        self.offer = null;
    }
    fn leave(self: *Drag) void {
        if (self.device != null) c.wl_data_device_send_leave(self.device);
        if (self.source != null and self.target != null) {
            c.wl_data_source_send_target(self.source.?.resource, null);
            self.choose(0, 0);
        }
        self.invalidate();
        self.target = null;
        self.device = null;
        self.accepted = false;
    }
    fn endGrab(self: *Drag) void {
        self.seat.transfer = null;
        c.wl_list_remove(&self.origin_gone.link);
        self.origin = null;
        const server: *c.struct_server = self.seat.server;
        if (server.drag_icon != null) {
            c.rediwm_node_set_enabled(&server.drag_icon.*.tree.*.node, false);
            server.drag_icon = null;
            @import("native_repaint_origin.zig").emit(server, .drag_end_grab);
        }
    }
    fn complete(self: *Drag, success: bool) void {
        self.invalidate();
        if (self.source) |source| {
            source.transfer = null;
            if (!success) c.wl_data_source_send_cancelled(source.resource) else if (c.wl_resource_get_version(source.resource) >= c.WL_DATA_SOURCE_DND_FINISHED_SINCE_VERSION) c.wl_data_source_send_dnd_finished(source.resource);
        }
        alloc.destroy(self);
    }
    fn enter(self: *Drag, target: *Surface, x: i32, y: i32) void {
        const client = c.wl_resource_get_client(target.base);
        if (self.source == null and client != c.wl_resource_get_client(self.origin.?.base)) return;
        const devices = &self.seat.clipboard.devices;
        var link = devices.next;
        while (link != devices) : (link = link.*.next) {
            const device = c.wl_resource_from_link(link);
            if (c.wl_resource_get_client(device) != client) continue;
            if (self.source) |source| {
                self.offer = c.source_offer(source, device, &requests, self, offerGone);
                if (self.offer == null) return;
                if (c.wl_resource_get_version(self.offer) >= c.WL_DATA_OFFER_SOURCE_ACTIONS_SINCE_VERSION) c.wl_data_offer_send_source_actions(self.offer, source.actions) else self.choose(copy, copy);
            }
            self.target = target;
            self.device = device;
            self.serial = c.wl_display_next_serial(self.seat.server.*.display);
            c.wl_data_device_send_enter(device, self.serial, target.base, x, y, self.offer);
            return;
        }
    }
};
fn current(seat: *Seat) ?*Drag {
    return @ptrCast(@alignCast(seat.transfer));
}
export fn drag_test_origin(seat: *Seat) ?*Surface {
    const drag = current(seat) orelse return null;
    return drag.origin;
}
export fn drag_cancel(seat: *Seat) void {
    const drag = current(seat) orelse return;
    drag.leave();
    drag.endGrab();
    drag.complete(false);
}
export fn drag_source_gone(source: *Source) void {
    const drag: *Drag = @ptrCast(@alignCast(source.transfer orelse return));
    drag.source = null;
    if (drag.dropped) drag.complete(false) else drag_cancel(drag.seat);
}
export fn drag_device_gone(clip: *c.struct_clipboard, device: R) void {
    const drag = current(clip.seat) orelse return;
    if (drag.device != device) return;
    drag.device = null;
    drag.leave();
}
fn originGone(listener: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    const ptr: *c.struct_wl_listener = listener;
    const drag: *Drag = @fieldParentPtr("origin_gone", ptr);
    drag_cancel(drag.seat);
}
fn offerGone(offer: R) callconv(.c) void {
    const drag = wl.owner(Drag, offer) orelse return;
    drag.offer = null;
    if (drag.dropped) drag.complete(c.wl_resource_get_version(offer) < c.WL_DATA_OFFER_FINISH_SINCE_VERSION) else drag.accepted = false;
}
fn accept(_: Client, offer: R, serial: u32, mime: [*c]const u8) callconv(.c) void {
    const drag = wl.owner(Drag, offer) orelse return;
    if (drag.dropped or drag.serial != serial) return;
    drag.accepted = mime != null and c.source_advertised(drag.source.?, mime);
    c.wl_data_source_send_target(drag.source.?.resource, if (drag.accepted) mime else null);
}
fn receive(_: Client, offer: R, mime: [*c]const u8, fd: i32) callconv(.c) void {
    const drag = wl.owner(Drag, offer);
    c.source_send(if (drag) |d| d.source else null, mime, fd);
}
fn finish(_: Client, offer: R) callconv(.c) void {
    const drag = wl.owner(Drag, offer) orelse return;
    if (!drag.dropped or !drag.accepted or drag.action == 0 or drag.action == ask) return c.wl_resource_post_error(offer, c.WL_DATA_OFFER_ERROR_INVALID_FINISH, "no completed drop");
    drag.complete(true);
}
fn actions(_: Client, offer: R, supported: u32, preferred: u32) callconv(.c) void {
    const drag = wl.owner(Drag, offer) orelse return;
    if (supported & ~(copy | move | ask) != 0) return c.wl_resource_post_error(offer, c.WL_DATA_OFFER_ERROR_INVALID_ACTION_MASK, "invalid drag actions");
    if (preferred & ~supported != 0 or preferred & (preferred -% 1) != 0) return c.wl_resource_post_error(offer, c.WL_DATA_OFFER_ERROR_INVALID_ACTION, "invalid preferred action");
    if (drag.dropped and drag.action != ask) return;
    drag.choose(supported, preferred);
}
const requests = c.struct_wl_data_offer_interface{ .accept = accept, .receive = receive, .destroy = wl.destroy_request, .finish = finish, .set_actions = actions };

export fn drag_motion(seat: *Seat, time: u32) void {
    const drag = current(seat).?;
    var x: i32 = undefined;
    var y: i32 = undefined;
    const target: ?*Surface = c.surface_at(seat.server, seat.x, seat.y, &x, &y);
    if (drag.target != target) {
        drag.leave();
        if (target) |surface| drag.enter(surface, x, y);
    }
    if (drag.device != null) c.wl_data_device_send_motion(drag.device, time, x, y);
}
export fn drag_sync(seat: *Seat) void {
    const drag = current(seat) orelse return;
    if (drag.origin.?.root == null) return drag_cancel(seat);
    if (drag.target != null and drag.target.?.root == null) drag.leave();
}
export fn drag_release(seat: *Seat) void {
    const drag = current(seat).?;
    if (drag.device == null or (drag.source != null and (drag.offer == null or !drag.accepted or drag.action == 0))) return drag_cancel(seat);
    c.wl_data_device_send_drop(drag.device);
    if (drag.source) |source| {
        if (c.wl_resource_get_version(source.resource) >= c.WL_DATA_SOURCE_DND_DROP_PERFORMED_SINCE_VERSION) c.wl_data_source_send_dnd_drop_performed(source.resource);
    }
    c.wl_data_device_send_leave(drag.device);
    drag.device = null;
    drag.target = null;
    drag.dropped = true;
    drag.endGrab();
    if (drag.source == null) drag.complete(true);
}
export fn start_drag(client: Client, device: R, resource: R, origin: R, icon: R, serial: u32) void {
    const seat: *Seat = wl.owner(c.struct_clipboard, device).?.seat;
    const server: *c.struct_server = seat.server;
    const source = if (resource != null) wl.owner(Source, resource) else null;
    if (source) |s| {
        if (s.used) return c.wl_resource_post_error(resource, c.WL_DATA_SOURCE_ERROR_INVALID_SOURCE, "source already used");
        s.used = true;
    }
    if (server.locker != null or seat.buttons == 0 or serial != seat.press_serial or seat.hover == null or seat.hover.*.base != origin or seat.transfer != null or seat.grab.target != null or !c.seat_take_serial(seat, client, serial, c.INPUT_ACTION)) {
        if (resource != null) c.wl_data_source_send_cancelled(resource);
        return;
    }
    const image = if (icon != null) wl.owner(Surface, icon) else null;
    if (image) |s| {
        if (s.role != null or s.lock_role or s.cursor_role or s.was_child or s.constructed) return c.wl_resource_post_error(device, c.WL_DATA_DEVICE_ERROR_ROLE, "drag icon already has a role");
    }
    const drag = alloc.create(Drag) catch return c.wl_client_post_no_memory(client);
    drag.* = .{ .seat = seat, .origin = seat.hover, .source = source };
    c.wl_resource_add_destroy_listener(origin, &drag.origin_gone);
    if (source) |s| s.transfer = @ptrCast(drag);
    seat.transfer = @ptrCast(drag);
    if (image) |s| {
        s.drag_role = true;
        server.drag_icon = s;
        c.rediwm_node_set_position(&s.tree.*.node, c.wl_fixed_to_int(seat.x), c.wl_fixed_to_int(seat.y));
        c.rediwm_node_set_enabled(&s.tree.*.node, s.visual.buffer.*.image != null);
    }
    c.seat_begin_drag(seat);
    drag_motion(seat, 0);
    if (image != null) @import("native_repaint_origin.zig").emit(server, .drag_start_drag);
}
