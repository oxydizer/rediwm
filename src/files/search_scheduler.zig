//! Fair, bounded recursive-search directory scheduler.
//!
//! The scheduler is UI-thread owned. It never performs filesystem I/O and
//! never owns a window or App pointer. Directory paths move to workers as
//! individual tasks.
const std = @import("std");
const discovery = @import("io_discovery.zig");
const sessions = @import("search_sessions.zig");
const Allocator = std.mem.Allocator;

pub const max_queued_directories: usize = 65_536;
pub const max_session_queued_directories: usize = 16_384;
/// Directory-count limits are disabled; retained path memory remains bounded.
pub const max_process_directories: usize = std.math.maxInt(usize);
/// Bounds memory retained by deduplication keys, including their NUL bytes.
pub const max_process_seen_path_bytes: usize = 256 * 1024 * 1024;
/// Prevents one generation from retaining an unusually large set of long paths.
pub const max_session_seen_path_bytes: usize = 64 * 1024 * 1024;
/// Bounds duplicate path storage held by queued scheduler entries.
pub const max_process_queued_path_bytes: usize = 64 * 1024 * 1024;
/// Prevents one search from monopolizing the queued-path memory budget.
pub const max_session_queued_path_bytes: usize = 16 * 1024 * 1024;
/// Directory-count limits are disabled; path-memory budgets bound retained state.
pub const max_session_directories: usize = std.math.maxInt(usize);
/// No artificial depth ceiling; the Linux path-length limit remains authoritative.
pub const max_search_depth: usize = std.math.maxInt(usize);
/// Linux PATH_MAX, including room for the terminating NUL.
pub const max_search_path_bytes: usize = 4095;

/// Lower enum values have higher scheduling priority.
pub const Priority = enum(u8) {
    foreground_navigation = 0,
    promoted_subtree = 1,
    background_bfs = 2,
};

/// Describes what happened when a path was submitted.
pub const EnqueueResult = enum {
    added,
    reprioritized,
    already_queued,
    already_dispatched,
};

/// Two foreground dispatches, one promoted dispatch, one background
/// dispatch. Empty lanes are skipped without changing the weighting of
/// the remaining lanes.
const priority_cycle = [_]Priority{
    .foreground_navigation,
    .foreground_navigation,
    .promoted_subtree,
    .background_bfs,
};

pub const Directory = struct {
    session_id: u64,
    generation: u64,
    priority: Priority,
    depth: usize,
    revision: u64,
    path: [:0]u8,

    pub fn deinit(self: *Directory, allocator: Allocator) void {
        allocator.free(self.path);
        self.* = undefined;
    }
};

/// A FIFO with an advancing head. Dispatching normally costs O(1).
/// Compaction happens occasionally rather than on every dispatch.
const PathQueue = struct {
    items: std.ArrayList([:0]u8) = .empty,
    head: usize = 0,

    fn deinit(self: *PathQueue, allocator: Allocator) void {
        for (self.items.items[self.head..]) |path| {
            allocator.free(path);
        }
        self.items.deinit(allocator);
        self.* = undefined;
    }

    fn append(
        self: *PathQueue,
        allocator: Allocator,
        path: [:0]u8,
    ) !void {
        // Reuse consumed capacity before growing the allocation.
        if (self.head > 0 and self.items.items.len == self.items.capacity) {
            self.compact();
        }
        try self.items.append(allocator, path);
    }

    fn pop(self: *PathQueue) ?[:0]u8 {
        if (self.head >= self.items.items.len) return null;

        const path = self.items.items[self.head];
        self.head += 1;

        if (self.head == self.items.items.len) {
            self.items.clearRetainingCapacity();
            self.head = 0;
        } else if (self.head >= 64 and
            self.head * 2 >= self.items.items.len)
        {
            self.compact();
        }

        return path;
    }

    fn remove(
        self: *PathQueue,
        path: []const u8,
    ) ?[:0]u8 {
        for (self.items.items[self.head..], self.head..) |candidate, index| {
            if (!std.mem.eql(u8, candidate, path)) continue;

            _ = self.items.orderedRemove(index);
            if (self.head == self.items.items.len) {
                self.items.clearRetainingCapacity();
                self.head = 0;
            }
            return candidate;
        }
        return null;
    }

    fn count(self: *const PathQueue) usize {
        return self.items.items.len - self.head;
    }

    fn compact(self: *PathQueue) void {
        const remaining = self.items.items.len - self.head;
        std.mem.copyForwards(
            [:0]u8,
            self.items.items[0..remaining],
            self.items.items[self.head..],
        );
        self.items.items.len = remaining;
        self.head = 0;
    }
};

pub const DirectoryIdentity = struct {
    device: u64,
    inode: u64,
    ctime_sec: i64,
    ctime_nsec: i64,
    birthtime_sec: i64 = 0,
    birthtime_nsec: i64 = 0,
    birthtime_valid: bool = false,
};

const SeenDirectory = struct {
    priority: ?Priority,
    depth: usize,
    revision: u64,
    identity_valid: bool = false,
    device_id: u64 = 0,
    inode_id: u64 = 0,
    ctime_sec: i64 = 0,
    ctime_nsec: i64 = 0,
    birthtime_sec: i64 = 0,
    birthtime_nsec: i64 = 0,
    birthtime_valid: bool = false,
};

const SessionQueue = struct {
    id: u64,
    generation: u64,
    queues: [3]PathQueue = .{ .{}, .{}, .{} },

    /// A present value means the directory is queued at that priority.
    /// null priority means it has already been dispatched. Entries remain here
    /// until the session generation is replaced or cancelled. Depth is kept
    /// alongside the deduplication record so queue entries stay compact.
    seen: std.StringHashMapUnmanaged(SeenDirectory) = .empty,
    seen_path_bytes: usize = 0,
    queued_path_bytes: usize = 0,

    fn deinit(self: *SessionQueue, allocator: Allocator) void {
        for (&self.queues) |*queue| queue.deinit(allocator);

        var iterator = self.seen.iterator();
        while (iterator.next()) |entry| {
            allocator.free(entry.key_ptr.*);
        }
        self.seen.deinit(allocator);
        self.* = undefined;
    }

    fn queuedCount(self: *const SessionQueue) usize {
        var count: usize = 0;
        for (&self.queues) |*queue| count += queue.count();
        return count;
    }
};

fn alwaysEligible(_: ?*anyopaque, _: u64) bool {
    return true;
}

/// A discovered directory name must remain exactly one filesystem component.
/// readdir() normally guarantees this, but keep the scheduler's path boundary
/// defensive against malformed batches and future callers.
fn isValidChildName(name: []const u8) bool {
    if (name.len == 0 or
        std.mem.eql(u8, name, ".") or
        std.mem.eql(u8, name, ".."))
    {
        return false;
    }

    return std.mem.indexOfAny(u8, name, "/\x00") == null;
}

