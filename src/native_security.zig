// A committed listener and each accepted client independently retain
// immutable metadata after the creator destroys its protocol object.
const std = @import("std");
const alloc = std.heap.c_allocator;
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const R = wl.Resource;
const Client = wl.Client;
const Server = c.struct_server;
const Listener = c.struct_wl_listener;
const Event = ?*c.struct_wl_event_source;
extern fn close(c_int) c_int;
extern fn accept4(c_int, ?*c.struct_sockaddr, ?*c.socklen_t, c_int) c_int;

const Context = struct {
    server: *Server,
    refs: usize = 1,
    socket: i32,
    close_fd: i32,
    link: c.struct_wl_list = .{},
    accept: Event = null,
    hangup: Event = null,
    engine: [*c]u8 = null,
    app: [*c]u8 = null,
    instance: [*c]u8 = null,
    committed: bool = false,

    fn closeDescriptors(self: *Context) void {
        if (self.socket >= 0) _ = close(self.socket);
        if (self.close_fd >= 0) _ = close(self.close_fd);
        self.socket = -1;
        self.close_fd = -1;
    }
    fn release(self: *Context) void {
        self.refs -= 1;
        if (self.refs != 0) return;
        self.closeDescriptors();
        c.free(self.engine);
        c.free(self.app);
        c.free(self.instance);
        alloc.destroy(self);
    }
    fn retire(self: *Context) void {
        _ = c.wl_event_source_remove(self.accept);
        _ = c.wl_event_source_remove(self.hangup);
        c.wl_list_remove(&self.link);
        self.closeDescriptors();
        self.release();
    }
};
const Identity = struct {
    destroyed: Listener = .{ .notify = clientGone },
    context: *Context,
};
fn proxyGone(r: R) callconv(.c) void {
    wl.owner(Context, r).?.release();
}
fn clientGone(listener: [*c]Listener, _: ?*anyopaque) callconv(.c) void {
    const ptr: *Listener = listener;
    const id: *Identity = @fieldParentPtr("destroyed", ptr);
    c.wl_list_remove(&ptr.link);
    id.context.release();
    alloc.destroy(id);
}
fn lookup(client: ?*const c.struct_wl_client) ?*Context {
    const listener = c.wl_client_get_destroy_listener(@constCast(client), clientGone);
    if (listener == null) return null;
    const ptr: *Listener = listener;
    const id: *Identity = @fieldParentPtr("destroyed", ptr);
    return id.context;
}
fn visible(client: ?*const c.struct_wl_client, global: ?*const c.struct_wl_global, data: ?*anyopaque) callconv(.c) bool {
    const server: *Server = @ptrCast(@alignCast(data.?));
    if (global == server.xwayland_shell) return client == server.xwayland;
    const ctx = lookup(client) orelse return true;
    return contextAllows(ctx, c.wl_global_get_interface(global).*.name);
}
pub fn allowsGlobal(client: ?*const c.struct_wl_client, name: [*c]const u8) bool {
    const ctx = lookup(client) orelse return true;
    return contextAllows(ctx, name);
}
fn contextAllows(ctx: *Context, name: [*c]const u8) bool {
    const host = ctx.server.desktop_input;
    return host != null and host.*.allow_global != null and host.*.allow_global.?(host.*.context, ctx.engine, ctx.app, name);
}
const closing = c.WL_EVENT_HANGUP | c.WL_EVENT_ERROR;
fn closed(_: i32, mask: u32, data: ?*anyopaque) callconv(.c) c_int {
    const ctx: *Context = @ptrCast(@alignCast(data.?));
    if (mask & closing != 0) ctx.retire();
    return 0;
}
fn acceptClient(fd: i32, mask: u32, data: ?*anyopaque) callconv(.c) c_int {
    const ctx: *Context = @ptrCast(@alignCast(data.?));
    // Closure takes priority when both descriptors become ready together.
    var end = c.struct_pollfd{ .fd = ctx.close_fd };
    const ready = while (true) {
        const result = c.poll(&end, 1, 0);
        if (result >= 0 or c.__errno_location().* != c.EINTR) break result;
    };
    if (mask & closing != 0 or ready != 0) {
        ctx.retire();
        return 0;
    }
    const accepted = accept4(fd, null, null, c.SOCK_CLOEXEC | c.SOCK_NONBLOCK);
    if (accepted < 0) {
        switch (c.__errno_location().*) {
            c.EAGAIN, c.EINTR, c.ECONNABORTED => {},
            else => ctx.retire(),
        }
        return 0;
    }
    const identity = alloc.create(Identity) catch {
        _ = close(accepted);
        return 0;
    };
    const client = c.wl_client_create(ctx.server.display, accepted) orelse {
        _ = close(accepted);
        alloc.destroy(identity);
        return 0;
    };
    identity.* = .{ .context = ctx };
    ctx.refs += 1;
    c.wl_client_add_destroy_listener(client, &identity.destroyed);
    return 0;
}
fn editable(r: R) ?*Context {
    const ctx = wl.owner(Context, r).?;
    if (!ctx.committed) return ctx;
    c.wl_resource_post_error(r, c.WP_SECURITY_CONTEXT_V1_ERROR_ALREADY_USED, "context already committed");
    return null;
}
fn set(comptime field: []const u8) type {
    return struct {
        fn metadata(_: Client, r: R, value: [*c]const u8) callconv(.c) void {
            const ctx = editable(r) orelse return;
            const slot = &@field(ctx.*, field);
            if (slot.* != null) return c.wl_resource_post_error(r, c.WP_SECURITY_CONTEXT_V1_ERROR_ALREADY_SET, "duplicate metadata");
            slot.* = c.strdup(value);
            if (slot.* == null) c.wl_resource_post_no_memory(r);
        }
    };
}
fn commit(client: Client, r: R) callconv(.c) void {
    const ctx = editable(r) orelse return;
    const loop = c.wl_display_get_event_loop(ctx.server.display);
    ctx.hangup = c.wl_event_loop_add_fd(loop, ctx.close_fd, 0, closed, ctx) orelse return c.wl_client_post_no_memory(client);
    ctx.accept = c.wl_event_loop_add_fd(loop, ctx.socket, c.WL_EVENT_READABLE, acceptClient, ctx) orelse {
        _ = c.wl_event_source_remove(ctx.hangup);
        ctx.hangup = null;
        return c.wl_client_post_no_memory(client);
    };
    ctx.committed = true;
    ctx.refs += 1;
    c.wl_list_insert(&ctx.server.contexts, &ctx.link);
}
fn listening(fd: i32) bool {
    var address: c.struct_sockaddr_storage = undefined;
    var size: c.socklen_t = @sizeOf(@TypeOf(address));
    if (c.getsockname(fd, @ptrCast(&address), &size) != 0 or address.ss_family != c.AF_UNIX) return false;
    var value: c_int = undefined;
    size = @sizeOf(c_int);
    if (c.getsockopt(fd, c.SOL_SOCKET, c.SO_TYPE, &value, &size) != 0 or value != c.SOCK_STREAM) return false;
    if (c.getsockopt(fd, c.SOL_SOCKET, c.SO_ACCEPTCONN, &value, &size) != 0 or value == 0) return false;
    const flags = c.fcntl(fd, c.F_GETFL);
    return flags >= 0 and c.fcntl(fd, c.F_SETFL, flags | c.O_NONBLOCK) == 0;
}
const contexts = c.struct_wp_security_context_v1_interface{ .destroy = wl.destroy_request, .set_sandbox_engine = set("engine").metadata, .set_app_id = set("app").metadata, .set_instance_id = set("instance").metadata, .commit = commit };
fn createListener(client: Client, manager: R, id: u32, socket: i32, close_fd: i32) callconv(.c) void {
    if (lookup(client) != null) {
        c.wl_resource_post_error(manager, c.WP_SECURITY_CONTEXT_MANAGER_V1_ERROR_NESTED, "nested security context");
    } else if (!listening(socket)) {
        c.wl_resource_post_error(manager, c.WP_SECURITY_CONTEXT_MANAGER_V1_ERROR_INVALID_LISTEN_FD, "expected Unix listener");
    } else if (alloc.create(Context)) |ctx| {
        ctx.* = .{ .server = wl.owner(Server, manager).?, .socket = socket, .close_fd = close_fd };
        if (wl.create_resource(client, id, &c.wp_security_context_v1_interface, &contexts, ctx, proxyGone) != null) return;
        alloc.destroy(ctx);
    } else |_| c.wl_client_post_no_memory(client);
    _ = close(socket);
    _ = close(close_fd);
}
const managers = c.struct_wp_security_context_manager_v1_interface{ .destroy = wl.destroy_request, .create_listener = createListener };
fn bindManager(client: Client, data: ?*anyopaque, _: u32, id: u32) callconv(.c) void {
    _ = wl.create_resource(client, id, &c.wp_security_context_manager_v1_interface, &managers, data, null);
}
export fn security_init(server: *Server) bool {
    c.wl_list_init(&server.contexts);
    c.wl_display_set_global_filter(server.display, visible, server);
    return c.wl_global_create(server.display, &c.wp_security_context_manager_v1_interface, 1, server, bindManager) != null;
}
export fn security_finish(server: *Server) void {
    var it = wl.Iterator(Context, "link").init(&server.contexts);
    while (it.next()) |ctx| ctx.retire();
}
