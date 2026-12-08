//! Model of the authenticated route handoff, after association is established.
//! Handles and Wayland identities are synthetic. No Files or FS code is invoked.
const std = @import("std");
const mock = @import("file_transfer_admission_mock.zig");

const Receiver = struct { endpoint: u64, surface: u32, device: u32, offer: u32 };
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
};

const Lease = struct { route: Route, state: enum { open, closing, awaiting_ack } = .open };

const Adapter = struct {
    service: *mock.Service,
    leases: [mock.origin_capacity]?Lease = @splat(null),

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

    fn acknowledge(self: *Adapter, route: Route) bool {
        const lease = self.find(route) orelse return false;
        if (lease.state != .awaiting_ack) return false;
        self.leases[route.origin.slot] = null;
        return true;
    }

    fn closeEpoch(self: *Adapter) void {
        self.service.closeEpoch();
        self.leases = @splat(null);
    }
};

const receiver: Receiver = .{ .endpoint = 27, .surface = 12, .device = 14, .offer = 16 };
const window_id = 19;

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
    try std.testing.expect(!origins.acknowledge(old));
    try std.testing.expectError(error.InvalidOrigin, origins.prepare(old, old.claim(2), 102, 202));
    // A commit accepted before the compositor fenced the route precedes retire.
    service.process(.{ .commit = old.claim(1) });
    try std.testing.expectEqual(mock.Receipt.unknown, origins.receipt(old, old.claim(1)));
    try std.testing.expect(origins.orderedRetire(old));
    try std.testing.expectError(error.OriginBusy, origins.register(0, window_id + 1, receiver));
    try std.testing.expect(origins.acknowledge(old));
    const replacement = try origins.register(0, window_id + 1, receiver);
    try std.testing.expect(replacement.origin.generation > old.origin.generation);
    try std.testing.expect(!origins.closeUi(old));
    try std.testing.expectEqual(mock.Receipt.unknown, origins.receipt(replacement, old.claim(1)));

    try service.stage(102);
    try origins.prepare(replacement, replacement.claim(2), 102, 202);
    try std.testing.expect(origins.closeUi(replacement));
    try std.testing.expect(origins.orderedRetire(replacement));
    service.process(.{ .commit = replacement.claim(2) });
    try std.testing.expect(!origins.acknowledge(old));
    try std.testing.expectError(error.OriginBusy, origins.register(0, window_id + 2, receiver));
    try std.testing.expect(origins.acknowledge(replacement));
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
    try std.testing.expect(!fresh.acknowledge(old));
    try std.testing.expect(!fresh.orderedRetire(old));
    try std.testing.expectError(error.InvalidOrigin, fresh.prepare(old, old.claim(1), 101, 201));
    restarted.process(.{ .commit = old.claim(1) });
    try std.testing.expectEqual(@as(usize, 1), audit.publications);
}
