//! wlr-foreign-toplevel-management-v1, for docks, taskbars and window
//! switchers from outside: Classic's `foreign_toplevel.zig` on Clint's own
//! windows. Like there, every mapped window counts, on every workspace and
//! with its dialogs. Who may bind it is `global_filter.zig`'s decision.
//!
//! A handle identifies one mapping by its ID and never keeps the window.
const std = @import("std");
const c = @import("native_scene");
const isWindow = @import("native_surface_role.zig").isWindow;
const wl = @import("native_resource.zig");
const alloc = std.heap.c_allocator;
const Client = wl.Client;
const Resource = wl.Resource;
const Head = c.struct_output_head;
const Server = c.struct_server;
const Surface = c.struct_surface;

const Manager = struct {
    resource: Resource = null,
    link: c.struct_wl_list = .{},
    seen: u64 = 0,
};

const States = packed struct(u8) {
    maximized: bool = false,
    minimized: bool = false,
    activated: bool = false,
    fullscreen: bool = false,
    unused: u4 = 0,
};

const Handle = struct {
    resource: Resource = null,
    link: c.struct_wl_list = .{},
    server: *Server,
    id: u64,
    title: ?[:0]u8 = null,
    app: ?[:0]u8 = null,
    states: ?States = null,
    outputs: u32 = 0,
    parent: u64 = 0,

    fn client(self: *const Handle) Client {
        return c.wl_resource_get_client(self.resource);
    }

    fn done(self: *Handle) void {
        c.zwlr_foreign_toplevel_handle_v1_send_done(self.resource);
    }

    fn text(self: *Handle, known: *?[:0]u8, value: [*c]const u8, comptime send: anytype) bool {
        const wanted: []const u8 = if (value == null) "" else std.mem.span(value);
        if (known.*) |old| if (std.mem.eql(u8, old, wanted)) return false;
        const copy = alloc.dupeSentinel(u8, wanted, 0) catch {
            c.wl_resource_post_no_memory(self.resource);
            return false;
        };
        if (known.*) |old| alloc.free(old);
        known.* = copy;
        send(self.resource, copy.ptr);
        return true;
    }

    fn sendStates(self: *Handle, states: States) bool {
        if (self.states) |known| if (known == states) return false;
        self.states = states;
        var values: [4]u32 = undefined;
        var count: usize = 0;
        for ([_]struct { bool, u32 }{
            .{ states.maximized, c.ZWLR_FOREIGN_TOPLEVEL_HANDLE_V1_STATE_MAXIMIZED },
            .{ states.minimized, c.ZWLR_FOREIGN_TOPLEVEL_HANDLE_V1_STATE_MINIMIZED },
            .{ states.activated, c.ZWLR_FOREIGN_TOPLEVEL_HANDLE_V1_STATE_ACTIVATED },
            .{ states.fullscreen and c.wl_resource_get_version(self.resource) >= c.ZWLR_FOREIGN_TOPLEVEL_HANDLE_V1_STATE_FULLSCREEN_SINCE_VERSION, c.ZWLR_FOREIGN_TOPLEVEL_HANDLE_V1_STATE_FULLSCREEN },
        }) |state| if (state[0]) {
            values[count] = state[1];
            count += 1;
        };
        var array: c.struct_wl_array = .{ .data = &values, .size = count * @sizeOf(u32) };
        c.zwlr_foreign_toplevel_handle_v1_send_state(self.resource, &array);
        return true;
    }

    /// Enter or leave, for each time this client has bound the output.
    fn sendOutput(self: *Handle, head: *const Head, entered: bool) void {
        const bindings = &self.server.output_bindings;
        var link = bindings.next;
        while (link != bindings) : (link = link.*.next) {
            const output = c.wl_resource_from_link(link);
            if (wl.owner(Head, output) != @as(?*Head, @constCast(head)) or c.wl_resource_get_client(output) != self.client()) continue;
            if (entered)
                c.zwlr_foreign_toplevel_handle_v1_send_output_enter(self.resource, output)
            else
                c.zwlr_foreign_toplevel_handle_v1_send_output_leave(self.resource, output);
        }
    }

    fn sendOutputs(self: *Handle, mask: u32) bool {
        const changed = self.outputs ^ mask;
        if (changed == 0) return false;
        self.outputs = mask;
        for (self.server.heads[0..self.server.head_count]) |*head| {
            if (changed & bit(head) != 0) self.sendOutput(head, mask & bit(head) != 0);
        }
        return true;
    }

    fn sendParent(self: *Handle, surface: *Surface) bool {
        if (c.wl_resource_get_version(self.resource) < c.ZWLR_FOREIGN_TOPLEVEL_HANDLE_V1_PARENT_SINCE_VERSION) return false;
        const id = if (surface.owner != null) surface.owner.*.map_id else 0;
        const parent: ?*Handle = if (id == 0) null else find: {
            var handles = wl.Iterator(Handle, "link").init(&lists.handles);
            while (handles.next()) |other| if (other.id == id and other.client() == self.client()) break :find other;
            break :find null;
        };
        const known = if (parent != null) id else 0;
        if (self.parent == known) return false;
        self.parent = known;
        c.zwlr_foreign_toplevel_handle_v1_send_parent(self.resource, if (parent) |handle| handle.resource else null);
        return true;
    }

    fn update(self: *Handle, surface: *Surface) void {
        var changed = self.text(&self.title, surface.title, c.zwlr_foreign_toplevel_handle_v1_send_title);
        changed = self.text(&self.app, surface.app_id, c.zwlr_foreign_toplevel_handle_v1_send_app_id) or changed;
        const hidden = minimized(surface);
        changed = self.sendStates(.{
            .maximized = surface.maximized,
            .minimized = hidden,
            .activated = self.server.focused_window == self.id,
            .fullscreen = surface.fullscreen,
        }) or changed;
        // A window out of view stays where it was last: docks that list one
        // display's windows would drop it otherwise.
        if (!hidden and surface.visual.outputs != 0) changed = self.sendOutputs(surface.visual.outputs) or changed;
        changed = self.sendParent(surface) or changed;
        if (changed) self.done();
    }
};

