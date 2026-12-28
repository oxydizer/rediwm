//! Private simulated-seat bridge for rediwm_client_inspection_v1. Bindings
//! belong to wl_surface resources, independently of XDG role and map lifetime.
const std = @import("std");
const wl = @import("wayland").server.wl;
const rediwm = @import("wayland").server.rediwm;
const c = @import("native_scene");
const Host = @import("native_desktop.zig").Host;
const Ipc = @import("ipc/native_server.zig");
const protocol = @import("ipc/protocol.zig");
const inspection = @import("ui").client_inspection;
const native = @import("native_ipc.zig");
const nowMs = @import("platform").clock.monotonicMs;
const a = std.heap.c_allocator;
const Manager = @This();
const Factory = rediwm.ClientInspectionV1;
const Resource = rediwm.ClientInspectionSurfaceV1;
const Args = @FieldType(protocol.Request, "get_client_tree");
// Match Classic’s outstanding get_client_tree limits.
const max_per_client = 8;
const max_per_window = 4;
const closed = "ClientInspectionClosed: the window closed before its application answered";

ipc: *Ipc,
host: *Host,
global: *wl.Global,
objects: wl.list.Head(Object, .link) = undefined,
pending: wl.list.Head(Query, .link) = undefined,
idle: ?*wl.EventSource = null,
next_serial: u64 = 1,

pub fn create(ipc: *Ipc, host: *Host) !*Manager {
    const self = try a.create(Manager);
    errdefer a.destroy(self);
    const scene: *c.struct_server = @ptrCast(@alignCast(host.server));
    self.* = .{
        .ipc = ipc,
        .host = host,
        .global = try wl.Global.create(@ptrCast(scene.display), Factory, 1, *Manager, self, bind),
    };
    self.objects.init();
    self.pending.init();
    return self;
}

// Native shutdown destroys Wayland clients before desktop_finish tears
// down IPC. IPC peers cancel their outstanding queries before this call.
pub fn destroy(self: *Manager) void {
    if (self.idle) |source| source.remove();
    std.debug.assert(self.pending.first() == null and self.objects.first() == null);
    self.global.destroy();
    a.destroy(self);
}

fn bind(client: *wl.Client, self: *Manager, version: u32, id: u32) void {
    const factory = Factory.create(client, version, id) catch return client.postNoMemory();
    factory.setHandler(*Manager, factoryRequest, null, self);
}

fn factoryRequest(factory: *Factory, request: Factory.Request, self: *Manager) void {
    switch (request) {
        .destroy => factory.destroy(),
        .get_inspection => |args| {
            const base: *wl.Resource = @ptrCast(args.surface);
            if (self.objectFor(base) != null) {
                factory.postError(.already_constructed, "surface already has a client inspection object");
                return;
            }
            const client = factory.getClient();
            const obj = a.create(Object) catch return client.postNoMemory();
            const resource = Resource.create(client, factory.getVersion(), args.id) catch {
                a.destroy(obj);
                return client.postNoMemory();
            };
            obj.* = .{ .manager = self, .resource = resource, .base = base };
            self.objects.append(obj);
            base.addDestroyListener(&obj.listener);
            resource.setHandler(*Object, Object.request, Object.destroyed, obj);
        },
    }
}

fn objectFor(self: *Manager, base: *wl.Resource) ?*Object {
    var objects = self.objects.iterator(.forward);
    while (objects.next()) |obj| if (obj.base == base) return obj;
    return null;
}

fn lookup(self: *Manager, id: u64) !*Object {
    const scene: *c.struct_server = @ptrCast(@alignCast(self.host.server));
    const surface = @import("native_ipc_inspect.zig").mappedWindow(scene, id) orelse return error.UnknownWindow;
    if (surface.xwayland or surface.top == null) return error.ClientInspectionUnavailable;
    // Exact resource identity also establishes the owning Wayland client.
    // Never follow parents, subsurface roots, app IDs or PIDs.
    const obj = self.objectFor(@ptrCast(surface.base)) orelse return error.ClientInspectionUnavailable;
    if (!@import("native_resource.zig").owns(@ptrCast(@alignCast(obj.resource)), surface)) return error.ClientInspectionUnavailable;
    return obj;
}

const Object = struct {
    manager: *Manager,
    resource: *Resource,
    base: ?*wl.Resource,
    listener: wl.Listener(*wl.Resource) = .init(surfaceGone),
    link: wl.list.Link = undefined,

    fn surfaceGone(listener: *wl.Listener(*wl.Resource), _: *wl.Resource) void {
        const self: *Object = @fieldParentPtr("listener", listener);
        self.detach();
    }

    fn destroyed(_: *Resource, self: *Object) void {
        if (self.base != null) self.detach();
        self.link.remove();
        a.destroy(self);
    }

    fn detach(self: *Object) void {
        self.listener.link.remove();
        self.base = null;
        // A reply can close a slow IPC peer and cancel its other queries.
        while (self.manager.find(self, null)) |query| query.finish(.{ .err = closed });
    }

    fn request(resource: *Resource, message: Resource.Request, self: *Object) void {
        switch (message) {
            .destroy => resource.destroy(),
            .snapshot_part => |args| {
                const query = self.manager.find(self, args.serial) orelse return;
                if (query.failure != null) return;
                const part = std.mem.span(args.payload);
                if (part.len > inspection.max_chunk or part.len > inspection.max_payload - query.parts.items.len)
                    return query.malformed();
                query.parts.appendSlice(a, part) catch resource.getClient().postNoMemory();
            },
            .snapshot => |args| {
                const query = self.manager.find(self, args.serial) orelse return;
                if (query.failure != null) return;
                var arena = std.heap.ArenaAllocator.init(a);
                defer arena.deinit();
                const snapshot = inspection.parse(arena.allocator(), query.parts.items) catch return query.malformed();
                if (snapshot.entries.len > inspection.max_entries) return query.malformed();
                query.finish(.{ .ok = .{ .client_tree = .{
                    .window_id = query.args.id,
                    .entry_offset = query.args.entry_offset,
                    .snapshot = snapshot,
                } } });
            },
        }
    }
};

