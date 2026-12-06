//! Admission-side staging state. All calls must be serialized by the
//! Service mutex once integrated. No filesystem operations here.
//! Resource IDs are ledger generations, never reused within a Service.
const std = @import("std");

pub const ResourceId = u64;
pub const JobId = u64;
pub const State = enum { creating, open, disposal_requested, sealed };
pub const ObjectIdentity = struct { device: u64, inode: u64 };

const Entry = struct {
    root: []u8,
    identity: ?ObjectIdentity = null,
    state: State = .creating,
    reservations: usize = 0,
};

const JobReservation = struct {
    ids: []ResourceId,
    dispatched: bool = false,
    cancelled: bool = false,
};

pub const Registry = struct {
    allocator: std.mem.Allocator,
    entries: std.AutoHashMapUnmanaged(ResourceId, Entry) = .{},
    roots: std.StringHashMapUnmanaged(void) = .empty,
    objects: std.AutoHashMapUnmanaged(ObjectIdentity, ResourceId) = .empty,
    jobs: std.AutoHashMapUnmanaged(JobId, JobReservation) = .empty,
    reservation_count: usize = 0,
    last_registered: ResourceId = 0,
    identity_limit: usize = 4096,
    reservation_limit: usize = 16384,

    pub fn init(allocator: std.mem.Allocator) Registry {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Registry) void {
        self.roots.deinit(self.allocator);
        self.objects.deinit(self.allocator);
        var it = self.entries.valueIterator();
        while (it.next()) |entry| self.allocator.free(entry.root);
        self.entries.deinit(self.allocator);
        var jobs = self.jobs.valueIterator();
        while (jobs.next()) |job| self.allocator.free(job.ids);
        self.jobs.deinit(self.allocator);
    }

    /// Register in ledger allocation order, before any worker can expose the
    /// path. Workers can finish and publish in any order.
    pub fn register(self: *Registry, id: ResourceId, root: []const u8) !void {
        if (id == 0 or root.len == 0 or root[0] != '/') return error.InvalidIdentity;
        if (id <= self.last_registered) return error.DuplicateIdentity;
        if (self.roots.contains(root)) return error.DuplicateRoot;
        if (self.entries.count() >= self.identity_limit) return error.IdentityCapacity;
        const owned = try self.allocator.dupe(u8, root);
        errdefer self.allocator.free(owned);
        try self.entries.ensureUnusedCapacity(self.allocator, 1);
        try self.roots.ensureUnusedCapacity(self.allocator, 1);
        self.entries.putAssumeCapacity(id, .{ .root = owned });
        self.roots.putAssumeCapacity(owned, {});
        self.last_registered = id;
    }

    /// The coordinator must retain a descriptor pinning the observed object
    /// until the associated cleanup obligation is resolved.
    pub fn publish(self: *Registry, id: ResourceId, identity: ObjectIdentity) !void {
        const entry = self.entries.getPtr(id) orelse return error.UnknownIdentity;
        if (entry.state != .creating) return error.InvalidState;
        if (self.objects.contains(identity)) return error.DuplicateObject;
        try self.objects.put(self.allocator, identity, id);
        entry.identity = identity;
        entry.state = .open;
    }

    pub fn validate(self: *const Registry, id: ResourceId, root: []const u8, identity: ObjectIdentity) !void {
        const entry = self.entries.get(id) orelse return error.UnknownIdentity;
        if (entry.state != .open) return error.StagingUnavailable;
        if (!std.mem.eql(u8, entry.root, root) or self.objects.get(identity) != id)
            return error.StagingIdentityChanged;
    }

    pub fn idForObject(self: *const Registry, identity: ObjectIdentity) ?ResourceId {
        return self.objects.get(identity);
    }

    pub fn state(self: *const Registry, id: ResourceId) ?State {
        return if (self.entries.get(id)) |entry| entry.state else null;
    }

    /// All-or-nothing reservation of explicit identities. Duplicate IDs in
    /// a request count once. No allocation occurs after capacity is secured.
    pub fn reserve(self: *Registry, job: JobId, ids: []const ResourceId) !void {
        if (job == 0) return error.InvalidJob;
        if (self.jobs.contains(job)) return error.JobAlreadyReserved;
        if (ids.len == 0) return;
        var unique: std.AutoArrayHashMapUnmanaged(ResourceId, void) = .empty;
        defer unique.deinit(self.allocator);
        for (ids) |id| {
            if ((self.state(id) orelse return error.UnknownIdentity) != .open)
                return error.StagingUnavailable;
            try unique.put(self.allocator, id, {});
            if (unique.count() > self.reservation_limit -| self.reservation_count)
                return error.ReservationCapacity;
        }
        try self.jobs.ensureUnusedCapacity(self.allocator, 1);
        const held = try self.allocator.dupe(ResourceId, unique.keys());
        for (held) |id| self.entries.getPtr(id).?.reservations += 1;
        self.reservation_count += held.len;
        self.jobs.putAssumeCapacity(job, .{ .ids = held });
    }

    pub fn hasReservations(self: *const Registry, id: ResourceId) bool {
        const entry = self.entries.get(id) orelse return false;
        return entry.reservations != 0;
    }

    /// The queue's reservations become coordinator-owned holds in place.
    /// No change to the resource counts and no opportunity for cleanup.
    pub fn adoptJob(self: *Registry, job: JobId) bool {
        const reservation = self.jobs.getPtr(job) orelse return false;
        std.debug.assert(!reservation.dispatched);
        reservation.dispatched = true;
        return reservation.cancelled;
    }

    pub fn cancelQueuedJob(self: *Registry, job: JobId) bool {
        const reservation = self.jobs.getPtr(job) orelse return false;
        if (reservation.dispatched) return false;
        reservation.cancelled = true;
        return true;
    }

    /// Caller has established that no consumer can still access the source.
    /// Allocation-free, including rollback of a job that never dispatched.
    pub fn releaseJob(self: *Registry, job: JobId) void {
        const held = (self.jobs.fetchRemove(job) orelse return).value.ids;
        for (held) |id| self.entries.getPtr(id).?.reservations -= 1;
        self.reservation_count -= held.len;
        self.allocator.free(held);
    }

    pub fn requestDisposal(self: *Registry, id: ResourceId) !void {
        const entry = self.entries.getPtr(id) orelse return error.UnknownIdentity;
        if (entry.state == .open or entry.state == .creating) entry.state = .disposal_requested;
    }

    /// Caller (coordinator) must establish absence of ledger holds before
    /// calling, while maintaining exclusive ledger mutation ownership.
    pub fn trySeal(self: *Registry, id: ResourceId) !bool {
        const entry = self.entries.getPtr(id) orelse return error.UnknownIdentity;
        if (entry.state == .sealed) return true;
        if (entry.state != .disposal_requested) return error.InvalidState;
        if (entry.reservations != 0) return false;
        entry.state = .sealed;
        return true;
    }

    /// Only after authoritative cleanup completion.
    pub fn retire(self: *Registry, id: ResourceId) !void {
        const entry = self.entries.getPtr(id) orelse return error.UnknownIdentity;
        if (entry.state != .sealed) return error.InvalidState;
        const root = entry.root;
        if (entry.identity) |identity| {
            if (!self.objects.remove(identity)) unreachable;
        }
        if (!self.roots.remove(root)) unreachable;
        if (!self.entries.remove(id)) unreachable;
        self.allocator.free(root);
    }
};

