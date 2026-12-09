//! Native Wayland protocol controls with a synthetic, compositor-issued
//! reference. No renderer, Files process, destination authorization or job.
const std = @import("std");
const c = @import("c");
const wayland = @import("wayland");
const cw = wayland.client.wl;
const sw = wayland.server.wl;
const wire = wayland.client.rediwm;
const wlr = @import("wlroots");
const clock = @import("platform").clock;
const transfer = @import("file_transfer.zig");
const authority = @import("file_transfer_registry.zig");

const protected_mime = @import("file_transfer_drag.zig").protected_mime;
const reference: u64 = 41;
const left_button = 0x110;
const lease_ms = 10_000;
const short_lease_ms = 250;
const timeout_ms = 500;

const State = struct {
    compositor: ?*cw.Compositor = null,
    seat: ?*cw.Seat = null,
    data_manager: ?*cw.DataDeviceManager = null,
    transfer_name: ?u32 = null,
    association_name: ?u32 = null,

    fn globals(registry: *cw.Registry, event: cw.Registry.Event, self: *State) void {
        if (event != .global) return;
        const global = event.global;
        const interface = std.mem.span(global.interface);
        if (std.mem.eql(u8, interface, "wl_compositor")) {
            self.compositor = registry.bind(global.name, cw.Compositor, 5) catch null;
        } else if (std.mem.eql(u8, interface, "wl_seat")) {
            self.seat = registry.bind(global.name, cw.Seat, 8) catch null;
        } else if (std.mem.eql(u8, interface, "wl_data_device_manager")) {
            self.data_manager = registry.bind(global.name, cw.DataDeviceManager, 3) catch null;
        } else if (std.mem.eql(u8, interface, transfer.interface_name)) {
            self.transfer_name = global.name;
        } else if (std.mem.eql(u8, interface, "rediwm_test_association_v1")) {
            self.association_name = global.name;
        }
    }
};

const Device = struct {
    offer: ?*cw.DataOffer = null,
    surface: ?*cw.Surface = null,
    serial: u32 = 0,
    dropped: bool = false,
    has_uri: bool = false,

    fn event(_: *cw.DataDevice, message: cw.DataDevice.Event, self: *Device) void {
        switch (message) {
            .data_offer => |created| created.id.setListener(*Device, ignoreOffer, self),
            .enter => |entered| {
                self.offer = entered.id;
                self.surface = entered.surface;
                self.serial = entered.serial;
            },
            .drop => self.dropped = true,
            else => {},
        }
    }

    fn ignoreOffer(_: *cw.DataOffer, message: cw.DataOffer.Event, self: *Device) void {
        if (message == .offer and std.mem.eql(u8, std.mem.span(message.offer.mime_type), "text/uri-list"))
            self.has_uri = true;
    }
};

