//! Model of the authenticated route handoff with native acknowledgment framing.
//! Handles and Wayland identities are synthetic. No Files or FS code is invoked.
const std = @import("std");
const mock = @import("file_transfer_admission_mock.zig");

extern "c" fn rediwm_transport_probe_open(pair: *[2]c_int) void;
extern "c" fn rediwm_transport_probe_send_origin_ack(fd: c_int, slot: u64, generation: u64, window_id: u64) c_int;
extern "c" fn rediwm_transport_probe_receive_origin_ack(fd: c_int, fields: *[3]u64) c_int;

const Receiver = struct { endpoint: u64, surface: u32, device: u32, offer: u32 };
const Window = struct { id: u64, endpoint: u64, surface: u32, device: u32 };
const Channel = struct { epoch: u64, service_instance: u64 };
const Associated = struct { epoch: u64, window: Window };
const Nonce = [2]u64;
const RetirementAck = struct { epoch: u64, slot: usize, generation: u64, window_id: u64 };

const Association = struct {
    channel: ?Channel,
    highest_serial: u64 = 0,
    intents: [mock.origin_capacity]?Intent = @splat(null),

    const Intent = struct { serial: u64, window: Window, deadline: u64, nonce: ?Nonce = null };

    fn authorized(self: *const Association, channel: Channel) bool {
        return if (self.channel) |managed| std.meta.eql(managed, channel) else false;
    }

    fn begin(self: *Association, channel: Channel, serial: u64, window: Window, now: u64) !void {
        if (!self.authorized(channel)) return error.Unauthorized;
        if (serial <= self.highest_serial) return error.Replay;
        self.highest_serial = serial;
        const deadline = try std.math.add(u64, now, mock.control_timeout_ms);
        var free: ?*?Intent = null;
        for (&self.intents) |*slot| {
            if (slot.*) |intent| {
                if (now >= intent.deadline) slot.* = null else if (intent.window.id == window.id) return error.WindowBusy;
            }
            if (slot.* == null and free == null) free = slot;
        }
        const slot = free orelse return error.AssociationCapacity;
        slot.* = .{ .serial = serial, .window = window, .deadline = deadline };
    }

    fn find(self: *Association, serial: u64, now: u64) ?*?Intent {
        for (&self.intents) |*slot| {
            const intent = slot.* orelse continue;
            if (intent.serial != serial) continue;
            if (now >= intent.deadline) {
                slot.* = null;
                return null;
            }
            return slot;
        }
        return null;
    }

    // The fixture supplies nonce bytes and trusted window ownership.
    fn issue(self: *Association, serial: u64, presenter: Window, nonce: Nonce, now: u64) bool {
        const slot = self.find(serial, now) orelse return false;
        const intent = &slot.*.?;
        if (!std.meta.eql(intent.window, presenter) or intent.nonce != null or (nonce[0] | nonce[1]) == 0) return false;
        for (self.intents) |maybe_intent| {
            const other = maybe_intent orelse continue;
            if (other.nonce) |used| {
                if (now < other.deadline and std.meta.eql(used, nonce)) return false;
            }
        }
        intent.nonce = nonce;
        return true;
    }

    fn accept(self: *Association, channel: Channel, serial: u64, native_window: u64, nonce: Nonce, now: u64) ?Associated {
        if (!self.authorized(channel)) return null;
        const slot = self.find(serial, now) orelse return null;
        const intent = slot.*.?;
        const issued = intent.nonce orelse return null;
        if (native_window != intent.window.id or !std.meta.eql(issued, nonce)) return null;
        slot.* = null;
        return .{ .epoch = channel.epoch, .window = intent.window };
    }

    fn close(self: *Association, window: Window) void {
        for (&self.intents) |*slot| {
            if (slot.*) |intent| {
                if (std.meta.eql(intent.window, window)) slot.* = null;
            }
        }
    }
};

const Route = struct {
    epoch: u64,
    origin: mock.Origin,
    window_id: u64,
    receiver: Receiver,

    fn binding(self: Route) mock.Binding {
        return .{
            .origin = self.origin,
            .surface = self.receiver.surface,
            .device = self.receiver.device,
            .offer = self.receiver.offer,
        };
    }

    fn claim(self: Route, sequence: u64) mock.Key {
        return .{ .epoch = self.epoch, .sequence = sequence };
    }

    fn ack(self: Route) RetirementAck {
        return .{ .epoch = self.epoch, .slot = self.origin.slot, .generation = self.origin.generation, .window_id = self.window_id };
    }
};

const Lease = struct { route: Route, state: enum { open, closing, awaiting_ack } = .open };

