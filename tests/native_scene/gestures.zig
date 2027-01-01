// The real request tables: a gesture belongs to the objects that saw it
// begin, and leaves them with an end whenever the pointer goes elsewhere.
const std = @import("std");
const c = @import("native_scene");
const f = @import("protocols.zig");
const expect = std.testing.expect;
const e = &f.entries;

test "touchpad gestures stay with their client and end cancelled when it loses the pointer" {
    f.globals = 0;
    f.events = @splat(0);
    defer for (e) |*item| {
        item.* = .{};
    };
    var server: c.struct_server = .{};
    var seat: c.struct_seat = .{ .server = &server, .inside = true };
    c.wl_list_init(&seat.gestures);
    c.wl_list_init(&seat.watches);
    // Windows of two clients; entry 3 is a gesture object of the first and
    // counts its events: begin, update, end.
    var clients: [2]u64 align(16) = @splat(0);
    var windows: [3]c.struct_surface = @splat(.{});
    for (&windows, 4..) |*window, i| {
        window.base = e[i].handle();
        e[i].resource.client = @ptrCast(&clients[i / 6]);
    }
    // The second belongs to the first, as a popup does; the last is alone.
    for (&windows) |*window| window.root = window;
    windows[1].root = &windows[0];
    e[2].data = &seat;
    try expect(c.gestures_init(&seat) and f.globals == 1);
    const client: ?*c.struct_wl_client = @ptrCast(&clients[0]);
    f.bindings[0].?(client, &seat, 3, 0);
    const manager = e[0].requests(c.struct_zwp_pointer_gestures_v1_interface);
    manager.get_swipe_gesture.?(client, e[0].handle(), 3, e[2].handle());
    f.watch_gesture = e[3].handle();
    defer f.watch_gesture = null;
    const sent = struct {
        fn check(begins: u32, updates: u32, ends: u32) !void {
            errdefer std.debug.print("{any}\n", .{f.events[0..3]});
            try expect(std.mem.eql(u32, f.events[0..3], &.{ begins, updates, ends }));
        }
    }.check;

    seat.hover = &windows[0];
    c.gesture_begin(&seat, c.GESTURE_PINCH, 1, 2); // another kind
    c.gesture_update(&seat, 2, 1, 1, 256, 0);
    c.gesture_end(&seat, 3, false);
    try sent(0, 0, 0);
    c.gesture_begin(&seat, c.GESTURE_SWIPE, 1, 3);
    c.gesture_update(&seat, 2, 256, 0, 256, 0);
    // A popup of its window keeps it.
    c.gestures_leave(&seat, &windows[1]);
    c.gesture_update(&seat, 3, 256, 0, 256, 0);
    c.gesture_end(&seat, 4, false);
    try sent(1, 2, 1);
    // Another client's, and the desktop, do not; the rest goes nowhere.
    for ([_]?*c.struct_surface{ &windows[2], null }) |target| {
        f.events = @splat(0);
        seat.hover = &windows[0];
        c.gesture_begin(&seat, c.GESTURE_SWIPE, 1, 3);
        c.gestures_leave(&seat, target);
        seat.hover = target;
        try sent(1, 0, 1);
        c.gesture_update(&seat, 2, 256, 0, 256, 0);
        c.gesture_end(&seat, 3, false);
        try sent(1, 0, 1);
        c.gesture_begin(&seat, c.GESTURE_SWIPE, 4, 3);
        try sent(1, 0, 1);
    }
    // A window move takes the pointer, and a new gesture replaces one that
    // never ended.
    f.events = @splat(0);
    seat.hover = &windows[0];
    c.gesture_begin(&seat, c.GESTURE_SWIPE, 1, 3);
    c.gesture_begin(&seat, c.GESTURE_SWIPE, 2, 4);
    try sent(2, 0, 1);
    seat.grab.target = &windows[0];
    c.gesture_update(&seat, 3, 256, 0, 256, 0);
    try sent(2, 0, 2);
    c.gesture_begin(&seat, c.GESTURE_SWIPE, 4, 3);
    try sent(2, 0, 2);
    seat.grab.target = null;
    // The lock screen ends it, and so does unlocking, for a client with
    // windows on both sides, whether the pointer or the fingers move first.
    var lock: c.struct_lock = .{};
    for ([_]bool{ true, false }) |locks| for ([_]u8{ 0, 1, 2 }) |first| {
        f.events = @splat(0);
        server.locker = if (locks) null else &lock;
        c.gesture_begin(&seat, c.GESTURE_SWIPE, 1, 3);
        server.locker = if (locks) &lock else null;
        switch (first) {
            0 => {
                c.gestures_leave(&seat, &windows[1]);
                try sent(1, 0, 1); // at once
            },
            1 => c.gesture_update(&seat, 2, 256, 0, 256, 0),
            else => {},
        }
        c.gesture_end(&seat, 3, false);
        try sent(1, 0, 1);
        try expect(f.gesture_cancelled);
        f.gesture_cancelled = false;
    };
    server.locker = null;
    f.events = @splat(0);
    // Another window of its own client does not have it either.
    c.gesture_begin(&seat, c.GESTURE_SWIPE, 1, 3);
    windows[1].root = &windows[1];
    c.gestures_leave(&seat, &windows[1]);
    c.gesture_end(&seat, 2, false);
    try sent(1, 0, 1);
    try expect(f.gesture_cancelled);
    f.events = @splat(0);
    // An object made in mid-gesture did not see it begin.
    c.destroy_request(client, e[3].handle());
    c.gesture_begin(&seat, c.GESTURE_SWIPE, 5, 3);
    manager.get_swipe_gesture.?(client, e[0].handle(), 3, e[2].handle());
    c.gesture_update(&seat, 6, 256, 0, 256, 0);
    c.gesture_end(&seat, 7, false);
    try sent(0, 0, 0);
    c.destroy_request(client, e[3].handle());
    try expect(c.wl_list_empty(&seat.gestures) != 0);
}