pub const Fixture = struct {
    server: *sw.Server,
    seat: *wlr.Seat,
    manager: *transfer.Manager,
    client: *cw.Display,
    generation: u64,
    compositor: *cw.Compositor,
    extra_uri: bool = false,
    start: sw.Listener(*wlr.Seat.event.RequestStartDrag) = .init(startDrag),
    origin: *cw.Surface,
    destination: *cw.Surface,
    source_device: *cw.DataDevice,
    receiving_device: *cw.DataDevice,
    data_manager: *cw.DataDeviceManager,
    receiver: *wire.FileTransferReceiverV1,
    protocol: *wire.FileTransferManagerV1,
    name: u32,
    source: ?*cw.DataSource = null,
    preparation: ?*wire.FileTransferPreparedV1 = null,
    ready: bool = false,
    rejected: bool = false,
    pressed_serial: ?u32 = null,
    eligible: Device = .{},
    sibling: Device = .{},
    protected_offer: ?*cw.DataOffer = null,
    drop: ?*wire.FileTransferDropV1 = null,
    drop_offer: ?*cw.DataOffer = null,
    drop_action: cw.DataDeviceManager.DndAction = .{},
    status: ?wire.FileTransferDropV1.State = null,
    status_count: usize = 0,
    job_id: u64 = 0,
    source_send: usize = 0,
    core_finish: usize = 0,

    pub fn init(self: *Fixture) !void {
        const server = try sw.Server.create();
        errdefer server.destroy();
        const seat = try wlr.Seat.create(server, "transfer-test");
        errdefer seat.destroy();
        seat.setCapabilities(.{ .pointer = true });
        _ = try wlr.Compositor.create(server, 5, null);
        _ = try wlr.DataDeviceManager.create(server);
        const manager = try transfer.Manager.create(server, seat, std.testing.allocator);
        errdefer manager.destroy();
        server.setGlobalFilter(*transfer.Manager, filter, manager);

        const endpoint = try manager.openEndpoint();
        const client = try cw.Display.connectToFd(endpoint.fd);
        errdefer client.disconnect();
        const registry = try client.getRegistry();
        defer registry.destroy();
        var state: State = .{};
        registry.setListener(*State, State.globals, &state);
        try roundtrip(server, client);
        const compositor = state.compositor orelse return error.NoCompositor;
        const client_seat = state.seat orelse return error.NoSeat;
        const data_manager = state.data_manager orelse return error.NoDataDeviceManager;
        const name = state.transfer_name orelse return error.NoFileTransferGlobal;
        const protocol = try registry.bind(name, wire.FileTransferManagerV1, 1);
        const origin = try compositor.createSurface();
        const destination = try compositor.createSurface();
        const source_device = try data_manager.getDataDevice(client_seat);
        const receiving_device = try data_manager.getDataDevice(client_seat);
        const pointer = try client_seat.getPointer();
        const receiver = try protocol.getReceiver(destination, receiving_device);
        self.* = .{
            .server = server,
            .seat = seat,
            .manager = manager,
            .client = client,
            .generation = endpoint.generation,
            .compositor = compositor,
            .origin = origin,
            .destination = destination,
            .source_device = source_device,
            .receiving_device = receiving_device,
            .data_manager = data_manager,
            .receiver = receiver,
            .protocol = protocol,
            .name = name,
        };
        pointer.setListener(*Fixture, pointerEvent, self);
        self.source_device.setListener(*Device, Device.event, &self.sibling);
        self.receiving_device.setListener(*Device, Device.event, &self.eligible);
        receiver.setListener(*Fixture, receiverEvent, self);
        seat.events.request_start_drag.add(&self.start);
        errdefer self.start.link.remove();
        try self.pump();
    }

    pub fn deinit(self: *Fixture) void {
        self.start.link.remove();
        self.client.disconnect();
        self.server.destroyClients();
        self.manager.destroy();
        self.seat.destroy();
        self.server.destroy();
    }

    fn filter(client: *const sw.Client, global: *const sw.Global, manager: *transfer.Manager) bool {
        return (global != manager.global and rediwm_association_global(global) == 0) or manager.visible(client);
    }

    fn startDrag(listener: *sw.Listener(*wlr.Seat.event.RequestStartDrag), request: *wlr.Seat.event.RequestStartDrag) void {
        const self: *Fixture = @fieldParentPtr("start", listener);
        if (self.seat.validatePointerGrabSerial(request.origin, request.serial) and self.manager.acceptedStart(request)) {
            self.seat.startPointerDrag(request.drag, request.serial);
            return;
        }
        if (request.drag.source) |source| source.destroy();
    }

    pub fn pump(self: *Fixture) !void {
        try roundtrip(self.server, self.client);
    }

    fn prepare(self: *Fixture, key: u64, lease: u64) !void {
        self.ready = false;
        self.rejected = false;
        const source = try self.data_manager.createDataSource();
        self.source = source;
        source.setListener(*Fixture, sourceEvent, self);
        source.offer(protected_mime);
        if (self.extra_uri) source.offer("text/uri-list");
        source.setActions(.{ .copy = true, .move = true, .ask = true });
        try self.manager.stageServiceEvidence(self.generation, @fromBackingInt(key), nowMs() + lease);
        var encoded: [8]u8 align(4) = undefined;
        std.mem.writeInt(u64, &encoded, key, .big);
        var bytes: cw.Array = .{ .size = encoded.len, .alloc = encoded.len, .data = &encoded };
        self.preparation = try self.protocol.prepare(source, &bytes);
        self.preparation.?.setListener(*Fixture, preparedEvent, self);
        try self.pump();
        try std.testing.expect(self.ready);
    }

    fn startAtOrigin(self: *Fixture) !void {
        const origin = self.surface(self.origin);
        self.seat.pointerNotifyEnter(origin, 1, 1);
        _ = self.seat.pointerNotifyButton(10, left_button, .pressed);
        self.seat.pointerNotifyFrame();
        try self.pump();
        const serial = self.pressed_serial orelse return error.NoButtonSerial;
        self.source_device.startDrag(self.source.?, self.origin, null, serial);
        try self.pump();
    }

    fn begin(self: *Fixture, target: *cw.Surface) !void {
        try self.startAtOrigin();
        try std.testing.expect(self.seat.drag != null);
        self.seat.pointerNotifyEnter(self.surface(target), 2, 2);
        try self.pump();
        try std.testing.expectEqual(target, self.eligible.surface.?);
        try std.testing.expect(self.eligible.offer != self.sibling.offer);
    }

    fn surface(self: *Fixture, proxy: *cw.Surface) *wlr.Surface {
        const resource = self.manager.endpoint.?.getObject(proxy.getId()).?;
        return wlr.Surface.fromWlSurface(@ptrCast(resource));
    }

    fn selectAction(self: *Fixture, device: *Device, action: cw.DataDeviceManager.DndAction) !void {
        device.offer.?.accept(device.serial, protected_mime);
        device.offer.?.setActions(action, action);
        try self.pump();
    }

    fn release(self: *Fixture) !void {
        _ = self.seat.pointerNotifyButton(20, left_button, .released);
        self.seat.pointerNotifyFrame();
        try self.pump();
        try std.testing.expect(self.seat.drag == null);
    }

    fn acceptAndDrop(self: *Fixture, lease: u64) !void {
        try self.prepare(reference, lease);
        try self.begin(self.destination);
        try std.testing.expectEqual(self.eligible.offer, self.protected_offer);
        try std.testing.expect(!self.eligible.has_uri);
        try std.testing.expect(!self.sibling.has_uri);
        try self.selectAction(&self.eligible, .{ .copy = true });
        try self.release();
        try std.testing.expect(self.eligible.dropped);
        try std.testing.expectEqual(self.eligible.offer, self.drop_offer);
        try std.testing.expect(self.drop_action.copy);
        try std.testing.expect(self.drop != null);
    }

    fn waitForExpiry(self: *Fixture) !void {
        const timeout = nowMs() + short_lease_ms + timeout_ms;
        while (self.manager.deadline != null and nowMs() < timeout)
            try self.server.getEventLoop().dispatch(25);
        try std.testing.expect(self.manager.deadline == null);
    }

    fn expectStatus(self: *Fixture, expected: wire.FileTransferDropV1.State) !void {
        self.drop.?.getStatus();
        try self.pump();
        try std.testing.expectEqual(expected, self.status.?);
        try std.testing.expectEqual(@as(u64, 0), self.job_id);
    }

    fn pointerEvent(_: *cw.Pointer, event: cw.Pointer.Event, self: *Fixture) void {
        if (event == .button and event.button.state == .pressed) self.pressed_serial = event.button.serial;
    }

    fn preparedEvent(_: *wire.FileTransferPreparedV1, event: wire.FileTransferPreparedV1.Event, self: *Fixture) void {
        switch (event) {
            .ready => self.ready = true,
            .rejected => self.rejected = true,
        }
    }

    fn sourceEvent(_: *cw.DataSource, event: cw.DataSource.Event, self: *Fixture) void {
        switch (event) {
            .send => |send| {
                self.source_send += 1;
                _ = c.close(send.fd);
            },
            .dnd_finished => self.core_finish += 1,
            else => {},
        }
    }

    fn receiverEvent(_: *wire.FileTransferReceiverV1, event: wire.FileTransferReceiverV1.Event, self: *Fixture) void {
        switch (event) {
            .protected_offer => |offer| self.protected_offer = offer.offer,
            .drop_ready => |drop| {
                self.drop = drop.id;
                self.drop_offer = drop.offer;
                self.drop_action = drop.action;
                drop.id.setListener(*Fixture, statusEvent, self);
            },
        }
    }

    fn statusEvent(_: *wire.FileTransferDropV1, event: wire.FileTransferDropV1.Event, self: *Fixture) void {
        self.status = event.status.state;
        self.job_id = (@as(u64, event.status.job_id_hi) << 32) | event.status.job_id_lo;
        self.status_count += 1;
    }
};

