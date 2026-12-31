// A focused client authorizes a single activation. The source may close
// before the target process redeems the token, so retain only its map ID.
const std = @import("std");
const c = @import("native_scene");
const isWindow = @import("native_surface_role.zig").isWindow;
const workspace = @import("native_workspace.zig");
const wl = @import("native_resource.zig");
const Client = wl.Client;
const Resource = wl.Resource;
const Seat = c.struct_seat;
const alloc = std.heap.c_allocator;
const lifetime = 10 * std.time.ns_per_s;

extern fn native_activation_token(name: [*]u8, capacity: usize) bool;

const Request = struct {
    seat: *Seat,
    source: u64 = 0,
    serial: u32 = 0,
    committed: bool = false,
    seat_valid: bool = false,

    fn pending(resource: Resource) ?*Request {
        const request = wl.owner(Request, resource).?;
        if (!request.committed) return request;
        c.wl_resource_post_error(resource, c.XDG_ACTIVATION_TOKEN_V1_ERROR_ALREADY_USED, "token already committed");
        return null;
    }
};

fn setSerial(_: Client, resource: Resource, serial: u32, binding: Resource) callconv(.c) void {
    const request = Request.pending(resource) orelse return;
    request.serial = serial;
    request.seat_valid = c.wl_resource_get_user_data(binding) == @as(*anyopaque, request.seat);
}

fn setSource(_: Client, resource: Resource, base: Resource) callconv(.c) void {
    const request = Request.pending(resource) orelse return;
    const surface = wl.owner(c.struct_surface, base).?;
    request.source = if (surface.root != null) surface.root.*.map_id else 0;
}

fn setAppId(_: Client, resource: Resource, _: [*c]const u8) callconv(.c) void {
    // An advisory app ID cannot grant authority.
    _ = Request.pending(resource);
}

fn remember(ring: *c.struct_activation_ring, name: *const [c.TOKEN_BYTES * 2 + 1]u8) void {
    const index = ring.next;
    ring.next = (index + 1) % c.TOKEN_SLOTS;
    ring.tokens[index] = .{ .name = name.*, .expires = c.frame_time_ns() +% lifetime };
}

/// Whether the token is a known one. It is good for one request, also a denied one.
fn take(ring: *c.struct_activation_ring, name: [*c]const u8) bool {
    const now = c.frame_time_ns();
    for (&ring.tokens) |*token| {
        if (token.expires <= now or !std.mem.eql(u8, std.mem.span(name), std.mem.sliceTo(&token.name, 0))) continue;
        token.* = .{};
        return true;
    }
    return false;
}

fn commit(client: Client, resource: Resource) callconv(.c) void {
    const request = Request.pending(resource) orelse return;
    request.committed = true;
    var name: [c.TOKEN_BYTES * 2 + 1]u8 = @splat(0);
    const seat = request.seat;
    if (native_activation_token(&name, name.len)) {
        const granted = seat.server.*.locker == null and request.seat_valid and
            request.source != 0 and request.source == seat.server.*.focused_window and
            c.seat_take_serial(seat, client, request.serial, c.INPUT_ACTION);
        // In a ring of their own: many of them push out no granted one.
        remember(if (granted) &seat.activation.granted else &seat.activation.asking, &name);
    }
    c.xdg_activation_token_v1_send_done(resource, &name);
}

// An action chosen in a trusted, active shell panel may authorize exactly
// one native window activation. No protocol client can invoke this path.
export fn desktop_activation_token(server: *c.struct_server, out: [*c]u8, capacity: usize) bool {
    const seat: *Seat = server.seat orelse return false;
    if (!seat.active or !seat.desktop_focus or server.locker != null or seat.buttons != 0 or seat.transfer != null or seat.grab.target != null or c.popup_grab(server) != null or out == null) return false;
    return issueDesktopToken(seat, out, capacity);
}

// This capability exists only while completing a physical shell panel
// click. The app need not have keyboard focus when its notification is shown.
export fn desktop_notification_activation_token(server: *c.struct_server, out: [*c]u8, capacity: usize) bool {
    const seat: *Seat = server.seat orelse return false;
    if (!seat.notification_dispatch or !seat.active or server.locker != null or server.capture_suspended or server.failed != 0 or seat.buttons != 0 or seat.transfer != null or seat.grab.target != null or
        seat.protocols.active != null or c.popup_grab(server) != null or (server.layer_count != 0 and c.layer_keyboard(server) != null) or out == null) return false;
    seat.notification_dispatch = false; // One token per completed click.
    return issueDesktopToken(seat, out, capacity);
}

fn issueDesktopToken(seat: *Seat, out: [*c]u8, capacity: usize) bool {
    var name: [c.TOKEN_BYTES * 2 + 1]u8 = @splat(0);
    if (capacity < name.len or !native_activation_token(&name, name.len)) return false;
    remember(&seat.activation.granted, &name);
    @memcpy(out[0..name.len], &name);
    return true;
}

fn gone(resource: Resource) callconv(.c) void {
    alloc.destroy(wl.owner(Request, resource).?);
}

const token_requests: c.struct_xdg_activation_token_v1_interface = .{
    .set_serial = setSerial,
    .set_app_id = setAppId,
    .set_surface = setSource,
    .commit = commit,
    .destroy = wl.destroy_request,
};
fn getToken(client: Client, manager: Resource, id: u32) callconv(.c) void {
    const request = alloc.create(Request) catch return c.wl_client_post_no_memory(client);
    request.* = .{ .seat = wl.owner(Seat, manager).? };
    if (wl.create_resource(client, id, &c.xdg_activation_token_v1_interface, &token_requests, request, gone) == null)
        alloc.destroy(request);
}

fn activate(_: Client, manager: Resource, name: [*c]const u8, base: Resource) callconv(.c) void {
    const seat = wl.owner(Seat, manager).?;
    const granted = take(&seat.activation.granted, name);
    if (!granted and !take(&seat.activation.asking, name)) return;
    const target = wl.owner(c.struct_surface, base).?;
    if (seat.server.*.locker != null or !isWindow(target) or target.map_id == 0 or target.visual.buffer.*.image == null) return;
    if (granted and workspace.visible(target) and seat.buttons == 0 and c.popup_grab(seat.server) == null)
        return c.seat_activate_window(seat, target);
    // As in Classic, a request that may not take the focus asks for attention.
    c.window_set_attention(target, true);
}

const manager_requests: c.struct_xdg_activation_v1_interface = .{ .destroy = wl.destroy_request, .get_activation_token = getToken, .activate = activate };
fn bind(client: Client, data: ?*anyopaque, _: u32, id: u32) callconv(.c) void {
    _ = wl.create_resource(client, id, &c.xdg_activation_v1_interface, &manager_requests, data, null);
}

pub export fn activation_init(seat: *Seat) bool {
    return c.wl_global_create(seat.server.*.display, &c.xdg_activation_v1_interface, 1, seat, bind) != null;
}
