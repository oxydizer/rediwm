//! UI-owned validation obligations independent of worker completion.
//! Reservations and path copies happen outside any mutation publication lease.
const std = @import("std");
const validation = @import("search_validation.zig");

/// At most one entry per logical path and session. Capacity covers the
/// engine's 16 worker slots and 64 pending submissions without unbounded
/// allocation on repeated mutation notifications.
pub const capacity: usize = 80;
pub const State = enum { reserved, submitted };

pub const Key = struct {
    session_id: u64,
    generation: u64,
    mutation_revision: u64,
    parent_revision: u64,
    target_revision: ?u64 = null,
    path: []const u8,
    kind: enum { indexed, traversed_directory },

    fn samePath(a: Key, b: Key) bool {
        return a.session_id == b.session_id and
            a.generation == b.generation and
            a.kind == b.kind and
            std.mem.eql(u8, a.path, b.path);
    }

    fn sameObservation(a: Key, b: Key) bool {
        return a.samePath(b) and
            a.mutation_revision == b.mutation_revision and
            a.parent_revision == b.parent_revision and
            a.target_revision == b.target_revision;
    }
};

pub const Entry = struct {
    key: Key,
    state: State = .reserved,
    attempt_id: u64 = 0,
};

/// A worker result alone cannot remove an entry. Only explicit resolution,
/// supersession/cancellation, or session teardown can retire it.
pub const Store = struct {
    entries: [capacity]?Entry = @splat(null),
    count: usize = 0,
    path_bytes: usize = 0,

    pub fn reserve(self: *Store, allocator: std.mem.Allocator, key: Key) !void {
        if (key.path.len == 0 or key.path[0] != '/' or
            key.path.len > validation.max_validation_path_bytes)
            return error.InvalidValidationPath;
        for (self.entries[0..self.count]) |*slot| {
            const entry = &(slot.*.?);
            if (!entry.key.samePath(key)) continue;
            if (key.mutation_revision < entry.key.mutation_revision)
                return error.SupersededValidationObligation;
            if (!entry.key.sameObservation(key)) {
                entry.key.mutation_revision = key.mutation_revision;
                entry.key.parent_revision = key.parent_revision;
                entry.key.target_revision = key.target_revision;
                entry.state = .reserved;
                entry.attempt_id = 0;
            }
            return;
        }
        if (self.count == capacity) return error.ValidationObligationCapacity;
        const path = try allocator.dupe(u8, key.path);
        var owned = key;
        owned.path = path;
        self.entries[self.count] = .{ .key = owned };
        self.count += 1;
        self.path_bytes += path.len;
    }

    pub fn markSubmitted(self: *Store, key: Key) bool {
        // Compatibility for callers that do not yet return the admission ID.
        // An unassigned attempt cannot authorize completion.
        return self.markSubmittedAttempt(key, 0);
    }

    /// Binds the obligation to the attempt that will observe it. Attempt IDs
    /// are monotonic, so a newer admission rebinds an obligation still bound
    /// to an older attempt: the older completion can then neither resolve nor
    /// retry it, and the obligation is never left tied to a retired worker.
    /// An older or unassigned (zero) attempt never displaces a newer binding.
    pub fn markSubmittedAttempt(self: *Store, key: Key, attempt_id: u64) bool {
        const entry = self.find(key) orelse return false;
        if (entry.state == .submitted and attempt_id < entry.attempt_id) return false;
        entry.state = .submitted;
        entry.attempt_id = attempt_id;
        return true;
    }

    /// Resolves every obligation bound to this exact attempt. Deduplicated
    /// admission can bind one attempt to both an indexed and a traversed
    /// obligation for the same path. Returns how many were resolved.
    pub fn resolveAttemptId(self: *Store, allocator: std.mem.Allocator, attempt_id: u64) usize {
        if (attempt_id == 0) return 0;
        var resolved: usize = 0;
        var i: usize = 0;
        while (i < self.count) {
            const entry = self.entries[i].?;
            if (entry.state == .submitted and entry.attempt_id == attempt_id) {
                self.retireAt(allocator, i);
                resolved += 1;
            } else {
                i += 1;
            }
        }
        return resolved;
    }

    /// A rejected or unpublishable observation returns every obligation bound
    /// to its attempt to `reserved`; none is removed. Late attempts match
    /// nothing because supersession and rebinding already cleared them.
    pub fn retryAttemptId(self: *Store, attempt_id: u64) usize {
        if (attempt_id == 0) return 0;
        var retried: usize = 0;
        for (self.entries[0..self.count]) |*slot| {
            const entry = &(slot.*.?);
            if (entry.state != .submitted or entry.attempt_id != attempt_id) continue;
            entry.state = .reserved;
            entry.attempt_id = 0;
            retried += 1;
        }
        return retried;
    }

    pub fn matchesSubmittedAttempt(self: *Store, key: Key, attempt_id: u64) bool {
        if (attempt_id == 0) return false;
        const entry = self.find(key) orelse return false;
        return entry.state == .submitted and entry.attempt_id == attempt_id;
    }

    /// A rejected result leaves the obligation owned and eligible for retry.
    /// Late completions cannot change a superseding revision's state.
    pub fn retry(self: *Store, key: Key) bool {
        const entry = self.find(key) orelse return false;
        entry.state = .reserved;
        entry.attempt_id = 0;
        return true;
    }

    pub fn resolveAttempt(self: *Store, allocator: std.mem.Allocator, key: Key, attempt_id: u64) bool {
        if (!self.matchesSubmittedAttempt(key, attempt_id)) return false;
        return self.resolve(allocator, key);
    }

    pub fn retryAttempt(self: *Store, key: Key, attempt_id: u64) bool {
        if (!self.matchesSubmittedAttempt(key, attempt_id)) return false;
        return self.retry(key);
    }

    pub fn resolve(self: *Store, allocator: std.mem.Allocator, key: Key) bool {
        for (self.entries[0..self.count], 0..) |slot, i| {
            if (slot.?.key.sameObservation(key)) {
                self.retireAt(allocator, i);
                return true;
            }
        }
        return false;
    }

    /// Revisions are monotonic; every outstanding path remains reserved for a
    /// fresh observation. No dependency on the visible-result cursor.
    pub fn supersedeRevision(self: *Store, session_id: u64, generation: u64, revision: u64) void {
        for (self.entries[0..self.count]) |*slot| {
            const entry = &(slot.*.?);
            if (entry.key.session_id != session_id or entry.key.generation != generation or
                entry.key.mutation_revision >= revision) continue;
            entry.key.mutation_revision = revision;
            entry.state = .reserved;
            entry.attempt_id = 0;
        }
    }

    pub fn nextReserved(self: *const Store, session_id: u64, generation: u64) ?Key {
        for (self.entries[0..self.count]) |slot| {
            const entry = slot.?;
            if (entry.key.session_id == session_id and
                entry.key.generation == generation and entry.state == .reserved)
                return entry.key;
        }
        return null;
    }

    pub fn cancelSession(self: *Store, allocator: std.mem.Allocator, session_id: u64) void {
        var i: usize = 0;
        while (i < self.count) {
            if (self.entries[i].?.key.session_id == session_id) {
                self.retireAt(allocator, i);
            } else {
                i += 1;
            }
        }
    }

    pub fn deinit(self: *Store, allocator: std.mem.Allocator) void {
        while (self.count > 0) self.retireAt(allocator, self.count - 1);
    }

    fn find(self: *Store, key: Key) ?*Entry {
        for (self.entries[0..self.count]) |*slot| {
            const entry = &(slot.*.?);
            if (entry.key.sameObservation(key)) return entry;
        }
        return null;
    }

    fn retireAt(self: *Store, allocator: std.mem.Allocator, index: usize) void {
        const entry = self.entries[index].?;
        self.path_bytes -= entry.key.path.len;
        allocator.free(entry.key.path);
        self.count -= 1;
        self.entries[index] = self.entries[self.count];
        self.entries[self.count] = null;
    }
};