fn nowMs() u64 {
    return clock.monotonicNs() / std.time.ns_per_ms;
}

fn roundtrip(server: *sw.Server, client: *cw.Display) !void {
    var done = false;
    const sync = try client.sync();
    defer sync.destroy();
    sync.setListener(*bool, syncDone, &done);
    if (client.flush() != .SUCCESS) return error.ClientFlushFailed;
    try server.getEventLoop().dispatch(0);
    server.flushClients();
    var pending = c.struct_pollfd{ .fd = client.getFd(), .events = c.POLLIN, .revents = 0 };
    if (c.poll(&pending, 1, timeout_ms) != 1) return error.RoundtripTimeout;
    if (client.dispatch() != .SUCCESS) return error.WaylandRejected;
    try std.testing.expect(done);
}

fn syncDone(_: *cw.Callback, _: cw.Callback.Event, done: *bool) void {
    done.* = true;
}

test "native protected drop survives core grab end and redemption stays terminal" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.acceptAndDrop(lease_ms);
    try fixture.expectStatus(.ready);
    try std.testing.expectEqual(@as(usize, 0), fixture.source_send);
    try std.testing.expectEqual(@as(usize, 0), fixture.core_finish);
    var destination: cw.Array = .{ .size = 0, .alloc = 0, .data = null };
    fixture.drop.?.redeem(&destination);
    fixture.drop.?.redeem(&destination);
    try fixture.pump();
    try std.testing.expectEqual(wire.FileTransferDropV1.State.rejected, fixture.status.?);
    try std.testing.expectEqual(@as(usize, 3), fixture.status_count);
    try std.testing.expectEqual(@as(u64, 0), fixture.job_id);
}

