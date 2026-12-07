//! Compositor-side state for protected drag sessions. Keys come from verified
//! compositor objects. Evidence is an opaque Files service reference.
const std = @import("std");

pub const Id = enum(u64) { _ };
pub const Endpoint = enum(u64) { _ };
pub const Source = enum(u64) { _ };
pub const Seat = enum(u64) { _ };
pub const Drag = enum(u64) { _ };
pub const Surface = enum(u64) { _ };
pub const Device = enum(u64) { _ };
pub const Offer = enum(u64) { _ };
pub const Evidence = enum(u64) { _ };
pub const Action = enum { copy, move };

pub const Receiver = union(enum) {
    wayland: struct { endpoint: Endpoint, surface: Surface, device: Device, offer: Offer },
    embedded: Endpoint,
};

pub const Loss = union(enum) {
    source: Source,
    endpoint: Endpoint,
    receiver: Receiver,
    seat: Seat,
    drag: struct { seat: Seat, drag: Drag },

    fn affectsReceiver(self: Loss, receiver: Receiver) bool {
        return switch (self) {
            .receiver => |lost| std.meta.eql(lost, receiver),
            .endpoint => |lost| lost == switch (receiver) {
                .wayland => |wayland| wayland.endpoint,
                .embedded => |embedded| embedded,
            },
            else => false,
        };
    }
};

pub const Binding = struct { receiver: Receiver, action: Action };
pub const Claim = struct { evidence: Evidence, action: Action };
const ActiveDrag = struct { seat: Seat, drag: Drag, receiver: ?Receiver = null };
const FrozenDrop = struct { seat: Seat, binding: Binding };
const Phase = union(enum) {
    prepared,
    dragging: ActiveDrag,
    dropped: FrozenDrop,
    redeeming: FrozenDrop,
    committed,
    revoked,
    expired,

    fn pending(self: Phase) bool {
        return switch (self) {
            .prepared, .dragging, .dropped, .redeeming => true,
            .committed, .revoked, .expired => false,
        };
    }
};

const Session = struct {
    id: Id,
    endpoint: Endpoint,
    source: Source,
    evidence: Evidence,
    deadline_ms: u64,
    phase: Phase = .prepared,

    fn expire(self: *Session, now_ms: u64) void {
        if (self.phase.pending() and now_ms >= self.deadline_ms) self.phase = .expired;
    }

    fn invalidate(self: *Session, loss: Loss) void {
        if (!self.phase.pending()) return;
        const lost_source = switch (loss) {
            .source => |source| source == self.source,
            .endpoint => |endpoint| endpoint == self.endpoint,
            else => false,
        };
        if (lost_source) {
            self.phase = .revoked;
            return;
        }
        switch (self.phase) {
            .dragging => |*active| {
                const lost_drag = switch (loss) {
                    .seat => |seat| seat == active.seat,
                    .drag => |drag| drag.seat == active.seat and drag.drag == active.drag,
                    else => false,
                };
                if (lost_drag) {
                    self.phase = .revoked;
                } else if (active.receiver) |receiver| {
                    if (loss.affectsReceiver(receiver)) active.receiver = null;
                }
            },
            .dropped, .redeeming => |frozen| {
                const lost_seat = loss == .seat and loss.seat == frozen.seat;
                if (lost_seat or loss.affectsReceiver(frozen.binding.receiver)) self.phase = .revoked;
            },
            else => {},
        }
    }

    fn activeDrag(self: *Session, seat: Seat, drag: Drag) !*ActiveDrag {
        switch (self.phase) {
            .dragging => |*active| {
                if (active.seat != seat or active.drag != drag) return error.WrongDrag;
                return active;
            },
            else => return error.WrongPhase,
        }
    }
};

pub const Slot = struct { session: ?Session = null };