pub const Scheduler = struct {
    allocator: Allocator,
    sessions: std.ArrayList(SessionQueue) = .empty,
    next_session: [3]usize = .{ 0, 0, 0 },
    cycle_position: usize = 0,
    next_revision: u64 = 1,
    /// Test-visible scan count for bounded subtree reconciliation.
    reconciliation_scan_steps: usize = 0,
    queued: usize = 0,
    seen_directories: usize = 0,
    seen_path_bytes: usize = 0,
    queued_path_bytes: usize = 0,
    process_directory_limit: usize = max_process_directories,
    process_seen_path_bytes_limit: usize = max_process_seen_path_bytes,
    session_seen_path_bytes_limit: usize = max_session_seen_path_bytes,
    process_queued_path_bytes_limit: usize = max_process_queued_path_bytes,
    session_queued_path_bytes_limit: usize = max_session_queued_path_bytes,
    session_directory_limit: usize = max_session_directories,
    session_queued_limit: usize = max_session_queued_directories,
    depth_limit: usize = max_search_depth,
    path_limit: usize = max_search_path_bytes,

    pub fn init(allocator: Allocator) Scheduler {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Scheduler) void {
        for (self.sessions.items) |*session| {
            session.deinit(self.allocator);
        }
        self.sessions.deinit(self.allocator);
        self.* = undefined;
    }

    /// Registers or replaces a session generation.
    /// Replacing a generation discards all pending paths and deduplication
    /// state belonging to the previous search.
    pub fn begin(
        self: *Scheduler,
        lease: sessions.SessionLease,
    ) !void {
        if (lease.isCancelled()) return error.CancelledSession;

        if (self.find(lease.id)) |index| {
            var old = &self.sessions.items[index];
            self.queued -= old.queuedCount();
            self.seen_directories -= old.seen.count();
            self.seen_path_bytes -= old.seen_path_bytes;
            self.queued_path_bytes -= old.queued_path_bytes;
            old.deinit(self.allocator);
            self.sessions.items[index] = .{
                .id = lease.id,
                .generation = lease.generation,
            };
            return;
        }

        try self.sessions.append(self.allocator, .{
            .id = lease.id,
            .generation = lease.generation,
        });
    }

    /// Cancels a session and releases every directory it has not dispatched.
    /// Already-dispatched tasks retain their own leases and are rejected
    /// when their results return.
    pub fn cancel(self: *Scheduler, id: u64) void {
        const index = self.find(id) orelse return;
        var session = self.sessions.orderedRemove(index);
        self.queued -= session.queuedCount();
        self.seen_directories -= session.seen.count();
        self.seen_path_bytes -= session.seen_path_bytes;
        self.queued_path_bytes -= session.queued_path_bytes;
        session.deinit(self.allocator);

        for (&self.next_session) |*next| {
            if (self.sessions.items.len == 0) {
                next.* = 0;
            } else if (index < next.*) {
                next.* -= 1;
            } else if (next.* >= self.sessions.items.len) {
                next.* = 0;
            }
        }
    }

    /// Adds the root directory at foreground priority.
    pub fn enqueueRoot(
        self: *Scheduler,
        lease: sessions.SessionLease,
        path: []const u8,
    ) !EnqueueResult {
        return self.enqueueRootAtPriority(
            lease,
            path,
            .foreground_navigation,
        );
    }

    pub fn enqueueRootAtPriority(
        self: *Scheduler,
        lease: sessions.SessionLease,
        path: []const u8,
        priority: Priority,
    ) !EnqueueResult {
        return self.enqueuePath(
            lease.id,
            lease.generation,
            path,
            priority,
            0,
        );
    }

    /// Queues a newly discovered or replacement directory at its actual
    /// traversal depth, preserving the session's depth budget.
    pub fn enqueueDirectoryAtDepth(
        self: *Scheduler,
        lease: sessions.SessionLease,
        path: []const u8,
        depth: usize,
    ) !EnqueueResult {
        if (depth > self.depth_limit) return error.SearchDepthLimit;
        return self.enqueuePath(lease.id, lease.generation, path, .background_bfs, depth);
    }

    /// Adds discovered child directories at background BFS priority.
    pub fn enqueueChildren(
        self: *Scheduler,
        lease: sessions.SessionLease,
        parent_path: []const u8,
        parent_depth: usize,
        batch: *discovery.SearchBatch,
    ) !usize {
        return self.enqueueChildrenAtPriority(
            lease,
            parent_path,
            parent_depth,
            batch,
            .background_bfs,
        );
    }

    /// Adds discovered children at an explicitly selected priority.
    pub fn enqueueChildrenAtPriority(
        self: *Scheduler,
        lease: sessions.SessionLease,
        parent_path: []const u8,
        parent_depth: usize,
        batch: *discovery.SearchBatch,
        priority: Priority,
    ) !usize {
        if (lease.isCancelled()) return error.CancelledSession;

        // Validate the complete batch before mutating scheduler state. A
        // malformed later entry must not leave earlier children queued.
        for (batch.entries.items) |entry| {
            if (!isValidChildName(entry.name))
                return error.InvalidDirectoryName;
            if (entry.kind == .directory and parent_depth >= self.depth_limit)
                return error.SearchDepthLimit;
        }

        var added: usize = 0;
        for (batch.entries.items) |*entry| {
            const separator: []const u8 =
                if (std.mem.endsWith(u8, parent_path, "/")) "" else "/";
            const path = try std.fmt.allocPrint(
                self.allocator,
                "{s}{s}{s}",
                .{ parent_path, separator, entry.name },
            );
            defer self.allocator.free(path);
            const session_index = self.find(lease.id) orelse return error.UnknownSession;
            const previous = self.sessions.items[session_index].seen.get(path);

            if (entry.kind == .unavailable) continue;
            if (entry.kind != .directory) {
                // A successfully inspected non-directory at a previously
                // traversed directory path proves that the old subtree no
                // longer belongs to this namespace entry.
                if (previous != null) {
                    _ = try self.invalidateSubtree(lease, path);
                    entry.identity_replaced = true;
                }
                continue;
            }
            if (path.len > self.path_limit) return error.SearchPathTooLong;

            const device_id = entry.metadata.device_id;
            const inode_id = entry.metadata.inode_id;
            const incarnation_matches = if (previous) |seen| blk: {
                if (seen.birthtime_valid != entry.metadata.birthtime_valid) break :blk false;
                if (seen.birthtime_valid) {
                    break :blk seen.birthtime_sec == entry.metadata.birthtime_sec and
                        seen.birthtime_nsec == entry.metadata.birthtime_nsec;
                }
                // ctime is the conservative fallback on filesystems that do
                // not expose statx birth time. It may classify in-place
                // directory changes as replacement, but avoids silently
                // trusting an inode number after possible reuse.
                break :blk seen.ctime_sec == entry.metadata.ctime_sec and
                    seen.ctime_nsec == entry.metadata.ctime_nsec;
            } else true;
            const replaced = if (previous) |seen|
                seen.identity_valid and
                    (device_id == null or inode_id == null or
                    seen.device_id != device_id.? or seen.inode_id != inode_id.? or
                    !incarnation_matches)
            else
                false;

            if (replaced) {
                // A path now names a different directory incarnation. Retire
                // its old work and descendants before scheduling the new one.
                _ = try self.invalidateSubtree(lease, path);
                entry.identity_replaced = true;
            } else if (previous) |seen| {
                const contents_changed = seen.identity_valid and
                    (seen.ctime_sec != entry.metadata.ctime_sec or
                    seen.ctime_nsec != entry.metadata.ctime_nsec);
                if (contents_changed and seen.priority == null) {
                    // The same directory object changed its contents or
                    // metadata. Reopen it with a fresh revision but retain
                    // descendant deduplication records; this is not identity
                    // replacement and must not discard unrelated traversal.
                    _ = try self.reopenDirectory(lease, path);
                }
            }

            const outcome = try self.enqueuePath(
                lease.id,
                lease.generation,
                path,
                priority,
                parent_depth + 1,
            );
            if (outcome == .added) added += 1;

            if (device_id != null and inode_id != null) {
                const refreshed_index = self.find(lease.id) orelse return error.UnknownSession;
                const current = self.sessions.items[refreshed_index].seen.getPtr(path) orelse return error.SchedulerQueueCorrupt;
                current.identity_valid = true;
                current.device_id = device_id.?;
                current.inode_id = inode_id.?;
                current.ctime_sec = entry.metadata.ctime_sec;
                current.ctime_nsec = entry.metadata.ctime_nsec;
                current.birthtime_sec = entry.metadata.birthtime_sec;
                current.birthtime_nsec = entry.metadata.birthtime_nsec;
                current.birthtime_valid = entry.metadata.birthtime_valid;
            }
        }
        return added;
    }

    /// Promotes a queued directory without losing its path or its position
    /// in the deduplication history. Returns false if it is not queued.
    pub fn promotePath(
        self: *Scheduler,
        lease: sessions.SessionLease,
        path: []const u8,
        priority: Priority,
    ) !bool {
        if (lease.isCancelled()) return error.CancelledSession;

        const index = self.find(lease.id) orelse return error.UnknownSession;
        var session = &self.sessions.items[index];
        if (session.generation != lease.generation)
            return error.StaleGeneration;

        const old_priority = session.seen.get(path) orelse return false;
        const old = old_priority.priority orelse return false;
        if (@backingInt(priority) >= @backingInt(old)) return false;

        const owned = try self.allocator.dupeSentinel(u8, path, 0);
        errdefer self.allocator.free(owned);

        try session.queues[@backingInt(priority)].append(
            self.allocator,
            owned,
        );

        const removed_path = session.queues[@backingInt(old)].remove(path) orelse {
            _ = session.queues[@backingInt(priority)].remove(path);
            return error.SchedulerQueueCorrupt;
        };
        self.allocator.free(removed_path);

        session.seen.getPtr(path).?.priority = priority;
        return true;
    }

    /// Takes one directory using weighted priority lanes and round-robin
    /// scheduling between eligible sessions within each lane.
    pub fn takeNext(self: *Scheduler) ?Directory {
        return self.takeNextEligible(null, alwaysEligible);
    }

    /// Like takeNext(), but skips sessions that cannot currently consume
    /// worker capacity. Skipped queues remain untouched and eligible sessions
    /// retain the normal weighted/round-robin ordering.
    pub fn takeNextEligible(
        self: *Scheduler,
        context: ?*anyopaque,
        eligible: *const fn (?*anyopaque, u64) bool,
    ) ?Directory {
        if (self.sessions.items.len == 0 or self.queued == 0) return null;

        for (0..priority_cycle.len) |_| {
            const priority = priority_cycle[self.cycle_position];
            self.cycle_position =
                (self.cycle_position + 1) % priority_cycle.len;

            const lane = @backingInt(priority);
            var examined: usize = 0;
            while (examined < self.sessions.items.len) : (examined += 1) {
                const index = self.next_session[lane] %
                    self.sessions.items.len;
                self.next_session[lane] =
                    (index + 1) % self.sessions.items.len;

                var session = &self.sessions.items[index];
                if (!eligible(context, session.id)) continue;
                const path = session.queues[lane].pop() orelse continue;

                self.queued -= 1;
                const path_bytes = path.len + 1;
                self.queued_path_bytes -= path_bytes;
                session.queued_path_bytes -= path_bytes;
                const seen = session.seen.getPtr(path) orelse unreachable;
                seen.priority = null;

                return .{
                    .session_id = session.id,
                    .generation = session.generation,
                    .priority = priority,
                    .depth = seen.depth,
                    .revision = seen.revision,
                    .path = path,
                };
            }
        }
        return null;
    }

    /// Remove queued directories in one stable pass per lane. Retain
    /// dispatched deduplication keys until revision-aware retirement exists.
    /// This primitive alone does not invalidate in-flight work.
    pub fn pruneQueuedSubtree(self: *Scheduler, lease: sessions.SessionLease, root: []const u8) !usize {
        if (lease.isCancelled()) return error.CancelledSession;
        const index = self.find(lease.id) orelse return error.UnknownSession;
        const session = &self.sessions.items[index];
        if (session.generation != lease.generation) return error.StaleGeneration;
        var removed: usize = 0;
        for (&session.queues) |*queue| {
            const live = queue.items.items[queue.head..];
            var kept: usize = 0;
            for (live) |path| {
                self.reconciliation_scan_steps +|= 1;
                if (subtreeContains(root, path)) {
                    const entry = session.seen.fetchRemove(path) orelse unreachable;
                    const bytes = path.len + 1;
                    self.allocator.free(entry.key);
                    self.allocator.free(path);
                    session.seen_path_bytes -= bytes;
                    session.queued_path_bytes -= bytes;
                    self.seen_path_bytes -= bytes;
                    self.queued_path_bytes -= bytes;
                    self.seen_directories -= 1;
                    self.queued -= 1;
                    removed += 1;
                } else {
                    queue.items.items[kept] = path;
                    kept += 1;
                }
            }
            queue.items.items.len = kept;
            queue.head = 0;
        }
        return removed;
    }

    /// Retire both queued and dispatched records. Restarting iteration after
    /// each removal would be quadratic; use a bounded snapshot of matching
    /// keys before modifying the hash table. Allocation failure leaves
    /// dispatched records untouched and requires conservative recovery.
    pub fn invalidateSubtree(self: *Scheduler, lease: sessions.SessionLease, root: []const u8) !usize {
        if (lease.isCancelled()) return error.CancelledSession;
        const index = self.find(lease.id) orelse return error.UnknownSession;
        const session = &self.sessions.items[index];
        if (session.generation != lease.generation) return error.StaleGeneration;

        var keys: std.ArrayList([]const u8) = .empty;
        defer keys.deinit(self.allocator);
        var iterator = session.seen.iterator();
        while (iterator.next()) |entry| {
            self.reconciliation_scan_steps +|= 1;
            if (entry.value_ptr.priority == null and subtreeContains(root, entry.key_ptr.*)) {
                // Bound temporary pointer storage independently of path bytes.
                if (keys.items.len >= max_session_queued_directories) return error.ReconciliationScopeLimit;
                try keys.append(self.allocator, entry.key_ptr.*);
            }
        }
        var removed = try self.pruneQueuedSubtree(lease, root);
        for (keys.items) |key| {
            const entry = session.seen.fetchRemove(key) orelse unreachable;
            const bytes = entry.key.len + 1;
            self.allocator.free(entry.key);
            session.seen_path_bytes -= bytes;
            self.seen_path_bytes -= bytes;
            self.seen_directories -= 1;
            removed += 1;
        }
        return removed;
    }

    /// Reopen exactly one dispatched directory while retaining descendant
    /// deduplication records. Failure requires conservative caller recovery.
    pub fn reopenDirectory(self: *Scheduler, lease: sessions.SessionLease, path: []const u8) !bool {
        if (lease.isCancelled()) return error.CancelledSession;
        const index = self.find(lease.id) orelse return error.UnknownSession;
        const session = &self.sessions.items[index];
        if (session.generation != lease.generation) return error.StaleGeneration;
        const old = session.seen.get(path) orelse return false;
        if (old.priority != null) return false;

        // Reopening retains the existing deduplication key and its memory
        // charge. Only a new queue copy and revision are needed. Reserve and
        // allocate everything before changing the dispatched record so OOM
        // cannot silently retire the only record of this directory.
        const path_bytes = path.len + 1;
        if (session.queuedCount() >= self.session_queued_limit) return error.SessionQueueFull;
        if (self.queued >= max_queued_directories) return error.QueueFull;
        if (path_bytes > self.session_queued_path_bytes_limit -| session.queued_path_bytes)
            return error.SessionQueueMemoryLimit;
        if (path_bytes > self.process_queued_path_bytes_limit -| self.queued_path_bytes)
            return error.ProcessQueueMemoryLimit;

        const owned_path = try self.allocator.dupeSentinel(u8, path, 0);
        errdefer self.allocator.free(owned_path);
        const queue = &session.queues[@intFromEnum(Priority.background_bfs)];
        // Reserve before mutating the seen record; append may compact the FIFO.
        const revision = self.next_revision;
        const next_revision = std.math.add(u64, revision, 1) catch return error.SearchRevisionExhausted;
        try queue.append(self.allocator, owned_path);
        self.next_revision = next_revision;
        const current = session.seen.getPtr(path) orelse unreachable;
        current.priority = .background_bfs;
        current.revision = revision;
        self.queued += 1;
        session.queued_path_bytes += path_bytes;
        self.queued_path_bytes += path_bytes;
        return true;
    }

    /// A removed or replaced record never accepts an older task token.
    pub fn acceptsRevision(self: *const Scheduler, id: u64, generation: u64, path: []const u8, revision: u64) bool {
        const index = self.find(id) orelse return false;
        const session = &self.sessions.items[index];
        if (session.generation != generation) return false;
        const seen = session.seen.get(path) orelse return false;
        return seen.revision == revision and seen.priority == null;
    }

    fn subtreeContains(root: []const u8, path: []const u8) bool {
        if (root.len == 0 or root[0] != '/' or path.len == 0 or path[0] != '/') return false;
        const trimmed = std.mem.trimEnd(u8, root, "/");
        if (trimmed.len == 0) return true;
        return std.mem.eql(u8, trimmed, path) or
            (path.len > trimmed.len and std.mem.startsWith(u8, path, trimmed) and path[trimmed.len] == '/');
    }

    /// Returns the latest no-follow identity recorded for a traversed
    /// directory. Unknown identities are never promoted to continuity.
    pub fn identityForPath(
        self: *const Scheduler,
        lease: sessions.SessionLease,
        path: []const u8,
    ) ?DirectoryIdentity {
        const index = self.find(lease.id) orelse return null;
        const session = &self.sessions.items[index];
        if (session.generation != lease.generation) return null;
        const seen = session.seen.get(path) orelse return null;
        if (!seen.identity_valid) return null;
        return .{
            .device = seen.device_id,
            .inode = seen.inode_id,
            .ctime_sec = seen.ctime_sec,
            .ctime_nsec = seen.ctime_nsec,
            .birthtime_sec = seen.birthtime_sec,
            .birthtime_nsec = seen.birthtime_nsec,
            .birthtime_valid = seen.birthtime_valid,
        };
    }

    /// Returns the current revision token for a queued or dispatched
    /// directory in this session generation.
    pub fn revisionForPath(self: *const Scheduler, lease: sessions.SessionLease, path: []const u8) ?u64 {
        const index = self.find(lease.id) orelse return null;
        const session = &self.sessions.items[index];
        if (session.generation != lease.generation) return null;
        const seen = session.seen.get(path) orelse return null;
        return seen.revision;
    }

    /// Returns the recorded traversal depth for a queued or dispatched
    /// directory. Used when a validated replacement is admitted beneath its
    /// existing parent without resetting the search depth budget.
    pub fn depthForPath(self: *const Scheduler, lease: sessions.SessionLease, path: []const u8) ?usize {
        const index = self.find(lease.id) orelse return null;
        const session = &self.sessions.items[index];
        if (session.generation != lease.generation) return null;
        const seen = session.seen.get(path) orelse return null;
        return seen.depth;
    }

    pub fn queuedCount(self: *const Scheduler) usize {
        return self.queued;
    }

    pub fn sessionCount(self: *const Scheduler) usize {
        return self.sessions.items.len;
    }

    pub fn sessionQueuedCount(
        self: *const Scheduler,
        id: u64,
    ) usize {
        const index = self.find(id) orelse return 0;
        return self.sessions.items[index].queuedCount();
    }

    fn enqueuePath(
        self: *Scheduler,
        id: u64,
        generation: u64,
        path: []const u8,
        priority: Priority,
        depth: usize,
    ) !EnqueueResult {
        if (path.len > self.path_limit) return error.SearchPathTooLong;
        const index = self.find(id) orelse return error.UnknownSession;
        var session = &self.sessions.items[index];

        if (session.generation != generation)
            return error.StaleGeneration;

        if (session.seen.get(path)) |previous| {
            const old_priority = previous.priority orelse {
                return .already_dispatched;
            };

            if (@backingInt(priority) >= @backingInt(old_priority)) {
                return .already_queued;
            }

            const promoted = try self.allocator.dupeSentinel(u8, path, 0);
            errdefer self.allocator.free(promoted);
            try session.queues[@backingInt(priority)].append(
                self.allocator,
                promoted,
            );

            const removed_path = session.queues[@backingInt(old_priority)].remove(path) orelse {
                // Roll back the destination insertion. errdefer owns
                // and frees the duplicated path on this error path.
                _ = session.queues[@backingInt(priority)].remove(path);
                return error.SchedulerQueueCorrupt;
            };
            self.allocator.free(removed_path);

            session.seen.getPtr(path).?.priority = priority;
            return .reprioritized;
        }

        if (session.seen.count() >= self.session_directory_limit)
            return error.SessionDirectoryLimit;
        if (self.seen_directories >= self.process_directory_limit)
            return error.ProcessDirectoryLimit;

        // Count the terminating NUL too: both the hash key and queued path
        // are separately allocated sentinel strings.
        const path_bytes = path.len + 1;
        if (path_bytes > self.session_seen_path_bytes_limit -| session.seen_path_bytes)
            return error.SessionPathMemoryLimit;
        if (path_bytes > self.process_seen_path_bytes_limit -| self.seen_path_bytes)
            return error.ProcessPathMemoryLimit;
        if (session.queuedCount() >= self.session_queued_limit)
            return error.SessionQueueFull;
        if (self.queued >= max_queued_directories)
            return error.QueueFull;
        if (path_bytes > self.session_queued_path_bytes_limit -| session.queued_path_bytes)
            return error.SessionQueueMemoryLimit;
        if (path_bytes > self.process_queued_path_bytes_limit -| self.queued_path_bytes)
            return error.ProcessQueueMemoryLimit;

        const revision = self.next_revision;
        self.next_revision = std.math.add(u64, revision, 1) catch return error.SearchRevisionExhausted;
        const owned_key = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned_key);
        const owned_path = try self.allocator.dupeSentinel(u8, path, 0);
        errdefer self.allocator.free(owned_path);

        try session.queues[@backingInt(priority)].append(
            self.allocator,
            owned_path,
        );
        errdefer {
            _ = session.queues[@backingInt(priority)].remove(path);
        }

        try session.seen.put(
            self.allocator,
            owned_key,
            .{ .priority = priority, .depth = depth, .revision = revision },
        );
        self.queued += 1;
        self.seen_directories += 1;
        session.seen_path_bytes += path_bytes;
        session.queued_path_bytes += path_bytes;
        self.seen_path_bytes += path_bytes;
        self.queued_path_bytes += path_bytes;
        return .added;
    }

    fn find(self: *const Scheduler, id: u64) ?usize {
        for (self.sessions.items, 0..) |session, index| {
            if (session.id == id) return index;
        }
        return null;
    }
};

