const std = @import("std");
const expect = std.testing.expect;
const c = @import("native_scene");
const h = @import("protocols.zig");

var forwarded: u32 = 0;
var callbacks: usize = 0;
export fn nested_cursor(_: *c.struct_cursor) void {}
export fn nested_flush(_: *c.struct_server) void {}
export fn schedule_callbacks(_: *c.struct_server) void {
    callbacks += 1;
}
fn publish(_: [*c]c.struct_server) callconv(.c) bool {
    return true;
}

export fn wl_proxy_get_version(_: ?*c.struct_wl_proxy) u32 {
    return 1;
}
export fn wl_proxy_marshal_flags(proxy: ?*c.struct_wl_proxy, opcode: u32, interface: [*c]const c.struct_wl_interface, _: u32, flags: u32, ...) ?*c.struct_wl_proxy {
    if (interface == null and flags == 0 and opcode == c.WP_CURSOR_SHAPE_DEVICE_V1_SET_SHAPE) {
        var args = @cVaStart();
        defer @cVaEnd(&args);
        forwarded = @cVaArg(&args, u32);
    }
    return proxy;
}

test "only the current focus may assign a cursor and commit offsets follow its image" {
    h.errors = 0;
    callbacks = 0;
    c.wl_list_init(&h.notifications);
    var server: c.struct_server = .{};
    var seat: c.struct_seat = .{ .server = &server };
    server.seat = &seat;
    const cursor = &seat.cursor;
    cursor.* = .{ .server = &server, .local = true, .inside = true };
    const client: ?*c.struct_wl_client = @ptrCast(&server);
    const other: ?*c.struct_wl_client = @ptrCast(&seat);
    var target: c.struct_surface = .{ .base = h.entries[2].handle() };
    h.entries[2].resource.client = client;
    h.entries[1].data = &seat;
    var image: c.struct_surface = .{ .base = h.entries[4].handle(), .server = &server };
    h.entries[4].data = &image;
    const pointer = h.entries[1].handle();
    c.cursor_focus(cursor, &target, 42);
    c.cursor_set(other, pointer, 42, image.base, 8, 4);
    c.cursor_set(client, pointer, 41, image.base, 8, 4);
    try expect(cursor.image == null and callbacks == 0);
    image.lock_role = true;
    c.cursor_set(client, pointer, 42, image.base, 8, 4);
    try expect(h.errors == 1 and h.last_error == c.WL_POINTER_ERROR_ROLE and cursor.image == null);
    image.lock_role = false;
    c.cursor_set(client, pointer, 42, image.base, 8, 4);
    try expect(cursor.image == &image and callbacks == 1 and image.cursor_role);
    image.cursor_commit.?(&image, 2, -1);
    try expect(cursor.revision == 2 and cursor.x == 6 and cursor.y == 5);
    cursor.destroyed.notify.?(&cursor.destroyed, null);
    try expect(cursor.image == null and image.cursor_commit == null and c.wl_list_empty(&h.notifications) != 0);
    c.cursor_set(client, pointer, 42, null, 0, 0);
    try expect(cursor.hidden);
    c.cursor_focus(cursor, null, 43);
    try expect(!cursor.hidden);
}

