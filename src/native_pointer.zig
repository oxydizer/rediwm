// Translate pointer requests at the child-seat boundary: relative motion,
// warps, and the parent or managed-seat globals behind them.
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const constraints = @import("native_pointer_constraints.zig");
const std = @import("std");
const Client = wl.Client;
const Resource = wl.Resource;
const Seat = c.struct_seat;
const Surface = c.struct_surface;
const Fixed = c.wl_fixed_t;

fn relativeMotion(data: ?*anyopaque, parent: ?*c.struct_zwp_relative_pointer_v1, hi: u32, lo: u32, dx: Fixed, dy: Fixed, raw_x: Fixed, raw_y: Fixed) callconv(.c) void {
    const seat: *Seat = @ptrCast(@alignCast(data.?));
    c.idle_activity(seat);
    if (!seat.inside or seat.hover == null or seat.transfer != null or seat.grab.target != null) return;
    var delivered = false;
    var receivers = wl.Resources.init(&seat.protocols.receivers);
    while (receivers.next()) |resource| {
        if (!wl.owns(resource, seat.hover)) continue;
        c.zwp_relative_pointer_v1_send_relative_motion(resource, hi, lo, dx, dy, raw_x, raw_y);
        delivered = true;
    }
    // A direct locked sample cannot reach seat_motion's absolute frame.
    // Complete relative delivery for its pointer-focused client only.
    // Open motion already gets its frame; leave the nested parent path alone.
    if (delivered and parent == null and seat.protocols.local and c.pointer_holds_focus(seat)) {
        var pointers = wl.Resources.init(&seat.pointers);
        while (pointers.next()) |resource| {
            if (wl.owns(resource, seat.hover)) _ = wl.sendPointerFrame(resource);
        }
    }
}

export fn pointer_relative(seat: *Seat, time: u64, dx: f64, dy: f64, raw_x: f64, raw_y: f64) void {
    relativeMotion(seat, null, @intCast(time >> 32), @truncate(time), c.wl_fixed_from_double(dx), c.wl_fixed_from_double(dy), c.wl_fixed_from_double(raw_x), c.wl_fixed_from_double(raw_y));
}

const relative_events: c.struct_zwp_relative_pointer_v1_listener = .{ .relative_motion = relativeMotion };

// Hold a parent relative pointer only while a client listens.
fn syncRelative(seat: *Seat) void {
    const protocols = &seat.protocols;
    const needed = protocols.relative_manager != null and seat.pointer != null and c.wl_list_empty(&protocols.receivers) == 0;
    if (needed == (protocols.relative != null)) return;
    if (needed) {
        protocols.relative = c.zwp_relative_pointer_manager_v1_get_relative_pointer(protocols.relative_manager, seat.pointer);
        if (protocols.relative) |relative| _ = c.zwp_relative_pointer_v1_add_listener(relative, &relative_events, seat);
    } else {
        c.zwp_relative_pointer_v1_destroy(protocols.relative);
        protocols.relative = null;
    }
    if (seat.server.*.publish != null) c.nested_flush(seat.server);
}

export fn pointer_sync(seat: *Seat) void {
    syncRelative(seat);
    constraints.sync(seat);
}

fn relativeGone(resource: Resource) callconv(.c) void {
    c.wl_list_remove(c.wl_resource_get_link(resource));
    syncRelative(wl.owner(Seat, resource).?);
}

const relative_requests: c.struct_zwp_relative_pointer_v1_interface = .{ .destroy = wl.destroy_request };

fn getRelative(client: Client, _: Resource, id: u32, pointer: Resource) callconv(.c) void {
    const seat = wl.owner(Seat, pointer).?;
    const resource = wl.create_resource(client, id, &c.zwp_relative_pointer_v1_interface, &relative_requests, seat, relativeGone);
    if (resource == null) return;
    c.wl_list_insert(&seat.protocols.receivers, c.wl_resource_get_link(resource));
    syncRelative(seat);
}

const relative_manager_requests: c.struct_zwp_relative_pointer_manager_v1_interface = .{
    .destroy = wl.destroy_request,
    .get_relative_pointer = getRelative,
};