test "native sibling acceptance and conflicting action cannot publish a drop grant" {
    const cases = enum { sibling_accept, sibling_action, wrong_surface };
    for (std.enums.values(cases)) |kind| {
        var fixture: Fixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        try fixture.prepare(reference, lease_ms);
        try fixture.begin(if (kind == .wrong_surface) fixture.origin else fixture.destination);
        switch (kind) {
            .sibling_accept => {
                fixture.eligible.offer.?.setActions(.{ .copy = true }, .{ .copy = true });
                fixture.sibling.offer.?.accept(fixture.sibling.serial, protected_mime);
                try fixture.pump();
            },
            .sibling_action => {
                try fixture.selectAction(&fixture.eligible, .{ .copy = true });
                fixture.sibling.offer.?.setActions(.{ .move = true }, .{ .move = true });
                try fixture.pump();
            },
            .wrong_surface => {
                try std.testing.expect(fixture.protected_offer == null);
                try fixture.selectAction(&fixture.eligible, .{ .copy = true });
            },
        }
        try fixture.release();
        try std.testing.expect(fixture.drop == null);
    }
}

test "native closed resources and early core finish revoke the frozen grant" {
    const cases = enum { origin, source, receiving_surface, receiving_device, offer, finish, expiry };
    for (std.enums.values(cases)) |kind| {
        var fixture: Fixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        try fixture.acceptAndDrop(if (kind == .expiry) short_lease_ms else lease_ms);
        switch (kind) {
            .origin => fixture.origin.destroy(),
            .source => fixture.source.?.destroy(),
            .receiving_surface => fixture.destination.destroy(),
            .receiving_device => fixture.receiving_device.release(),
            .offer => fixture.eligible.offer.?.destroy(),
            .finish => fixture.eligible.offer.?.finish(),
            .expiry => {
                try fixture.waitForExpiry();
                try fixture.expectStatus(.expired);
                continue;
            },
        }
        try fixture.pump();
        try fixture.expectStatus(.revoked);
        try std.testing.expectEqual(@as(usize, 0), fixture.source_send);
    }
}

test "native drag cancellation never publishes a drop grant" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.prepare(reference, lease_ms);
    try fixture.begin(fixture.destination);
    fixture.seat.pointerEndGrab();
    try fixture.pump();
    try std.testing.expect(fixture.seat.drag == null);
    try std.testing.expect(fixture.drop == null);
    try std.testing.expect(fixture.manager.grant == null);
}

