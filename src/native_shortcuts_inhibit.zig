//! zwp_keyboard_shortcuts_inhibit_manager_v1: a virtual machine or remote
//! desktop takes over the shell's shortcuts, and Settings does to record one.
//! The rules are those of `input/shortcuts_inhibit.zig`: the inhibitor of the
//! focused surface is active without a prompt. `restore_shortcuts` revokes it
//! until focus leaves the surface or the client asks again.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const Client = wl.Client;
const Resource = wl.Resource;
const Seat = c.struct_seat;
const Surface = c.struct_surface;
const alloc = std.heap.c_allocator;

const Inhibitor = struct {
    link: c.struct_wl_list = .{},
    resource: Resource = null,
    seat: *Seat,
    surface: ?*Surface,
    listener: c.struct_wl_listener = .{ .notify = surfaceGone },

    /// No event: the surface or the inhibitor itself is ending.
    fn forget(self: *Inhibitor) void {
        const seat = self.seat;
        if (seat.shortcuts_active == @as(?*anyopaque, self)) seat.shortcuts_active = null;
        if (seat.shortcuts_revoked == @as(?*anyopaque, self)) seat.shortcuts_revoked = null;
        if (self.surface != null) c.wl_list_remove(&self.listener.link);
        self.surface = null;
    }

    fn surfaceGone(listener: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
        const ptr: *c.struct_wl_listener = listener;
        const self: *Inhibitor = @fieldParentPtr("listener", ptr);
        self.forget();
    }

    fn gone(resource: Resource) callconv(.c) void {
        const self = wl.owner(Inhibitor, resource).?;
        self.forget();
        c.wl_list_remove(&self.link);
        alloc.destroy(self);
    }
};

fn from(data: ?*anyopaque) ?*Inhibitor {
    return @ptrCast(@alignCast(data));
}

fn of(seat: *Seat, surface: *Surface) ?*Inhibitor {
    var inhibitors = wl.Iterator(Inhibitor, "link").init(&seat.shortcut_inhibitors);
    while (inhibitors.next()) |inhibitor| if (inhibitor.surface == surface) return inhibitor;
    return null;
}

/// After the keyboard focus or the inhibitors changed.
pub export fn shortcuts_sync(seat: *Seat) void {
    const focused: ?*Surface = if (seat.server.*.locker == null) seat.focus else null;
    if (from(seat.shortcuts_revoked)) |revoked| {
        if (revoked.surface != focused) seat.shortcuts_revoked = null;
    }
    var wanted = if (focused) |surface| of(seat, surface) else null;
    if (wanted != null and seat.shortcuts_revoked == @as(?*anyopaque, wanted)) wanted = null;
    const active = from(seat.shortcuts_active);
    if (active == wanted) return;
    if (active) |inhibitor| c.zwp_keyboard_shortcuts_inhibitor_v1_send_inactive(inhibitor.resource);
    seat.shortcuts_active = wanted;
    if (wanted) |inhibitor| c.zwp_keyboard_shortcuts_inhibitor_v1_send_active(inhibitor.resource);
}

/// False when nothing was inhibited, so the key still reaches clients.
pub export fn shortcuts_revoke(seat: *Seat) bool {
    if (seat.shortcuts_active == null) return false;
    seat.shortcuts_revoked = seat.shortcuts_active;
    shortcuts_sync(seat);
    return true;
}

pub export fn desktop_shortcuts_inhibitor(data: ?*anyopaque) [*c]const u8 {
    const server: *c.struct_server = @ptrCast(@alignCast(data orelse return null));
    const seat: *Seat = server.seat orelse return null;
    const active = from(seat.shortcuts_active) orelse return null;
    const surface = active.surface orelse return null;
    return if (surface.app_id != null) surface.app_id else "";
}

const requests: c.struct_zwp_keyboard_shortcuts_inhibitor_v1_interface = .{ .destroy = wl.destroy_request };

fn inhibit(client: Client, manager: Resource, id: u32, surface_resource: Resource, _: Resource) callconv(.c) void {
    const seat = wl.owner(Seat, manager).?; // There is one seat.
    const surface = wl.owner(Surface, surface_resource).?;
    if (of(seat, surface) != null)
        return c.wl_resource_post_error(manager, c.ZWP_KEYBOARD_SHORTCUTS_INHIBIT_MANAGER_V1_ERROR_ALREADY_INHIBITED, "Shortcuts are already inhibited for this surface");
    const self = alloc.create(Inhibitor) catch return c.wl_client_post_no_memory(client);
    self.* = .{ .seat = seat, .surface = surface };
    self.resource = wl.create_resource(client, id, &c.zwp_keyboard_shortcuts_inhibitor_v1_interface, &requests, self, Inhibitor.gone);
    if (self.resource == null) return alloc.destroy(self);
    c.wl_list_insert(&seat.shortcut_inhibitors, &self.link);
    c.wl_resource_add_destroy_listener(surface_resource, &self.listener);
    shortcuts_sync(seat);
}

const manager_requests: c.struct_zwp_keyboard_shortcuts_inhibit_manager_v1_interface = .{ .destroy = wl.destroy_request, .inhibit_shortcuts = inhibit };

fn bind(client: Client, data: ?*anyopaque, _: u32, id: u32) callconv(.c) void {
    _ = wl.create_resource(client, id, &c.zwp_keyboard_shortcuts_inhibit_manager_v1_interface, &manager_requests, data, null);
}

pub export fn shortcuts_init(seat: *Seat) bool {
    c.wl_list_init(&seat.shortcut_inhibitors);
    return c.wl_global_create(seat.server.*.display, &c.zwp_keyboard_shortcuts_inhibit_manager_v1_interface, 1, seat, bind) != null;
}
