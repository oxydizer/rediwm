//! Bounded, owned mutation coverage history. Caller serializes all access.
//! Each epoch transition is recorded, including begin and end. Active and
//! pending lifetimes must additionally be checked by the hub.
const std = @import("std");
const coverage = @import("mutation_coverage.zig");

pub fn History(comptime capacity: usize, comptime scopes: usize, comptime path_bytes: usize) type {
    if (capacity == 0 or scopes == 0 or path_bytes == 0) @compileError("history bounds must be positive");
    return struct {
        const Self = @This();
        const Stored = struct {
            start: usize,
            len: usize,
            effect: coverage.Effect,
            namespace_verified: bool,
        };
        const Record = struct {
            epoch: u64 = 0,
            count: usize = 0,
            entries: [scopes]Stored = undefined,
            bytes: [path_bytes]u8 = undefined,
        };
        records: [capacity]Record = @splat(.{}),
        head: usize = 0,
        count: usize = 0,
        latest: u64 = 0,
        floor: u64 = 0,

        /// A gap invalidates older baselines. Oversized reports retain an
        /// explicit unknown record, never a truncated set of precise paths.
        pub fn append(self: *Self, epoch: u64, mutations: []const coverage.Mutation) !void {
            if (epoch <= self.latest) return error.NonMonotonicEpoch;
            if (epoch - self.latest != 1) {
                self.head = 0;
                self.count = 0;
                self.floor = epoch - 1;
            }
            if (self.count == capacity) {
                self.floor = self.records[self.head].epoch;
                self.head = (self.head + 1) % capacity;
                self.count -= 1;
            }
            const record = &self.records[(self.head + self.count) % capacity];
            record.epoch = epoch;
            record.count = 0;
            var used: usize = 0;
            if (mutations.len <= scopes) {
                for (mutations) |mutation| {
                    if (mutation.path.len > path_bytes - used) {
                        record.count = 0;
                        break;
                    }
                    @memcpy(record.bytes[used..][0..mutation.path.len], mutation.path);
                    record.entries[record.count] = .{
                        .start = used,
                        .len = mutation.path.len,
                        .effect = mutation.effect,
                        .namespace_verified = mutation.namespace_verified,
                    };
                    used += mutation.path.len;
                    record.count += 1;
                }
            }
            self.count += 1;
            self.latest = epoch;
        }

        /// Only covers historical transitions after baseline. A disjoint
        /// result is not itself permission to publish: the hub must check
        /// active/pending coverage and consumer delivery under the same lock.
        pub fn check(self: *const Self, baseline: u64, deps: []const coverage.Dependency) coverage.Conflict {
            if (baseline < self.floor or baseline > self.latest or deps.len == 0) return .unknown;
            var result: coverage.Conflict = .disjoint;
            for (0..self.count) |i| {
                const record = &self.records[(self.head + i) % capacity];
                if (record.epoch <= baseline) continue;
                if (record.count == 0) {
                    result = .unknown;
                    continue;
                }
                for (record.entries[0..record.count]) |entry| {
                    const mutation: coverage.Mutation = .{
                        .path = record.bytes[entry.start..][0..entry.len],
                        .effect = entry.effect,
                        .namespace_verified = entry.namespace_verified,
                    };
                    for (deps) |dep| {
                        switch (coverage.compare(dep, mutation)) {
                            .conflict => return .conflict,
                            .unknown => result = .unknown,
                            .disjoint => {},
                        }
                    }
                }
            }
            return result;
        }
    };
}

// Fixed inline storage: 128 transitions, at most 8 scopes and 4096 path
// bytes per transition (512 KiB path storage plus fixed metadata).
pub const Default = History(128, 8, 4096);

test "history owns paths and expires old baselines without pinning" {
    var history: History(2, 2, 32) = .{};
    var path = [_]u8{ '/', 'a' };
    const deps = [_]coverage.Dependency{.{ .path = "/a", .kind = .entry, .namespace_verified = true }};
    try history.append(1, &.{.{ .path = &path, .effect = .entry_changed, .namespace_verified = true }});
    path[1] = 'b';
    try std.testing.expectEqual(coverage.Conflict.conflict, history.check(0, &deps));
    try history.append(2, &.{.{ .path = &path, .effect = .entry_changed, .namespace_verified = true }});
    try history.append(3, &.{.{ .path = &path, .effect = .entry_changed, .namespace_verified = true }});
    try std.testing.expectEqual(coverage.Conflict.unknown, history.check(0, &deps));
    try std.testing.expectEqual(coverage.Conflict.disjoint, history.check(1, &deps));
    try std.testing.expectEqual(coverage.Conflict.unknown, history.check(4, &deps));
}

test "history preserves union and degrades oversized reports atomically" {
    var history: History(4, 2, 8) = .{};
    const deps = [_]coverage.Dependency{.{ .path = "/b", .kind = .directory, .namespace_verified = true }};
    try history.append(1, &.{
        .{ .path = "/a/x", .effect = .entry_changed, .namespace_verified = true },
        .{ .path = "/b/y", .effect = .entry_changed, .namespace_verified = true },
    });
    try std.testing.expectEqual(coverage.Conflict.conflict, history.check(0, &deps));
    try history.append(2, &.{
        .{ .path = "/a/x", .effect = .entry_changed, .namespace_verified = true },
        .{ .path = "/other", .effect = .entry_changed, .namespace_verified = true },
    });
    try std.testing.expectEqual(coverage.Conflict.unknown, history.check(1, &deps));
    try history.append(3, &.{});
    try std.testing.expectEqual(coverage.Conflict.unknown, history.check(2, &deps));
}

test "history detects skipped epochs and rejects nonmonotonic append" {
    var history: History(4, 1, 16) = .{};
    const deps = [_]coverage.Dependency{.{ .path = "/a", .kind = .entry, .namespace_verified = true }};
    const changes = [_]coverage.Mutation{.{ .path = "/b", .effect = .entry_changed, .namespace_verified = true }};
    try history.append(1, &changes);
    try history.append(4, &changes);
    try std.testing.expectEqual(coverage.Conflict.unknown, history.check(1, &deps));
    try std.testing.expectEqual(coverage.Conflict.disjoint, history.check(3, &deps));
    try std.testing.expectError(error.NonMonotonicEpoch, history.append(4, &changes));
    try std.testing.expectEqual(@as(u64, 4), history.latest);
}