pub const Registry = struct {
    slots: []Slot,
    generation: u64 = 0,

    /// Initialize once per authority epoch. The caller keeps storage alive.
    pub fn init(slots: []Slot) Registry {
        @memset(slots, .{});
        return .{ .slots = slots };
    }

    fn find(self: *Registry, id: Id) ?*Session {
        for (self.slots) |*slot| {
            if (slot.session) |*session| {
                if (session.id == id) return session;
            }
        }
        return null;
    }

    fn pendingSession(self: *Registry, id: Id, now_ms: u64) !*Session {
        const session = self.find(id) orelse return error.UnknownSession;
        session.expire(now_ms);
        return switch (session.phase) {
            .expired => error.Expired,
            .revoked => error.Revoked,
            else => session,
        };
    }

    pub fn prepare(self: *Registry, endpoint: Endpoint, source: Source, evidence: Evidence, deadline_ms: u64, now_ms: u64) !Id {
        if (now_ms >= deadline_ms) return error.Expired;
        var available: ?*Slot = null;
        for (self.slots) |*slot| {
            if (slot.session) |*session| {
                session.expire(now_ms);
                if (session.source == source and session.phase.pending()) return error.SourceBusy;
            } else if (available == null) {
                available = slot;
            }
        }
        const slot = available orelse return error.RegistryFull;
        self.generation = std.math.add(u64, self.generation, 1) catch return error.GenerationExhausted;
        const id: Id = @fromBackingInt(@intCast(self.generation));
        slot.session = .{ .id = id, .endpoint = endpoint, .source = source, .evidence = evidence, .deadline_ms = deadline_ms };
        return id;
    }

    pub fn start(self: *Registry, id: Id, endpoint: Endpoint, source: Source, seat: Seat, drag: Drag, now_ms: u64) !void {
        const session = try self.pendingSession(id, now_ms);
        if (session.phase != .prepared) return error.WrongPhase;
        if (session.endpoint != endpoint or session.source != source) return error.WrongSource;
        for (self.slots) |*slot| {
            if (slot.session) |*other| {
                other.expire(now_ms);
                if (other.phase == .dragging and other.phase.dragging.seat == seat) return error.SeatBusy;
            }
        }
        session.phase = .{ .dragging = .{ .seat = seat, .drag = drag } };
    }

    pub fn setFocus(self: *Registry, id: Id, seat: Seat, drag: Drag, receiver: ?Receiver, now_ms: u64) !void {
        const session = try self.pendingSession(id, now_ms);
        const active = try session.activeDrag(seat, drag);
        active.receiver = receiver;
    }

    /// Call with the accepted core offer and action observed at the drop.
    pub fn drop(self: *Registry, id: Id, seat: Seat, drag: Drag, binding: Binding, now_ms: u64) !void {
        const session = try self.pendingSession(id, now_ms);
        const active = try session.activeDrag(seat, drag);
        const receiver = active.receiver orelse return error.WrongReceiver;
        if (!std.meta.eql(receiver, binding.receiver)) return error.WrongReceiver;
        session.phase = .{ .dropped = .{ .seat = seat, .binding = binding } };
    }

    pub fn beginRedeem(self: *Registry, id: Id, binding: Binding, now_ms: u64) !Claim {
        const session = try self.pendingSession(id, now_ms);
        const dropped = switch (session.phase) {
            .dropped => |value| value,
            else => return error.WrongPhase,
        };
        if (!std.meta.eql(dropped.binding, binding)) return error.WrongBinding;
        session.phase = .{ .redeeming = dropped };
        return .{ .evidence = session.evidence, .action = dropped.binding.action };
    }

    /// Record the authority decision at the approved admission boundary.
    /// This state transition alone neither queues a job nor authorizes I/O.
    pub fn commit(self: *Registry, id: Id, now_ms: u64) !void {
        const session = try self.pendingSession(id, now_ms);
        if (session.phase != .redeeming) return error.WrongPhase;
        session.phase = .committed;
    }

    /// Normal drag destruction after drop does not invalidate its frozen grant.
    pub fn invalidate(self: *Registry, loss: Loss) void {
        for (self.slots) |*slot| {
            if (slot.session) |*session| session.invalidate(loss);
        }
    }

    pub fn revoke(self: *Registry, id: Id) void {
        const session = self.find(id) orelse return;
        if (session.phase.pending()) session.phase = .revoked;
    }

    pub fn expire(self: *Registry, now_ms: u64) void {
        for (self.slots) |*slot| {
            if (slot.session) |*session| session.expire(now_ms);
        }
    }

    /// Release the entry after the caller has retired its associated resources.
    pub fn retire(self: *Registry, id: Id) bool {
        for (self.slots) |*slot| {
            if (slot.session) |*session| {
                if (session.id != id) continue;
                if (session.phase.pending()) return false;
                slot.session = null;
                return true;
            }
        }
        return false;
    }
};

