//! The private file-transfer global is visible only on a connection created
//! by the compositor for a managed endpoint.
const std = @import("std");
const c = @import("c");
const wl = @import("wayland").server.wl;
const rediwm = @import("wayland").server.rediwm;

const ManagerResource = rediwm.FileTransferManagerV1;
const Prepared = rediwm.FileTransferPreparedV1;

const Receiver = rediwm.FileTransferReceiverV1;
const Drop = rediwm.FileTransferDropV1;
const authority = @import("file_transfer_registry.zig");
const core = @import("file_transfer_drag.zig");
const wlr = @import("wlroots");
const clock = @import("platform").clock;

test {
    _ = @import("file_transfer_roundtrip_tests.zig");
}

extern fn wl_display_add_protocol_logger(
    display: *wl.Server,
    callback: *const fn (?*anyopaque, wl.ProtocolLogger.Type, *const wl.ProtocolLogger.LogMessage) callconv(.c) void,
    data: ?*anyopaque,
) ?*wl.ProtocolLogger;

// One pending protected drag, with one receiver per Files window.
pub const max_receivers = 16;
const max_managed_mimes = 64;

const Route = struct {
    manager: *Manager,
    resource: *Receiver,
    surface: *wl.Surface,
    device: *wl.DataDevice,
    surface_destroy: wl.Listener(*wl.Resource) = .init(surfaceDestroyed),
    device_destroy: wl.Listener(*wl.Resource) = .init(deviceDestroyed),

    fn surfaceDestroyed(listener: *wl.Listener(*wl.Resource), _: *wl.Resource) void {
        const self: *Route = @fieldParentPtr("surface_destroy", listener);
        self.resource.destroy();
    }

    fn deviceDestroyed(listener: *wl.Listener(*wl.Resource), _: *wl.Resource) void {
        const self: *Route = @fieldParentPtr("device_destroy", listener);
        self.resource.destroy();
    }

    fn request(resource: *Receiver, message: Receiver.Request, _: *Route) void {
        switch (message) {
            .destroy => resource.destroy(),
        }
    }

    fn destroyed(_: *Receiver, self: *Route) void {
        const manager = self.manager;
        manager.routeDestroyed(self);
        self.surface_destroy.link.remove();
        self.device_destroy.link.remove();
        for (&manager.routes) |*route| {
            if (route.* == self) {
                route.* = null;
                break;
            }
        }
        manager.allocator.destroy(self);
    }
};

fn pointerKey(comptime T: type, pointer: anytype) T {
    return @fromBackingInt(@as(u64, @intFromPtr(pointer)));
}

fn nowMs() u64 {
    return clock.monotonicNs() / std.time.ns_per_ms;
}

pub const interface_name = "rediwm_file_transfer_manager_v1";
pub const Endpoint = struct { fd: std.posix.fd_t, generation: u64 };