fn bindRelative(client: Client, data: ?*anyopaque, _: u32, id: u32) callconv(.c) void {
    _ = wl.create_resource(client, id, &c.zwp_relative_pointer_manager_v1_interface, &relative_manager_requests, data, null);
}

fn warp(_: Client, _: Resource, base: Resource, pointer: Resource, sx: Fixed, sy: Fixed, serial: u32) callconv(.c) void {
    const seat = wl.owner(Seat, pointer).?;
    const surface = wl.owner(Surface, base).?;
    if (seat.server.*.locker != null or !seat.inside or seat.hover == null or surface.root == null or
        seat.hover.*.root != surface.root or seat.transfer != null or seat.grab.target != null or
        serial != seat.cursor.child_serial) return;
    const point = constraints.layoutPoint(surface, sx, sy) orelse return;
    if (constraints.current(seat)) |active| {
        if (active.locked or !constraints.contains(&active.allowed, point[0], point[1])) return;
    }
    const protocols = &seat.protocols;
    if (protocols.warp != null and seat.pointer != null) {
        c.wp_pointer_warp_v1_warp_pointer(protocols.warp, protocols.window, seat.pointer, point[0], point[1], seat.cursor.parent_serial);
        c.nested_flush(seat.server);
    } else if (protocols.local) {
        c.seat_motion(seat, null, 0, point[0], point[1]);
        @import("native_repaint_origin.zig").emit(seat.server, .pointer_warp);
    }
}

const warp_requests: c.struct_wp_pointer_warp_v1_interface = .{ .destroy = wl.destroy_request, .warp_pointer = warp };

fn bindWarp(client: Client, data: ?*anyopaque, _: u32, id: u32) callconv(.c) void {
    _ = wl.create_resource(client, id, &c.wp_pointer_warp_v1_interface, &warp_requests, data, null);
}

fn expose(seat: *Seat, interface: *const c.struct_wl_interface, bind: c.wl_global_bind_func_t) bool {
    return c.wl_global_create(seat.server.*.display, interface, 1, seat, bind) != null;
}

export fn pointer_local_init(seat: *Seat) bool {
    if (seat.protocols.local) return true;
    seat.protocols.local = true;
    return expose(seat, &c.zwp_relative_pointer_manager_v1_interface, bindRelative) and
        expose(seat, &c.wp_pointer_warp_v1_interface, bindWarp) and
        expose(seat, &c.zwp_pointer_constraints_v1_interface, constraints.bind);
}

// Offer each protocol to clients only once the parent provides it.
fn adopt(seat: *Seat, slot: anytype, registry: ?*c.struct_wl_registry, name: u32, wanted: [*:0]const u8, interface: *const c.struct_wl_interface, bind: c.wl_global_bind_func_t) ?bool {
    if (slot.* != null or !std.mem.eql(u8, std.mem.span(wanted), std.mem.span(interface.name))) return null;
    slot.* = @ptrCast(c.wl_registry_bind(registry, name, interface, 1));
    return slot.* != null and expose(seat, interface, bind);
}

export fn pointer_bind(seat: *Seat, registry: ?*c.struct_wl_registry, name: u32, interface: [*:0]const u8) void {
    const protocols = &seat.protocols;
    const adopted = adopt(seat, &protocols.relative_manager, registry, name, interface, &c.zwp_relative_pointer_manager_v1_interface, bindRelative) orelse
        adopt(seat, &protocols.constraints, registry, name, interface, &c.zwp_pointer_constraints_v1_interface, constraints.bind) orelse
        adopt(seat, &protocols.warp, registry, name, interface, &c.wp_pointer_warp_v1_interface, bindWarp) orelse return;
    if (adopted) return;
    seat.server.*.failed = 1;
    c.wl_display_terminate(seat.server.*.display);
}

export fn pointer_finish(seat: *Seat) void {
    const protocols = &seat.protocols;
    if (protocols.relative) |relative| c.zwp_relative_pointer_v1_destroy(relative);
    if (protocols.relative_manager) |manager| c.zwp_relative_pointer_manager_v1_destroy(manager);
    if (protocols.constraints) |manager| c.zwp_pointer_constraints_v1_destroy(manager);
    if (protocols.warp) |manager| c.wp_pointer_warp_v1_destroy(manager);
}