const source_endpoint: Endpoint = @fromBackingInt(@intCast(1));
const test_source: Source = @fromBackingInt(@intCast(2));
const test_evidence: Evidence = @fromBackingInt(@intCast(3));
const test_seat: Seat = @fromBackingInt(@intCast(4));
const test_drag: Drag = @fromBackingInt(@intCast(5));
const test_receiver: Receiver = .{ .wayland = .{
    .endpoint = @fromBackingInt(@intCast(6)),
    .surface = @fromBackingInt(@intCast(7)),
    .device = @fromBackingInt(@intCast(8)),
    .offer = @fromBackingInt(@intCast(9)),
} };
const drop_binding: Binding = .{ .receiver = test_receiver, .action = .copy };

test "only the frozen offer and action can redeem once" {
    var slots: [1]Slot = undefined;
    var registry = Registry.init(&slots);
    const id = try registry.prepare(source_endpoint, test_source, test_evidence, 50, 10);
    try registry.start(id, source_endpoint, test_source, test_seat, test_drag, 11);
    try registry.setFocus(id, test_seat, test_drag, test_receiver, 12);
    try registry.setFocus(id, test_seat, test_drag, null, 13);
    try std.testing.expectError(error.WrongReceiver, registry.drop(id, test_seat, test_drag, drop_binding, 14));
    try registry.setFocus(id, test_seat, test_drag, test_receiver, 15);
    try registry.drop(id, test_seat, test_drag, drop_binding, 16);
    try std.testing.expectError(error.WrongPhase, registry.setFocus(id, test_seat, test_drag, null, 17));

    var sibling = drop_binding;
    sibling.receiver.wayland.offer = @fromBackingInt(@intCast(10));
    try std.testing.expectError(error.WrongBinding, registry.beginRedeem(id, sibling, 18));
    var wrong_surface = drop_binding;
    wrong_surface.receiver.wayland.surface = @fromBackingInt(@intCast(10));
    try std.testing.expectError(error.WrongBinding, registry.beginRedeem(id, wrong_surface, 18));
    var wrong_action = drop_binding;
    wrong_action.action = .move;
    try std.testing.expectError(error.WrongBinding, registry.beginRedeem(id, wrong_action, 19));

    try std.testing.expectEqual(Claim{ .evidence = test_evidence, .action = .copy }, try registry.beginRedeem(id, drop_binding, 20));
    try std.testing.expectError(error.WrongPhase, registry.beginRedeem(id, drop_binding, 21));
    try registry.commit(id, 22);
    registry.revoke(id);
    try std.testing.expectError(error.WrongPhase, registry.commit(id, 23));
    try std.testing.expect(registry.retire(id));
}

test "revocation, deadline and slot reuse exclude stale authority" {
    var slots: [1]Slot = undefined;
    var registry = Registry.init(&slots);
    const first = try registry.prepare(source_endpoint, test_source, test_evidence, 50, 10);
    try std.testing.expectError(error.SourceBusy, registry.prepare(source_endpoint, test_source, test_evidence, 50, 11));
    try std.testing.expect(!registry.retire(first));
    registry.revoke(first);
    try std.testing.expectError(error.Revoked, registry.commit(first, 12));
    try std.testing.expectError(error.RegistryFull, registry.prepare(source_endpoint, test_source, test_evidence, 50, 13));
    try std.testing.expect(registry.retire(first));

    const reused = try registry.prepare(source_endpoint, test_source, test_evidence, 50, 14);
    try std.testing.expect(first != reused);
    try std.testing.expectError(error.UnknownSession, registry.commit(first, 15));
    registry.expire(50);
    try std.testing.expectError(error.Expired, registry.start(reused, source_endpoint, test_source, test_seat, test_drag, 50));
    try std.testing.expect(registry.retire(reused));
}