test "unprovisioned client cannot bind a guessed private global" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var sockets: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC, 0, &sockets));
    _ = sw.Client.create(fixture.server, sockets[0]) orelse {
        _ = c.close(sockets[0]);
        _ = c.close(sockets[1]);
        return error.ClientCreateFailed;
    };
    const ordinary = try cw.Display.connectToFd(sockets[1]);
    defer ordinary.disconnect();
    const registry = try ordinary.getRegistry();
    defer registry.destroy();
    var state: State = .{};
    registry.setListener(*State, State.globals, &state);
    try roundtrip(fixture.server, ordinary);
    try std.testing.expect(state.transfer_name == null);
    const guessed = try registry.bind(fixture.name, wire.FileTransferManagerV1, 1);
    defer @as(*cw.Proxy, @ptrCast(guessed)).destroy();
    try std.testing.expectError(error.WaylandRejected, roundtrip(fixture.server, ordinary));
}

test "native sibling source and mixed MIME cannot acquire or downgrade a protected drag" {
    const cases = enum { sibling, mixed, abandoned_mixed };
    for (std.enums.values(cases)) |kind| {
        var fixture: Fixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        fixture.extra_uri = kind != .sibling;
        try fixture.prepare(reference, lease_ms);
        switch (kind) {
            .sibling => {
                const unrelated = try fixture.data_manager.createDataSource();
                unrelated.setListener(*Fixture, Fixture.sourceEvent, &fixture);
                unrelated.offer(protected_mime);
                unrelated.setActions(.{ .copy = true });
                fixture.source = unrelated;
            },
            .mixed => {},
            .abandoned_mixed => {
                fixture.preparation.?.destroy();
                fixture.preparation = null;
                try fixture.pump();
                try std.testing.expect(fixture.manager.grant == null);
            },
        }
        try fixture.startAtOrigin();
        try std.testing.expect(fixture.seat.drag == null);
        try std.testing.expect(fixture.drop == null);
        try std.testing.expect(fixture.protected_offer == null);
    }
}

test "native receiver budget recovers after retirement and rejects overflow" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const available = transfer.max_receivers - 1;
    var receivers: [available]*wire.FileTransferReceiverV1 = undefined;
    for (&receivers) |*receiver| {
        const surface = try fixture.compositor.createSurface();
        receiver.* = try fixture.protocol.getReceiver(surface, fixture.receiving_device);
    }
    try fixture.pump();
    for (0..3) |_| {
        receivers[0].destroy();
        const replacement_surface = try fixture.compositor.createSurface();
        receivers[0] = try fixture.protocol.getReceiver(replacement_surface, fixture.receiving_device);
        try fixture.pump();
    }
    const overflow_surface = try fixture.compositor.createSurface();
    _ = try fixture.protocol.getReceiver(overflow_surface, fixture.receiving_device);
    try std.testing.expectError(error.WaylandRejected, fixture.pump());
}

test "staged evidence expires before preparation and the native endpoint can recover" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const expired: authority.Evidence = @fromBackingInt(reference - 1);
    try fixture.manager.stageServiceEvidence(fixture.generation, expired, nowMs() + short_lease_ms);
    try fixture.waitForExpiry();
    try std.testing.expect(fixture.manager.service_evidence == null);
    try std.testing.expectError(error.StaleEvidence, fixture.manager.stageServiceEvidence(fixture.generation, expired, nowMs() + lease_ms));
    try fixture.acceptAndDrop(lease_ms);
    try fixture.expectStatus(.ready);
}

test "native endpoint disconnect retires its frozen grant and invalidates stale evidence epochs" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.acceptAndDrop(lease_ms);

    try std.testing.expectEqual(@as(c_int, 0), c.shutdown(fixture.client.getFd(), c.SHUT_RDWR));
    const timeout = nowMs() + timeout_ms;
    while (fixture.manager.endpoint != null and nowMs() < timeout)
        try fixture.server.getEventLoop().dispatch(25);
    try std.testing.expect(fixture.manager.endpoint == null);
    try std.testing.expect(fixture.manager.grant == null);
    try std.testing.expect(fixture.manager.drop_resource == null);

    const replacement = try fixture.manager.openEndpoint();
    const client = try cw.Display.connectToFd(replacement.fd);
    defer client.disconnect();
    try std.testing.expect(replacement.generation != fixture.generation);
    try std.testing.expectError(error.StaleEndpoint, fixture.manager.stageServiceEvidence(fixture.generation, @fromBackingInt(reference), nowMs() + lease_ms));

    const registry = try client.getRegistry();
    defer registry.destroy();
    var state: State = .{};
    registry.setListener(*State, State.globals, &state);
    try roundtrip(fixture.server, client);
    try std.testing.expect(state.transfer_name != null);
}

