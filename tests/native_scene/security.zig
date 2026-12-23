const std = @import("std");
const expect = std.testing.expect;
const c = @import("native_scene");
const h = @import("protocols.zig");
var filter: c.wl_display_global_filter_func_t = null;
var hangup: c.wl_event_loop_fd_func_t = null;
var owner: ?*anyopaque = null;
extern fn pipe(*[2]c_int) c_int;
extern fn close(c_int) c_int;
export fn wl_display_set_global_filter(_: ?*c.struct_wl_display, callback: c.wl_display_global_filter_func_t, _: ?*anyopaque) void {
    filter = callback;
}
export fn wl_client_get_destroy_listener(_: ?*c.struct_wl_client, _: c.wl_notify_func_t) [*c]c.struct_wl_listener {
    return null;
}
export fn wl_event_loop_add_fd(_: ?*c.struct_wl_event_loop, _: c_int, mask: u32, callback: c.wl_event_loop_fd_func_t, data: ?*anyopaque) ?*c.struct_wl_event_source {
    if (mask == 0) {
        hangup = callback;
        owner = data;
    }
    return @ptrCast(data);
}
fn init(server: *c.struct_server) !*const c.struct_wp_security_context_manager_v1_interface {
    h.globals = 0;
    h.errors = 0;
    try expect(c.security_init(server));
    h.bindings[0].?(null, server, 1, 1);
    return h.entries[1].requests(c.struct_wp_security_context_manager_v1_interface);
}
test "security context rejects non-listeners, closes both fds and reserves Xwayland shell" {
    var server: c.struct_server = .{};
    const manager = try init(&server);
    defer c.wl_resource_destroy(h.entries[1].handle());
    server.xwayland_shell = @ptrCast(&server);
    server.xwayland = @ptrCast(&h.entries[1]);
    const other: *c.struct_wl_client = @ptrCast(&h.entries[2]);
    try expect(!filter.?(other, server.xwayland_shell, &server));
    try expect(filter.?(server.xwayland, server.xwayland_shell, &server));
    try expect(filter.?(other, @ptrCast(&h.entries[3]), &server));
    var fds: [2]c_int = undefined;
    try expect(pipe(&fds) == 0);
    manager.create_listener.?(null, h.entries[1].handle(), 2, fds[0], fds[1]);
    try expect(h.errors == 1 and h.last_error == c.WP_SECURITY_CONTEXT_MANAGER_V1_ERROR_INVALID_LISTEN_FD);
    try expect(close(fds[0]) == -1 and close(fds[1]) == -1);
    c.security_finish(&server);
}
test "committed security context survives proxy destruction until close descriptor hangup" {
    const fd = c.socket(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC, 0);
    if (fd < 0 and c.__errno_location().* == c.EPERM) return error.SkipZigTest;
    try expect(fd >= 0);
    var address: c.struct_sockaddr = .{ .sa_family = c.AF_UNIX };
    try expect(c.bind(fd, &address, @sizeOf(@TypeOf(address.sa_family))) == 0 and c.listen(fd, 1) == 0);
    var server: c.struct_server = .{};
    const manager = try init(&server);
    defer c.wl_resource_destroy(h.entries[1].handle());
    var fds: [2]c_int = undefined;
    try expect(pipe(&fds) == 0);
    manager.create_listener.?(null, h.entries[1].handle(), 2, fd, fds[0]);
    try expect(h.errors == 0);
    const r = h.entries[2].handle();
    const ops = h.entries[2].requests(c.struct_wp_security_context_v1_interface);
    ops.set_app_id.?(null, r, "test");
    ops.set_app_id.?(null, r, "duplicate");
    try expect(h.last_error == c.WP_SECURITY_CONTEXT_V1_ERROR_ALREADY_SET);
    ops.commit.?(null, r);
    ops.set_sandbox_engine.?(null, r, "late");
    try expect(h.last_error == c.WP_SECURITY_CONTEXT_V1_ERROR_ALREADY_USED);
    c.wl_resource_destroy(r);
    try expect(c.wl_list_empty(&server.contexts) == 0);
    _ = close(fds[1]);
    _ = hangup.?(fds[0], c.WL_EVENT_HANGUP, owner);
    try expect(c.wl_list_empty(&server.contexts) != 0 and close(fd) == -1 and close(fds[0]) == -1);
    c.security_finish(&server);
}
