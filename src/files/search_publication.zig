//! Live Search prepared publication and recovery intents (MOD-0041).
//!
//! A validation observation reaches a window's projection in three owned
//! stages, each independent of the others:
//!
//! 1. Prepare, outside any lease: decide the projection commit and its
//!    dependency union, and reserve every recovery intent the commit will
//!    need (path copies happen here). Reservation failure rejects the
//!    observation; its obligation stays owned.
//! 2. Publish: `Gate.begin` takes a registered publication lease from the
//!    mutation hub. While it is held the window revalidates the exact session,
//!    generation and local revision and performs only a bounded, infallible,
//!    allocation-free commit, then releases exactly once on every path.
//!    Any outcome other than `granted` rejects the observation.
//! 3. Recover, after release: armed intents (traversal reopen, subtree
//!    invalidation, directory replacement, root restart) run in order outside
//!    any lease. They are fenced by session and generation, retried a bounded
//!    number of times, and their failure marks the search incomplete. Intent
//!    retention is projection convergence, distinct from the observation's
//!    delivery and from the obligation it resolved.
//!
//! The window's state is owned by the main thread; that ownership is the
//! consumer state lock the hub contract requires.
const std = @import("std");
const Hub = @import("mutation_hub.zig").Hub;
const coverage = @import("mutation_coverage.zig");

pub const Authorization = Hub.Authorization;

/// The window's handle on its registered mutation consumer.
pub const Gate = struct {
    hub: *Hub,
    consumer: Hub.Consumer,
    /// Epoch at which the consumer registered; observations cannot claim an
    /// earlier baseline.
    registration_baseline: u64,

    /// `observed_revision` is the delivered mutation revision at which the
    /// observation was admitted: every mutation that ended at or before it had
    /// ended before the worker looked. A `.granted` result must be followed
    /// by exactly one `end`.
    pub fn begin(self: Gate, observed_revision: u64, deps: []const coverage.Dependency) Authorization {
        return self.hub.beginRegisteredPublication(
            self.consumer,
            @max(observed_revision, self.registration_baseline),
            deps,
        );
    }

    pub fn end(self: Gate) void {
        self.hub.endPublication();
    }
};

pub const IntentKind = enum {
    reopen_directory,
    invalidate_subtree,
    /// `path` replaced beneath `parent`.
    replace_directory,
    /// New directory `path` scheduled beneath `parent`.
    enqueue_directory,
    /// After `parent` was reopened, record its new revision on row `path`.
    refresh_parent_revision,
    restart_root,
    root_unavailable,
};

/// Borrowed description of an intent, copied by `reserve`.
pub const Spec = struct {
    kind: IntentKind,
    path: []const u8 = "",
    parent: []const u8 = "",
};

pub const max_per_publication = 3;
pub const max_attempts: u8 = 3;

pub const Intent = struct {
    kind: IntentKind,
    session_id: u64,
    generation: u64,
    mutation_revision: u64,
    path: []u8,
    parent: []u8,
    sequence: u64,
    armed: bool = false,
    attempts: u8 = 0,
};

pub const Reservation = struct {
    slots: [max_per_publication]usize = undefined,
    count: usize = 0,
};

pub const Fence = struct {
    session_id: u64,
    generation: u64,
    mutation_revision: u64,
};

/// Fixed-capacity, window-owned recovery intents. Allocation happens only in
/// `reserve`, before a lease; arming and retirement never allocate.
pub const IntentStore = struct {
    pub const capacity = 32;

    entries: [capacity]?Intent = @splat(null),
    count: usize = 0,
    next_sequence: u64 = 1,

    /// All or nothing. On error nothing is reserved.
    pub fn reserve(self: *IntentStore, allocator: std.mem.Allocator, fence: Fence, specs: []const Spec) !Reservation {
        std.debug.assert(specs.len <= max_per_publication);
        if (capacity - self.count < specs.len) return error.RecoveryIntentCapacity;
        var reservation: Reservation = .{};
        errdefer self.cancel(allocator, reservation);
        for (specs) |spec| {
            const index = self.freeSlot().?;
            const path = try allocator.dupe(u8, spec.path);
            errdefer allocator.free(path);
            const parent = try allocator.dupe(u8, spec.parent);
            self.entries[index] = .{
                .kind = spec.kind,
                .session_id = fence.session_id,
                .generation = fence.generation,
                .mutation_revision = fence.mutation_revision,
                .path = path,
                .parent = parent,
                .sequence = self.next_sequence,
            };
            self.next_sequence += 1;
            self.count += 1;
            reservation.slots[reservation.count] = index;
            reservation.count += 1;
        }
        return reservation;
    }

    /// Makes a committed publication's intents schedulable. Infallible and
    /// allocation-free, so it may run inside the publication lease.
    pub fn arm(self: *IntentStore, reservation: Reservation) void {
        for (reservation.slots[0..reservation.count]) |index| self.entries[index].?.armed = true;
    }

    /// Releases a reservation whose publication was not committed.
    pub fn cancel(self: *IntentStore, allocator: std.mem.Allocator, reservation: Reservation) void {
        for (reservation.slots[0..reservation.count]) |index| {
            std.debug.assert(!self.entries[index].?.armed);
            self.retireAt(allocator, index);
        }
    }

    /// Oldest armed intent of the session, so a publication's intents run in
    /// the order they were reserved and sessions do not reorder each other.
    pub fn next(self: *IntentStore, session_id: u64) ?usize {
        var chosen: ?usize = null;
        for (self.entries, 0..) |slot, index| {
            const intent = slot orelse continue;
            if (!intent.armed or intent.session_id != session_id) continue;
            if (chosen == null or intent.sequence < self.entries[chosen.?].?.sequence) chosen = index;
        }
        return chosen;
    }

    pub fn get(self: *IntentStore, index: usize) *Intent {
        return &self.entries[index].?;
    }

    pub fn complete(self: *IntentStore, allocator: std.mem.Allocator, index: usize) void {
        self.retireAt(allocator, index);
    }

    /// Charges one failed attempt. Returns true, retiring the intent, once its
    /// attempts are spent; the caller reports the search incomplete.
    pub fn fail(self: *IntentStore, allocator: std.mem.Allocator, index: usize) bool {
        const intent = &self.entries[index].?;
        intent.attempts += 1;
        if (intent.attempts < max_attempts) return false;
        self.retireAt(allocator, index);
        return true;
    }

    pub fn pending(self: *const IntentStore, session_id: u64) bool {
        for (self.entries) |slot| {
            const intent = slot orelse continue;
            if (intent.armed and intent.session_id == session_id) return true;
        }
        return false;
    }

    /// Retires every intent of a session generation older than `generation`
    /// (pass maxInt to retire the whole session).
    pub fn retireBefore(self: *IntentStore, allocator: std.mem.Allocator, session_id: u64, generation: u64) void {
        for (self.entries, 0..) |slot, index| {
            const intent = slot orelse continue;
            if (intent.session_id == session_id and intent.generation < generation) self.retireAt(allocator, index);
        }
    }

    pub fn deinit(self: *IntentStore, allocator: std.mem.Allocator) void {
        for (self.entries, 0..) |slot, index| {
            if (slot != null) self.retireAt(allocator, index);
        }
    }

    fn freeSlot(self: *const IntentStore) ?usize {
        for (self.entries, 0..) |slot, index| {
            if (slot == null) return index;
        }
        return null;
    }

    fn retireAt(self: *IntentStore, allocator: std.mem.Allocator, index: usize) void {
        const intent = self.entries[index].?;
        allocator.free(intent.path);
        allocator.free(intent.parent);
        self.entries[index] = null;
        self.count -= 1;
    }
};