test "scheduler distributes directories fairly between sessions" {
    var service = sessions.Service.init(std.testing.allocator);
    defer service.deinit();

    const first_id = try service.createSession();
    const second_id = try service.createSession();
    var first = try service.begin(first_id);
    defer first.release();
    var second = try service.begin(second_id);
    defer second.release();

    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();

    try scheduler.begin(first);
    try scheduler.begin(second);

    _ = try scheduler.enqueueRoot(first, "/first/a");
    _ = try scheduler.enqueueRoot(first, "/first/b");
    _ = try scheduler.enqueueRoot(first, "/first/c");
    _ = try scheduler.enqueueRoot(second, "/second/a");
    _ = try scheduler.enqueueRoot(second, "/second/b");

    const expected = [_][]const u8{
        "/first/a",
        "/second/a",
        "/first/b",
        "/second/b",
        "/first/c",
    };

    for (expected) |path| {
        var directory = scheduler.takeNext().?;
        defer directory.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(path, directory.path);
    }

    try std.testing.expectEqual(@as(usize, 0), scheduler.queuedCount());
}

test "scheduler queues discovered children for recursive traversal" {
    var service = sessions.Service.init(std.testing.allocator);
    defer service.deinit();

    const id = try service.createSession();
    var lease = try service.begin(id);
    defer lease.release();

    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();
    try scheduler.begin(lease);

    var batch: discovery.SearchBatch = .{
        .allocator = std.testing.allocator,
        .complete = true,
    };
    defer batch.deinit();

    try batch.entries.append(std.testing.allocator, .{
        .name = try std.testing.allocator.dupe(u8, "nested"),
        .kind = .directory,
    });
    try batch.entries.append(std.testing.allocator, .{
        .name = try std.testing.allocator.dupe(u8, "file.txt"),
        .kind = .other,
    });
    try batch.entries.append(std.testing.allocator, .{
        .name = try std.testing.allocator.dupe(u8, "linked"),
        .kind = .other,
    });

    const added = try scheduler.enqueueChildren(
        lease,
        "/root",
        0,
        &batch,
    );

    try std.testing.expectEqual(@as(usize, 1), added);
    try std.testing.expectEqual(@as(usize, 1), scheduler.queuedCount());

    var child = scheduler.takeNext().?;
    defer child.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("/root/nested", child.path);
    try std.testing.expectEqual(Priority.background_bfs, child.priority);
    try std.testing.expectEqual(@as(usize, 1), child.depth);
}