fn find(self: *Manager, obj: *Object, serial: ?u32) ?*Query {
    var items = self.pending.iterator(.forward);
    while (items.next()) |query| {
        if (query.obj == obj and (serial == null or serial.? == query.serial)) return query;
    }
    return null;
}

pub fn available(self: *Manager) bool {
    return @import("native_test_screenshot.zig").enabled(self.host) and
        (native.frameLayout(self.host) catch null) != null;
}

pub fn submit(self: *Manager, caller: Ipc.Caller, args: Args) !?protocol.Response {
    if (!@import("native_test_screenshot.zig").enabled(self.host)) return error.PermissionDenied;
    const epoch = try native.epoch(self.host);
    const layout = try native.frameLayout(self.host);
    const obj = self.lookup(args.id) catch |err| switch (err) {
        error.ClientInspectionUnavailable => return .{ .err = "ClientInspectionUnavailable: the window's application publishes no client inspection" },
        else => return err,
    };
    var peer_count: usize = 0;
    var window_count: usize = 0;
    var items = self.pending.iterator(.forward);
    while (items.next()) |query| {
        if (query.caller.client == caller.client) peer_count += 1;
        if (query.args.id == args.id) window_count += 1;
    }
    if (peer_count >= max_per_client or window_count >= max_per_window)
        return .{ .err = "Busy: client inspection query limit reached" };
    // Never reuse a wire serial for delayed responses in this session.
    if (self.next_serial > std.math.maxInt(u32)) return error.Busy;
    const query = try a.create(Query);
    errdefer a.destroy(query);
    const timer = try self.ipc.loop.addTimer(*Query, Query.timeout, query);
    errdefer timer.remove();
    try timer.timerUpdate(@intCast(args.timeout_ms));
    query.* = .{
        .obj = obj,
        .caller = try caller.own(a),
        .serial = @intCast(self.next_serial),
        .args = args,
        .epoch = epoch,
        .layout = layout,
        .timer = timer,
        .deadline = nowMs() + args.timeout_ms,
    };
    self.next_serial += 1;
    self.pending.append(query);
    obj.resource.sendSnapshotRequest(query.serial, args.entry_offset, args.entry_count);
    return null;
}

pub fn cancel(self: *Manager, client: u64) void {
    var items = self.pending.iterator(.forward);
    while (items.next()) |query| if (query.caller.client == client) query.release();
}

// Remember revocation synchronously, even across a quick unlock or reload.
// Unmap notifies before clearing map_id, so check that after dispatch.
pub fn changed(self: *Manager) void {
    if (self.pending.first() == null) return;
    var items = self.pending.iterator(.forward);
    while (items.next()) |query| if (query.failure == null) {
        query.authorize() catch |err| {
            query.failure = err;
        };
    };
    if (self.idle == null) self.idle = self.ipc.loop.addIdle(*Manager, check, self) catch null;
}

fn check(self: *Manager) void {
    self.idle = null;
    var items = self.pending.iterator(.forward);
    while (items.next()) |query| {
        if (query.failure != null or !query.mapped()) {
            query.finish(.{ .err = closed });
            items = self.pending.iterator(.forward);
        }
    }
}

const Query = struct {
    obj: *Object,
    caller: Ipc.Caller,
    serial: u32,
    args: Args,
    epoch: u64,
    layout: u64,
    timer: *wl.EventSource,
    deadline: i64,
    failure: ?anyerror = null,
    link: wl.list.Link = undefined,
    parts: std.ArrayList(u8) = .empty,

    fn authorize(self: *Query) !void {
        if (self.failure) |err| return err;
        const host = self.obj.manager.host;
        if (try native.epoch(host) != self.epoch or try native.frameLayout(host) != self.layout)
            return error.Unavailable;
        if (!@import("native_test_screenshot.zig").enabled(host)) return error.PermissionDenied;
    }

    fn mapped(self: *Query) bool {
        return (self.obj.manager.lookup(self.args.id) catch return false) == self.obj;
    }

    fn malformed(self: *Query) void {
        self.obj.resource.postError(.invalid_payload, "snapshot payload is not the agreed schema");
        self.finish(.{ .err = "ClientInspectionMalformed: the application's snapshot did not match the schema" });
    }

    fn timeout(self: *Query) c_int {
        self.finish(.{ .err = "ClientInspectionTimeout" });
        return 0;
    }

    fn finish(self: *Query, answer: protocol.Response) void {
        var buf: [128]u8 = undefined;
        const response: protocol.Response = blk: {
            self.authorize() catch |err| break :blk .{ .err = @errorName(err) };
            if (!self.mapped()) break :blk .{ .err = closed };
            if (nowMs() >= self.deadline) {
                const reason = std.fmt.bufPrint(&buf, "ClientInspectionTimeout: the window's application did not answer within {d}ms", .{self.args.timeout_ms}) catch "ClientInspectionTimeout";
                break :blk .{ .err = reason };
            }
            break :blk answer;
        };
        const ipc = self.obj.manager.ipc;
        self.link.remove();
        defer self.free();
        ipc.replyInspection(self.caller, self.epoch, self.layout, response);
    }

    fn release(self: *Query) void {
        self.link.remove();
        self.free();
    }

    fn free(self: *Query) void {
        self.timer.remove();
        if (self.caller.request) |id| id.free(a);
        self.parts.deinit(a);
        a.destroy(self);
    }
};
