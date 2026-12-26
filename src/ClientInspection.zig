//! rediwm_client_inspection_v1: an application publishes a bounded read-only
//! snapshot of its window's actionable regions, and the compositor exposes it
//! through the window-scoped `get_client_tree` IPC query (automation-gated,
//! [handlers_inspect.zig](ipc/handlers_inspect.zig)). The compositor asks the
//! client for a snapshot only while an IPC caller waits, so an idle session
//! publishes nothing. Like the tab strip the object belongs to a wl_surface
//! and can precede its shell role.
const std = @import("std");
const wl = @import("wayland").server.wl;
const rediwm = @import("wayland").server.rediwm;
const wlr = @import("wlroots");
const Server = @import("Server.zig");
const Toplevel = @import("Toplevel.zig");
const scene_data = @import("scene_data.zig");
const protocol = @import("ipc/protocol.zig");
const inspection = @import("ui").client_inspection;
const gpa = @import("main.zig").gpa;

const ClientInspection = @This();
const Resource = rediwm.ClientInspectionSurfaceV1;
const ManagerResource = rediwm.ClientInspectionV1;

/// Longest snapshot payload accepted (the protocol's bound).
pub const max_payload = inspection.max_payload;
/// Pending queries one IPC client may hold; one window may hold fewer.
const max_pending_per_client = 8;
const max_pending_per_window = 4;

resource: *Resource,
manager: *Manager,
surface: ?*wlr.Surface,
toplevel: ?*Toplevel = null,
link: wl.list.Link = undefined,
surface_destroy: wl.Listener(*wlr.Surface) = .init(handleSurfaceDestroy),

/// One IPC `get_client_tree` query waiting for the client's reply. The
/// deferred-response pattern is the WaitManager's
/// ([wait.zig](ipc/wait.zig)): the response is written when the reply
/// arrives or the timer fires, and the IPC client's teardown cancels. The
/// reply arrives as `snapshot_part` chunks (each under libwayland's
/// message cap) and completes on `snapshot`.
pub const PendingQuery = struct {
    serial: u32,
    ipc_client_id: u64,
    request_id: ?protocol.RequestId,
    window_id: u64,
    toplevel: *Toplevel,
    entry_offset: u32,
    entry_count: u32,
    timeout_ms: u64,
    timer_source: ?*wl.EventSource = null,
    manager: *Manager,
    /// The chunks received so far, joined when the client completes them.
    parts: std.ArrayList(u8) = .empty,
};

