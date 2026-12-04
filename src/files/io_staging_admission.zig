//! Admission-side staging state. All calls must be serialized by the
//! Service mutex once integrated. No filesystem operations here.
//! Resource IDs are ledger generations, never reused within a Service.
//! This module does not yet classify paths or participate in admission.
const std = @import("std");

pub const ResourceId = u64;
pub const JobId = u64;
pub const State = enum { open, disposal_requested, sealed, retired };

const Entry = struct {
    root: []u8,
    state: State = .open,
};
const Reservation = struct {
    resource: ResourceId,
    job: JobId,
};

pub const Registry = struct {
    allocator: std.mem.Allocator,
    entries: std.AutoHashMapUnmanaged(ResourceId, Entry) = .{},
    reservations: std.ArrayList(Reservation) = .empty,
    // Explicit bounds for the prototype; never evict an identity to make room.
    identity_limit: usize = 4096,
    reservation_limit: usize = 16384,

    pub fn init(allocator: std.mem.Allocator) Registry {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Registry) void {
        var it = self.entries.valueIterator();
        while (it.next()) |entry| self.allocator.free(entry.root);
        self.entries.deinit(self.allocator);
        self.reservations.deinit(self.allocator);
    }

    /// Retired entries deliberately retain identity in this prototype.
    /// Integration requires a bounded, fail-closed retirement policy.
    pub fn publish(self: *Registry, id: ResourceId, root: []const u8) !void {
        if (id == 0 or root.len == 0 or root[0] != '/') return error.InvalidIdentity;
        if (self.entries.contains(id)) return error.DuplicateIdentity;
        var it = self.entries.valueIterator();
        while (it.next()) |entry| {
            if (std.mem.eql(u8, entry.root, root)) return error.DuplicateRoot;
        }
        if (self.entries.count() >= self.identity_limit) return error.IdentityCapacity;
        const owned = try self.allocator.dupe(u8, root);
        errdefer self.allocator.free(owned);
        try self.entries.put(self.allocator, id, .{ .root = owned });
    }

    pub fn state(self: *const Registry, id: ResourceId) ?State {
        return if (self.entries.get(id)) |entry| entry.state else null;
    }

    /// All-or-nothing reservation of explicit identities. Duplicate IDs in
    /// a request count once. No allocation occurs after capacity is secured.
    pub fn reserve(self: *Registry, job: JobId, ids: []const ResourceId) !void {
        if (job == 0) return error.InvalidJob;
        for (self.reservations.items) |item| {
            if (item.job == job) return error.JobAlreadyReserved;
        }
        for (ids) |id| {
            if ((self.state(id) orelse return error.UnknownIdentity) != .open)
                return error.StagingUnavailable;
        }
        var unique: usize = 0;
        for (ids, 0..) |id, index| {
            if (std.mem.indexOfScalar(ResourceId, ids[0..index], id) == null) unique += 1;
        }
        if (unique > self.reservation_limit -| self.reservations.items.len)
            return error.ReservationCapacity;
        try self.reservations.ensureUnusedCapacity(self.allocator, unique);
        for (ids, 0..) |id, index| {
            if (std.mem.indexOfScalar(ResourceId, ids[0..index], id) != null) continue;
            self.reservations.appendAssumeCapacity(.{ .resource = id, .job = job });
        }
    }

    pub fn hasReservations(self: *const Registry, id: ResourceId) bool {
        for (self.reservations.items) |item| {
            if (item.resource == id) return true;
        }
        return false;
    }

    /// Caller must first acquire coordinator holds or establish that no
    /// consumer can run. Allocation-free, including rollback.
    pub fn releaseJob(self: *Registry, job: JobId) void {
        var i: usize = 0;
        while (i < self.reservations.items.len) {
            if (self.reservations.items[i].job == job) {
                _ = self.reservations.swapRemove(i);
            } else {
                i += 1;
            }
        }
    }

    pub fn requestDisposal(self: *Registry, id: ResourceId) !void {
        const entry = self.entries.getPtr(id) orelse return error.UnknownIdentity;
        if (entry.state == .open) entry.state = .disposal_requested;
    }

    /// Caller (coordinator) must establish absence of ledger holds before
    /// calling, while maintaining exclusive ledger mutation ownership.
    pub fn trySeal(self: *Registry, id: ResourceId) !bool {
        const entry = self.entries.getPtr(id) orelse return error.UnknownIdentity;
        if (entry.state == .sealed) return true;
        if (entry.state != .disposal_requested) return error.InvalidState;
        if (self.hasReservations(id)) return false;
        entry.state = .sealed;
        return true;
    }

    /// Only after authoritative cleanup completion.
    pub fn retire(self: *Registry, id: ResourceId) !void {
        const entry = self.entries.getPtr(id) orelse return error.UnknownIdentity;
        if (entry.state == .retired) return;
        if (entry.state != .sealed) return error.InvalidState;
        entry.state = .retired;
    }
};