test "scheduler prevalidates all child names before enqueueing" {
    var service = sessions.Service.init(std.testing.allocator);
    defer service.deinit();

    const id = try service.createSession();
    var lease = try service.begin(id);
    defer lease.release();

    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();
    try scheduler.begin(lease);

    var batch: discovery.SearchBatch = .{
        .allocator = std.testing.allocator,
        .complete = true,
    };
    defer batch.deinit();

    try batch.entries.append(std.testing.allocator, .{
        .name = try std.testing.allocator.dupe(u8, "valid-child"),
        .kind = .directory,
    });
    try batch.entries.append(std.testing.allocator, .{
        .name = try std.testing.allocator.dupe(u8, "../escape"),
        .kind = .directory,
    });

    try std.testing.expectError(
        error.InvalidDirectoryName,
        scheduler.enqueueChildren(lease, "/root", 0, &batch),
    );
    try std.testing.expectEqual(@as(usize, 0), scheduler.queuedCount());
    try std.testing.expectEqual(@as(usize, 0), scheduler.seen_directories);
}

test "scheduler rejects malformed child names without queue mutation" {
    const invalid_names = [_][]const u8{
        "",
        ".",
        "..",
        "../outside",
        "nested/child",
        "/absolute",
        "nested\x00child",
    };

    var service = sessions.Service.init(std.testing.allocator);
    defer service.deinit();

    const id = try service.createSession();
    var lease = try service.begin(id);
    defer lease.release();

    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();
    try scheduler.begin(lease);

    for (invalid_names) |name| {
        var batch: discovery.SearchBatch = .{
            .allocator = std.testing.allocator,
            .complete = true,
        };
        defer batch.deinit();

        try batch.entries.append(std.testing.allocator, .{
            .name = try std.testing.allocator.dupe(u8, name),
            .kind = .directory,
        });

        try std.testing.expectError(
            error.InvalidDirectoryName,
            scheduler.enqueueChildren(
                lease,
                "/root",
                0,
                &batch,
            ),
        );
        try std.testing.expectEqual(@as(usize, 0), scheduler.queuedCount());
        try std.testing.expectEqual(@as(usize, 0), scheduler.seen_directories);
    }
}