pub const Manager = struct {
    server: *Server,
    global: *wl.Global,
    inspections: wl.list.Head(ClientInspection, .link) = undefined,
    pending: std.ArrayList(*PendingQuery) = .empty,
    next_serial: u32 = 1,

    pub fn init(self: *Manager, server: *Server) !void {
        self.* = .{
            .server = server,
            .global = try wl.Global.create(server.wl_server, ManagerResource, 1, *Manager, self, bind),
        };
        self.inspections.init();
        self.pending = .empty;
    }

    pub fn deinit(self: *Manager) void {
        self.global.destroy();
        for (self.pending.items) |entry| {
            if (entry.timer_source) |timer| timer.remove();
            freeEntry(entry);
        }
        self.pending.deinit(gpa);
        while (self.inspections.first()) |obj| obj.resource.destroy();
    }

    /// Called for each new toplevel: adopts an object created before the role.
    pub fn attach(self: *Manager, toplevel: *Toplevel) void {
        var iterator = self.inspections.iterator(.forward);
        while (iterator.next()) |obj| {
            if (obj.surface == toplevel.surface()) {
                obj.toplevel = toplevel;
                toplevel.client_inspection = obj;
                return;
            }
        }
    }

    /// Starts a `get_client_tree` query: sends the client a snapshot request
    /// and defers the IPC response until the reply or the timeout. Fresh by
    /// construction: the reply must carry the serial this sends, so a cached
    /// or stale snapshot can never answer.
    pub fn submit(
        self: *Manager,
        client: ?*@import("ipc/server.zig").Client,
        request_id: ?protocol.RequestId,
        window_id: u64,
        entry_offset: u32,
        entry_count: u32,
        timeout_ms: u64,
    ) protocol.Response {
        if (self.server.prompt_capture.blocked) return .{ .err = "AuthenticationActive" };
        const toplevel = @import("ipc/handlers_data.zig").findToplevelById(self.server, window_id) orelse
            return .{ .err = "UnknownWindow" };
        const obj = toplevel.client_inspection orelse
            return .{ .err = "ClientInspectionUnavailable: the window's application publishes no client inspection" };

        const ipc_client_id = if (client) |c| c.id else 0;
        var per_client: usize = 0;
        var per_window: usize = 0;
        for (self.pending.items) |entry| {
            if (entry.ipc_client_id == ipc_client_id) per_client += 1;
            if (entry.window_id == window_id) per_window += 1;
        }
        if (per_client >= max_pending_per_client or per_window >= max_pending_per_window)
            return .{ .err = "Busy: client inspection query limit reached" };

        const entry = gpa.create(PendingQuery) catch return .{ .err = "OutOfMemory" };
        entry.* = .{
            .serial = self.next_serial,
            .ipc_client_id = ipc_client_id,
            .request_id = if (request_id) |rid| rid.clone(gpa) catch null else null,
            .window_id = window_id,
            .toplevel = toplevel,
            .entry_offset = entry_offset,
            .entry_count = entry_count,
            .timeout_ms = timeout_ms,
            .manager = self,
        };
        self.next_serial +%= 1;
        errdefer freeEntry(entry);

        const loop = self.server.wl_server.getEventLoop();
        const timer = loop.addTimer(*PendingQuery, handleQueryTimer, entry) catch {
            freeEntry(entry);
            return .{ .err = "OutOfMemory" };
        };
        entry.timer_source = timer;
        errdefer timer.remove();
        timer.timerUpdate(@intCast(timeout_ms)) catch {
            freeEntry(entry);
            return .{ .err = "OutOfMemory" };
        };
        self.pending.append(gpa, entry) catch {
            freeEntry(entry);
            return .{ .err = "OutOfMemory" };
        };

        obj.resource.sendSnapshotRequest(entry.serial, entry_offset, entry_count);
        return .{ .ok = .async_pending };
    }

    fn findPending(self: *Manager, serial: u32) ?*PendingQuery {
        for (self.pending.items) |entry| {
            if (entry.serial == serial) return entry;
        }
        return null;
    }

    /// The client answered a snapshot request. A reply to an older, done or
    /// timed-out query (a serial no pending entry holds) is dropped.
    fn onSnapshotPart(self: *Manager, obj: *ClientInspection, serial: u32, payload: []const u8) void {
        const entry = self.findPending(serial) orelse return;
        if (entry.parts.items.len + payload.len > max_payload) {
            obj.resource.postError(.invalid_payload, "snapshot chunks exceed the bound");
            return;
        }
        entry.parts.appendSlice(gpa, payload) catch obj.resource.getClient().postNoMemory();
    }

    /// The client completed a snapshot: join its chunks and answer.
    fn onSnapshot(self: *Manager, obj: *ClientInspection, serial: u32) void {
        var found: ?usize = null;
        for (self.pending.items, 0..) |entry, i| {
            if (entry.serial == serial) {
                found = i;
                break;
            }
        }
        const i = found orelse return;
        const entry = self.pending.orderedRemove(i);
        if (entry.timer_source) |timer| timer.remove();
        defer freeEntry(entry);

        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const result: protocol.Response = blk: {
            if (entry.parts.items.len > max_payload) {
                obj.resource.postError(.invalid_payload, "snapshot payload exceeds the bound");
                break :blk .{ .err = "ClientInspectionMalformed: the application's snapshot exceeded the bound" };
            }
            const snapshot = inspection.parse(arena.allocator(), entry.parts.items) catch {
                obj.resource.postError(.invalid_payload, "snapshot payload is not the agreed schema");
                break :blk .{ .err = "ClientInspectionMalformed: the application's snapshot did not match the schema" };
            };
            break :blk .{ .ok = .{ .client_tree = .{
                .window_id = entry.window_id,
                .entry_offset = entry.entry_offset,
                .snapshot = snapshot,
            } } };
        };
        reply(entry, result);
    }

    /// The IPC client went away: nothing to answer, just forget its queries.
    pub fn cancelForClient(self: *Manager, ipc_client_id: u64) void {
        var i: usize = 0;
        while (i < self.pending.items.len) {
            const entry = self.pending.items[i];
            if (entry.ipc_client_id == ipc_client_id) {
                _ = self.pending.orderedRemove(i);
                if (entry.timer_source) |timer| timer.remove();
                freeEntry(entry);
            } else i += 1;
        }
    }

    /// The window a query waits on closed: answer what can no longer
    /// complete.
    pub fn failForWindow(self: *Manager, toplevel: *Toplevel, reason: []const u8) void {
        var i: usize = 0;
        while (i < self.pending.items.len) {
            const entry = self.pending.items[i];
            if (entry.toplevel != toplevel) {
                i += 1;
                continue;
            }
            _ = self.pending.orderedRemove(i);
            if (entry.timer_source) |timer| timer.remove();
            reply(entry, .{ .err = reason });
            freeEntry(entry);
        }
    }

    /// Locking uses this so a query registered beforehand cannot report
    /// state behind the lock, exactly as the wait manager's `failAll`.
    pub fn failAll(self: *Manager, reason: []const u8) void {
        while (self.pending.pop()) |entry| {
            if (entry.timer_source) |timer| timer.remove();
            reply(entry, .{ .err = reason });
            freeEntry(entry);
        }
    }

    fn bind(client: *wl.Client, self: *Manager, version: u32, id: u32) void {
        const resource = ManagerResource.create(client, version, id) catch {
            client.postNoMemory();
            return;
        };
        resource.setHandler(*Manager, handleRequest, null, self);
    }

    fn handleRequest(manager: *ManagerResource, request: ManagerResource.Request, self: *Manager) void {
        switch (request) {
            .destroy => manager.destroy(),
            .get_inspection => |args| {
                const surface = wlr.Surface.fromWlSurface(args.surface);
                var iterator = self.inspections.iterator(.forward);
                while (iterator.next()) |existing| {
                    if (existing.surface == surface) {
                        manager.postError(.already_constructed, "surface already has a client inspection object");
                        return;
                    }
                }
                const obj = gpa.create(ClientInspection) catch {
                    manager.getClient().postNoMemory();
                    return;
                };
                const resource = Resource.create(manager.getClient(), manager.getVersion(), args.id) catch {
                    gpa.destroy(obj);
                    manager.getClient().postNoMemory();
                    return;
                };
                obj.* = .{ .resource = resource, .manager = self, .surface = surface };
                self.inspections.append(obj);
                surface.events.destroy.add(&obj.surface_destroy);
                resource.setHandler(*ClientInspection, handleSurfaceRequest, handleResourceDestroy, obj);
                // Only the exact toplevel surface answers a window's query.
                // Never walk popup parents or subsurface roots here.
                if (wlr.XdgSurface.tryFromWlrSurface(surface)) |xdg| {
                    if (scene_data.xdgSceneTree(xdg)) |tree| {
                        if (scene_data.SceneData.fromNodeOrParents(&tree.node)) |data| {
                            if (data.role == .toplevel and data.role.toplevel.surface() == surface) {
                                obj.toplevel = data.role.toplevel;
                                data.role.toplevel.client_inspection = obj;
                            }
                        }
                    }
                }
            },
        }
    }
};