fn registerAndPublish(registry: *Registry, id: ResourceId, root: []const u8) !void {
    try registry.register(id, root);
    try registry.publish(id, .{ .device = 1, .inode = id });
}

test "publish records the directory object and validation refuses copied names" {
    var registry = Registry.init(std.testing.allocator);
    defer registry.deinit();
    const object: ObjectIdentity = .{ .device = 1, .inode = 1 };
    try registerAndPublish(&registry, 1, "/tmp/staging");
    try registry.validate(1, "/tmp/staging", object);
    try std.testing.expectError(error.StagingIdentityChanged, registry.validate(1, "/other/staging", object));
    try std.testing.expectError(error.StagingIdentityChanged, registry.validate(1, "/tmp/staging", .{ .device = 1, .inode = 2 }));
    try registry.register(2, "/tmp/other-staging");
    try std.testing.expectError(error.DuplicateObject, registry.publish(2, object));

    try registry.requestDisposal(1);
    try std.testing.expectError(error.StagingUnavailable, registry.validate(1, "/tmp/staging", object));
    try std.testing.expect(try registry.trySeal(1));
    try std.testing.expectEqual(@as(?ResourceId, 1), registry.idForObject(object));
    try registry.retire(1);
    try std.testing.expectEqual(@as(?ResourceId, null), registry.idForObject(object));
}