test "scheduler applies weighted priority without starving background work" {
    var service = sessions.Service.init(std.testing.allocator);
    defer service.deinit();

    const id = try service.createSession();
    var lease = try service.begin(id);
    defer lease.release();

    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();
    try scheduler.begin(lease);

    _ = try scheduler.enqueueRoot(lease, "/root/a");
    _ = try scheduler.enqueueRoot(lease, "/root/b");

    var batch: discovery.SearchBatch = .{
        .allocator = std.testing.allocator,
        .complete = true,
    };
    defer batch.deinit();

    try batch.entries.append(std.testing.allocator, .{
        .name = try std.testing.allocator.dupe(u8, "promoted"),
        .kind = .directory,
    });
    try batch.entries.append(std.testing.allocator, .{
        .name = try std.testing.allocator.dupe(u8, "background"),
        .kind = .directory,
    });

    _ = try scheduler.enqueueChildrenAtPriority(
        lease,
        "/root",
        0,
        &batch,
        .promoted_subtree,
    );

    // Add a separate background directory.
    _ = try scheduler.enqueueRootAtPriority(
        lease,
        "/root/background",
        .background_bfs,
    );

    const expected = [_][]const u8{
        "/root/a",
        "/root/b",
        "/root/promoted",
        "/root/background",
    };

    for (expected) |path| {
        var directory = scheduler.takeNext().?;
        defer directory.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(path, directory.path);
    }
}

test "scheduler deduplicates paths and remembers dispatched directories" {
    var service = sessions.Service.init(std.testing.allocator);
    defer service.deinit();

    const id = try service.createSession();
    var lease = try service.begin(id);
    defer lease.release();

    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();
    try scheduler.begin(lease);

    try std.testing.expectEqual(
        EnqueueResult.added,
        try scheduler.enqueueRoot(lease, "/root/child"),
    );
    try std.testing.expectEqual(
        EnqueueResult.already_queued,
        try scheduler.enqueueRoot(lease, "/root/child"),
    );

    var directory = scheduler.takeNext().?;
    defer directory.deinit(std.testing.allocator);

    try std.testing.expectEqual(
        EnqueueResult.already_dispatched,
        try scheduler.enqueueRoot(lease, "/root/child"),
    );
    try std.testing.expectEqual(@as(usize, 0), scheduler.queuedCount());
}

test "scheduler promotes queued work without losing its path" {
    var service = sessions.Service.init(std.testing.allocator);
    defer service.deinit();

    const id = try service.createSession();
    var lease = try service.begin(id);
    defer lease.release();

    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();
    try scheduler.begin(lease);

    _ = try scheduler.enqueueRootAtPriority(
        lease,
        "/root/subtree",
        .background_bfs,
    );

    try std.testing.expect(try scheduler.promotePath(
        lease,
        "/root/subtree",
        .promoted_subtree,
    ));

    try std.testing.expect(!try scheduler.promotePath(
        lease,
        "/root/subtree",
        .background_bfs,
    ));

    var directory = scheduler.takeNext().?;
    defer directory.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("/root/subtree", directory.path);
    try std.testing.expectEqual(Priority.promoted_subtree, directory.priority);
}

test "scheduler enqueue rolls back allocation failures" {
    var service = sessions.Service.init(std.testing.allocator);
    defer service.deinit();

    const id = try service.createSession();
    var lease = try service.begin(id);
    defer lease.release();

    for (0..4) |offset| {
        var failing = std.testing.FailingAllocator.init(
            std.testing.allocator,
            .{},
        );
        var scheduler = Scheduler.init(failing.allocator());
        defer scheduler.deinit();
        try scheduler.begin(lease);

        failing.fail_index = failing.alloc_index + offset;
        failing.resize_fail_index = failing.resize_index + offset;

        try std.testing.expectError(
            error.OutOfMemory,
            scheduler.enqueueRoot(lease, "/root/child"),
        );
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(@as(usize, 0), scheduler.queued);
        try std.testing.expectEqual(@as(usize, 0), scheduler.seen_directories);
        try std.testing.expectEqual(@as(usize, 0), scheduler.sessionQueuedCount(id));
        try std.testing.expectEqual(@as(usize, 0), scheduler.sessions.items[0].seen.count());
        try std.testing.expect(scheduler.takeNext() == null);
    }
}

test "scheduler promotion preserves original queue after allocation failure" {
    var service = sessions.Service.init(std.testing.allocator);
    defer service.deinit();

    const id = try service.createSession();
    var lease = try service.begin(id);
    defer lease.release();

    for (0..2) |offset| {
        var failing = std.testing.FailingAllocator.init(
            std.testing.allocator,
            .{},
        );
        var scheduler = Scheduler.init(failing.allocator());
        defer scheduler.deinit();
        try scheduler.begin(lease);

        _ = try scheduler.enqueueRootAtPriority(
            lease,
            "/root/subtree",
            .background_bfs,
        );

        failing.fail_index = failing.alloc_index + offset;
        failing.resize_fail_index = failing.resize_index + offset;

        try std.testing.expectError(
            error.OutOfMemory,
            scheduler.promotePath(
                lease,
                "/root/subtree",
                .promoted_subtree,
            ),
        );
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(@as(usize, 1), scheduler.queued);
        try std.testing.expectEqual(@as(usize, 1), scheduler.seen_directories);
        try std.testing.expectEqual(@as(usize, 1), scheduler.sessionQueuedCount(id));
        try std.testing.expectEqual(@as(usize, 0), scheduler.sessions.items[0].queues[0].count());
        try std.testing.expectEqual(@as(usize, 0), scheduler.sessions.items[0].queues[1].count());
        try std.testing.expectEqual(@as(usize, 1), scheduler.sessions.items[0].queues[2].count());
        try std.testing.expectEqual(
            Priority.background_bfs,
            scheduler.sessions.items[0].seen.get("/root/subtree").?.priority.?,
        );

        var directory = scheduler.takeNext().?;
        defer directory.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("/root/subtree", directory.path);
        try std.testing.expectEqual(Priority.background_bfs, directory.priority);
    }
}