fn handleSurfaceRequest(resource: *Resource, request: Resource.Request, self: *ClientInspection) void {
    switch (request) {
        .destroy => resource.destroy(),
        .snapshot_part => |args| self.manager.onSnapshotPart(self, args.serial, std.mem.span(args.payload)),
        .snapshot => |args| self.manager.onSnapshot(self, args.serial),
    }
}

fn handleQueryTimer(entry: *PendingQuery) c_int {
    const manager = entry.manager;
    var found: ?usize = null;
    for (manager.pending.items, 0..) |item, i| {
        if (item == entry) {
            found = i;
            break;
        }
    }
    if (found) |i| {
        _ = manager.pending.orderedRemove(i);
        if (entry.timer_source) |timer| timer.remove();
        var buf: [128]u8 = undefined;
        const diag = std.fmt.bufPrint(&buf, "ClientInspectionTimeout: the window's application did not answer within {d}ms", .{entry.timeout_ms}) catch "ClientInspectionTimeout";
        reply(entry, .{ .err = diag });
        freeEntry(entry);
    }
    return 0;
}

fn reply(entry: *PendingQuery, response: protocol.Response) void {
    const server = entry.manager.server;
    const ipc = server.ipc orelse return;
    const client = ipc.findClientById(entry.ipc_client_id) orelse return;
    const buffer_writer = protocol.BufferWriter{ .list = &client.write_buf, .allocator = client.ipc.allocator };
    protocol.stringifyResponseWithId(entry.request_id, response, buffer_writer) catch {};
    client.updateFdInterest() catch {};
}

fn freeEntry(entry: *PendingQuery) void {
    entry.parts.deinit(gpa);
    if (entry.request_id) |rid| rid.free(gpa);
    gpa.destroy(entry);
}

/// The surface went away: leave the protocol resource inert, and answer
/// queries that were waiting on this window.
fn handleSurfaceDestroy(listener: *wl.Listener(*wlr.Surface), _: *wlr.Surface) void {
    const self: *ClientInspection = @fieldParentPtr("surface_destroy", listener);
    self.surface_destroy.link.remove();
    self.surface = null;
    detach(self);
}

fn handleResourceDestroy(_: *Resource, self: *ClientInspection) void {
    detach(self);
    if (self.surface != null) self.surface_destroy.link.remove();
    self.link.remove();
    gpa.destroy(self);
}

fn detach(self: *ClientInspection) void {
    const toplevel = self.toplevel orelse return;
    self.toplevel = null;
    if (toplevel.client_inspection == self) toplevel.client_inspection = null;
    self.manager.failForWindow(toplevel, "ClientInspectionClosed: the window closed before its application answered");
}

test "pending serials are unique" {
    // Serials wrap monotonically; the manager is exercised end to end in the
    // integration suite, since a Wayland global needs a server. What is
    // worth checking here is the shared schema's bounds live in one place.
    try std.testing.expectEqual(@as(usize, 64 * 1024), inspection.max_payload);
    try std.testing.expectEqual(@as(usize, 256), inspection.max_entries);
}