const AssociationWire = opaque {};
const Present = *const fn (*Association, *sw.Resource, u32, *sw.Resource, *sw.Resource) callconv(.c) void;
const ChallengeListener = extern struct {
    receive: *const fn (*Association, *cw.Proxy, *const cw.Array) callconv(.c) void,
};
extern "c" fn rediwm_association_create(*sw.Server, *sw.Client, *Association, Present) ?*AssociationWire;
extern "c" fn rediwm_association_destroy(*AssociationWire) void;
extern "c" fn rediwm_association_global(*const sw.Global) c_int;
extern "c" fn rediwm_association_send(*sw.Resource, *const [16]u8) void;
extern "c" fn rediwm_association_bind(*cw.Registry, u32, *const ChallengeListener, *Association) ?*cw.Proxy;
extern "c" fn rediwm_association_present(*cw.Proxy, u32, *cw.Surface, *cw.DataDevice) void;
extern "c" fn rediwm_association_proxy_destroy(*cw.Proxy) void;
extern "c" fn rediwm_transport_probe_open(*[2]c_int) void;
extern "c" fn rediwm_transport_probe_send_association(c_int, c_int, u64, *const [3]u64) c_int;
extern "c" fn rediwm_transport_probe_receive_association(c_int, c_int, c_int, *[4]u64) c_int;