test "scheduler rejects stale generations and cancels pending paths" {
    var service = sessions.Service.init(std.testing.allocator);
    defer service.deinit();

    const id = try service.createSession();
    var old = try service.begin(id);
    defer old.release();
    var current = try service.begin(id);
    defer current.release();

    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();
    try scheduler.begin(current);

    try std.testing.expectError(
        error.StaleGeneration,
        scheduler.enqueueRoot(old, "/stale"),
    );

    _ = try scheduler.enqueueRoot(current, "/current/a");
    _ = try scheduler.enqueueRoot(current, "/current/b");
    try std.testing.expectEqual(@as(usize, 2), scheduler.queuedCount());

    scheduler.cancel(id);
    try std.testing.expectEqual(@as(usize, 0), scheduler.queuedCount());
    try std.testing.expectEqual(@as(usize, 0), scheduler.sessionCount());
    try std.testing.expect(scheduler.takeNext() == null);
}

test "scheduler enforces per-session queue capacity" {
    var service = sessions.Service.init(std.testing.allocator);
    defer service.deinit();

    const id = try service.createSession();
    var lease = try service.begin(id);
    defer lease.release();

    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();
    try scheduler.begin(lease);

    for (0..max_session_queued_directories) |i| {
        const path = try std.fmt.allocPrint(
            std.testing.allocator,
            "/root/{d}",
            .{i},
        );
        defer std.testing.allocator.free(path);
        _ = try scheduler.enqueueRoot(lease, path);
    }

    try std.testing.expectError(
        error.SessionQueueFull,
        scheduler.enqueueRoot(lease, "/root/overflow"),
    );
    try std.testing.expectEqual(
        max_session_queued_directories,
        scheduler.sessionQueuedCount(id),
    );
}

test "scheduler bounds total unique directories after dispatch" {
    var service = sessions.Service.init(std.testing.allocator);
    defer service.deinit();

    const id = try service.createSession();
    var lease = try service.begin(id);
    defer lease.release();

    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();
    scheduler.session_directory_limit = 2;
    try scheduler.begin(lease);

    _ = try scheduler.enqueueRoot(lease, "/root/one");
    var first = scheduler.takeNext().?;
    defer first.deinit(std.testing.allocator);
    _ = try scheduler.enqueueRoot(lease, "/root/two");
    var second = scheduler.takeNext().?;
    defer second.deinit(std.testing.allocator);

    try std.testing.expectError(
        error.SessionDirectoryLimit,
        scheduler.enqueueRoot(lease, "/root/three"),
    );
    try std.testing.expectEqual(@as(usize, 0), scheduler.queuedCount());
}

test "scheduler bounds retained directory records across sessions and reclaims them" {
    var service = sessions.Service.init(std.testing.allocator);
    defer service.deinit();

    const first_id = try service.createSession();
    const second_id = try service.createSession();
    var first = try service.begin(first_id);
    defer first.release();
    var second = try service.begin(second_id);
    defer second.release();

    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();
    scheduler.process_directory_limit = 2;
    try scheduler.begin(first);
    try scheduler.begin(second);

    _ = try scheduler.enqueueRoot(first, "/first/root");
    _ = try scheduler.enqueueRoot(second, "/second/root");
    var dispatched = scheduler.takeNext().?;
    dispatched.deinit(std.testing.allocator);
    dispatched = scheduler.takeNext().?;
    dispatched.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), scheduler.seen_directories);
    try std.testing.expectError(
        error.ProcessDirectoryLimit,
        scheduler.enqueueRoot(second, "/second/overflow"),
    );

    // Closing/replacing a generation releases its deduplication records,
    // allowing another live session to use the reclaimed process budget.
    scheduler.cancel(first_id);
    try std.testing.expectEqual(@as(usize, 1), scheduler.seen_directories);
    _ = try scheduler.enqueueRoot(second, "/second/after-reclaim");
    try std.testing.expectEqual(@as(usize, 2), scheduler.seen_directories);

    try scheduler.begin(second);
    try std.testing.expectEqual(@as(usize, 0), scheduler.seen_directories);
    _ = try scheduler.enqueueRoot(second, "/second/new-generation");
    try std.testing.expectEqual(@as(usize, 1), scheduler.seen_directories);
}

test "scheduler enforces search depth and path length" {
    var service = sessions.Service.init(std.testing.allocator);
    defer service.deinit();

    const id = try service.createSession();
    var lease = try service.begin(id);
    defer lease.release();

    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();
    try scheduler.begin(lease);

    var batch: discovery.SearchBatch = .{
        .allocator = std.testing.allocator,
        .complete = true,
    };
    defer batch.deinit();
    try batch.entries.append(std.testing.allocator, .{
        .name = try std.testing.allocator.dupe(u8, "child"),
        .kind = .directory,
    });

    scheduler.depth_limit = 0;
    try std.testing.expectError(
        error.SearchDepthLimit,
        scheduler.enqueueChildren(lease, "/root", 0, &batch),
    );

    scheduler.depth_limit = 1;
    scheduler.path_limit = 8;
    try std.testing.expectError(
        error.SearchPathTooLong,
        scheduler.enqueueChildren(lease, "/root", 0, &batch),
    );
}

test "scheduler joins child paths correctly beneath filesystem root" {
    var service = sessions.Service.init(std.testing.allocator);
    defer service.deinit();

    const id = try service.createSession();
    var lease = try service.begin(id);
    defer lease.release();

    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();
    try scheduler.begin(lease);

    var batch: discovery.SearchBatch = .{
        .allocator = std.testing.allocator,
        .complete = true,
    };
    defer batch.deinit();
    try batch.entries.append(std.testing.allocator, .{
        .name = try std.testing.allocator.dupe(u8, "nested"),
        .kind = .directory,
    });

    _ = try scheduler.enqueueChildren(lease, "/", 0, &batch);
    var child = scheduler.takeNext().?;
    defer child.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("/nested", child.path);
}

test "scheduler bounds retained path bytes and reclaims them on dispatch and cancellation" {
    var service = sessions.Service.init(std.testing.allocator);
    defer service.deinit();

    const first_id = try service.createSession();
    const second_id = try service.createSession();
    var first = try service.begin(first_id);
    defer first.release();
    var second = try service.begin(second_id);
    defer second.release();

    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();
    scheduler.process_seen_path_bytes_limit = 20;
    scheduler.session_seen_path_bytes_limit = 14;
    scheduler.process_queued_path_bytes_limit = 14;
    scheduler.session_queued_path_bytes_limit = 10;
    try scheduler.begin(first);
    try scheduler.begin(second);

    // "/a" consumes three bytes including its sentinel.
    _ = try scheduler.enqueueRoot(first, "/a");
    try std.testing.expectEqual(@as(usize, 3), scheduler.seen_path_bytes);
    try std.testing.expectEqual(@as(usize, 3), scheduler.queued_path_bytes);

    // Dispatch releases the queue copy budget, but retains the dedup key.
    var dispatched = scheduler.takeNext().?;
    try std.testing.expectEqualStrings("/a", dispatched.path);
    try std.testing.expectEqual(@as(usize, 0), scheduler.queued_path_bytes);
    try std.testing.expectEqual(@as(usize, 3), scheduler.seen_path_bytes);
    dispatched.deinit(std.testing.allocator);

    _ = try scheduler.enqueueRoot(first, "/bbbb");
    try std.testing.expectEqual(@as(usize, 9), scheduler.seen_path_bytes);
    try std.testing.expectEqual(@as(usize, 6), scheduler.queued_path_bytes);

    // The session budget is checked before allocation or scheduler mutation.
    try std.testing.expectError(
        error.SessionPathMemoryLimit,
        scheduler.enqueueRoot(first, "/long-path"),
    );
    try std.testing.expectEqual(@as(usize, 2), scheduler.seen_directories);
    try std.testing.expectEqual(@as(usize, 1), scheduler.queuedCount());

    // A different session can still use its independent session allowance.
    _ = try scheduler.enqueueRoot(second, "/other");
    try std.testing.expectEqual(@as(usize, 16), scheduler.seen_path_bytes);
    try std.testing.expectEqual(@as(usize, 13), scheduler.queued_path_bytes);

    // Queue bytes have a separate cap, even while dedup-key capacity remains.
    try std.testing.expectError(
        error.ProcessQueueMemoryLimit,
        scheduler.enqueueRoot(second, "/x"),
    );
    try std.testing.expectEqual(@as(usize, 2), scheduler.queuedCount());

    scheduler.cancel(first_id);
    try std.testing.expectEqual(@as(usize, 7), scheduler.seen_path_bytes);
    try std.testing.expectEqual(@as(usize, 7), scheduler.queued_path_bytes);
    try std.testing.expectEqual(@as(usize, 1), scheduler.seen_directories);

    try scheduler.begin(second);
    try std.testing.expectEqual(@as(usize, 0), scheduler.seen_path_bytes);
    try std.testing.expectEqual(@as(usize, 0), scheduler.queued_path_bytes);
    try std.testing.expectEqual(@as(usize, 0), scheduler.seen_directories);
}