test "rejected observation retains an independently owned validation obligation" {
    const allocator = std.testing.allocator;
    var store: Store = .{};
    defer store.deinit(allocator);
    var path = [_]u8{ '/', 'r', 'o', 'o', 't', '/', 'a' };
    const first: Key = .{
        .session_id = 1, .generation = 2, .mutation_revision = 10,
        .parent_revision = 4, .path = &path, .kind = .traversed_directory,
    };
    try store.reserve(allocator, first);
    try store.reserve(allocator, first);
    try std.testing.expectEqual(@as(usize, 1), store.count);
    const submitted = store.nextReserved(1, 2).?;
    path[6] = 'z';
    try std.testing.expectEqualStrings("/root/a", submitted.path);
    try std.testing.expect(store.markSubmitted(submitted));
    try std.testing.expect(store.retry(submitted));
    try std.testing.expectEqual(State.reserved, store.entries[0].?.state);
    store.supersedeRevision(1, 2, 11);
    try std.testing.expect(!store.resolve(allocator, submitted));
    try std.testing.expect(!store.retry(submitted));
    const fresh = store.nextReserved(1, 2).?;
    try std.testing.expectEqual(@as(u64, 11), fresh.mutation_revision);
    try std.testing.expect(store.markSubmitted(fresh));
    try std.testing.expect(store.resolve(allocator, fresh));
    try std.testing.expectEqual(@as(usize, 0), store.count);
    try std.testing.expectEqual(@as(usize, 0), store.path_bytes);
}