// The holder of the second socketpair endpoint is the synthetic Files service.
// The carrier forwards no descriptors and has no role in production admission.
pub const Association = struct {
    fixture: *Fixture,
    wire_fixture: *AssociationWire,
    proxy: *cw.Proxy,
    sockets: [2]c_int,
    nonce: [16]u8,
    observed: ?[16]u8 = null,
    intent: ?Intent = null,
    accepted: ?u64 = null,
    highest_serial: u64 = 0,
    route_live: bool = false,
    window_id: u64 = 91,
    route_destroy: sw.Listener(*sw.Resource) = .init(routeDestroyed),
    const Intent = struct { serial: u64, receiver: u32, issued: bool = false };
    const begin_op = 14;
    const return_op = 15;
    const accept_op = 16;
    const listener: ChallengeListener = .{ .receive = receiveChallenge };

    pub fn init(self: *Association, fixture: *Fixture, mode: enum { managed, ordinary_singleton }) !void {
        if (mode == .ordinary_singleton) return error.OrdinarySingleton;
        const endpoint = fixture.manager.endpoint orelse return error.NoManagedEndpoint;
        var nonce: [16]u8 = undefined;
        try @import("platform").login_io.random(&nonce);
        if (std.mem.allEqual(u8, &nonce, 0)) return error.NoChallenge;
        const fixture_wire = rediwm_association_create(fixture.server, endpoint, self, present) orelse return error.NoCarrier;
        errdefer rediwm_association_destroy(fixture_wire);
        const registry = try fixture.client.getRegistry();
        defer registry.destroy();
        var state: State = .{};
        registry.setListener(*State, State.globals, &state);
        try fixture.pump();
        const proxy = rediwm_association_bind(registry, state.association_name orelse return error.NoAssociationGlobal, &listener, self) orelse return error.NoAssociationBinding;
        errdefer rediwm_association_proxy_destroy(proxy);
        var sockets: [2]c_int = undefined;
        rediwm_transport_probe_open(&sockets);
        self.* = .{ .fixture = fixture, .wire_fixture = fixture_wire, .proxy = proxy, .sockets = sockets, .nonce = nonce };
    }

    pub fn deinit(self: *Association) void {
        if (self.route_live) self.route_destroy.link.remove();
        rediwm_association_proxy_destroy(self.proxy);
        rediwm_association_destroy(self.wire_fixture);
        for (self.sockets) |fd| _ = c.close(fd);
    }

    pub fn begin(self: *Association) !void {
        const receiver_id = self.fixture.receiver.getId();
        try std.testing.expectEqual(@as(c_int, 0), rediwm_transport_probe_send_association(self.sockets[1], begin_op, 1, &.{ self.window_id, receiver_id, 0 }));
        var fields: [4]u64 = undefined;
        try std.testing.expectEqual(@as(c_int, 0), rediwm_transport_probe_receive_association(self.sockets[0], 1, begin_op, &fields));
        if (fields[0] <= self.highest_serial or fields[1] != self.window_id or fields[2] != receiver_id or self.fixture.manager.endpoint == null)
            return error.InvalidIntent;
        self.highest_serial = fields[0];
        self.intent = .{ .serial = fields[0], .receiver = receiver_id };
    }

    fn present(self: *Association, resource: *sw.Resource, receiver_id: u32, surface: *sw.Resource, device: *sw.Resource) callconv(.c) void {
        const intent = self.intent orelse return;
        if (intent.issued or receiver_id != intent.receiver or self.fixture.manager.endpoint_generation != self.fixture.generation) return;
        const endpoint = self.fixture.manager.endpoint orelse return;
        if (resource.getClient() != endpoint) return;
        for (self.fixture.manager.routes) |slot| {
            const route = slot orelse continue;
            if (endpoint.getObject(receiver_id) != @as(*sw.Resource, @ptrCast(route.resource))) continue;
            if (surface != @as(*sw.Resource, @ptrCast(route.surface)) or device != @as(*sw.Resource, @ptrCast(route.device))) continue;
            @as(*sw.Resource, @ptrCast(route.resource)).addDestroyListener(&self.route_destroy);
            self.route_live = true;
            self.intent.?.issued = true;
            rediwm_association_send(resource, &self.nonce);
            return;
        }
    }

    fn receiveChallenge(self: *Association, _: *cw.Proxy, array: *const cw.Array) callconv(.c) void {
        if (array.size != 16) return;
        const bytes: *const [16]u8 = @ptrCast(array.data);
        self.observed = bytes.*;
    }

    fn routeDestroyed(listener_ptr: *sw.Listener(*sw.Resource), _: *sw.Resource) void {
        const self: *Association = @fieldParentPtr("route_destroy", listener_ptr);
        listener_ptr.link.remove();
        self.route_live = false;
        self.intent = null;
        self.accepted = null;
    }

    pub fn request(self: *Association, surface: *cw.Surface, device: *cw.DataDevice) !void {
        rediwm_association_present(self.proxy, self.fixture.receiver.getId(), surface, device);
        try self.fixture.pump();
    }

    pub fn prove(self: *Association, nonce: [16]u8) !bool {
        const args = [3]u64{ std.mem.readInt(u64, nonce[0..8], .big), std.mem.readInt(u64, nonce[8..16], .big), self.window_id };
        try std.testing.expectEqual(@as(c_int, 0), rediwm_transport_probe_send_association(self.sockets[1], return_op, 1, &args));
        var fields: [4]u64 = undefined;
        try std.testing.expectEqual(@as(c_int, 0), rediwm_transport_probe_receive_association(self.sockets[0], 1, return_op, &fields));
        const intent = self.intent orelse return false;
        if (!self.route_live or !intent.issued or self.fixture.manager.endpoint == null or fields[0] != intent.serial or fields[3] != self.window_id or
            fields[1] != std.mem.readInt(u64, self.nonce[0..8], .big) or fields[2] != std.mem.readInt(u64, self.nonce[8..16], .big)) return false;
        self.intent = null;
        try std.testing.expectEqual(@as(c_int, 0), rediwm_transport_probe_send_association(self.sockets[0], accept_op, intent.serial, &.{ self.window_id, 0, 0 }));
        self.accepted = intent.serial;
        return true;
    }

    pub fn takeAccept(self: *Association) enum { none, stale, applied } {
        var fields: [4]u64 = undefined;
        if (rediwm_transport_probe_receive_association(self.sockets[1], 0, accept_op, &fields) != 0) return .none;
        const expected = self.accepted orelse return .stale;
        if (!self.route_live or fields[0] != expected or fields[1] != self.window_id) return .stale;
        self.accepted = null;
        return .applied;
    }
};

