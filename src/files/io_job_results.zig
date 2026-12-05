//! What became of each source of a job an endpoint client submitted
//! (`SubmitJob`, docs/plans/files-io-api.md §3.5): built by the coordinator
//! when the job ends (`io_coordinator_results.zig`), kept by the Service
//! until the submitting connection sends the job's final record, which
//! carries them once (`io_endpoint_subscribers.zig`). Too big for the
//! fixed-size job record, so kept beside the table, bounded.
const std = @import("std");

pub const Status = enum { done, skipped, failed, cancelled };

pub const Result = struct {
    source: []const u8,
    status: Status,
    /// Where it landed, when it did (`done`); after a rename, the new name.
    path: ?[]const u8 = null,
};

/// One job's results, in one arena, which also holds this struct.
pub const Results = struct {
    arena: std.heap.ArenaAllocator,
    job_id: u64,
    /// The submitting connection's consumer id: only it may take them.
    origin: u64,
    items: []Result = &.{},

    pub fn create(backing: std.mem.Allocator, job_id: u64, origin: u64) !*Results {
        var arena = std.heap.ArenaAllocator.init(backing);
        errdefer arena.deinit();
        const self = try arena.allocator().create(Results);
        self.* = .{ .arena = arena, .job_id = job_id, .origin = origin };
        return self;
    }

    pub fn allocator(self: *Results) std.mem.Allocator {
        return self.arena.allocator();
    }

    /// Bytes held, for the store's budget.
    pub fn size(self: *const Results) usize {
        var total: usize = @sizeOf(Results) + self.items.len * @sizeOf(Result);
        for (self.items) |item| total += item.source.len + if (item.path) |path| path.len else 0;
        return total;
    }

    pub fn destroy(self: *Results) void {
        var arena = self.arena;
        arena.deinit();
    }
};

/// Results waiting for their connection. Owned by the Service and guarded
/// by its mutex. Bounded in count and bytes: the oldest go first, and a
/// client that never reads its events loses them, not the process memory.
pub const Store = struct {
    pub const max_kept = 32;
    pub const max_bytes = 4 * 1024 * 1024;

    kept: [max_kept]?*Results = @splat(null),
    bytes: usize = 0,

    pub fn deinit(self: *Store) void {
        for (&self.kept) |*slot| if (slot.*) |results| {
            results.destroy();
            slot.* = null;
        };
        self.bytes = 0;
    }

    /// Takes ownership of `results`. Larger than the whole budget: dropped.
    pub fn put(self: *Store, results: *Results) void {
        const size = results.size();
        if (size > max_bytes) return results.destroy();
        while (self.bytes + size > max_bytes or self.count() == max_kept) self.dropOldest();
        for (&self.kept) |*slot| if (slot.* == null) {
            slot.* = results;
            self.bytes += size;
            return;
        };
        unreachable;
    }

    /// The results of `job_id`, if `origin` submitted it; the caller owns them.
    pub fn take(self: *Store, job_id: u64, origin: u64) ?*Results {
        for (&self.kept) |*slot| if (slot.*) |results| {
            if (results.job_id != job_id or results.origin != origin) continue;
            slot.* = null;
            self.bytes -= results.size();
            return results;
        };
        return null;
    }

    /// The connection is gone: nobody will take its results.
    pub fn dropOrigin(self: *Store, origin: u64) void {
        for (&self.kept) |*slot| if (slot.*) |results| {
            if (results.origin != origin) continue;
            self.bytes -= results.size();
            results.destroy();
            slot.* = null;
        };
    }

    fn count(self: *const Store) usize {
        var total: usize = 0;
        for (self.kept) |slot| total += @intFromBool(slot != null);
        return total;
    }

    /// Job ids grow, so the smallest is the oldest.
    fn dropOldest(self: *Store) void {
        var oldest: ?usize = null;
        for (self.kept, 0..) |slot, i| if (slot) |results| {
            if (oldest == null or results.job_id < self.kept[oldest.?].?.job_id) oldest = i;
        };
        const i = oldest orelse return;
        const results = self.kept[i].?;
        self.bytes -= results.size();
        results.destroy();
        self.kept[i] = null;
    }
};

fn testResults(job_id: u64, origin: u64, source: []const u8) !*Results {
    const results = try Results.create(std.testing.allocator, job_id, origin);
    const items = try results.allocator().alloc(Result, 1);
    items[0] = .{ .source = try results.allocator().dupe(u8, source), .status = .done };
    results.items = items;
    return results;
}

test "job results: only the submitter takes them, once; a gone client's are dropped" {
    var store: Store = .{};
    defer store.deinit();
    store.put(try testResults(1, 7, "/a"));
    store.put(try testResults(2, 8, "/b"));
    try std.testing.expect(store.take(1, 8) == null);
    const mine = store.take(1, 7).?;
    defer mine.destroy();
    try std.testing.expectEqualStrings("/a", mine.items[0].source);
    try std.testing.expect(store.take(1, 7) == null);
    store.dropOrigin(8);
    try std.testing.expect(store.take(2, 8) == null);
    try std.testing.expectEqual(@as(usize, 0), store.bytes);
}

test "job results: past the count bound the oldest are dropped" {
    var store: Store = .{};
    defer store.deinit();
    for (0..Store.max_kept + 2) |i| store.put(try testResults(i + 1, 7, "/x"));
    try std.testing.expect(store.take(1, 7) == null);
    try std.testing.expect(store.take(2, 7) == null);
    const newest = store.take(Store.max_kept + 2, 7).?;
    newest.destroy();
}