test "obligation capacity refusal preserves other sessions and exact retirement" {
    const allocator = std.testing.allocator;
    var store: Store = .{};
    defer store.deinit(allocator);
    for (0..capacity) |i| {
        var buffer: [48]u8 = undefined;
        const path = try std.fmt.bufPrint(&buffer, "/root/item-{d}", .{i});
        try store.reserve(allocator, .{
            .session_id = if (i % 2 == 0) 1 else 2,
            .generation = 3, .mutation_revision = 7, .parent_revision = 4,
            .path = path, .kind = .indexed,
        });
    }
    try std.testing.expectEqual(capacity, store.count);
    const extra: Key = .{
        .session_id = 3, .generation = 1, .mutation_revision = 7,
        .parent_revision = 4, .path = "/root/extra", .kind = .indexed,
    };
    try std.testing.expectError(error.ValidationObligationCapacity, store.reserve(allocator, extra));
    store.cancelSession(allocator, 1);
    try std.testing.expectEqual(capacity / 2, store.count);
    try std.testing.expect(store.nextReserved(2, 3) != null);
    try store.reserve(allocator, extra);
    try std.testing.expectEqual(capacity / 2 + 1, store.count);
    try std.testing.expect(store.resolve(allocator, extra));
    store.cancelSession(allocator, 2);
    try std.testing.expectEqual(@as(usize, 0), store.count);
    try std.testing.expectEqual(@as(usize, 0), store.path_bytes);
}

test "same path in separate generations and sessions retains distinct identity" {
    const allocator = std.testing.allocator;
    var store: Store = .{};
    defer store.deinit(allocator);
    const first: Key = .{ .session_id = 1, .generation = 3, .mutation_revision = 8, .parent_revision = 2, .path = "/a/b", .kind = .indexed };
    var next = first;
    next.generation = 4;
    try store.reserve(allocator, first);
    try store.reserve(allocator, next);
    try std.testing.expectEqual(@as(usize, 2), store.count);
    try std.testing.expect(store.resolve(allocator, first));
    try std.testing.expect(store.nextReserved(1, 4) != null);
    try std.testing.expect(!store.retry(first));
    store.cancelSession(allocator, 1);
    try std.testing.expectEqual(@as(usize, 0), store.count);
}

test "attempt matching rejects late completion after identical resubmission" {
    const allocator = std.testing.allocator;
    var store: Store = .{};
    defer store.deinit(allocator);
    const key: Key = .{
        .session_id = 7, .generation = 2, .mutation_revision = 5,
        .parent_revision = 3, .path = "/root/child", .kind = .indexed,
    };
    try store.reserve(allocator, key);
    try std.testing.expect(store.markSubmittedAttempt(key, 31));
    try std.testing.expect(!store.resolveAttempt(allocator, key, 32));
    try std.testing.expect(store.retryAttempt(key, 31));
    try std.testing.expect(store.markSubmittedAttempt(key, 32));
    try std.testing.expect(!store.retryAttempt(key, 31));
    try std.testing.expect(!store.resolveAttempt(allocator, key, 31));
    try std.testing.expect(store.resolveAttempt(allocator, key, 32));
    try std.testing.expectEqual(@as(usize, 0), store.count);
}

test "newer admission rebinds an obligation and late completions cannot touch it" {
    const allocator = std.testing.allocator;
    var store: Store = .{};
    defer store.deinit(allocator);
    const key: Key = .{
        .session_id = 4, .generation = 1, .mutation_revision = 2,
        .parent_revision = 3, .path = "/root/rebound", .kind = .indexed,
    };
    try store.reserve(allocator, key);
    try std.testing.expect(store.markSubmittedAttempt(key, 40));
    try std.testing.expect(store.markSubmittedAttempt(key, 41));
    try std.testing.expect(!store.markSubmittedAttempt(key, 40));
    try std.testing.expect(!store.markSubmittedAttempt(key, 0));
    try std.testing.expectEqual(@as(usize, 0), store.retryAttemptId(40));
    try std.testing.expectEqual(@as(usize, 0), store.resolveAttemptId(allocator, 40));
    try std.testing.expectEqual(@as(usize, 1), store.count);
    try std.testing.expectEqual(@as(usize, 1), store.resolveAttemptId(allocator, 41));
    try std.testing.expectEqual(@as(usize, 0), store.count);
}

test "rejected publication keeps every obligation bound to the attempt outstanding" {
    const allocator = std.testing.allocator;
    var store: Store = .{};
    defer store.deinit(allocator);
    const indexed: Key = .{
        .session_id = 5, .generation = 1, .mutation_revision = 2,
        .parent_revision = 3, .target_revision = 4, .path = "/root/dir", .kind = .indexed,
    };
    var traversed = indexed;
    traversed.kind = .traversed_directory;
    try store.reserve(allocator, indexed);
    try store.reserve(allocator, traversed);
    // Deduplicated admission returned one attempt for both obligations.
    try std.testing.expect(store.markSubmittedAttempt(indexed, 9));
    try std.testing.expect(store.markSubmittedAttempt(traversed, 9));
    try std.testing.expectEqual(@as(usize, 2), store.retryAttemptId(9));
    try std.testing.expectEqual(@as(usize, 2), store.count);
    try std.testing.expect(store.nextReserved(5, 1) != null);
    try std.testing.expect(!store.matchesSubmittedAttempt(indexed, 9));
    try std.testing.expectEqual(@as(usize, 0), store.resolveAttemptId(allocator, 9));
    try std.testing.expect(store.markSubmittedAttempt(indexed, 10));
    try std.testing.expect(store.markSubmittedAttempt(traversed, 10));
    try std.testing.expectEqual(@as(usize, 2), store.resolveAttemptId(allocator, 10));
    try std.testing.expectEqual(@as(usize, 0), store.path_bytes);
}
