//! ext-workspace-v1: bars from outside show the workspaces and switch between
//! them. IDs and names are Classic's (`extra_protocols.c`). Clint's workspaces
//! span all displays, so there is one group with every display in it, and they
//! are numbered from the start: Classic's unnumbered "Classic" has no place in
//! a model where the keyboard makes the first of many of it.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const docks = @import("native_docks.zig");
const workspace = @import("native_workspace.zig");
const alloc = std.heap.c_allocator;
const Client = wl.Client;
const Resource = wl.Resource;
const Head = c.struct_output_head;
const Server = c.struct_server;

const Workspace = struct {
    manager: *Manager,
    id: u32,
    /// Null too when the client had enough of this one.
    resource: Resource = null,
    announced: bool = false,
    active: bool = false,

    fn announce(self: *Workspace, active: bool) void {
        const manager = self.manager;
        const client = c.wl_resource_get_client(manager.resource);
        self.resource = wl.create_resource(client, 0, &c.ext_workspace_handle_v1_interface, &workspace_requests, self, workspaceGone);
        if (self.resource == null) return;
        self.announced = true;
        self.active = active;
        var id: [40]u8 = undefined;
        var name: [12]u8 = undefined;
        c.ext_workspace_manager_v1_send_workspace(manager.resource, self.resource);
        c.ext_workspace_handle_v1_send_id(self.resource, (std.fmt.bufPrintSentinel(&id, "rediwm-workspace-{d}", .{self.id}, 0) catch unreachable).ptr);
        c.ext_workspace_handle_v1_send_name(self.resource, (std.fmt.bufPrintSentinel(&name, "{d}", .{self.id}, 0) catch unreachable).ptr);
        c.ext_workspace_handle_v1_send_capabilities(self.resource, c.EXT_WORKSPACE_HANDLE_V1_WORKSPACE_CAPABILITIES_ACTIVATE);
        self.sendState();
        if (manager.group != null) c.ext_workspace_group_handle_v1_send_workspace_enter(manager.group, self.resource);
    }

    fn sendState(self: *const Workspace) void {
        if (self.resource != null) c.ext_workspace_handle_v1_send_state(self.resource, if (self.active) c.EXT_WORKSPACE_HANDLE_V1_STATE_ACTIVE else 0);
    }

    fn remove(self: *Workspace) void {
        const resource = self.resource;
        self.retire();
        self.announced = false;
        if (resource == null) return;
        if (self.manager.group != null) c.ext_workspace_group_handle_v1_send_workspace_leave(self.manager.group, resource);
        c.ext_workspace_handle_v1_send_removed(resource);
        c.wl_resource_set_user_data(resource, null);
    }

    /// The object means nothing any more, and neither does what it asked for.
    fn retire(self: *Workspace) void {
        self.resource = null;
        if (self.manager.wanted.id == self.id) self.manager.wanted = .{};
    }
};

const Manager = struct {
    server: *Server,
    resource: Resource = null,
    /// Null before the client was told anything, and when it had enough of it.
    group: Resource = null,
    grouped: bool = false,
    outputs: docks.Outputs = .{},
    link: c.struct_wl_list = .{},
    workspaces: [workspace.count]Workspace = undefined,
    /// Asked for since the last commit, if that was allowed. The last counts.
    wanted: c.struct_workspace_request = .{},

    fn sendOutputs(self: *Manager, mask: u32) bool {
        if (self.group == null) return false;
        return self.outputs.send(self.server, self.group, mask, c.ext_workspace_group_handle_v1_send_output_enter, c.ext_workspace_group_handle_v1_send_output_leave);
    }

    fn sendGroup(self: *Manager) bool {
        if (self.grouped) return false;
        self.group = wl.create_resource(c.wl_resource_get_client(self.resource), 0, &c.ext_workspace_group_handle_v1_interface, &group_requests, self, groupGone);
        if (self.group == null) return false;
        self.grouped = true;
        c.ext_workspace_manager_v1_send_workspace_group(self.resource, self.group);
        c.ext_workspace_group_handle_v1_send_capabilities(self.group, 0);
        return true;
    }

    fn update(self: *Manager) void {
        const server = self.server;
        var changed = self.sendGroup();
        var displays: u32 = 0;
        for (server.heads[0..server.head_count]) |*head| {
            if (head.global != null) displays |= docks.bit(head);
        }
        changed = self.sendOutputs(displays) or changed;
        const existing = workspace.existing(server);
        for (&self.workspaces) |*entry| {
            const exists = existing & workspace.bit(entry.id) != 0;
            const active = workspace.active(server) == entry.id;
            if (exists == entry.announced and (!exists or active == entry.active)) continue;
            changed = true;
            if (!exists) {
                entry.remove();
            } else if (!entry.announced) {
                entry.announce(active);
            } else {
                entry.active = active;
                entry.sendState();
            }
        }
        if (changed) self.done();
    }

    fn done(self: *Manager) void {
        c.ext_workspace_manager_v1_send_done(self.resource);
    }
};