test "receiver loss clears focus or revokes only the exact drop" {
    var slots: [1]Slot = undefined;
    var registry = Registry.init(&slots);
    const id = try registry.prepare(source_endpoint, test_source, test_evidence, 50, 10);
    try registry.start(id, source_endpoint, test_source, test_seat, test_drag, 11);
    try registry.setFocus(id, test_seat, test_drag, test_receiver, 12);
    registry.invalidate(.{ .receiver = test_receiver });
    try std.testing.expectError(error.WrongReceiver, registry.drop(id, test_seat, test_drag, drop_binding, 13));

    try registry.setFocus(id, test_seat, test_drag, test_receiver, 14);
    var sibling = test_receiver;
    sibling.wayland.offer = @fromBackingInt(@as(u64, 10));
    registry.invalidate(.{ .receiver = sibling });
    try registry.drop(id, test_seat, test_drag, drop_binding, 15);
    registry.invalidate(.{ .drag = .{ .seat = test_seat, .drag = test_drag } });

    _ = try registry.beginRedeem(id, drop_binding, 16);
    registry.invalidate(.{ .receiver = sibling });
    try std.testing.expect(!registry.retire(id));
    registry.invalidate(.{ .receiver = test_receiver });
    try std.testing.expectError(error.Revoked, registry.commit(id, 17));
}

test "loss of a bound seat or endpoint revokes a pending redemption" {
    const losses = [_]Loss{
        .{ .seat = test_seat },
        .{ .source = test_source },
        .{ .endpoint = source_endpoint },
        .{ .endpoint = test_receiver.wayland.endpoint },
    };
    for (losses) |loss| {
        var slots: [1]Slot = undefined;
        var registry = Registry.init(&slots);
        const id = try registry.prepare(source_endpoint, test_source, test_evidence, 50, 10);
        try registry.start(id, source_endpoint, test_source, test_seat, test_drag, 11);
        try registry.setFocus(id, test_seat, test_drag, test_receiver, 12);
        try registry.drop(id, test_seat, test_drag, drop_binding, 13);
        _ = try registry.beginRedeem(id, drop_binding, 14);
        registry.invalidate(loss);
        try std.testing.expectError(error.Revoked, registry.commit(id, 15));
        try std.testing.expect(registry.retire(id));
    }
}

test "seat teardown only revokes grants on that seat" {
    var slots: [2]Slot = undefined;
    var registry = Registry.init(&slots);
    const other_seat: Seat = @fromBackingInt(@as(u64, 24));
    const other_drag: Drag = @fromBackingInt(@as(u64, 25));
    const other_source: Source = @fromBackingInt(@as(u64, 26));
    const other_binding: Binding = .{ .receiver = .{ .embedded = @fromBackingInt(@as(u64, 27)) }, .action = .move };
    const first = try registry.prepare(source_endpoint, test_source, test_evidence, 50, 10);
    const second = try registry.prepare(source_endpoint, other_source, test_evidence, 50, 10);
    try registry.start(first, source_endpoint, test_source, test_seat, test_drag, 11);
    try std.testing.expectError(error.SeatBusy, registry.start(second, source_endpoint, other_source, test_seat, other_drag, 11));
    try registry.start(second, source_endpoint, other_source, other_seat, other_drag, 11);
    try registry.setFocus(first, test_seat, test_drag, test_receiver, 12);
    try registry.setFocus(second, other_seat, other_drag, other_binding.receiver, 12);
    try registry.drop(first, test_seat, test_drag, drop_binding, 13);
    try registry.drop(second, other_seat, other_drag, other_binding, 13);
    _ = try registry.beginRedeem(first, drop_binding, 14);
    _ = try registry.beginRedeem(second, other_binding, 14);

    registry.invalidate(.{ .seat = test_seat });
    try std.testing.expectError(error.Revoked, registry.commit(first, 15));
    try registry.commit(second, 15);
    try std.testing.expect(registry.retire(first));
    try std.testing.expect(registry.retire(second));
}

test "redemption has no authority at the deadline" {
    var slots: [1]Slot = undefined;
    var registry = Registry.init(&slots);
    const id = try registry.prepare(source_endpoint, test_source, test_evidence, 50, 10);
    try registry.start(id, source_endpoint, test_source, test_seat, test_drag, 11);
    try registry.setFocus(id, test_seat, test_drag, test_receiver, 12);
    try registry.drop(id, test_seat, test_drag, drop_binding, 13);
    _ = try registry.beginRedeem(id, drop_binding, 49);
    try std.testing.expectError(error.Expired, registry.commit(id, 50));
    try std.testing.expect(registry.retire(id));
}