test "bulk queued subtree pruning preserves dispatched history and sibling order" {
    const allocator = std.testing.allocator;
    var service = sessions.Service.init(allocator);
    defer service.deinit();
    const id = try service.createSession();
    var lease = try service.begin(id);
    defer lease.release();
    var scheduler = Scheduler.init(allocator);
    defer scheduler.deinit();
    try scheduler.begin(lease);
    _ = try scheduler.enqueueRoot(lease, "/a");
    var dispatched = scheduler.takeNext().?;
    defer dispatched.deinit(allocator);
    for ([_][]const u8{ "/a/x", "/ab", "/a/y", "/z" }) |path| {
        _ = try scheduler.enqueueRoot(lease, path);
    }
    try std.testing.expectEqual(@as(usize, 2), try scheduler.pruneQueuedSubtree(lease, "/a/"));
    try std.testing.expectEqual(@as(usize, 2), scheduler.queuedCount());
    try std.testing.expectEqual(@as(usize, 3), scheduler.seen_directories);
    try std.testing.expectEqual(@as(usize, 10), scheduler.seen_path_bytes);
    try std.testing.expectEqual(@as(usize, 7), scheduler.queued_path_bytes);
    try std.testing.expectEqual(EnqueueResult.already_dispatched, try scheduler.enqueueRoot(lease, "/a"));
    var first = scheduler.takeNext().?;
    defer first.deinit(allocator);
    var second = scheduler.takeNext().?;
    defer second.deinit(allocator);
    try std.testing.expectEqualStrings("/ab", first.path);
    try std.testing.expectEqualStrings("/z", second.path);
}

test "directory revisions reject obsolete tokens after queued removal and requeue" {
    const allocator = std.testing.allocator;
    var service = sessions.Service.init(allocator);
    defer service.deinit();
    const id = try service.createSession();
    var lease = try service.begin(id);
    defer lease.release();
    var scheduler = Scheduler.init(allocator);
    defer scheduler.deinit();
    try scheduler.begin(lease);
    _ = try scheduler.enqueueRoot(lease, "/a");
    const old = scheduler.next_revision - 1;
    _ = try scheduler.pruneQueuedSubtree(lease, "/a");
    _ = try scheduler.enqueueRoot(lease, "/a");
    var directory = scheduler.takeNext().?;
    defer directory.deinit(allocator);
    try std.testing.expect(!scheduler.acceptsRevision(id, lease.generation, "/a", old));
    try std.testing.expect(scheduler.acceptsRevision(id, lease.generation, "/a", directory.revision));
    scheduler.cancel(id);
    try std.testing.expect(!scheduler.acceptsRevision(id, lease.generation, "/a", directory.revision));
}

test "subtree invalidation retires dispatched revisions without touching siblings" {
    const allocator = std.testing.allocator;
    var service = sessions.Service.init(allocator);
    defer service.deinit();
    const id = try service.createSession();
    var lease = try service.begin(id);
    defer lease.release();
    var scheduler = Scheduler.init(allocator);
    defer scheduler.deinit();
    try scheduler.begin(lease);
    _ = try scheduler.enqueueRoot(lease, "/a");
    _ = try scheduler.enqueueRoot(lease, "/ab");
    var old = scheduler.takeNext().?;
    defer old.deinit(allocator);
    var sibling = scheduler.takeNext().?;
    defer sibling.deinit(allocator);
    _ = try scheduler.enqueueRoot(lease, "/a/child");
    try std.testing.expectEqual(@as(usize, 2), try scheduler.invalidateSubtree(lease, "/a"));
    try std.testing.expect(!scheduler.acceptsRevision(id, lease.generation, old.path, old.revision));
    try std.testing.expect(scheduler.acceptsRevision(id, lease.generation, sibling.path, sibling.revision));
    try std.testing.expectEqual(@as(usize, 4), scheduler.seen_path_bytes);
    try std.testing.expectEqual(@as(usize, 0), scheduler.queued_path_bytes);
    _ = try scheduler.enqueueRoot(lease, "/a");
    var replacement = scheduler.takeNext().?;
    defer replacement.deinit(allocator);
    try std.testing.expect(replacement.revision != old.revision);
    try std.testing.expect(scheduler.acceptsRevision(id, lease.generation, replacement.path, replacement.revision));
}

test "reopening a parent preserves dispatched descendant revisions" {
    const allocator = std.testing.allocator;
    var service = sessions.Service.init(allocator);
    defer service.deinit();
    const id = try service.createSession();
    var lease = try service.begin(id);
    defer lease.release();
    var scheduler = Scheduler.init(allocator);
    defer scheduler.deinit();
    try scheduler.begin(lease);
    _ = try scheduler.enqueueRoot(lease, "/a");
    _ = try scheduler.enqueueRoot(lease, "/a/child");
    var parent = scheduler.takeNext().?;
    defer parent.deinit(allocator);
    var child = scheduler.takeNext().?;
    defer child.deinit(allocator);
    try std.testing.expect(try scheduler.reopenDirectory(lease, parent.path));
    try std.testing.expect(!scheduler.acceptsRevision(id, lease.generation, parent.path, parent.revision));
    try std.testing.expect(scheduler.acceptsRevision(id, lease.generation, child.path, child.revision));
    var reopened = scheduler.takeNext().?;
    defer reopened.deinit(allocator);
    try std.testing.expectEqualStrings(parent.path, reopened.path);
    try std.testing.expect(reopened.revision != parent.revision);
    try std.testing.expectEqual(EnqueueResult.already_dispatched, try scheduler.enqueueRoot(lease, child.path));
}

test "reopening a directory preserves its dispatched record when queue allocation fails" {
    var service = sessions.Service.init(std.testing.allocator);
    defer service.deinit();
    const id = try service.createSession();
    var lease = try service.begin(id);
    defer lease.release();

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var scheduler = Scheduler.init(failing.allocator());
    defer scheduler.deinit();
    try scheduler.begin(lease);
    _ = try scheduler.enqueueRoot(lease, "/root/parent");
    var dispatched = scheduler.takeNext().?;
    defer dispatched.deinit(failing.allocator());

    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try std.testing.expectError(
        error.OutOfMemory,
        scheduler.reopenDirectory(lease, dispatched.path),
    );
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expect(scheduler.acceptsRevision(
        id,
        lease.generation,
        dispatched.path,
        dispatched.revision,
    ));
    try std.testing.expectEqual(@as(usize, 0), scheduler.queuedCount());
    try std.testing.expectEqual(@as(usize, 1), scheduler.seen_directories);

    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    try std.testing.expect(try scheduler.reopenDirectory(lease, dispatched.path));
    try std.testing.expect(!scheduler.acceptsRevision(
        id,
        lease.generation,
        dispatched.path,
        dispatched.revision,
    ));
    try std.testing.expectEqual(@as(usize, 1), scheduler.queuedCount());
    var reopened = scheduler.takeNext().?;
    defer reopened.deinit(failing.allocator());
    try std.testing.expectEqualStrings(dispatched.path, reopened.path);
}