// There is one server in a process.
var managers: c.struct_wl_list = .{};
const Managers = wl.Iterator(Manager, "link");

pub fn sync() void {
    var all = Managers.init(&managers);
    while (all.next()) |manager| manager.update();
}

pub fn outputBound(head: *Head, output: Resource) void {
    var all = Managers.init(&managers);
    while (all.next()) |manager| {
        if (manager.outputs.mask & docks.bit(head) == 0 or c.wl_resource_get_client(manager.resource) != c.wl_resource_get_client(output)) continue;
        manager.outputs.stale = true;
        if (manager.server.locker == null and manager.sendOutputs(manager.outputs.mask)) manager.done();
    }
}

pub fn outputGone(head: *Head) void {
    var all = Managers.init(&managers);
    while (all.next()) |manager| {
        if (manager.outputs.mask & docks.bit(head) == 0) continue;
        const left = manager.outputs.mask & ~docks.bit(head);
        if (manager.server.locker != null) {
            manager.outputs.mask = left;
            manager.outputs.stale = true;
        } else if (manager.sendOutputs(left)) manager.done();
    }
}

fn workspaceGone(resource: Resource) callconv(.c) void {
    const entry = wl.owner(Workspace, resource) orelse return;
    entry.retire();
}

/// Counts from the commit on, and only if the bar may switch now as well as
/// then, with nothing in between: no lock, press or other choice of the user.
fn activate(client: Client, resource: Resource) callconv(.c) void {
    const entry = wl.owner(Workspace, resource) orelse return;
    const server = entry.manager.server;
    entry.manager.wanted = if (server.ask_workspace) |ask| ask(server.seat, entry.id, client) else .{};
}

fn commit(client: Client, resource: Resource) callconv(.c) void {
    const manager = wl.owner(Manager, resource).?;
    const wanted = manager.wanted;
    manager.wanted = .{};
    const server = manager.server;
    if (wanted.id == 0 or workspace.existing(server) & workspace.bit(wanted.id) == 0) return;
    if (server.show_workspace) |show| show(server.seat, wanted, client);
}

// Not among the capabilities, so no client should ask.
fn unsupported(_: Client, _: Resource) callconv(.c) void {}
fn assign(_: Client, _: Resource, _: Resource) callconv(.c) void {}
fn create(_: Client, _: Resource, _: [*c]const u8) callconv(.c) void {}

const workspace_requests: c.struct_ext_workspace_handle_v1_interface = .{
    .destroy = wl.destroy_request,
    .activate = activate,
    .deactivate = unsupported,
    .assign = assign,
    .remove = unsupported,
};

fn groupGone(resource: Resource) callconv(.c) void {
    const manager = wl.owner(Manager, resource) orelse return;
    manager.group = null;
    manager.outputs.deinit();
}

const group_requests: c.struct_ext_workspace_group_handle_v1_interface = .{ .create_workspace = create, .destroy = wl.destroy_request };

fn stop(_: Client, resource: Resource) callconv(.c) void {
    c.ext_workspace_manager_v1_send_finished(resource);
    c.wl_resource_destroy(resource);
}

const manager_requests: c.struct_ext_workspace_manager_v1_interface = .{ .commit = commit, .stop = stop };

/// Without their manager, the group and workspaces are inert.
fn managerGone(resource: Resource) callconv(.c) void {
    const manager = wl.owner(Manager, resource).?;
    if (manager.group != null) c.wl_resource_set_user_data(manager.group, null);
    for (&manager.workspaces) |*entry| {
        if (entry.resource != null) c.wl_resource_set_user_data(entry.resource, null);
    }
    manager.outputs.deinit();
    c.wl_list_remove(&manager.link);
    alloc.destroy(manager);
}

fn bind(client: Client, data: ?*anyopaque, _: u32, id: u32) callconv(.c) void {
    const server: *Server = @ptrCast(@alignCast(data.?));
    const manager = alloc.create(Manager) catch return c.wl_client_post_no_memory(client);
    manager.* = .{ .server = server };
    manager.outputs.init();
    for (&manager.workspaces, 1..) |*entry, number| entry.* = .{ .manager = manager, .id = @intCast(number) };
    manager.resource = wl.create_resource(client, id, &c.ext_workspace_manager_v1_interface, &manager_requests, manager, managerGone);
    if (manager.resource == null) return alloc.destroy(manager);
    c.wl_list_insert(&managers, &manager.link);
    server.docks = &docks.hooks;
    if (server.locker == null) manager.update();
}

pub export fn workspace_manager_init(server: *Server) bool {
    c.wl_list_init(&managers);
    return c.wl_global_create(server.display, &c.ext_workspace_manager_v1_interface, 1, server, bind) != null;
}
