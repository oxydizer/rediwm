// The real request table: one inhibitor for each surface, active only while
// its surface has the keyboard, and quiet after it was revoked.
const std = @import("std");
const c = @import("native_scene");
const f = @import("protocols.zig");
const expect = std.testing.expect;
const e = &f.entries;

test "a shortcut inhibitor follows focus, revocation, lock and its surface" {
    f.globals = 0;
    f.errors = 0;
    f.events = @splat(0);
    c.wl_list_init(&f.notifications);
    defer for (e) |*item| {
        item.* = .{};
    };
    var lock: c.struct_lock = .{};
    var server: c.struct_server = .{};
    var seat: c.struct_seat = .{ .server = &server };
    server.seat = &seat;
    var windows: [2]c.struct_surface = @splat(.{});
    for (&windows, 1..) |*window, i| {
        window.base = e[i].handle();
        e[i].data = window;
    }
    windows[0].app_id = @constCast("org.example.VM");
    try expect(c.shortcuts_init(&seat) and f.globals == 1);
    f.bindings[0].?(null, &seat, 1, 0);
    const inhibit = e[0].requests(c.struct_zwp_keyboard_shortcuts_inhibit_manager_v1_interface).inhibit_shortcuts.?;
    // Entry 3 counts its events: active, then inactive.
    const active = &f.events[0];
    const inactive = &f.events[1];

    seat.focus = &windows[1];
    inhibit(null, e[0].handle(), 3, e[1].handle(), null);
    try expect(active.* == 0 and c.desktop_shortcuts_inhibitor(&server) == null and !c.shortcuts_revoke(&seat));
    inhibit(null, e[0].handle(), 4, e[1].handle(), null);
    try expect(f.errors == 1 and f.last_error == c.ZWP_KEYBOARD_SHORTCUTS_INHIBIT_MANAGER_V1_ERROR_ALREADY_INHIBITED);

    seat.focus = &windows[0];
    c.shortcuts_sync(&seat);
    c.shortcuts_sync(&seat);
    try expect(active.* == 1 and inactive.* == 0);
    try expect(std.mem.eql(u8, std.mem.span(c.desktop_shortcuts_inhibitor(&server)), "org.example.VM"));

    // Revoked until focus leaves the surface.
    try expect(c.shortcuts_revoke(&seat) and inactive.* == 1 and seat.shortcuts_active == null);
    c.shortcuts_sync(&seat);
    try expect(active.* == 1 and !c.shortcuts_revoke(&seat));
    seat.focus = &windows[1];
    c.shortcuts_sync(&seat);
    seat.focus = &windows[0];
    c.shortcuts_sync(&seat);
    try expect(active.* == 2);

    server.locker = &lock;
    c.shortcuts_sync(&seat);
    try expect(inactive.* == 2 and seat.shortcuts_active == null);
    server.locker = null;
    c.shortcuts_sync(&seat);
    try expect(active.* == 3);

    // A new request after a revocation is granted.
    try expect(c.shortcuts_revoke(&seat));
    c.destroy_request(null, e[3].handle());
    try expect(seat.shortcuts_revoked == null and c.wl_list_empty(&f.notifications) != 0);
    inhibit(null, e[0].handle(), 3, e[1].handle(), null);
    try expect(active.* == 4);

    // The surface goes first; the inert inhibitor stays the client's to end.
    const link: *c.struct_wl_list = f.notifications.next;
    const listener: *c.struct_wl_listener = @fieldParentPtr("link", link);
    listener.notify.?(listener, null);
    try expect(seat.shortcuts_active == null and inactive.* == 3 and c.wl_list_empty(&f.notifications) != 0);
    c.shortcuts_sync(&seat);
    try expect(active.* == 4);
    c.destroy_request(null, e[3].handle());
    try expect(c.wl_list_empty(&seat.shortcut_inhibitors) != 0);
}
