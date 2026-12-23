const std = @import("std");
const expect = std.testing.expect;
const c = @import("native_scene");
const h = @import("protocols.zig");
var locked = false;
var stopped = false;
var resets: usize = 0;
var covered: usize = 0;
var keys: usize = 0;
fn announce(_: ?*anyopaque, state: bool) callconv(.c) void {
    locked = state;
}
fn key(_: ?*anyopaque, _: u32) callconv(.c) void {
    keys += 1;
}
fn cover(_: ?*anyopaque) callconv(.c) void {
    covered += 1;
}
fn reset(_: [*c]c.struct_seat) callconv(.c) void {
    resets += 1;
}
fn publish(_: [*c]c.struct_server) callconv(.c) bool {
    return true;
}
export fn window_take_configure(_: *c.struct_surface, _: u32) bool {
    return false;
}
export fn desktop_stop_capture(data: ?*anyopaque) void {
    const server: *c.struct_server = @ptrCast(@alignCast(data.?));
    stopped = locked and server.locker != null;
}
test "guard survives client death, rejects stale presentation and isolates local recovery" {
    for ([_]bool{ false, true }) |local| {
        h.globals = 0;
        h.errors = 0;
        locked = false;
        stopped = false;
        covered = 0;
        resets = 0;
        keys = 0;
        const host = c.struct_desktop_host{ .announce_lock = announce, .guard_key = key, .lock_covered = cover };
        var server: c.struct_server = .{ .desktop_input = &host, .publish = publish, .reset_input = reset, .presentation_available = true, .head_count = 1, .focused_window = 42 };
        c.wl_list_init(&server.surfaces);
        try expect(c.lock_init(&server));
        h.bindings[0].?(null, &server, 1, 1);
        const request = h.entries[1].requests(c.struct_ext_session_lock_manager_v1_interface).lock.?;
        request(null, h.entries[1].handle(), 2);
        const lock = h.entries[2].requests(c.struct_ext_session_lock_v1_interface);
        const ticket = c.lock_ticket(&server);
        try expect(ticket != 0 and locked and stopped and resets == 1);
        lock.unlock_and_destroy.?(null, h.entries[2].handle());
        try expect(locked and h.last_error == c.EXT_SESSION_LOCK_V1_ERROR_INVALID_UNLOCK);
        c.wl_resource_destroy(h.entries[2].handle());
        try expect(server.locker != null and locked and resets == 2);
        if (local) try expect(c.lock_key(&server, 0, true) and keys == 0);
        request(null, h.entries[1].handle(), 3);
        if (local) {
            try expect(h.entries[3].data == null and server.guard.origin == c.LOCK_BUILTIN);
            c.wl_resource_destroy(h.entries[3].handle());
            c.desktop_guard_authenticated(&server);
        } else {
            c.lock_presented(&server, ticket);
            try expect(covered == 0 and !server.guard.covered);
            c.desktop_guard_authenticated(&server);
            try expect(locked);
            c.lock_presented(&server, c.lock_ticket(&server));
            try expect(covered == 1 and server.guard.covered);
            lock.destroy.?(null, h.entries[3].handle());
            try expect(locked and h.last_error == c.EXT_SESSION_LOCK_V1_ERROR_INVALID_DESTROY);
            lock.unlock_and_destroy.?(null, h.entries[3].handle());
        }
        try expect(!locked and server.locker == null and server.pending_focus == 42);
        c.wl_resource_destroy(h.entries[1].handle());
    }
}
test "lock buffer requires ack, image and matching size" {
    var s: c.struct_surface = .{ .lock_surface = h.entries[1].handle() };
    var u: c.struct_update = .{ .width = 8, .height = 4 };
    try expect(!c.lock_validate(&s, &u) and h.last_error == c.EXT_SESSION_LOCK_SURFACE_V1_ERROR_COMMIT_BEFORE_FIRST_ACK);
    s.phase = c.ACKED;
    try expect(!c.lock_validate(&s, &u) and h.last_error == c.EXT_SESSION_LOCK_SURFACE_V1_ERROR_NULL_BUFFER);
    u.image = @ptrCast(&s);
    try expect(!c.lock_validate(&s, &u) and h.last_error == c.EXT_SESSION_LOCK_SURFACE_V1_ERROR_DIMENSIONS_MISMATCH);
    u.window.ack.serial = 1;
    u.window.ack.box = .{ .width = 8, .height = 4 };
    try expect(c.lock_validate(&s, &u) and s.lock_size.width == 8);
}