// There is one server in a process.
var lists: struct { managers: c.struct_wl_list = .{}, handles: c.struct_wl_list = .{} } = .{};

fn bit(head: *const Head) u32 {
    return @as(u32, 1) << @intCast(head.index);
}

fn minimized(surface: *Surface) bool {
    var window: ?*Surface = surface;
    while (window) |current| : (window = current.owner) if (current.minimized) return true;
    return false;
}

fn listed(surface: *Surface) bool {
    return isWindow(surface) and surface.base != null and surface.map_id != 0;
}

fn find(server: *Server, id: u64) ?*Surface {
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| if (surface.map_id == id and listed(surface)) return surface;
    return null;
}

/// The oldest window after `seen`, so that a list starts in opening order.
fn nextWindow(server: *Server, seen: u64) ?*Surface {
    var found: ?*Surface = null;
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (listed(surface) and surface.map_id > seen and (found == null or surface.map_id < found.?.map_id)) found = surface;
    }
    return found;
}

fn announce(server: *Server, manager: *Manager) void {
    const client = c.wl_resource_get_client(manager.resource);
    while (nextWindow(server, manager.seen)) |surface| {
        const handle = alloc.create(Handle) catch return c.wl_client_post_no_memory(client);
        handle.* = .{ .server = server, .id = surface.map_id };
        handle.resource = wl.create_version(client, 0, @intCast(c.wl_resource_get_version(manager.resource)), &c.zwlr_foreign_toplevel_handle_v1_interface, &handle_requests, handle, handleGone);
        if (handle.resource == null) return alloc.destroy(handle);
        c.wl_list_insert(lists.handles.prev, &handle.link);
        manager.seen = surface.map_id;
        c.zwlr_foreign_toplevel_manager_v1_send_toplevel(manager.resource, handle.resource);
    }
}

/// Sends what differs, whenever the shell looks at the windows. Nothing about
/// windows leaves while the session is locked.
fn sync(server: [*c]Server) callconv(.c) void {
    if (server.*.locker != null) return;
    var managers = wl.Iterator(Manager, "link").init(&lists.managers);
    while (managers.next()) |manager| announce(server, manager);
    var handles = wl.Iterator(Handle, "link").init(&lists.handles);
    while (handles.next()) |handle| {
        if (find(server, handle.id)) |surface| {
            handle.update(surface);
            continue;
        }
        const resource = handle.resource;
        c.zwlr_foreign_toplevel_handle_v1_send_closed(resource);
        handleGone(resource);
        c.wl_resource_set_user_data(resource, null);
    }
}

/// A client may bind an output after it learned of the windows on it.
fn outputBound(head: [*c]Head, output: Resource) callconv(.c) void {
    var handles = wl.Iterator(Handle, "link").init(&lists.handles);
    while (handles.next()) |handle| {
        if (handle.outputs & bit(head) == 0 or handle.client() != c.wl_resource_get_client(output)) continue;
        c.zwlr_foreign_toplevel_handle_v1_send_output_enter(handle.resource, output);
        handle.done();
    }
}

/// No longer counted in `heads`, where the next display may get its place.
fn outputGone(head: [*c]Head) callconv(.c) void {
    var handles = wl.Iterator(Handle, "link").init(&lists.handles);
    while (handles.next()) |handle| {
        if (handle.outputs & bit(head) == 0) continue;
        handle.outputs &= ~bit(head);
        handle.sendOutput(head, false);
        handle.done();
    }
}

const hooks: c.struct_dock_hooks = .{ .sync = sync, .output_bound = outputBound, .output_gone = outputGone };