pub const Manager = struct {
    display: *wl.Server,
    allocator: std.mem.Allocator,
    global: *wl.Global,
    endpoint: ?*wl.Client = null,
    endpoint_destroy: wl.Listener(*wl.Client) = .init(endpointDestroyed),
    binding: ?*ManagerResource = null,
    preparation: ?*Prepared = null,
    seat: ?*wlr.Seat,
    seat_destroy: wl.Listener(*wlr.Seat) = .init(seatDestroyed),
    logger: ?*wl.ProtocolLogger = null,
    endpoint_generation: u64 = 0,
    last_evidence_key: u64 = 0,
    routes: [max_receivers]?*Route = @splat(null),
    slots: [1]authority.Slot = undefined,
    registry: authority.Registry = undefined,
    grant: ?authority.Id = null,
    service_evidence: ?struct { key: authority.Evidence, deadline_ms: u64 } = null,
    deadline: ?*wl.EventSource = null,
    source_resource: ?*wl.Resource = null,
    source_destroy: wl.Listener(*wl.Resource) = .init(sourceDestroyed),
    origin: ?*wl.Resource = null,
    origin_destroy: wl.Listener(*wl.Resource) = .init(originDestroyed),
    start_candidate: ?core.Start = null,
    drag: ?*wlr.Drag = null,
    drag_focus: wl.Listener(*wlr.Drag) = .init(focusChanged),
    drag_drop: wl.Listener(*wlr.Drag.event.Drop) = .init(dragDropped),
    drag_destroy: wl.Listener(*wlr.Drag) = .init(dragDestroyed),
    delivered: ?core.Delivery = null,
    entering: ?core.Delivery = null,
    offer_destroy: wl.Listener(*wl.Resource) = .init(offerDestroyed),
    drop_resource: ?*Drop = null,
    drop_binding: ?authority.Binding = null,
    drop_state: Drop.State = .revoked,
    native_source: ?*wlr.DataSource = null,
    native_source_destroy: wl.Listener(*wlr.DataSource) = .init(nativeSourceDestroyed),

    pub fn create(display: *wl.Server, seat: *wlr.Seat, allocator: std.mem.Allocator) !*Manager {
        const self = try allocator.create(Manager);
        errdefer allocator.destroy(self);
        self.* = .{
            .display = display,
            .allocator = allocator,
            .seat = seat,
            .global = try wl.Global.create(display, ManagerResource, 1, *Manager, self, bind),
        };
        self.registry = authority.Registry.init(&self.slots);
        seat.events.destroy.add(&self.seat_destroy);
        return self;
    }

    pub fn destroy(self: *Manager) void {
        self.global.destroy();
        if (self.endpoint) |client| client.destroy();
        if (self.seat != null) self.seat_destroy.link.remove();
        self.allocator.destroy(self);
    }

    pub fn visible(self: *const Manager, client: *const wl.Client) bool {
        return self.endpoint == client;
    }

    /// The caller owns the returned CLOEXEC peer and may pass it only to the
    /// managed Files process. No public socket or Wayland request calls this.
    pub fn openEndpoint(self: *Manager) !Endpoint {
        if (self.endpoint != null) return error.EndpointBusy;
        const generation = std.math.add(u64, self.endpoint_generation, 1) catch return error.GenerationExhausted;
        const logger = wl_display_add_protocol_logger(self.display, observe, self) orelse return error.OutOfMemory;
        errdefer logger.destroy();
        var sockets: [2]c_int = undefined;
        if (c.socketpair(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC, 0, &sockets) != 0)
            return error.SocketFailed;
        const client = wl.Client.create(self.display, sockets[0]) orelse {
            _ = c.close(sockets[0]);
            _ = c.close(sockets[1]);
            return error.ClientCreateFailed;
        };
        self.endpoint = client;
        self.endpoint_generation = generation;
        self.last_evidence_key = 0;
        self.logger = logger;
        client.addDestroyListener(&self.endpoint_destroy);
        return .{ .fd = sockets[1], .generation = generation };
    }

    fn endpointDestroyed(listener: *wl.Listener(*wl.Client), _: *wl.Client) void {
        const self: *Manager = @fieldParentPtr("endpoint_destroy", listener);
        listener.link.remove();
        self.endpoint = null;
        self.service_evidence = null;
        self.clearGrant(.revoked);
        if (self.logger) |logger| logger.destroy();
        self.logger = null;
    }

    fn bind(client: *wl.Client, self: *Manager, version: u32, id: u32) void {
        if (!self.visible(client) or self.binding != null) {
            client.postImplementationError("File transfer endpoint unavailable");
            return;
        }
        const resource = ManagerResource.create(client, version, id) catch {
            client.postNoMemory();
            return;
        };
        self.binding = resource;
        resource.setHandler(*Manager, request, bindingDestroyed, self);
    }

    fn bindingDestroyed(_: *ManagerResource, self: *Manager) void {
        self.binding = null;
    }

    fn request(resource: *ManagerResource, message: ManagerResource.Request, self: *Manager) void {
        const client = resource.getClient();
        if (!self.visible(client)) {
            client.postImplementationError("File transfer endpoint revoked");
            return;
        }
        switch (message) {
            .destroy => resource.destroy(),
            .prepare => |args| {
                if (self.preparation != null) {
                    client.postImplementationError("File transfer preparation limit reached");
                    return;
                }
                const preparation = Prepared.create(client, resource.getVersion(), args.id) catch {
                    client.postNoMemory();
                    return;
                };
                self.preparation = preparation;
                preparation.setHandler(*Manager, preparationRequest, preparationDestroyed, self);
                self.prepare(args.source, args.evidence) catch {
                    preparation.sendRejected();
                    return;
                };
                preparation.sendReady();
            },
            .get_receiver => |args| self.registerRoute(client, resource.getVersion(), args.id, args.surface, args.device) catch |err| {
                switch (err) {
                    error.OutOfMemory, error.ResourceCreateFailed => client.postNoMemory(),
                    else => client.postImplementationError("File transfer receiver unavailable"),
                }
            },
        }
    }

    fn preparationRequest(resource: *Prepared, message: Prepared.Request, _: *Manager) void {
        switch (message) {
            .destroy => resource.destroy(),
        }
    }

    fn preparationDestroyed(_: *Prepared, self: *Manager) void {
        self.preparation = null;
        self.clearGrant(.revoked);
    }

    /// Only the future authenticated service channel may publish this record
    /// after it has captured immutable source evidence. There is no Wayland
    /// request to mint one. Admission also requires a separate service gate.
    pub fn stageServiceEvidence(self: *Manager, generation: u64, key: authority.Evidence, deadline_ms: u64) !void {
        if (self.endpoint == null or self.seat == null) return error.EndpointUnavailable;
        if (generation != self.endpoint_generation) return error.StaleEndpoint;
        if (@backingInt(key) <= self.last_evidence_key) return error.StaleEvidence;
        const now = nowMs();
        if (self.grant != null) return error.PreparationBusy;
        if (self.service_evidence) |pending| {
            if (pending.deadline_ms > now) return error.PreparationBusy;
            self.clearGrant(.expired);
        }
        const remaining = deadline_ms -| now;
        if (remaining == 0 or remaining > std.math.maxInt(c_int)) return error.Expired;
        const deadline = try self.display.getEventLoop().addTimer(*Manager, deadlineReached, self);
        errdefer deadline.remove();
        try deadline.timerUpdate(@intCast(remaining));
        self.deadline = deadline;
        self.service_evidence = .{ .key = key, .deadline_ms = deadline_ms };
        self.last_evidence_key = @backingInt(key);
    }

    fn prepare(self: *Manager, source: *wl.DataSource, reference: *wl.Array) !void {
        if (self.grant != null or self.drop_resource != null) return error.PreparationBusy;
        const endpoint = self.endpoint orelse return error.EndpointUnavailable;
        if (source.getClient() != endpoint or source.getVersion() < 3) return error.WrongSource;
        const evidence = self.service_evidence orelse return error.NoServiceEvidence;
        const bytes = reference.slice(u8);
        if (bytes.len != @sizeOf(u64) or std.mem.readInt(u64, bytes[0..8], .big) != @backingInt(evidence.key))
            return error.NoServiceEvidence;

        const resource: *wl.Resource = @ptrCast(source);
        self.grant = try self.registry.prepare(self.endpointKey(), pointerKey(authority.Source, resource), evidence.key, evidence.deadline_ms, nowMs());
        self.service_evidence = null;
        self.source_resource = resource;
        resource.addDestroyListener(&self.source_destroy);
    }

    fn endpointKey(self: *const Manager) authority.Endpoint {
        return @fromBackingInt(self.endpoint_generation);
    }

    fn deadlineReached(self: *Manager) c_int {
        self.clearGrant(.expired);
        return 0;
    }

    fn sourceDestroyed(listener: *wl.Listener(*wl.Resource), _: *wl.Resource) void {
        const self: *Manager = @fieldParentPtr("source_destroy", listener);
        self.clearGrant(.revoked);
    }

    fn originDestroyed(listener: *wl.Listener(*wl.Resource), _: *wl.Resource) void {
        const self: *Manager = @fieldParentPtr("origin_destroy", listener);
        self.clearGrant(.revoked);
    }

    fn nativeSourceDestroyed(listener: *wl.Listener(*wlr.DataSource), _: *wlr.DataSource) void {
        const self: *Manager = @fieldParentPtr("native_source_destroy", listener);
        self.clearGrant(.revoked);
    }

    fn seatDestroyed(listener: *wl.Listener(*wlr.Seat), _: *wlr.Seat) void {
        const self: *Manager = @fieldParentPtr("seat_destroy", listener);
        listener.link.remove();
        self.seat = null;
        self.clearGrant(.revoked);
    }

    fn clearGrant(self: *Manager, status: Drop.State) void {
        self.detachDrag();
        self.clearDelivery();
        if (self.source_resource != null) self.source_destroy.link.remove();
        if (self.native_source != null) self.native_source_destroy.link.remove();
        if (self.origin != null) self.origin_destroy.link.remove();
        self.origin = null;
        self.native_source = null;
        if (self.deadline) |timer| timer.remove();
        if (self.grant) |id| {
            self.registry.revoke(id);
            const retired = self.registry.retire(id);
            std.debug.assert(retired);
        }
        self.grant = null;
        self.service_evidence = null;
        self.deadline = null;
        self.source_resource = null;
        self.start_candidate = null;
        self.entering = null;
        self.drop_binding = null;
        if (self.drop_state == .ready) self.drop_state = status;
    }

    fn detachDrag(self: *Manager) void {
        if (self.drag == null) return;
        self.drag_focus.link.remove();
        self.drag_drop.link.remove();
        self.drag_destroy.link.remove();
        self.drag = null;
    }

    fn clearDelivery(self: *Manager) void {
        if (self.delivered != null) self.offer_destroy.link.remove();
        self.delivered = null;
    }

    fn offerDestroyed(listener: *wl.Listener(*wl.Resource), _: *wl.Resource) void {
        const self: *Manager = @fieldParentPtr("offer_destroy", listener);
        self.deliveryGone();
    }

    fn deliveryGone(self: *Manager) void {
        if (self.delivered) |delivery| self.registry.invalidate(.{ .receiver = delivery.receiver(self.endpointKey()) });
        self.clearDelivery();
        if (self.drop_state == .ready) self.drop_state = .revoked;
    }

    fn routeDestroyed(self: *Manager, route: *const Route) void {
        if (self.entering) |entry| {
            if (entry.surface == route.surface and entry.device == route.device) self.entering = null;
        }
        if (self.delivered) |entry| {
            if (entry.surface == route.surface and entry.device == route.device) self.deliveryGone();
        }
    }

    fn routeFor(self: *Manager, device: *wl.DataDevice, surface: *wl.Surface) ?*Route {
        for (&self.routes) |slot| {
            const route = slot orelse continue;
            if (route.device == device and route.surface == surface) return route;
        }
        return null;
    }

    fn registerRoute(self: *Manager, client: *wl.Client, version: u32, new_id: u32, surface: *wl.Surface, device: *wl.DataDevice) !void {
        const seat = self.seat orelse return error.EndpointUnavailable;
        if (surface.getClient() != client or device.getClient() != client or device.getVersion() < 3) return error.WrongReceiver;
        const seat_client = seat.clientForWlClient(client) orelse return error.WrongReceiver;
        if (!core.hasDevice(seat_client, device)) return error.WrongReceiver;
        for (self.routes) |slot| {
            const route = slot orelse continue;
            if (route.surface == surface) return error.DuplicateReceiver;
        }
        for (&self.routes) |*slot| {
            if (slot.* != null) continue;
            const route = try self.allocator.create(Route);
            errdefer self.allocator.destroy(route);
            const resource = try Receiver.create(client, version, new_id);
            route.* = .{ .manager = self, .surface = surface, .device = device, .resource = resource };
            slot.* = route;
            @as(*wl.Resource, @ptrCast(surface)).addDestroyListener(&route.surface_destroy);
            @as(*wl.Resource, @ptrCast(device)).addDestroyListener(&route.device_destroy);
            resource.setHandler(*Route, Route.request, Route.destroyed, route);
            return;
        }
        return error.ReceiverLimit;
    }

    /// Runs synchronously inside the core start_drag request, after the
    /// compositor has validated the grab serial.
    pub fn acceptedStart(self: *Manager, event: *const wlr.Seat.event.RequestStartDrag) bool {
        if (self.endpoint != event.drag.seat_client.client) return true;
        const source = event.drag.source orelse return true;
        const candidate = self.start_candidate;
        self.start_candidate = null;
        const offered = source.mime_types.slice([*:0]const u8);
        if (offered.len > max_managed_mimes) {
            if (candidate != null) self.clearGrant(.revoked);
            return false;
        }
        const protected = for (offered) |mime| {
            if (std.mem.eql(u8, std.mem.span(mime), core.protected_mime)) break true;
        } else false;
        const observed = candidate orelse return !protected;
        const id = self.grant orelse return false;
        if (!protected or offered.len != 1 or event.drag.seat != self.seat or !observed.matches(event)) {
            self.clearGrant(.revoked);
            return false;
        }

        self.registry.start(id, self.endpointKey(), pointerKey(authority.Source, observed.source), pointerKey(authority.Seat, event.drag.seat), pointerKey(authority.Drag, event.drag), nowMs()) catch {
            self.clearGrant(.revoked);
            return false;
        };
        self.native_source = source;
        source.events.destroy.add(&self.native_source_destroy);
        const origin: *wl.Resource = @ptrCast(event.origin.resource);
        self.origin = origin;
        origin.addDestroyListener(&self.origin_destroy);
        self.drag = event.drag;
        event.drag.events.focus.add(&self.drag_focus);
        event.drag.events.drop.add(&self.drag_drop);
        event.drag.events.destroy.add(&self.drag_destroy);
        return true;
    }

    fn observe(data: ?*anyopaque, direction: wl.ProtocolLogger.Type, message: *const wl.ProtocolLogger.LogMessage) callconv(.c) void {
        const self: *Manager = @ptrCast(@alignCast(data));
        if (self.grant == null or self.endpoint != message.resource.getClient()) return;
        if (direction == .request) self.start_candidate = null;
        const name = std.mem.span(message.message.name);
        const class = std.mem.span(message.resource.getClass());
        if (direction == .request and self.drop_binding != null and std.mem.eql(u8, class, "wl_data_offer") and
            (std.mem.eql(u8, name, "finish") or std.mem.eql(u8, name, "set_actions") or std.mem.eql(u8, name, "accept")))
        {
            // A sibling can also change the shared source state.
            self.deliveryGone();
            return;
        }
        const args = message.arguments orelse return;
        if (std.mem.eql(u8, class, "wl_data_device")) {
            if (direction == .request and std.mem.eql(u8, name, "start_drag")) {
                const source: *wl.Resource = @ptrCast(args[0].o orelse return);
                if (source != self.source_resource) return;
                self.start_candidate = .{
                    .device = @ptrCast(message.resource),
                    .source = @ptrCast(source),
                    .origin = @ptrCast(args[1].o orelse return),
                    .serial = args[3].u,
                };
            } else if (direction == .event and self.drag != null and std.mem.eql(u8, name, "enter")) {
                const device: *wl.DataDevice = @ptrCast(message.resource);
                const surface: *wl.Surface = @ptrCast(args[1].o orelse return);
                if (self.routeFor(device, surface) == null) return;
                self.entering = .{ .device = device, .surface = surface, .offer = @ptrCast(args[4].o orelse return), .serial = args[0].u };
            }
        } else if (std.mem.eql(u8, class, "wl_data_offer")) {
            const delivery = if (self.delivered) |*entry| entry else return;
            const offer: *wl.DataOffer = @ptrCast(message.resource);
            if (direction == .request and std.mem.eql(u8, name, "accept")) {
                if (self.drop_binding == null) delivery.accept(offer, args[0].u, args[1].s);
            } else if (direction == .event and std.mem.eql(u8, name, "action")) {
                delivery.setAction(offer, args[0].u);
            }
        }
    }

    fn focusChanged(listener: *wl.Listener(*wlr.Drag), drag: *wlr.Drag) void {
        const self: *Manager = @fieldParentPtr("drag_focus", listener);
        if (drag.dropped) return;
        self.clearDelivery();
        const id = self.grant orelse return;
        const candidate = self.entering;
        self.entering = null;
        const seat = pointerKey(authority.Seat, drag.seat);
        const key = pointerKey(authority.Drag, drag);
        self.registry.setFocus(id, seat, key, null, nowMs()) catch return;
        const delivery = candidate orelse return;
        const focused = drag.focus orelse return;
        if (focused.resource != delivery.surface) return;
        const route = self.routeFor(delivery.device, delivery.surface) orelse return;
        self.registry.setFocus(id, seat, key, delivery.receiver(self.endpointKey()), nowMs()) catch return;
        self.delivered = delivery;
        @as(*wl.Resource, @ptrCast(delivery.offer)).addDestroyListener(&self.offer_destroy);
        route.resource.sendProtectedOffer(delivery.offer);
    }

    fn dragDropped(listener: *wl.Listener(*wlr.Drag.event.Drop), event: *wlr.Drag.event.Drop) void {
        const self: *Manager = @fieldParentPtr("drag_drop", listener);
        const id = self.grant orelse return;
        const delivery = self.delivered orelse return;
        const binding = delivery.binding(event.drag, self.endpointKey()) orelse return;
        const route = self.routeFor(delivery.device, delivery.surface) orelse return;
        self.registry.drop(id, pointerKey(authority.Seat, event.drag.seat), pointerKey(authority.Drag, event.drag), binding, nowMs()) catch return;
        const resource = Drop.create(route.resource.getClient(), route.resource.getVersion(), 0) catch {
            self.registry.revoke(id);
            return;
        };
        self.drop_resource = resource;
        self.drop_binding = binding;
        self.drop_state = .ready;
        resource.setHandler(*Manager, dropRequest, dropDestroyed, self);
        route.resource.sendDropReady(resource, delivery.offer, switch (binding.action) {
            .copy => .{ .copy = true },
            .move => .{ .move = true },
        });
    }

    fn dragDestroyed(listener: *wl.Listener(*wlr.Drag), drag: *wlr.Drag) void {
        const self: *Manager = @fieldParentPtr("drag_destroy", listener);
        self.registry.invalidate(.{ .drag = .{
            .seat = pointerKey(authority.Seat, drag.seat),
            .drag = pointerKey(authority.Drag, drag),
        } });
        self.detachDrag();
        if (self.drop_binding == null) self.clearGrant(.revoked);
    }

    fn dropRequest(resource: *Drop, message: Drop.Request, self: *Manager) void {
        switch (message) {
            .destroy => resource.destroy(),
            .redeem => {
                if (self.drop_state == .ready) {
                    const id = self.grant orelse unreachable;
                    const binding = self.drop_binding orelse unreachable;
                    if (self.registry.beginRedeem(id, binding, nowMs())) |_| {
                        // Gate: no authenticated Files admission channel yet.
                        self.registry.revoke(id);
                        self.drop_state = .rejected;
                    } else |err| {
                        self.drop_state = if (err == error.Expired) .expired else .revoked;
                    }
                }
                resource.sendStatus(self.drop_state, 0, 0);
            },
            .get_status => resource.sendStatus(self.drop_state, 0, 0),
        }
    }

    fn dropDestroyed(_: *Drop, self: *Manager) void {
        self.drop_resource = null;
        self.clearGrant(.revoked);
    }
};