test "admission wins until every independent reservation is released" {
    var registry = Registry.init(std.testing.allocator);
    defer registry.deinit();
    try registry.publish(1, "/tmp/staging-a");
    try registry.reserve(10, &.{ 1, 1 });
    try registry.reserve(11, &.{1});
    try std.testing.expectEqual(@as(usize, 2), registry.reservations.items.len);
    try registry.requestDisposal(1);
    try registry.requestDisposal(1);
    try std.testing.expectError(error.StagingUnavailable, registry.reserve(12, &.{1}));
    try std.testing.expect(!try registry.trySeal(1));
    registry.releaseJob(11);
    try std.testing.expect(!try registry.trySeal(1));
    registry.releaseJob(10);
    try std.testing.expect(try registry.trySeal(1));
    try registry.retire(1);
    try std.testing.expectError(error.StagingUnavailable, registry.reserve(12, &.{1}));
    try std.testing.expectError(error.DuplicateIdentity, registry.publish(1, "/tmp/other"));
    try std.testing.expectError(error.DuplicateRoot, registry.publish(2, "/tmp/staging-a"));
}

test "multi-resource reservation rejects atomically" {
    var registry = Registry.init(std.testing.allocator);
    defer registry.deinit();
    try registry.publish(1, "/tmp/a");
    try registry.publish(2, "/tmp/b");
    try registry.requestDisposal(2);
    try std.testing.expect(try registry.trySeal(2));
    try std.testing.expectError(error.StagingUnavailable, registry.reserve(10, &.{ 1, 2 }));
    try std.testing.expectError(error.UnknownIdentity, registry.reserve(10, &.{ 1, 3 }));
    try std.testing.expect(!registry.hasReservations(1));
    try registry.reserve(10, &.{1});
    try std.testing.expectError(error.JobAlreadyReserved, registry.reserve(10, &.{1}));
    registry.releaseJob(10);
    try std.testing.expect(!registry.hasReservations(1));
}

test "cleanup cannot skip disposal or sealing" {
    var registry = Registry.init(std.testing.allocator);
    defer registry.deinit();
    try registry.publish(1, "/tmp/a");
    try std.testing.expectError(error.InvalidState, registry.trySeal(1));
    try std.testing.expectError(error.InvalidState, registry.retire(1));
    try registry.requestDisposal(1);
    try std.testing.expectError(error.InvalidState, registry.retire(1));
    try std.testing.expect(try registry.trySeal(1));
    try std.testing.expect(try registry.trySeal(1));
    try registry.retire(1);
    try registry.retire(1);
    try std.testing.expectEqual(State.retired, registry.state(1).?);
}

test "capacity exhaustion never evicts retired identities or partially reserves" {
    var registry = Registry.init(std.testing.allocator);
    defer registry.deinit();
    registry.identity_limit = 2;
    registry.reservation_limit = 1;
    try registry.publish(1, "/tmp/a");
    try registry.publish(2, "/tmp/b");
    try std.testing.expectError(error.ReservationCapacity, registry.reserve(10, &.{ 1, 2 }));
    try std.testing.expect(!registry.hasReservations(1));
    try std.testing.expect(!registry.hasReservations(2));
    try registry.reserve(10, &.{ 1, 1 });
    try std.testing.expectError(error.ReservationCapacity, registry.reserve(11, &.{2}));
    registry.releaseJob(10);
    try registry.requestDisposal(1);
    try std.testing.expect(try registry.trySeal(1));
    try registry.retire(1);
    try std.testing.expectError(error.IdentityCapacity, registry.publish(3, "/tmp/c"));
    try std.testing.expectError(error.StagingUnavailable, registry.reserve(11, &.{1}));
    try registry.reserve(11, &.{2});
    registry.releaseJob(11);
}

fn allocationFailureScenario(allocator: std.mem.Allocator) !void {
    var registry = Registry.init(allocator);
    defer registry.deinit();
    try registry.publish(1, "/tmp/a");
    try registry.publish(2, "/tmp/b");
    registry.reserve(10, &.{ 1, 2 }) catch |err| {
        try std.testing.expect(!registry.hasReservations(1));
        try std.testing.expect(!registry.hasReservations(2));
        return err;
    };
    registry.releaseJob(10);
    try std.testing.expect(!registry.hasReservations(1));
    try std.testing.expect(!registry.hasReservations(2));
}

test "publication and multi-resource reservation survive every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationFailureScenario, .{});
}

test "release disposal sealing and retirement require no allocation" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var registry = Registry.init(failing.allocator());
    defer registry.deinit();
    try registry.publish(1, "/tmp/a");
    try registry.reserve(10, &.{1});
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try registry.requestDisposal(1);
    try std.testing.expect(!try registry.trySeal(1));
    registry.releaseJob(10);
    try std.testing.expect(try registry.trySeal(1));
    try registry.retire(1);
}
