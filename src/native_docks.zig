//! What docks and bars from outside follow. The rest of Clint calls these hooks
//! once such a program has asked for windows or workspaces.
const std = @import("std");
const c = @import("native_scene");
const windows = @import("native_foreign_manager.zig");
const workspaces = @import("native_workspace_manager.zig");
const wl = @import("native_resource.zig");
const alloc = std.heap.c_allocator;
const Resource = wl.Resource;
const Head = c.struct_output_head;
const Server = c.struct_server;

pub const hooks: c.struct_dock_hooks = .{ .sync = sync, .output_bound = bound, .output_gone = gone };

/// Sends what differs, whenever the shell looks at the desktop. Nothing about
/// it leaves while the session is locked.
fn sync(raw: [*c]Server) callconv(.c) void {
    const server: *Server = raw;
    if (server.locker != null) return;
    windows.sync(server);
    workspaces.sync();
}

/// A client may bind an output after it learned of what is on it. While
/// locked, `sync` tells it afterwards.
fn bound(raw: [*c]Head, output: Resource) callconv(.c) void {
    const head: *Head = raw;
    windows.outputBound(head, output);
    workspaces.outputBound(head, output);
}

/// The next display may get its place in `heads`. The client's output objects
/// stay until it releases them, so while locked the news can wait for `sync`.
fn gone(raw: [*c]Head) callconv(.c) void {
    const head: *Head = raw;
    windows.outputGone(head);
    workspaces.outputGone(head);
}

pub fn bit(head: *const Head) u32 {
    return @as(u32, 1) << @intCast(head.index);
}

/// An output the client was told something is on, by the client's own object
/// for it. That may outlive the display, but not this.
const Entered = struct {
    output: Resource,
    link: c.struct_wl_list = .{},
    released: c.struct_wl_listener = .{ .notify = outputReleased },

    fn drop(self: *Entered) void {
        c.wl_list_remove(&self.link);
        c.wl_list_remove(&self.released.link);
        alloc.destroy(self);
    }

    fn outputReleased(listener: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
        const ptr: *c.struct_wl_listener = listener;
        const self: *Entered = @fieldParentPtr("released", ptr);
        self.drop();
    }
};

/// The displays that a window or a group of workspaces is on, and what the
/// client knows about that.
pub const Outputs = struct {
    mask: u32 = 0,
    /// The client may know too little: it can bind and lose outputs while
    /// nothing may be said.
    stale: bool = false,
    entered: c.struct_wl_list = .{},

    /// In its final place.
    pub fn init(self: *Outputs) void {
        self.* = .{};
        c.wl_list_init(&self.entered);
    }

    pub fn deinit(self: *Outputs) void {
        var known = wl.Iterator(Entered, "link").init(&self.entered);
        while (known.next()) |entered| entered.drop();
    }

    /// Tells `object`'s client what differs from `mask`. True: something did.
    pub fn send(self: *Outputs, server: *Server, object: Resource, mask: u32, comptime enter: anytype, comptime leave: anytype) bool {
        if (self.mask == mask and !self.stale) return false;
        self.mask = mask;
        self.stale = false;
        var changed = false;
        var known = wl.Iterator(Entered, "link").init(&self.entered);
        while (known.next()) |entered| {
            if (wl.owner(Head, entered.output)) |head| if (mask & bit(head) != 0) continue;
            leave(object, entered.output);
            entered.drop();
            changed = true;
        }
        // Each time this client has bound the output.
        const client = c.wl_resource_get_client(object);
        var bindings = wl.Resources.init(&server.output_bindings);
        while (bindings.next()) |output| {
            const head = wl.owner(Head, output) orelse continue;
            if (mask & bit(head) == 0 or c.wl_resource_get_client(output) != client or self.knows(output)) continue;
            const entered = alloc.create(Entered) catch {
                c.wl_resource_post_no_memory(object);
                return changed;
            };
            entered.* = .{ .output = output };
            c.wl_list_insert(&self.entered, &entered.link);
            c.wl_resource_add_destroy_listener(output, &entered.released);
            enter(object, output);
            changed = true;
        }
        return changed;
    }

    fn knows(self: *Outputs, output: Resource) bool {
        var known = wl.Iterator(Entered, "link").init(&self.entered);
        while (known.next()) |entered| if (entered.output == output) return true;
        return false;
    }
};