test "private global grants only the provisioned connection and bounds its endpoint" {
    const display = try wl.Server.create();
    defer display.destroy();
    const seat = try wlr.Seat.create(display, "test");
    defer seat.destroy();
    const manager = try Manager.create(display, seat, std.testing.allocator);
    defer manager.destroy();

    var sockets: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC, 0, &sockets));
    defer _ = c.close(sockets[1]);
    const ordinary = wl.Client.create(display, sockets[0]) orelse {
        _ = c.close(sockets[0]);
        return error.ClientCreateFailed;
    };
    defer ordinary.destroy();

    try std.testing.expect(!manager.visible(ordinary));
    const peer = try manager.openEndpoint();
    defer _ = c.close(peer.fd);
    const managed = manager.endpoint.?;
    try std.testing.expect(manager.visible(managed));
    try std.testing.expect(!manager.visible(ordinary));
    try std.testing.expectError(error.EndpointBusy, manager.openEndpoint());

    managed.destroy();
    try std.testing.expect(manager.endpoint == null);
    try std.testing.expect(manager.logger == null);
    const replacement = try manager.openEndpoint();
    defer _ = c.close(replacement.fd);
    try std.testing.expectEqual(@as(u64, 2), replacement.generation);
    try std.testing.expectError(error.StaleEndpoint, manager.stageServiceEvidence(peer.generation, @fromBackingInt(@as(u64, 1)), nowMs() + 1000));
    try std.testing.expect(!manager.visible(ordinary));
}

test "sibling core offers cannot set the delivered offer action or acceptance" {
    const offer: *wl.DataOffer = @ptrFromInt(0x1000);
    const sibling: *wl.DataOffer = @ptrFromInt(0x2000);
    var delivery: core.Delivery = .{
        .offer = offer,
        .surface = @ptrFromInt(0x3000),
        .device = @ptrFromInt(0x4000),
        .serial = 9,
    };
    delivery.setAction(sibling, 2);
    try std.testing.expect(delivery.action == null);
    delivery.setAction(offer, 1);
    try std.testing.expectEqual(authority.Action.copy, delivery.action.?);
    delivery.accept(offer, 8, core.protected_mime);
    try std.testing.expect(!delivery.accepted);
    delivery.accept(offer, 9, core.protected_mime);
    try std.testing.expect(delivery.accepted);
    delivery.accept(sibling, 9, core.protected_mime);
    try std.testing.expect(!delivery.accepted);
}