test "scheduler detects traversed directory incarnation changes and type replacement" {
    const allocator = std.testing.allocator;
    var service = sessions.Service.init(allocator);
    defer service.deinit();
    const id = try service.createSession();
    var lease = try service.begin(id);
    defer lease.release();

    var scheduler = Scheduler.init(allocator);
    defer scheduler.deinit();
    try scheduler.begin(lease);
    _ = try scheduler.enqueueRoot(lease, "/root");
    var root = scheduler.takeNext().?;
    defer root.deinit(allocator);

    var first_batch: discovery.SearchBatch = .{ .allocator = allocator };
    defer first_batch.deinit();
    try first_batch.entries.append(allocator, .{
        .name = try allocator.dupe(u8, "child"),
        .kind = .directory,
        .metadata = .{ .device_id = 1, .inode_id = 2, .ctime_sec = 3, .ctime_nsec = 4 },
    });
    _ = try scheduler.enqueueChildren(lease, "/root", 0, &first_batch);
    var old_child = scheduler.takeNext().?;
    defer old_child.deinit(allocator);

    var unavailable_batch: discovery.SearchBatch = .{ .allocator = allocator };
    defer unavailable_batch.deinit();
    try unavailable_batch.entries.append(allocator, .{
        .name = try allocator.dupe(u8, "child"),
        .kind = .unavailable,
    });
    _ = try scheduler.enqueueChildren(lease, "/root", 0, &unavailable_batch);
    try std.testing.expect(!unavailable_batch.entries.items[0].identity_replaced);
    try std.testing.expect(scheduler.acceptsRevision(id, lease.generation, old_child.path, old_child.revision));

    var replacement_batch: discovery.SearchBatch = .{ .allocator = allocator };
    defer replacement_batch.deinit();
    try replacement_batch.entries.append(allocator, .{
        .name = try allocator.dupe(u8, "child"),
        .kind = .directory,
        .metadata = .{ .device_id = 1, .inode_id = 2, .ctime_sec = 5, .ctime_nsec = 6 },
    });
    _ = try scheduler.enqueueChildren(lease, "/root", 0, &replacement_batch);
    try std.testing.expect(replacement_batch.entries.items[0].identity_replaced);
    try std.testing.expect(!scheduler.acceptsRevision(id, lease.generation, old_child.path, old_child.revision));
    try std.testing.expectEqual(@as(usize, 1), scheduler.queuedCount());

    var new_child = scheduler.takeNext().?;
    defer new_child.deinit(allocator);
    try std.testing.expect(new_child.revision != old_child.revision);

    var type_change: discovery.SearchBatch = .{ .allocator = allocator };
    defer type_change.deinit();
    try type_change.entries.append(allocator, .{
        .name = try allocator.dupe(u8, "child"),
        .kind = .other,
        .metadata = .{ .device_id = 1, .inode_id = 2, .ctime_sec = 7, .ctime_nsec = 8 },
    });
    _ = try scheduler.enqueueChildren(lease, "/root", 0, &type_change);
    try std.testing.expect(type_change.entries.items[0].identity_replaced);
    try std.testing.expect(!scheduler.acceptsRevision(id, lease.generation, new_child.path, new_child.revision));
    try std.testing.expectEqual(@as(usize, 0), scheduler.queuedCount());
}


test "subtree invalidation scans queued and dispatched records linearly" {
    const allocator = std.testing.allocator;
    var service = sessions.Service.init(allocator);
    defer service.deinit();
    const id = try service.createSession();
    var lease = try service.begin(id);
    defer lease.release();

    var scheduler = Scheduler.init(allocator);
    defer scheduler.deinit();
    try scheduler.begin(lease);

    const total: usize = 2_000;
    for (0..total) |index| {
        const path = try std.fmt.allocPrint(allocator, "/root/subtree/dir-{d}", .{index});
        defer allocator.free(path);
        _ = try scheduler.enqueueRoot(lease, path);
    }
    for (0..total / 2) |_| {
        var dispatched = scheduler.takeNext().?;
        dispatched.deinit(allocator);
    }

    scheduler.reconciliation_scan_steps = 0;
    try std.testing.expectEqual(total, try scheduler.invalidateSubtree(lease, "/root/subtree"));
    try std.testing.expectEqual(@as(usize, 0), scheduler.queuedCount());
    try std.testing.expectEqual(@as(usize, 0), scheduler.seen_directories);
    try std.testing.expect(scheduler.reconciliation_scan_steps <= 2 * total);
}

test "birth time distinguishes directory replacement from content change while preserving descendants" {
    const allocator = std.testing.allocator;
    var service = sessions.Service.init(allocator);
    defer service.deinit();
    const id = try service.createSession();
    var lease = try service.begin(id);
    defer lease.release();

    var scheduler = Scheduler.init(allocator);
    defer scheduler.deinit();
    try scheduler.begin(lease);
    _ = try scheduler.enqueueRoot(lease, "/root");
    var root = scheduler.takeNext().?;
    defer root.deinit(allocator);

    var first: discovery.SearchBatch = .{ .allocator = allocator };
    defer first.deinit();
    try first.entries.append(allocator, .{
        .name = try allocator.dupe(u8, "child"),
        .kind = .directory,
        .metadata = .{
            .device_id = 1,
            .inode_id = 2,
            .ctime_sec = 3,
            .ctime_nsec = 4,
            .birthtime_sec = 100,
            .birthtime_nsec = 5,
            .birthtime_valid = true,
        },
    });
    _ = try scheduler.enqueueChildren(lease, "/root", 0, &first);
    var original = scheduler.takeNext().?;
    defer original.deinit(allocator);
    _ = try scheduler.enqueueRoot(lease, "/root/child/grandchild");
    var grandchild = scheduler.takeNext().?;
    defer grandchild.deinit(allocator);

    var content_change: discovery.SearchBatch = .{ .allocator = allocator };
    defer content_change.deinit();
    try content_change.entries.append(allocator, .{
        .name = try allocator.dupe(u8, "child"),
        .kind = .directory,
        .metadata = .{
            .device_id = 1,
            .inode_id = 2,
            .ctime_sec = 9,
            .ctime_nsec = 10,
            .birthtime_sec = 100,
            .birthtime_nsec = 5,
            .birthtime_valid = true,
        },
    });
    _ = try scheduler.enqueueChildren(lease, "/root", 0, &content_change);
    try std.testing.expect(!content_change.entries.items[0].identity_replaced);
    try std.testing.expect(!scheduler.acceptsRevision(id, lease.generation, original.path, original.revision));
    try std.testing.expect(scheduler.acceptsRevision(id, lease.generation, grandchild.path, grandchild.revision));
    try std.testing.expectEqual(@as(usize, 1), scheduler.queuedCount());
    var reopened = scheduler.takeNext().?;
    defer reopened.deinit(allocator);
    try std.testing.expectEqualStrings(original.path, reopened.path);
    try std.testing.expect(scheduler.acceptsRevision(id, lease.generation, grandchild.path, grandchild.revision));

    var replacement: discovery.SearchBatch = .{ .allocator = allocator };
    defer replacement.deinit();
    try replacement.entries.append(allocator, .{
        .name = try allocator.dupe(u8, "child"),
        .kind = .directory,
        .metadata = .{
            .device_id = 1,
            .inode_id = 2,
            .ctime_sec = 11,
            .ctime_nsec = 12,
            .birthtime_sec = 101,
            .birthtime_nsec = 1,
            .birthtime_valid = true,
        },
    });
    _ = try scheduler.enqueueChildren(lease, "/root", 0, &replacement);
    try std.testing.expect(replacement.entries.items[0].identity_replaced);
    try std.testing.expect(!scheduler.acceptsRevision(id, lease.generation, original.path, original.revision));
    try std.testing.expect(!scheduler.acceptsRevision(id, lease.generation, reopened.path, reopened.revision));
    try std.testing.expect(!scheduler.acceptsRevision(id, lease.generation, grandchild.path, grandchild.revision));
    try std.testing.expectEqual(@as(usize, 1), scheduler.queuedCount());
}