fn handleGone(resource: Resource) callconv(.c) void {
    const handle = wl.owner(Handle, resource) orelse return;
    c.wl_list_remove(&handle.link);
    if (handle.title) |title| alloc.free(title);
    if (handle.app) |app| alloc.free(app);
    alloc.destroy(handle);
}

/// The window a request is for. None once it closed, and none while locked.
fn target(resource: Resource) ?*Surface {
    const handle = wl.owner(Handle, resource) orelse return null;
    return if (handle.server.locker != null) null else find(handle.server, handle.id);
}

/// As `target`, for a request that changes windows. Classic takes these at any
/// time. Here they wait for nobody: while the user drags, holds a button, has
/// a menu open or types into something else on top, they are dropped, like the
/// same commands over IPC. A tab behind another has no mode of its own.
fn changeable(resource: Resource) ?*Surface {
    const surface = target(resource) orelse return null;
    if (c.window_owner(surface).*.tab_hidden) return null;
    const allowed = surface.server.*.dock_allowed orelse return null;
    return if (allowed(surface.server.*.seat, c.wl_resource_get_client(resource))) surface else null;
}

fn activate(_: Client, resource: Resource, _: Resource) callconv(.c) void {
    show(resource);
}

fn show(resource: Resource) void {
    const surface = target(resource) orelse return;
    const bring = surface.server.*.show_window orelse return;
    bring(surface.server.*.seat, surface, c.wl_resource_get_client(resource));
}

/// This window alone, also in a tab group. The app may refuse or ask.
fn close(_: Client, resource: Resource) callconv(.c) void {
    c.window_send_close(target(resource) orelse return);
}

fn minimize(_: Client, resource: Resource) callconv(.c) void {
    const surface = changeable(resource) orelse return;
    if (!minimized(surface)) c.window_minimize(surface);
}

fn unminimize(_: Client, resource: Resource) callconv(.c) void {
    if (minimized(target(resource) orelse return)) show(resource);
}

fn Mode(comptime full: bool, comptime enabled: bool) type {
    return struct {
        fn request(_: Client, resource: Resource) callconv(.c) void {
            _ = c.window_set_mode(changeable(resource) orelse return, full, enabled, null);
        }
    };
}

fn fullscreen(_: Client, resource: Resource, output: Resource) callconv(.c) void {
    const head: ?*Head = if (output != null) wl.owner(Head, output) else null;
    _ = c.window_set_mode(changeable(resource) orelse return, true, true, head);
}

/// Where a dock shows the window, for minimize animations. Unused.
fn rectangle(_: Client, resource: Resource, _: Resource, _: i32, _: i32, width: i32, height: i32) callconv(.c) void {
    if (width < 0 or height < 0)
        c.wl_resource_post_error(resource, c.ZWLR_FOREIGN_TOPLEVEL_HANDLE_V1_ERROR_INVALID_RECTANGLE, "negative rectangle");
}

const handle_requests: c.struct_zwlr_foreign_toplevel_handle_v1_interface = .{
    .set_maximized = Mode(false, true).request,
    .unset_maximized = Mode(false, false).request,
    .set_minimized = minimize,
    .unset_minimized = unminimize,
    .activate = activate,
    .close = close,
    .set_rectangle = rectangle,
    .destroy = wl.destroy_request,
    .set_fullscreen = fullscreen,
    .unset_fullscreen = Mode(true, false).request,
};

fn stop(_: Client, resource: Resource) callconv(.c) void {
    // A destructor event: the handles live on without their manager.
    c.zwlr_foreign_toplevel_manager_v1_send_finished(resource);
    c.wl_resource_destroy(resource);
}

const manager_requests: c.struct_zwlr_foreign_toplevel_manager_v1_interface = .{ .stop = stop };

fn managerGone(resource: Resource) callconv(.c) void {
    const manager = wl.owner(Manager, resource).?;
    c.wl_list_remove(&manager.link);
    alloc.destroy(manager);
}

fn bind(client: Client, data: ?*anyopaque, version: u32, id: u32) callconv(.c) void {
    const server: *Server = @ptrCast(@alignCast(data.?));
    const manager = alloc.create(Manager) catch return c.wl_client_post_no_memory(client);
    manager.* = .{};
    manager.resource = wl.create_version(client, id, version, &c.zwlr_foreign_toplevel_manager_v1_interface, &manager_requests, manager, managerGone);
    if (manager.resource == null) return alloc.destroy(manager);
    c.wl_list_insert(&lists.managers, &manager.link);
    // Without docks, nothing here runs.
    server.docks = &hooks;
    sync(server);
}

pub export fn foreign_manager_init(server: *Server) bool {
    c.wl_list_init(&lists.managers);
    c.wl_list_init(&lists.handles);
    return c.wl_global_create(server.display, &c.zwlr_foreign_toplevel_manager_v1_interface, 3, server, bind) != null;
}
