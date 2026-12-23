// A handle identifies one mapping. A client can unmap and reuse the
// underlying wl_surface, so never retain a pointer to the mapped window.
const std = @import("std");
const c = @import("native_scene");
const isWindow = @import("native_surface_role.zig").isWindow;
const wl = @import("native_resource.zig");
const alloc = std.heap.c_allocator;
const Resource = wl.Resource;
const Server = c.struct_server;
const Surface = c.struct_surface;

const Subscription = struct {
    resource: Resource = null,
    link: c.struct_wl_list = .{},
    seen: u64 = 0,
    stopped: bool = false,
};

const Handle = struct {
    resource: Resource = null,
    link: c.struct_wl_list = .{},
    id: u64,
    title: ?[:0]u8 = null,
    app: ?[:0]u8 = null,

    fn changed(self: *Handle, previous: *?[:0]u8, value: [*c]const u8) bool {
        const text: []const u8 = if (value == null) "" else std.mem.span(value);
        if (previous.*) |old| if (std.mem.eql(u8, old, text)) return false;
        const copy = alloc.dupeSentinel(u8, text, 0) catch {
            c.wl_resource_post_no_memory(self.resource);
            return false;
        };
        if (previous.*) |old| alloc.free(old);
        previous.* = copy;
        return true;
    }

    fn update(self: *Handle, surface: *Surface) void {
        const title = self.changed(&self.title, surface.title);
        const app = self.changed(&self.app, surface.app_id);
        if (title) c.ext_foreign_toplevel_handle_v1_send_title(self.resource, self.title.?.ptr);
        if (app) c.ext_foreign_toplevel_handle_v1_send_app_id(self.resource, self.app.?.ptr);
        if (title or app) c.ext_foreign_toplevel_handle_v1_send_done(self.resource);
    }
};

pub export fn foreign_handle_id(resource: Resource) u64 {
    const handle = wl.owner(Handle, resource) orelse return 0;
    return handle.id;
}

fn handleGone(resource: Resource) callconv(.c) void {
    const handle = wl.owner(Handle, resource) orelse return;
    c.wl_list_remove(&handle.link);
    if (handle.title) |title| alloc.free(title);
    if (handle.app) |app| alloc.free(app);
    alloc.destroy(handle);
}

const handle_requests: c.struct_ext_foreign_toplevel_handle_v1_interface = .{ .destroy = wl.destroy_request };
fn announce(server: *Server, subscription: *Subscription) void {
    if (server.locker != null) return;
    const client = c.wl_resource_get_client(subscription.resource);
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (!isWindow(surface) or surface.base == null or surface.map_id <= subscription.seen) continue;
        const handle = alloc.create(Handle) catch return c.wl_client_post_no_memory(client);
        handle.* = .{ .id = surface.map_id };
        handle.resource = wl.create_resource(client, 0, &c.ext_foreign_toplevel_handle_v1_interface, &handle_requests, handle, handleGone);
        if (handle.resource == null) return alloc.destroy(handle);
        c.wl_list_insert(&server.handles, &handle.link);
        var storage: [33]u8 = undefined;
        const identifier = std.fmt.bufPrintSentinel(&storage, "{x:0>16}{x:0>16}", .{ server.generation, handle.id }, 0) catch unreachable;
        c.ext_foreign_toplevel_list_v1_send_toplevel(subscription.resource, handle.resource);
        c.ext_foreign_toplevel_handle_v1_send_identifier(handle.resource, identifier.ptr);
        handle.update(surface);
    }
    subscription.seen = server.newest_window;
}

pub export fn foreign_sync(server: *Server) void {
    if (server.locker != null) return;
    var handles = wl.Iterator(Handle, "link").init(&server.handles);
    while (handles.next()) |handle| {
        var surfaces = wl.Surfaces.init(&server.surfaces);
        while (surfaces.next()) |surface| {
            if (surface.map_id != handle.id or !isWindow(surface) or surface.base == null) continue;
            handle.update(surface);
            break;
        } else {
            const resource = handle.resource;
            c.ext_foreign_toplevel_handle_v1_send_closed(resource);
            handleGone(resource);
            c.wl_resource_set_user_data(resource, null);
        }
    }
    var subscriptions = wl.Iterator(Subscription, "link").init(&server.subscriptions);
    while (subscriptions.next()) |sub| {
        if (!sub.stopped and sub.seen != server.newest_window) announce(server, sub);
    }
}

fn stop(_: wl.Client, resource: Resource) callconv(.c) void {
    const sub = wl.owner(Subscription, resource).?;
    if (sub.stopped) return;
    sub.stopped = true;
    c.ext_foreign_toplevel_list_v1_send_finished(resource);
}

fn listGone(resource: Resource) callconv(.c) void {
    const sub = wl.owner(Subscription, resource).?;
    c.wl_list_remove(&sub.link);
    alloc.destroy(sub);
}

const list_requests: c.struct_ext_foreign_toplevel_list_v1_interface = .{ .stop = stop, .destroy = wl.destroy_request };
fn bind(client: wl.Client, data: ?*anyopaque, _: u32, id: u32) callconv(.c) void {
    const server: *Server = @ptrCast(@alignCast(data.?));
    const sub = alloc.create(Subscription) catch return c.wl_client_post_no_memory(client);
    sub.* = .{};
    sub.resource = wl.create_resource(client, id, &c.ext_foreign_toplevel_list_v1_interface, &list_requests, sub, listGone);
    if (sub.resource == null) return alloc.destroy(sub);
    c.wl_list_insert(&server.subscriptions, &sub.link);
    announce(server, sub);
}

pub export fn foreign_init(server: *Server) bool {
    server.generation = c.frame_time_ns();
    c.wl_list_init(&server.subscriptions);
    c.wl_list_init(&server.handles);
    return c.wl_global_create(server.display, &c.ext_foreign_toplevel_list_v1_interface, 1, server, bind) != null;
}
