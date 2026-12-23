const c = @import("native_scene");
const h = @import("protocols.zig");
const expect = @import("std").testing.expect;
var listener: *const c.struct_zwp_text_input_v3_listener = undefined;
var context: ?*anyopaque = null;
var proxies: usize = 0;
export fn wl_proxy_add_listener(_: ?*c.struct_wl_proxy, table: [*c]?*const fn () callconv(.c) void, data: ?*anyopaque) c_int {
    listener = @ptrCast(@alignCast(table));
    context = data;
    proxies += 1;
    return 0;
}
fn publish(_: [*c]c.struct_server) callconv(.c) bool {
    return true;
}

test "text relay follows client focus, gates parent replies and recreates proxies after lock" {
    h.globals = 0;
    h.events = @splat(0);
    proxies = 0;
    var server: c.struct_server = .{ .publish = publish };
    var seat: c.struct_seat = .{ .server = &server, .parent = @ptrCast(&server) };
    c.wl_list_init(&seat.text.inputs);
    const client: *c.struct_wl_client = @ptrCast(&seat);
    var surface: c.struct_surface = .{ .base = h.entries[4].handle() };
    surface.base.*.client = client;
    seat.focus = &surface;
    h.entries[1].data = &seat;
    c.text_bind_parent(&seat, @ptrCast(&seat), 1);
    h.bindings[0].?(client, &seat, 1, 2);
    h.entries[2].requests(c.struct_zwp_text_input_manager_v3_interface).get_text_input.?(client, h.entries[2].handle(), 3, h.entries[1].handle());
    const r = h.entries[3].handle();
    const requests = h.entries[3].requests(c.struct_zwp_text_input_v3_interface);
    try expect(h.events[c.ZWP_TEXT_INPUT_V3_ENTER] == 1);
    requests.enable.?(client, r);
    requests.set_surrounding_text.?(client, r, "abc", 2, 1);
    requests.set_surrounding_text.?(client, r, "bad", -1, 1);
    requests.set_cursor_rectangle.?(client, r, 4, 5, 1, 12);
    try expect(seat.text.active == null);
    requests.commit.?(client, r);
    try expect(seat.text.active != null and proxies == 1);
    listener.commit_string.?(context, null, "ignored");
    try expect(h.events[c.ZWP_TEXT_INPUT_V3_COMMIT_STRING] == 0);
    listener.enter.?(context, null, null);
    listener.commit_string.?(context, null, "ok");
    listener.done.?(context, null, 1);
    try expect(h.events[c.ZWP_TEXT_INPUT_V3_COMMIT_STRING] == 1 and h.events[c.ZWP_TEXT_INPUT_V3_DONE] == 1);
    server.locker = @ptrCast(@alignCast(&server));
    c.text_sync(&seat);
    try expect(seat.text.active == null and h.events[c.ZWP_TEXT_INPUT_V3_LEAVE] == 1);
    server.locker = null;
    surface.base.*.client = null;
    c.text_sync(&seat);
    try expect(seat.text.active == null);
    surface.base.*.client = client;
    c.text_sync(&seat);
    try expect(proxies == 2 and seat.text.active != null);
    c.wl_resource_destroy(r);
    try expect(seat.text.active == null and c.wl_list_empty(&seat.text.inputs) != 0);
    c.text_finish(&seat);
    c.wl_resource_destroy(h.entries[2].handle());
    h.entries[1] = .{};
    h.entries[4] = .{};
}