test "a managed seat keeps the shape of the focused client until focus or an image replaces it" {
    h.globals = 0;
    h.errors = 0;
    c.wl_list_init(&h.notifications);
    var server: c.struct_server = .{};
    var seat: c.struct_seat = .{ .server = &server };
    server.seat = &seat;
    const cursor = &seat.cursor;
    cursor.* = .{ .server = &server, .local = true, .inside = true };
    const arrow = c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_DEFAULT;
    const text = c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_TEXT;
    try expect(c.cursor_local_init(cursor) and h.globals == 1 and cursor.shape == arrow);
    const client: ?*c.struct_wl_client = @ptrCast(&server);
    const other: ?*c.struct_wl_client = @ptrCast(&seat);
    h.entries[2].resource.client = client;
    h.entries[1].data = &seat;
    var target: c.struct_surface = .{ .base = h.entries[2].handle() };
    var image: c.struct_surface = .{ .base = h.entries[4].handle(), .server = &server };
    h.entries[4].data = &image;
    h.bindings[0].?(client, cursor, 1, 0);
    h.entries[0].requests(c.struct_wp_cursor_shape_manager_v1_interface).get_pointer.?(client, h.entries[0].handle(), 3, h.entries[1].handle());
    const requests = h.entries[3].requests(c.struct_wp_cursor_shape_device_v1_interface);
    const resource = h.entries[3].handle();
    c.cursor_focus(cursor, &target, 42);
    requests.set_shape.?(client, resource, 41, text);
    requests.set_shape.?(other, resource, 42, text);
    try expect(cursor.shape == arrow and h.errors == 0);
    requests.set_shape.?(client, resource, 42, 99);
    try expect(cursor.shape == arrow and h.errors == 1);
    requests.set_shape.?(client, resource, 42, text);
    try expect(cursor.shape == text);
    // An image replaces the shape. Without it the arrow is back, not the text.
    c.cursor_set(client, h.entries[1].handle(), 42, image.base, 0, 0);
    try expect(cursor.image == &image);
    cursor.destroyed.notify.?(&cursor.destroyed, null);
    try expect(cursor.image == null and cursor.shape == arrow);
    // A hidden cursor shows again, and losing the focus takes the shape away.
    c.cursor_set(client, h.entries[1].handle(), 42, null, 0, 0);
    requests.set_shape.?(client, resource, 42, text);
    try expect(!cursor.hidden and cursor.shape == text);
    c.cursor_focus(cursor, null, 43);
    try expect(cursor.shape == arrow);
    // Entering compositor-owned reach uses the same focus retirement.
    // The lower client cannot overwrite the resize cue with a stale serial.
    c.cursor_compositor_shape(cursor, c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_E_RESIZE);
    requests.set_shape.?(client, resource, 42, text);
    c.cursor_set(client, h.entries[1].handle(), 42, null, 0, 0);
    try expect(cursor.shape == c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_E_RESIZE and !cursor.hidden and cursor.image == null);
    c.cursor_focus(cursor, &target, 44);
    requests.set_shape.?(client, resource, 42, text);
    try expect(cursor.shape == arrow);
    requests.set_shape.?(client, resource, 44, text);
    try expect(cursor.shape == text);
    requests.destroy.?(client, resource);
}

test "shape uses parent serial and becomes inert when pointer is destroyed" {
    h.globals = 0;
    h.errors = 0;
    c.wl_list_init(&h.notifications);
    var server: c.struct_server = .{ .publish = publish };
    const client: ?*c.struct_wl_client = @ptrCast(&server);
    var cursor: c.struct_cursor = .{ .server = &server, .parent_serial = 12, .child_serial = 67, .client = client, .inside = true, .pointer = @ptrCast(&server) };
    c.cursor_bind(&cursor, @ptrCast(&server), 1);
    h.bindings[0].?(client, &cursor, 1, 0);
    h.entries[0].requests(c.struct_wp_cursor_shape_manager_v1_interface).get_pointer.?(client, h.entries[0].handle(), 3, h.entries[1].handle());
    const requests = h.entries[3].requests(c.struct_wp_cursor_shape_device_v1_interface);
    const resource = h.entries[3].handle();
    requests.set_shape.?(client, resource, 67, 0);
    try expect(h.errors == 1 and forwarded == 0);
    requests.set_shape.?(client, resource, 67, c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_DEFAULT);
    try expect(forwarded == 12);
    const link: *c.struct_wl_list = h.notifications.next;
    const listener: *c.struct_wl_listener = @fieldParentPtr("link", link);
    listener.notify.?(listener, null);
    cursor.parent_serial = 13;
    requests.set_shape.?(client, resource, 67, c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_DEFAULT);
    try expect(forwarded == 12);
    requests.destroy.?(client, resource);
    c.cursor_finish(&cursor);
    try expect(c.wl_list_empty(&h.notifications) != 0);
}