test "admission wins until every independent reservation is released" {
    var registry = Registry.init(std.testing.allocator);
    defer registry.deinit();
    try registerAndPublish(&registry, 1, "/tmp/staging-a");
    try registry.reserve(10, &.{ 1, 1 });
    try registry.reserve(11, &.{1});
    try std.testing.expectEqual(@as(usize, 2), registry.reservation_count);
    try registry.requestDisposal(1);
    try registry.requestDisposal(1);
    try std.testing.expectError(error.StagingUnavailable, registry.reserve(12, &.{1}));
    try std.testing.expect(!try registry.trySeal(1));
    registry.releaseJob(11);
    try std.testing.expect(!try registry.trySeal(1));
    try std.testing.expect(registry.cancelQueuedJob(10));
    try std.testing.expect(registry.adoptJob(10));
    try std.testing.expect(!registry.cancelQueuedJob(10));
    try std.testing.expect(!try registry.trySeal(1));
    registry.releaseJob(10);
    try std.testing.expect(try registry.trySeal(1));
    try std.testing.expectError(error.DuplicateRoot, registry.register(2, "/tmp/staging-a"));
    try registry.retire(1);
    try std.testing.expectError(error.UnknownIdentity, registry.reserve(12, &.{1}));
    try std.testing.expectError(error.DuplicateIdentity, registry.register(1, "/tmp/other"));
}

test "multi-resource reservation rejects atomically" {
    var registry = Registry.init(std.testing.allocator);
    defer registry.deinit();
    try registry.register(1, "/tmp/a");
    try registerAndPublish(&registry, 2, "/tmp/b");
    try std.testing.expectError(error.StagingUnavailable, registry.reserve(10, &.{1}));
    try registry.publish(1, .{ .device = 1, .inode = 1 });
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
    try registerAndPublish(&registry, 1, "/tmp/a");
    try std.testing.expectError(error.InvalidState, registry.trySeal(1));
    try std.testing.expectError(error.InvalidState, registry.retire(1));
    try registry.requestDisposal(1);
    try std.testing.expectError(error.InvalidState, registry.retire(1));
    try std.testing.expect(try registry.trySeal(1));
    try std.testing.expect(try registry.trySeal(1));
    try registry.retire(1);
    try std.testing.expectEqual(@as(?State, null), registry.state(1));
}

test "capacity exhaustion never evicts active identities or partially reserves" {
    var registry = Registry.init(std.testing.allocator);
    defer registry.deinit();
    registry.identity_limit = 2;
    registry.reservation_limit = 1;
    try registerAndPublish(&registry, 1, "/tmp/a");
    try registerAndPublish(&registry, 2, "/tmp/b");
    try std.testing.expectError(error.ReservationCapacity, registry.reserve(10, &.{ 1, 2 }));
    try std.testing.expect(!registry.hasReservations(1));
    try std.testing.expect(!registry.hasReservations(2));
    try registry.reserve(10, &.{ 1, 1 });
    try std.testing.expectError(error.ReservationCapacity, registry.reserve(11, &.{2}));
    registry.releaseJob(10);
    try registry.requestDisposal(1);
    try std.testing.expect(try registry.trySeal(1));
    try registry.retire(1);
    try registerAndPublish(&registry, 3, "/tmp/c");
    try std.testing.expectError(error.IdentityCapacity, registry.register(4, "/tmp/d"));
    try std.testing.expectError(error.UnknownIdentity, registry.reserve(11, &.{1}));
    try registry.reserve(11, &.{2});
    registry.releaseJob(11);
}

fn allocationFailureScenario(allocator: std.mem.Allocator) !void {
    var registry = Registry.init(allocator);
    defer registry.deinit();
    try registerAndPublish(&registry, 1, "/tmp/a");
    try registerAndPublish(&registry, 2, "/tmp/b");
    registry.reserve(10, &.{ 1, 2 }) catch |err| {
        try std.testing.expect(!registry.hasReservations(1));
        try std.testing.expect(!registry.hasReservations(2));
        return err;
    };
    try std.testing.expect(registry.hasReservations(1));
    try std.testing.expect(registry.hasReservations(2));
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
    try registerAndPublish(&registry, 1, "/tmp/a");
    try registry.reserve(10, &.{1});
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try registry.requestDisposal(1);
    try std.testing.expect(!try registry.trySeal(1));
    registry.releaseJob(10);
    try std.testing.expect(try registry.trySeal(1));
    try registry.retire(1);
}