const Adapter = struct {
    service: *mock.Service,
    leases: [mock.origin_capacity]?Lease = @splat(null),

    fn registerAssociated(self: *Adapter, slot: usize, associated: Associated, accepted: Receiver, requested: Receiver) !Route {
        const window = associated.window;
        if (associated.epoch != self.service.epoch or accepted.endpoint != window.endpoint or accepted.surface != window.surface or accepted.device != window.device or
            !std.meta.eql(accepted, requested)) return error.InvalidOrigin;
        return self.register(slot, window.id, accepted);
    }

    fn register(self: *Adapter, slot: usize, validated_window: u64, accepted_receiver: Receiver) !Route {
        if (slot >= self.leases.len or validated_window == 0) return error.InvalidOrigin;
        if (self.leases[slot] != null) return error.OriginBusy;
        const route: Route = .{
            .epoch = self.service.epoch,
            .origin = try self.service.openOrigin(slot),
            .window_id = validated_window,
            .receiver = accepted_receiver,
        };
        self.leases[slot] = .{ .route = route };
        return route;
    }

    fn find(self: *Adapter, route: Route) ?*Lease {
        if (route.epoch != self.service.epoch or route.origin.slot >= self.leases.len) return null;
        if (self.leases[route.origin.slot]) |*lease| {
            if (std.meta.eql(lease.route, route)) return lease;
        }
        return null;
    }

    fn prepare(self: *Adapter, route: Route, key: mock.Key, source: u64, destination: u64) !void {
        const lease = self.find(route) orelse return error.InvalidOrigin;
        if (lease.state != .open) return error.InvalidOrigin;
        try self.service.prepare(key, lease.route.binding(), source, destination);
    }

    fn receipt(self: *Adapter, route: Route, key: mock.Key) mock.Receipt {
        const lease = self.find(route) orelse return .unknown;
        if (lease.state != .open) return .unknown;
        return self.service.receipt(key, lease.route.binding());
    }

    fn closeUi(self: *Adapter, route: Route) bool {
        const lease = self.find(route) orelse return false;
        if (lease.state != .open) return false;
        self.service.closeUi(lease.route.origin);
        lease.state = .closing;
        return true;
    }

    fn orderedRetire(self: *Adapter, route: Route) bool {
        const lease = self.find(route) orelse return false;
        if (lease.state != .closing) return false;
        self.service.process(.{ .retire_origin = .{ .epoch = route.epoch, .origin = route.origin } });
        lease.state = .awaiting_ack;
        return true;
    }

    fn acknowledge(self: *Adapter, ack: RetirementAck) bool {
        if (ack.slot >= self.leases.len) return false;
        const lease = self.leases[ack.slot] orelse return false;
        if (lease.state != .awaiting_ack or !std.meta.eql(lease.route.ack(), ack)) return false;
        self.leases[ack.slot] = null;
        return true;
    }

    fn closeEpoch(self: *Adapter) void {
        self.service.closeEpoch();
        self.leases = @splat(null);
    }
};

const receiver: Receiver = .{ .endpoint = 27, .surface = 12, .device = 14, .offer = 16 };
const window_id = 19;
const fixture_window: Window = .{ .id = window_id, .endpoint = receiver.endpoint, .surface = receiver.surface, .device = receiver.device };
const managed_channel: Channel = .{ .epoch = 17, .service_instance = 44 };
const challenge_bytes: Nonce = .{ 123, 456 };

fn transmitAck(pair: *const [2]c_int, ack: RetirementAck) !RetirementAck {
    try std.testing.expectEqual(@as(c_int, 0), rediwm_transport_probe_send_origin_ack(pair[1], ack.slot + 1, ack.generation, ack.window_id));
    var wire: [3]u64 = undefined;
    try std.testing.expectEqual(@as(c_int, 0), rediwm_transport_probe_receive_origin_ack(pair[0], &wire));
    // The fixture socket and C decoder share the single managed epoch.
    return .{ .epoch = managed_channel.epoch, .slot = @intCast(wire[0] - 1), .generation = wire[1], .window_id = wire[2] };
}