test "recovery intents reserve all or nothing and arm only after commit" {
    const allocator = std.testing.allocator;
    var store: IntentStore = .{};
    defer store.deinit(allocator);
    const fence: Fence = .{ .session_id = 1, .generation = 2, .mutation_revision = 3 };
    const specs = [_]Spec{
        .{ .kind = .invalidate_subtree, .path = "/r/a" },
        .{ .kind = .reopen_directory, .path = "/r" },
    };
    const rejected = try store.reserve(allocator, fence, &specs);
    try std.testing.expect(store.next(1) == null);
    store.cancel(allocator, rejected);
    try std.testing.expectEqual(@as(usize, 0), store.count);

    const committed = try store.reserve(allocator, fence, &specs);
    store.arm(committed);
    const first = store.next(1).?;
    try std.testing.expectEqual(IntentKind.invalidate_subtree, store.get(first).kind);
    store.complete(allocator, first);
    const second = store.next(1).?;
    try std.testing.expectEqualStrings("/r", store.get(second).path);
    try std.testing.expect(!store.fail(allocator, second));
    try std.testing.expect(!store.fail(allocator, second));
    try std.testing.expect(store.fail(allocator, second));
    try std.testing.expect(store.next(1) == null);
    try std.testing.expectEqual(@as(usize, 0), store.count);
}

test "recovery intent capacity refusal reserves nothing and generations retire exactly" {
    const allocator = std.testing.allocator;
    var store: IntentStore = .{};
    defer store.deinit(allocator);
    const old: Fence = .{ .session_id = 4, .generation = 1, .mutation_revision = 1 };
    const spec = [_]Spec{.{ .kind = .reopen_directory, .path = "/x" }};
    for (0..IntentStore.capacity - 1) |_| store.arm(try store.reserve(allocator, old, &spec));
    const two = [_]Spec{ spec[0], spec[0] };
    try std.testing.expectError(error.RecoveryIntentCapacity, store.reserve(allocator, old, &two));
    try std.testing.expectEqual(IntentStore.capacity - 1, store.count);
    const current: Fence = .{ .session_id = 4, .generation = 2, .mutation_revision = 1 };
    store.arm(try store.reserve(allocator, current, &spec));
    store.retireBefore(allocator, 4, 2);
    try std.testing.expectEqual(@as(usize, 1), store.count);
    try std.testing.expectEqual(@as(u64, 2), store.get(store.next(4).?).generation);
    store.retireBefore(allocator, 4, std.math.maxInt(u64));
    try std.testing.expectEqual(@as(usize, 0), store.count);
}

test "gate grants only without conflicting mutations since the observation and always releases" {
    const Delivery = @import("mutation_search_delivery.zig").Delivery;
    var delivery: Delivery = undefined;
    try delivery.init();
    defer delivery.deinit();
    const gate = delivery.gate();
    const deps = [_]coverage.Dependency{.{ .path = "/r/a", .kind = .entry }};

    try std.testing.expectEqual(Authorization.granted, gate.begin(delivery.revision, &deps));
    gate.end();

    // A mutation that ends after the observation's revision rejects it,
    // even when it is not yet delivered.
    const observed = delivery.revision;
    const token = try delivery.hub.tryBeginCoverage(&.{});
    try std.testing.expect(gate.begin(observed, &deps) != .granted);
    try delivery.hub.end(token);
    try delivery.dispatch();
    try std.testing.expect(gate.begin(observed, &deps) != .granted);
    // Re-observed at the delivered revision, the same dependency is granted.
    try std.testing.expectEqual(Authorization.granted, gate.begin(delivery.revision, &deps));
    gate.end();
}
