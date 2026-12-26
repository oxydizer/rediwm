const std = @import("std");
const expect = std.testing.expect;
const c = @import("native_scene");
const h = @import("protocols.zig");
const Surface = c.struct_surface;
const Seat = c.struct_seat;
const Server = c.struct_server;
pub var hit: ?*Surface = null;
var original: ?*Surface = null;
pub var serial: u32 = 0;
var presses: usize = 0;
var releases: usize = 0;
var focus_allowed = true;

export fn wl_display_next_serial(_: ?*c.struct_wl_display) u32 {
    serial += 1;
    return serial;
}
export fn surface_at(_: *Server, x: i32, y: i32, sx: *i32, sy: *i32) ?*Surface {
    sx.* = x;
    sy.* = y;
    return hit;
}
export fn surface_local(surface: *Surface, x: i32, y: i32, outside: bool, sx: *i32, sy: *i32) bool {
    sx.* = x;
    sy.* = y;
    return outside and surface == original;
}
export fn seat_touch_focus(seat: *Seat, surface: *Surface) bool {
    if (!focus_allowed) return false;
    seat.focus = surface;
    return true;
}
export fn seat_motion(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, x: i32, y: i32) void {
    const seat: *Seat = @ptrCast(@alignCast(data.?));
    seat.x = x;
    seat.y = y;
}
export fn seat_button(_: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, _: u32, button: u32, state: u32) void {
    std.debug.assert(button == 0x110);
    if (state == c.WL_POINTER_BUTTON_STATE_PRESSED) presses += 1 else releases += 1;
}
export fn desktop_motion(_: *Server, _: f64, _: f64, _: bool) void {}
export fn desktop_panel_motion(_: *Server, _: f64, _: f64, _: bool) bool {
    return false;
}
fn publish(_: [*c]Server) callconv(.c) bool {
    return true;
}

test "only original touch recipients see motion, metadata, frames and cancellation" {
    h.events = @splat(0);
    h.late_events = 0;
    c.wl_list_init(&h.notifications);
    var server: Server = .{};
    var seat: Seat = .{ .server = &server };
    server.seat = &seat;
    const touch = &seat.touch;
    touch.server = &server;
    c.wl_list_init(&seat.watches);
    c.wl_list_init(&touch.devices);
    const client: ?*c.struct_wl_client = @ptrCast(&server);
    var surface: Surface = .{ .base = h.entries[2].handle() };
    surface.root = &surface;
    h.entries[2].resource.client = client;
    h.entries[1].version = 8;
    c.touch_bind(touch, client, h.entries[1].handle(), 3);
    const events = &c.seat_touch_events;
    hit = &surface;
    original = hit;
    focus_allowed = false;
    events.down.?(touch, null, 0, 4, null, 12, 10, 30);
    try expect(h.events[c.WL_TOUCH_DOWN] == 0 and !c.touch_active(touch));
    focus_allowed = true;
    events.down.?(touch, null, 0, 5, null, 12, 10, 30);
    try expect(c.touch_active(touch) and h.events[c.WL_TOUCH_DOWN] == 1 and c.seat_take_serial(&seat, client, serial, c.INPUT_ACTION));
    c.touch_bind(touch, client, h.entries[1].handle(), 6);
    hit = null;
    events.motion.?(touch, null, 6, 12, -100, -10);
    events.shape.?(touch, null, 12, 12, 8);
    events.orientation.?(touch, null, 12, 0);
    events.frame.?(touch, null);
    events.frame.?(touch, null);
    try expect(h.events[c.WL_TOUCH_MOTION] == 1 and h.events[c.WL_TOUCH_FRAME] == 1);
    try expect(h.events[c.WL_TOUCH_SHAPE] == 1 and h.events[c.WL_TOUCH_ORIENTATION] == 1);
    events.up.?(touch, null, 0, 7, 12);
    try expect(h.events[c.WL_TOUCH_UP] == 1 and h.late_events == 0 and !c.touch_active(touch));
    try expect(c.wl_list_empty(&h.notifications) != 0);
    hit = &surface;
    events.down.?(touch, null, 0, 8, null, 13, 10, 30);
    events.down.?(touch, null, 0, 8, null, 14, 10, 30);
    events.up.?(touch, null, 0, 9, 13);
    try expect(c.touch_active(touch));
    surface.root = null;
    c.touch_sync(touch);
    try expect(h.events[c.WL_TOUCH_CANCEL] == 1 and c.wl_list_empty(&h.notifications) != 0 and !c.touch_active(touch));
    c.destroy_request(null, h.entries[3].handle());
    c.destroy_request(null, h.entries[6].handle());
    try expect(c.wl_list_empty(&touch.devices) != 0);
    hit = null;
    original = null;
}

test "physical pointer interruption ends one emulated contact and restores position" {
    var server: Server = .{ .publish = publish };
    var seat: Seat = .{ .server = &server, .x = 14, .y = 9, .inside = true };
    server.seat = &seat;
    const touch = &seat.touch;
    touch.server = &server;
    c.wl_list_init(&seat.watches);
    c.wl_list_init(&touch.devices);
    const events = &c.seat_touch_events;
    hit = null;
    presses = 0;
    releases = 0;
    events.down.?(touch, null, 0, 20, null, 4, 100, 200);
    events.down.?(touch, null, 0, 21, null, 5, 300, 400);
    try expect(touch.emulating and c.touch_active(touch) and touch.pointer_id == 4 and presses == 1);
    events.motion.?(touch, null, 22, 4, 99, 77);
    try expect(seat.x == 99 and seat.y == 77);
    c.touch_interrupt(touch);
    events.up.?(touch, null, 0, 23, 4);
    try expect(!touch.emulating and !c.touch_active(touch) and releases == 1 and seat.cursor.inside);
    try expect(seat.x == 14 and seat.y == 9);
}