test "association binds a one-shot proof to the managed instance and exact live window" {
    var ordinary: Association = .{ .channel = null };
    try std.testing.expectError(error.Unauthorized, ordinary.begin(managed_channel, 1, fixture_window, 0));
    var association: Association = .{ .channel = managed_channel };
    var foreign = managed_channel;
    foreign.service_instance += 1;
    try std.testing.expectError(error.Unauthorized, association.begin(foreign, 1, fixture_window, 0));
    try association.begin(managed_channel, 1, fixture_window, 0);
    inline for (.{ "id", "endpoint", "surface", "device" }) |field| {
        var sibling = fixture_window;
        @field(sibling, field) += 1;
        try std.testing.expect(!association.issue(1, sibling, challenge_bytes, 1));
    }
    try std.testing.expect(!association.issue(1, fixture_window, .{ 0, 0 }, 1));
    try std.testing.expect(association.issue(1, fixture_window, challenge_bytes, 1));
    try std.testing.expect(!association.issue(1, fixture_window, .{ 345, 678 }, 1));
    try std.testing.expect(association.accept(foreign, 1, window_id, challenge_bytes, 2) == null);
    foreign = managed_channel;
    foreign.epoch += 1;
    try std.testing.expect(association.accept(foreign, 1, window_id, challenge_bytes, 2) == null);
    try std.testing.expect(association.accept(managed_channel, 1, window_id + 1, challenge_bytes, 2) == null);
    try std.testing.expect(association.accept(managed_channel, 1, window_id, .{ 123, 789 }, 2) == null);
    const associated = association.accept(managed_channel, 1, window_id, challenge_bytes, 2).?;
    try std.testing.expectEqual(fixture_window, associated.window);
    try std.testing.expect(association.accept(managed_channel, 1, window_id, challenge_bytes, 2) == null);
    try std.testing.expectError(error.Replay, association.begin(managed_channel, 1, fixture_window, 3));

    var audit: mock.Audit = .{};
    var service = mock.Service.init(managed_channel.epoch, &audit);
    var origins: Adapter = .{ .service = &service };
    var sibling_offer = receiver;
    sibling_offer.offer += 1;
    try std.testing.expectError(error.InvalidOrigin, origins.registerAssociated(0, associated, receiver, sibling_offer));
    const route = try origins.registerAssociated(0, associated, receiver, receiver);
    try std.testing.expectEqual(window_id, route.window_id);
    var restarted = mock.Service.init(managed_channel.epoch + 1, &audit);
    var next: Adapter = .{ .service = &restarted };
    try std.testing.expectError(error.InvalidOrigin, next.registerAssociated(0, associated, receiver, receiver));
}

test "association expiry and close fence pending challenges at bounded capacity" {
    var association: Association = .{ .channel = managed_channel };
    for (1..mock.origin_capacity + 1) |serial| {
        var other = fixture_window;
        other.id += serial - 1;
        try association.begin(managed_channel, serial, other, 0);
    }
    var extra = fixture_window;
    extra.id += mock.origin_capacity;
    const refused = mock.origin_capacity + 1;
    try std.testing.expectError(error.AssociationCapacity, association.begin(managed_channel, refused, extra, 0));
    try std.testing.expect(association.issue(1, fixture_window, challenge_bytes, 1));
    var second = fixture_window;
    second.id += 1;
    try std.testing.expect(!association.issue(2, second, challenge_bytes, 1));
    try std.testing.expect(association.issue(2, second, .{ 345, 678 }, 1));
    association.close(fixture_window);
    try std.testing.expect(association.accept(managed_channel, 1, window_id, challenge_bytes, 2) == null);
    try std.testing.expect(association.accept(managed_channel, 2, second.id, .{ 345, 678 }, mock.control_timeout_ms) == null);
    try std.testing.expectError(error.Replay, association.begin(managed_channel, refused, extra, mock.control_timeout_ms));
    try association.begin(managed_channel, refused + 1, extra, mock.control_timeout_ms);
    try std.testing.expect(association.issue(refused + 1, extra, challenge_bytes, mock.control_timeout_ms));
}

test "origin handoff rejects each substituted identity and the sibling offer" {
    var audit: mock.Audit = .{};
    var service = mock.Service.init(17, &audit);
    var origins: Adapter = .{ .service = &service };
    const route = try origins.register(0, window_id, receiver);
    const claim = route.claim(1);
    try service.stage(101);
    inline for (.{ "epoch", "window_id", "slot", "generation", "endpoint", "surface", "device", "offer" }) |field| {
        var other = route;
        if (comptime std.mem.eql(u8, field, "epoch") or std.mem.eql(u8, field, "window_id")) {
            @field(other, field) += 1;
        } else if (comptime std.mem.eql(u8, field, "slot") or std.mem.eql(u8, field, "generation")) {
            @field(other.origin, field) += 1;
        } else {
            @field(other.receiver, field) += 1;
        }
        try std.testing.expectError(error.InvalidOrigin, origins.prepare(other, claim, 101, 201));
    }
    var sibling_receiver = receiver;
    sibling_receiver.offer += 1;
    sibling_receiver.device += 1;
    const sibling = try origins.register(1, window_id + 1, sibling_receiver);
    try origins.prepare(route, claim, 101, 201);
    service.process(.{ .commit = claim });
    try std.testing.expectEqual(mock.Receipt.unknown, origins.receipt(sibling, claim));
    try std.testing.expectEqual(mock.Receipt{ .admitted = 1 }, origins.receipt(route, claim));
    try std.testing.expectEqual(mock.Publication{ .key = claim, .job = 1, .source = 101, .destination = 201 }, audit.last.?);
}