test "native private association delivers OS entropy only for the exact receiver and accepts once" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var association: Association = undefined;
    try association.init(&fixture, .managed);
    defer association.deinit();
    try association.begin();
    const sibling = try fixture.protocol.getReceiver(fixture.origin, fixture.source_device);
    defer sibling.destroy();
    rediwm_association_present(association.proxy, sibling.getId(), fixture.origin, fixture.source_device);
    try fixture.pump();
    try association.request(fixture.origin, fixture.receiving_device);
    try association.request(fixture.destination, fixture.source_device);
    try std.testing.expect(association.observed == null);
    try association.request(fixture.destination, fixture.receiving_device);
    const nonce = association.observed orelse return error.NoChallengeEvent;
    try std.testing.expectEqual(association.nonce, nonce);
    var wrong = nonce;
    wrong[0] ^= 1;
    try std.testing.expect(!try association.prove(wrong));
    try std.testing.expect(try association.prove(nonce));
    try std.testing.expectEqual(.applied, association.takeAccept());
    try std.testing.expect(!try association.prove(nonce));
    try std.testing.expectEqual(.none, association.takeAccept());
}

test "native association loses authority on surface or device destruction and suppresses queued acceptance" {
    const Case = enum { surface, device, device_after_proof };
    for (std.enums.values(Case)) |kind| {
        var fixture: Fixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        var association: Association = undefined;
        try association.init(&fixture, .managed);
        defer association.deinit();
        try association.begin();
        try association.request(fixture.destination, fixture.receiving_device);
        const nonce = association.observed orelse return error.NoChallengeEvent;
        if (kind == .device_after_proof) try std.testing.expect(try association.prove(nonce));
        switch (kind) {
            .surface => fixture.destination.destroy(),
            .device, .device_after_proof => fixture.receiving_device.release(),
        }
        try fixture.pump();
        try std.testing.expect(!association.route_live);
        try std.testing.expect(!try association.prove(nonce));
        if (kind == .device_after_proof) {
            try std.testing.expectEqual(.stale, association.takeAccept());
        } else {
            try std.testing.expectEqual(.none, association.takeAccept());
        }
    }
}

test "native association revokes on endpoint close and refuses unavailable provisioning" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var association: Association = undefined;
    try std.testing.expectError(error.EndpointBusy, fixture.manager.openEndpoint());
    try association.init(&fixture, .managed);
    defer association.deinit();
    try association.begin();
    try association.request(fixture.destination, fixture.receiving_device);
    const nonce = association.observed orelse return error.NoChallengeEvent;
    try std.testing.expectEqual(@as(c_int, 0), c.shutdown(fixture.client.getFd(), c.SHUT_RDWR));
    const deadline = nowMs() + timeout_ms;
    while (fixture.manager.endpoint != null and nowMs() < deadline)
        try fixture.server.getEventLoop().dispatch(25);
    try std.testing.expect(!association.route_live and fixture.manager.endpoint == null);
    try std.testing.expect(!try association.prove(nonce));
    try std.testing.expectEqual(.none, association.takeAccept());
    var unavailable: Association = undefined;
    try std.testing.expectError(error.NoManagedEndpoint, unavailable.init(&fixture, .managed));
}

test "native ordinary Files singleton stays outside private association provisioning" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var sockets: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC, 0, &sockets));
    _ = sw.Client.create(fixture.server, sockets[0]) orelse {
        _ = c.close(sockets[0]);
        _ = c.close(sockets[1]);
        return error.ClientCreateFailed;
    };
    const ordinary = try cw.Display.connectToFd(sockets[1]);
    defer ordinary.disconnect();
    var refused: Association = undefined;
    try std.testing.expectError(error.OrdinarySingleton, refused.init(&fixture, .ordinary_singleton));
    var association: Association = undefined;
    try association.init(&fixture, .managed);
    defer association.deinit();
    const registry = try ordinary.getRegistry();
    defer registry.destroy();
    var state: State = .{};
    registry.setListener(*State, State.globals, &state);
    try roundtrip(fixture.server, ordinary);
    try std.testing.expect(state.transfer_name == null and state.association_name == null);
    try std.testing.expect(fixture.manager.grant == null);
}