test "UI close suppresses delivery and lost acknowledgment pins the protected slot" {
    var audit: mock.Audit = .{};
    var service = mock.Service.init(17, &audit);
    var origins: Adapter = .{ .service = &service };
    const old = try origins.register(0, window_id, receiver);
    try service.stage(101);
    try origins.prepare(old, old.claim(1), 101, 201);
    try std.testing.expect(origins.closeUi(old));
    try std.testing.expect(!origins.acknowledge(old.ack()));
    try std.testing.expectError(error.InvalidOrigin, origins.prepare(old, old.claim(2), 102, 202));
    // A commit accepted before the compositor fenced the route precedes retire.
    service.process(.{ .commit = old.claim(1) });
    try std.testing.expectEqual(mock.Receipt.unknown, origins.receipt(old, old.claim(1)));
    try std.testing.expect(origins.orderedRetire(old));
    try std.testing.expectError(error.OriginBusy, origins.register(0, window_id + 1, receiver));
    var pair: [2]c_int = undefined;
    rediwm_transport_probe_open(&pair);
    defer _ = std.c.close(pair[0]);
    defer _ = std.c.close(pair[1]);
    var wrong_window = old.ack();
    wrong_window.window_id += 1;
    try std.testing.expect(!origins.acknowledge(try transmitAck(&pair, wrong_window)));
    try std.testing.expect(origins.acknowledge(try transmitAck(&pair, old.ack())));
    const replacement = try origins.register(0, window_id + 1, receiver);
    try std.testing.expect(replacement.origin.generation > old.origin.generation);
    try std.testing.expect(!origins.closeUi(old));
    try std.testing.expectEqual(mock.Receipt.unknown, origins.receipt(replacement, old.claim(1)));

    try service.stage(102);
    try origins.prepare(replacement, replacement.claim(2), 102, 202);
    try std.testing.expect(origins.closeUi(replacement));
    try std.testing.expect(origins.orderedRetire(replacement));
    service.process(.{ .commit = replacement.claim(2) });
    try std.testing.expect(!origins.acknowledge(try transmitAck(&pair, old.ack())));
    try std.testing.expectError(error.OriginBusy, origins.register(0, window_id + 2, receiver));
    try std.testing.expect(origins.acknowledge(try transmitAck(&pair, replacement.ack())));
    try std.testing.expectEqual(@as(usize, 1), audit.publications);
    try std.testing.expectEqual(@as(usize, 1), audit.unpublished_releases);
    try std.testing.expect(service.retireJob(old.claim(1)));
}

test "epoch teardown resolves missing retirement and acknowledgment without replay" {
    var audit: mock.Audit = .{};
    var service = mock.Service.init(17, &audit);
    var origins: Adapter = .{ .service = &service };
    const old = try origins.register(0, window_id, receiver);
    const pending = try origins.register(1, window_id + 1, receiver);
    try service.stage(101);
    try origins.prepare(old, old.claim(1), 101, 201);
    service.process(.{ .commit = old.claim(1) });
    try service.stage(102);
    try origins.prepare(pending, pending.claim(2), 102, 202);
    try std.testing.expect(origins.closeUi(old));
    try std.testing.expect(origins.orderedRetire(old));
    try std.testing.expect(origins.closeUi(pending));
    origins.closeEpoch();
    service.process(.{ .commit = pending.claim(2) });
    try std.testing.expectError(error.InvalidOrigin, origins.register(0, window_id + 2, receiver));
    try std.testing.expectEqual(mock.Receipt.unknown, origins.receipt(pending, pending.claim(2)));
    try std.testing.expectEqual(@as(usize, 1), audit.unpublished_releases);
    try std.testing.expectEqual(@as(usize, 1), audit.publications);
    try std.testing.expect(service.retireJob(old.claim(1)));

    var restarted = mock.Service.init(18, &audit);
    var fresh: Adapter = .{ .service = &restarted };
    const replacement = try fresh.register(0, window_id, receiver);
    try std.testing.expectEqual(old.origin, replacement.origin);
    try std.testing.expect(!fresh.acknowledge(old.ack()));
    try std.testing.expect(!fresh.orderedRetire(old));
    try std.testing.expectError(error.InvalidOrigin, fresh.prepare(old, old.claim(1), 101, 201));
    restarted.process(.{ .commit = old.claim(1) });
    try std.testing.expectEqual(@as(usize, 1), audit.publications);
}
