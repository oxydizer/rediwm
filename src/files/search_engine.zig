//! Process-owned orchestration for recursive Files searches.
//!
//! The UI thread owns this engine. Filesystem work is performed exclusively
//! by search_worker.Pool. Results are returned to the UI in bounded batches.
const std = @import("std");
const sessions = @import("search_sessions.zig");
const scheduler_mod = @import("search_scheduler.zig");
const worker = @import("search_worker.zig");
const validation = @import("search_validation.zig");
const observations_mod = @import("search_validation_observations.zig");
const Allocator = std.mem.Allocator;
const c_api = @import("c_gfx");

pub const default_workers = 2;
pub const maximum_workers = 4;
pub const work_capacity = 16;
/// One Files window may use at most half the default worker count. This
/// leaves capacity for another active window while still allowing a search
/// to keep both default workers busy.
pub const max_session_inflight: usize = 2;
/// Drain at least one full pool capacity so coalesced eventfd wakes cannot
/// leave already-completed results stranded without another notification.
pub const max_results_per_drain = work_capacity;
/// Total directory entries inspected by one search generation. The final
/// worker batch is trimmed to this exact limit before it reaches the UI.
pub const max_session_entries: usize = 6_000_000;
/// A search that actively discovers work for two minutes is stopped rather
/// than monopolizing the shared worker pool indefinitely. Paused user time is excluded.
pub const max_session_duration_ms: u64 = 120_000;
pub const validation_workers = 1;
pub const max_validation_workers = 2;
pub const validation_capacity = 16;
pub const max_pending_validations = 64;
pub const max_session_validations = 2_048;
pub const max_session_validation_inflight = 8;

pub const ResultCallback = *const fn (?*anyopaque, worker.Result) void;
pub const ValidationCallback = *const fn (?*anyopaque, validation.Result) void;

/// Every admitted attempt is pending, worker-owned or a retained observation;
/// the three never overlap and together never exceed this budget.
pub const max_validation_attempts = validation_capacity + max_pending_validations;
pub const ObservationStore = observations_mod.Store(max_validation_attempts);

/// Everything an admission promises the worker will compare against.
/// Deduplication must preserve all of it: identities compare field by field
/// (ctime included even when birth time is valid), plus the target type and
/// the explicit parent change time.
pub const ValidationEvidence = struct {
    session_id: u64,
    generation: u64,
    mutation_revision: u64,
    parent_revision: u64,
    target_revision: ?u64,
    expected: validation.Identity,
    expected_parent: validation.Identity,
    expected_is_directory: bool,
    parent_ctime_sec: i64,
    parent_ctime_nsec: i64,
    path: []const u8,

    pub fn matches(self: ValidationEvidence, other: ValidationEvidence) bool {
        return self.session_id == other.session_id and
            self.generation == other.generation and
            self.mutation_revision == other.mutation_revision and
            self.parent_revision == other.parent_revision and
            self.target_revision == other.target_revision and
            std.meta.eql(self.expected, other.expected) and
            std.meta.eql(self.expected_parent, other.expected_parent) and
            self.expected_is_directory == other.expected_is_directory and
            self.parent_ctime_sec == other.parent_ctime_sec and
            self.parent_ctime_nsec == other.parent_ctime_nsec and
            std.mem.eql(u8, self.path, other.path);
    }
};

/// Worker accounting only: a record exists while its attempt is pending or
/// worker-owned, and is removed when the completion moves to the
/// observation store. `evidence.path` is owned by the engine.
const ActiveValidation = struct {
    attempt_id: u64,
    evidence: ValidationEvidence,
};

pub const Engine = struct {
    allocator: Allocator,
    sessions: sessions.Service,
    scheduler: scheduler_mod.Scheduler,
    pool: worker.Pool,
    validation_pool: validation.Pool,
    pending_validations: std.ArrayListUnmanaged(validation.Task) = .empty,
    active_validations: std.ArrayListUnmanaged(ActiveValidation) = .empty,
    next_validation_attempt_id: u64 = 1,
    /// Completed and retired-pending results, independently owned.
    validation_observations: ObservationStore = .{},
    validation_inflight: usize = 0,
    validation_inflight_by_session: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    session_validation_work: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    leases: std.AutoHashMapUnmanaged(u64, sessions.SessionLease) = .empty,
    session_inflight: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    session_scanned_entries: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    session_started_ns: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    session_paused_started_ns: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    session_paused_total_ns: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    entry_limit: usize = max_session_entries,
    duration_limit_ms: u64 = max_session_duration_ms,
    pending_directory: ?scheduler_mod.Directory = null,
    pending_continuations: std.ArrayListUnmanaged(worker.Task) = .empty,
    inflight: usize = 0,
    capacity: usize = work_capacity,

    pub fn init(allocator: Allocator) !Engine {
        var pool = try worker.Pool.init(
            allocator,
            default_workers,
            maximum_workers,
            work_capacity,
        );
        errdefer pool.deinit();
        var validation_pool = try validation.Pool.init(
            allocator,
            validation_workers,
            max_validation_workers,
            validation_capacity,
        );
        errdefer validation_pool.deinit();
        return .{
            .allocator = allocator,
            .sessions = sessions.Service.init(allocator),
            .scheduler = scheduler_mod.Scheduler.init(allocator),
            .pool = pool,
            .validation_pool = validation_pool,
        };
    }

    /// Stops all sessions before joining the process-owned pool.
    pub fn deinit(self: *Engine) void {
        var iterator = self.leases.iterator();
        while (iterator.next()) |entry| {
            self.sessions.cancel(entry.key_ptr.*);
            self.scheduler.cancel(entry.key_ptr.*);
        }

        if (self.pending_directory) |*directory| {
            directory.deinit(self.allocator);
        }
        for (self.pending_continuations.items) |*task| task.deinit(self.allocator);
        self.pending_continuations.deinit(self.allocator);
        // Every active record is pending or owned by the pool; retained
        // observations hold no active record.
        std.debug.assert(self.active_validations.items.len ==
            self.pending_validations.items.len + self.validation_inflight);
        for (self.pending_validations.items) |*task| task.deinit(self.allocator);
        self.pending_validations.deinit(self.allocator);
        self.validation_observations.deinit();
        for (self.active_validations.items) |active| self.allocator.free(active.evidence.path);
        self.active_validations.deinit(self.allocator);

        // Outstanding workers retain their own cancellation leases.
        // Joining here is safe: this is process shutdown, not window teardown.
        self.pool.deinit();
        self.validation_pool.deinit();
        self.scheduler.deinit();

        iterator = self.leases.iterator();
        while (iterator.next()) |entry| {
            entry.value_ptr.release();
        }
        self.leases.deinit(self.allocator);
        self.session_inflight.deinit(self.allocator);
        self.session_scanned_entries.deinit(self.allocator);
        self.session_started_ns.deinit(self.allocator);
        self.session_paused_started_ns.deinit(self.allocator);
        self.session_paused_total_ns.deinit(self.allocator);
        self.validation_inflight_by_session.deinit(self.allocator);
        self.session_validation_work.deinit(self.allocator);
        self.sessions.deinit();
        self.* = undefined;
    }

    /// Registers a Files window. IDs are never reused during this process.
    pub fn createSession(self: *Engine) !u64 {
        const id = try self.sessions.createSession();
        self.session_inflight.put(self.allocator, id, 0) catch |err| {
            self.sessions.closeSession(id);
            return err;
        };
        self.session_scanned_entries.put(self.allocator, id, 0) catch |err| {
            _ = self.session_inflight.fetchRemove(id);
            self.sessions.closeSession(id);
            return err;
        };
        self.session_started_ns.put(self.allocator, id, 0) catch |err| {
            _ = self.session_scanned_entries.fetchRemove(id);
            _ = self.session_inflight.fetchRemove(id);
            self.sessions.closeSession(id);
            return err;
        };
        self.session_paused_total_ns.put(self.allocator, id, 0) catch |err| {
            _ = self.session_started_ns.fetchRemove(id);
            _ = self.session_scanned_entries.fetchRemove(id);
            _ = self.session_inflight.fetchRemove(id);
            self.sessions.closeSession(id);
            return err;
        };
        self.validation_inflight_by_session.put(self.allocator, id, 0) catch |err| {
            _ = self.session_paused_total_ns.fetchRemove(id);
            _ = self.session_started_ns.fetchRemove(id);
            _ = self.session_scanned_entries.fetchRemove(id);
            _ = self.session_inflight.fetchRemove(id);
            self.sessions.closeSession(id);
            return err;
        };
        self.session_validation_work.put(self.allocator, id, 0) catch |err| {
            _ = self.validation_inflight_by_session.fetchRemove(id);
            _ = self.session_paused_total_ns.fetchRemove(id);
            _ = self.session_started_ns.fetchRemove(id);
            _ = self.session_scanned_entries.fetchRemove(id);
            _ = self.session_inflight.fetchRemove(id);
            self.sessions.closeSession(id);
            return err;
        };
        return id;
    }

    /// Starts a new generation and queues its root directory.
    /// Replacing a query invalidates the previous generation immediately.
    pub fn start(
        self: *Engine,
        session_id: u64,
        root: []const u8,
    ) !u64 {
        var lease = try self.sessions.begin(session_id);
        defer lease.release();

        // Any failure after beginning a generation must leave the session
        // cancelled rather than registered without runnable work.
        errdefer self.cancel(session_id);

        // The root path is immutable for this generation. Workers establish
        // its filesystem identity once, then verify that identity whenever
        // they reopen the root for a new directory task.
        if (root.len == 0 or root[0] != '/') return error.InvalidSearchRoot;
        const trimmed_root = std.mem.trimEnd(u8, root, "/");
        const normalized_root = if (trimmed_root.len == 0) "/" else trimmed_root;
        try lease.setRootPath(normalized_root);

        _ = self.session_paused_started_ns.fetchRemove(session_id);
        self.discardPendingValidations(session_id);
        _ = self.validation_observations.retireBeforeGeneration(session_id, lease.generation);
        try self.scheduler.begin(lease);
        try self.session_scanned_entries.put(self.allocator, session_id, 0);
        try self.session_validation_work.put(self.allocator, session_id, 0);
        try self.session_paused_total_ns.put(self.allocator, session_id, 0);
        try self.session_started_ns.put(
            self.allocator,
            session_id,
            monotonicNs(),
        );

        if (self.leases.fetchRemove(session_id)) |previous| {
            var old = previous.value;
            old.release();
        }

        {
            var retained_lease = lease.retain();
            errdefer retained_lease.release();
            try self.leases.put(
                self.allocator,
                session_id,
                retained_lease,
            );
            retained_lease = undefined;
        }

        _ = try self.scheduler.enqueueRoot(lease, normalized_root);
        try self.pump();
        return lease.generation;
    }

    /// Invalidates the active generation without waiting for workers.
    pub fn cancel(self: *Engine, session_id: u64) void {
        _ = self.session_paused_started_ns.fetchRemove(session_id);
        self.sessions.cancel(session_id);
        self.scheduler.cancel(session_id);
        self.discardPendingValidations(session_id);
        // Cancellation retires every observation of the session, including
        // the pending attempts just retired above. Window-owned obligations
        // are cancelled by the window itself; nothing here resolves them.
        _ = self.validation_observations.retireSession(session_id);

        if (self.pending_directory) |*directory| {
            if (directory.session_id == session_id) {
                directory.deinit(self.allocator);
                self.pending_directory = null;
            }
        }

        var pending_index: usize = 0;
        while (pending_index < self.pending_continuations.items.len) {
            if (self.pending_continuations.items[pending_index].lease.id == session_id) {
                var task = self.pending_continuations.orderedRemove(pending_index);
                task.deinit(self.allocator);
            } else {
                pending_index += 1;
            }
        }

        if (self.leases.fetchRemove(session_id)) |previous| {
            var lease = previous.value;
            lease.release();
        }
    }

    /// Invalidates queued and dispatched work beneath a namespace path.
    /// In-flight results become stale through scheduler revision retirement;
    /// locally retained work is also released immediately.
    pub fn invalidateSubtree(self: *Engine, session_id: u64, root: []const u8) !usize {
        const lease = self.leases.get(session_id) orelse return error.UnknownSession;
        const removed = try self.scheduler.invalidateSubtree(lease, root);
        self.discardPendingSubtree(session_id, root);
        try self.pump();
        return removed;
    }

    /// Replaces a directory identity at the same namespace path. Old traversal
    /// revisions and pending cursors are retired before the new directory is
    /// admitted at its original depth.
    pub fn replaceDirectory(
        self: *Engine,
        session_id: u64,
        path: []const u8,
        depth: usize,
    ) !void {
        const lease = self.leases.get(session_id) orelse return error.UnknownSession;
        _ = try self.scheduler.invalidateSubtree(lease, path);
        self.discardPendingSubtree(session_id, path);
        _ = try self.scheduler.enqueueDirectoryAtDepth(lease, path, depth);
        try self.pump();
    }

    /// Admits a directory discovered where the previous entry was not a
    /// traversable directory.
    pub fn enqueueDirectory(
        self: *Engine,
        session_id: u64,
        path: []const u8,
        depth: usize,
    ) !void {
        const lease = self.leases.get(session_id) orelse return error.UnknownSession;
        _ = try self.scheduler.enqueueDirectoryAtDepth(lease, path, depth);
        try self.pump();
    }

    /// Enqueue a directory beneath a currently known parent while retaining
    /// the original traversal depth and safety budget.
    pub fn enqueueDirectoryUnderParent(
        self: *Engine,
        session_id: u64,
        path: []const u8,
        parent_path: []const u8,
    ) !void {
        const lease = self.leases.get(session_id) orelse return error.UnknownSession;
        const parent_depth = self.scheduler.depthForPath(lease, parent_path) orelse return error.UnknownParentDirectory;
        const depth = std.math.add(usize, parent_depth, 1) catch return error.SearchDepthLimit;
        _ = try self.scheduler.enqueueDirectoryAtDepth(lease, path, depth);
        try self.pump();
    }

    /// Retire a replaced directory subtree and queue its new incarnation at
    /// the depth implied by its still-current parent.
    pub fn replaceDirectoryUnderParent(
        self: *Engine,
        session_id: u64,
        path: []const u8,
        parent_path: []const u8,
    ) !void {
        const lease = self.leases.get(session_id) orelse return error.UnknownSession;
        const parent_depth = self.scheduler.depthForPath(lease, parent_path) orelse return error.UnknownParentDirectory;
        const depth = std.math.add(usize, parent_depth, 1) catch return error.SearchDepthLimit;
        _ = try self.scheduler.invalidateSubtree(lease, path);
        self.discardPendingSubtree(session_id, path);
        _ = try self.scheduler.enqueueDirectoryAtDepth(lease, path, depth);
        try self.pump();
    }

    /// Reopens one previously dispatched directory. Descendant deduplication
    /// records are retained, so the parent can rediscover children without
    /// duplicating already-known descendant work.
    pub fn reopenDirectory(self: *Engine, session_id: u64, path: []const u8) !bool {
        const lease = self.leases.get(session_id) orelse return error.UnknownSession;
        const reopened = try self.scheduler.reopenDirectory(lease, path);
        if (reopened) try self.pump();
        return reopened;
    }

    /// Returns the active traversal revision for a queued or dispatched path.
    /// Callers use this after reopening a parent so future validation tasks do
    /// not carry the retired revision token.
    pub fn revisionForPath(self: *const Engine, session_id: u64, path: []const u8) ?u64 {
        const lease = self.leases.get(session_id) orelse return null;
        return self.scheduler.revisionForPath(lease, path);
    }

    /// Submit a no-follow namespace validation against the current parent
    /// traversal revision. Validation is bounded by queue, per-session and
    /// cumulative-work limits; filesystem calls run only in validation workers.
    pub fn validatePath(
        self: *Engine,
        session_id: u64,
        path: []const u8,
        expected: validation.Identity,
        expected_is_directory: bool,
        expected_parent: validation.Identity,
        parent_ctime_sec: i64,
        parent_ctime_nsec: i64,
        parent_revision: u64,
        target_revision: ?u64,
    ) !void {
        _ = try self.admitValidationPathAtMutationRevision(session_id, path, expected, expected_is_directory, expected_parent, parent_ctime_sec, parent_ctime_nsec, parent_revision, target_revision, 0);
    }

    pub fn validatePathAtMutationRevision(
        self: *Engine,
        session_id: u64,
        path: []const u8,
        expected: validation.Identity,
        expected_is_directory: bool,
        expected_parent: validation.Identity,
        parent_ctime_sec: i64,
        parent_ctime_nsec: i64,
        parent_revision: u64,
        target_revision: ?u64,
        mutation_revision: u64,
    ) !void {
        _ = try self.admitValidationPathAtMutationRevision(session_id, path, expected, expected_is_directory, expected_parent, parent_ctime_sec, parent_ctime_nsec, parent_revision, target_revision, mutation_revision);
    }

    /// Return the exact admitted attempt, including for deduplicated submissions.
    /// Zero is never issued; exhaustion cannot wrap to an earlier attempt.
    pub fn admitValidationPathAtMutationRevision(
        self: *Engine,
        session_id: u64,
        path: []const u8,
        expected: validation.Identity,
        expected_is_directory: bool,
        expected_parent: validation.Identity,
        parent_ctime_sec: i64,
        parent_ctime_nsec: i64,
        parent_revision: u64,
        target_revision: ?u64,
        mutation_revision: u64,
    ) !u64 {
        const lease = self.leases.get(session_id) orelse return error.UnknownSession;
        if (!self.sessions.accepts(lease)) return error.CancelledSession;
        const evidence: ValidationEvidence = .{
            .session_id = session_id,
            .generation = lease.generation,
            .mutation_revision = mutation_revision,
            .parent_revision = parent_revision,
            .target_revision = target_revision,
            .expected = expected,
            .expected_parent = expected_parent,
            .expected_is_directory = expected_is_directory,
            .parent_ctime_sec = parent_ctime_sec,
            .parent_ctime_nsec = parent_ctime_nsec,
            .path = path,
        };
        if (self.findActiveValidation(evidence)) |active| return active.attempt_id;
        if (self.next_validation_attempt_id == 0) return error.ValidationAttemptIdExhausted;
        const work = self.session_validation_work.get(session_id) orelse return error.UnknownSession;
        if (work >= max_session_validations) return error.ValidationWorkLimit;
        const inflight = self.validation_inflight_by_session.get(session_id) orelse return error.UnknownSession;
        // Retained observations stay charged until consumed or retired, so a
        // completion can always be retained and saturation refuses admission
        // (the caller's obligation stays reserved) instead of losing work.
        var outstanding_for_session = inflight + self.validation_observations.countForSession(session_id);
        for (self.pending_validations.items) |task| {
            if (task.lease.id == session_id) outstanding_for_session += 1;
        }
        if (outstanding_for_session >= max_session_validation_inflight)
            return error.ValidationQueueFull;
        if (self.validationAttemptsOutstanding() >= max_validation_attempts)
            return error.ValidationQueueFull;

        var task = try validation.Task.init(
            lease,
            path,
            expected,
            expected_parent,
            expected_is_directory,
            parent_ctime_sec,
            parent_ctime_nsec,
            parent_revision,
            target_revision,
        );
        task.mutation_revision = mutation_revision;
        task.attempt_id = self.next_validation_attempt_id;
        const active_path = self.allocator.dupe(u8, path) catch {
            task.deinit(self.allocator);
            return error.OutOfMemory;
        };
        var active_evidence = evidence;
        active_evidence.path = active_path;
        self.active_validations.append(self.allocator, .{
            .attempt_id = task.attempt_id,
            .evidence = active_evidence,
        }) catch {
            self.allocator.free(active_path);
            task.deinit(self.allocator);
            return error.OutOfMemory;
        };
        const parent_path = task.parent_path orelse unreachable;
        if (!self.scheduler.acceptsRevision(
            session_id,
            lease.generation,
            parent_path,
            parent_revision,
        ) or (target_revision != null and !self.scheduler.acceptsRevision(
            session_id,
            lease.generation,
            path,
            target_revision.?,
        ))) {
            self.removeActiveValidation(task.attempt_id);
            task.deinit(self.allocator);
            return error.SupersededValidation;
        }

        if (self.validation_pool.trySubmit(task)) {
            self.markValidationSubmitted(session_id);
        } else {
            self.pending_validations.append(self.allocator, task) catch {
                self.removeActiveValidation(task.attempt_id);
                task.deinit(self.allocator);
                return error.OutOfMemory;
            };
        }
        self.session_validation_work.getPtr(session_id).?.* += 1;
        const admitted_id = task.attempt_id;
        self.next_validation_attempt_id = if (admitted_id == std.math.maxInt(u64)) 0 else admitted_id + 1;
        self.pumpValidations();
        return admitted_id;
    }

    /// Validate a traversed directory even when its own name did not match
    /// the query and therefore has no visible result-index entry.
    pub fn validateDirectoryPath(self: *Engine, session_id: u64, path: []const u8) !void {
        return self.validateDirectoryPathAtMutationRevision(session_id, path, 0);
    }

    pub fn validateDirectoryPathAtMutationRevision(self: *Engine, session_id: u64, path: []const u8, mutation_revision: u64) !void {
        _ = try self.admitDirectoryPathAtMutationRevision(session_id, path, mutation_revision);
    }

    pub fn admitDirectoryPathAtMutationRevision(self: *Engine, session_id: u64, path: []const u8, mutation_revision: u64) !u64 {
        const lease = self.leases.get(session_id) orelse return error.UnknownSession;
        const root_path = lease.rootPath() orelse return error.MissingSearchRoot;
        if (std.mem.eql(u8, root_path, path)) return error.RootValidationNotSupported;
        const parent_path = std.fs.path.dirname(path) orelse return error.InvalidValidationPath;
        const target = self.scheduler.identityForPath(lease, path) orelse return error.UnknownDirectoryIdentity;
        const root_identity = lease.rootIdentity() orelse return error.RootIdentityUnavailable;
        const parent = if (std.mem.eql(u8, parent_path, root_path)) blk: {
            const root_ctime = lease.rootChangeTime() orelse [2]i64{ 0, 0 };
            break :blk validation.Identity{
                .device = root_identity.device,
                .inode = root_identity.inode,
                .ctime_sec = root_ctime[0],
                .ctime_nsec = root_ctime[1],
                .birthtime_sec = root_identity.birthtime_sec,
                .birthtime_nsec = root_identity.birthtime_nsec,
                .birthtime_valid = root_identity.birthtime_valid,
            };
        } else blk: {
            const identity = self.scheduler.identityForPath(lease, parent_path) orelse return error.UnknownParentDirectoryIdentity;
            break :blk validation.Identity{
                .device = identity.device,
                .inode = identity.inode,
                .ctime_sec = identity.ctime_sec,
                .ctime_nsec = identity.ctime_nsec,
                .birthtime_sec = identity.birthtime_sec,
                .birthtime_nsec = identity.birthtime_nsec,
                .birthtime_valid = identity.birthtime_valid,
            };
        };
        const parent_revision = self.scheduler.revisionForPath(lease, parent_path) orelse return error.UnknownParentDirectory;
        const target_revision = self.scheduler.revisionForPath(lease, path) orelse return error.UnknownDirectoryRevision;
        return self.admitValidationPathAtMutationRevision(
            session_id,
            path,
            .{
                .device = target.device,
                .inode = target.inode,
                .ctime_sec = target.ctime_sec,
                .ctime_nsec = target.ctime_nsec,
                .birthtime_sec = target.birthtime_sec,
                .birthtime_nsec = target.birthtime_nsec,
                .birthtime_valid = target.birthtime_valid,
            },
            true,
            parent,
            parent.ctime_sec,
            parent.ctime_nsec,
            parent_revision,
            target_revision,
            mutation_revision,
        );
    }

    /// Moves every ready worker completion into the observation store.
    /// Worker accounting (in-flight counts, active record) ends here; the
    /// observation itself stays owned until it is consumed or retired.
    /// Collection is not bounded by the delivery budget: the wake was already
    /// consumed, so a completion left in the pool would have no notification.
    pub fn collectValidationCompletions(self: *Engine) usize {
        var collected: usize = 0;
        while (collected < validation_capacity) {
            const result = self.validation_pool.tryPopResult() orelse break;
            self.validation_inflight -= 1;
            if (self.validation_inflight_by_session.getPtr(result.lease.id)) |count| {
                std.debug.assert(count.* > 0);
                count.* -= 1;
            }
            self.removeActiveValidation(result.attempt_id);
            self.retainValidationObservation(result);
            collected += 1;
        }
        return collected;
    }

    /// Delivers at most `max_results` retained observations, transferring
    /// ownership of each to `callback` exactly once, round-robin by session.
    /// Delivery re-checks session, generation and traversal revisions, so an
    /// observation that became stale while retained reaches the window as
    /// cancelled or superseded. Delivery grants no publication authority.
    pub fn drainValidationResults(
        self: *Engine,
        max_results: usize,
        context: ?*anyopaque,
        callback: ValidationCallback,
    ) usize {
        if (self.collectValidationCompletions() != 0) self.pumpValidations();
        const limit = @min(max_results, validation_capacity);
        var processed: usize = 0;
        while (processed < limit) {
            var result = self.validation_observations.takeFair() orelse break;
            const stale = switch (result.outcome) {
                .cancelled, .superseded => false,
                else => !self.acceptsValidationEvidence(result),
            };
            if (stale) result.outcome = if (result.lease.isCancelled()) .cancelled else .superseded;
            processed += 1;
            callback(context, result);
        }
        self.pumpValidations();
        return processed;
    }

    pub fn validationWakeFd(self: *const Engine) std.posix.fd_t {
        return self.validation_pool.wakeFd();
    }

    pub fn drainValidationWake(self: *Engine) u64 {
        return self.validation_pool.drainWake();
    }

    /// True while retained observations await delivery; the event loop polls
    /// without blocking until they are drained.
    pub fn hasRetainedValidationObservations(self: *const Engine) bool {
        return self.validation_observations.count != 0;
    }

    fn validationAttemptsOutstanding(self: *const Engine) usize {
        return self.validation_inflight + self.pending_validations.items.len + self.validation_observations.count;
    }

    fn acceptsValidationEvidence(self: *Engine, result: validation.Result) bool {
        return self.sessions.accepts(result.lease) and
            self.scheduler.acceptsRevision(
                result.lease.id,
                result.lease.generation,
                result.parent_path,
                result.parent_revision,
            ) and (result.target_revision == null or self.scheduler.acceptsRevision(
            result.lease.id,
            result.lease.generation,
            result.path,
            result.target_revision.?,
        ));
    }

    /// Admission charged this attempt against `max_validation_attempts`, so a
    /// slot exists. Failure is an accounting violation, not saturation.
    fn retainValidationObservation(self: *Engine, result: validation.Result) void {
        self.validation_observations.retain(result) catch
            @panic("validation observation retained beyond its admitted budget");
    }

    fn retirePendingValidation(self: *Engine, index: usize, cancelled: bool) void {
        const task = self.pending_validations.orderedRemove(index);
        self.removeActiveValidation(task.attempt_id);
        self.retainValidationObservation(validation.retirePending(task, if (cancelled) .cancelled else .superseded));
    }

    fn pumpValidations(self: *Engine) void {
        var index: usize = 0;
        while (index < self.pending_validations.items.len) {
            const task = self.pending_validations.items[index];
            const path = task.path orelse unreachable;
            const parent_path = task.parent_path orelse unreachable;
            if (!self.sessions.accepts(task.lease) or
                !self.scheduler.acceptsRevision(
                    task.lease.id,
                    task.lease.generation,
                    parent_path,
                    task.parent_revision,
                ) or (task.target_revision != null and !self.scheduler.acceptsRevision(
                    task.lease.id,
                    task.lease.generation,
                    path,
                    task.target_revision.?,
                )))
            {
                self.retirePendingValidation(index, task.lease.isCancelled());
                continue;
            }
            if (!self.validation_pool.trySubmit(task)) {
                index += 1;
                continue;
            }
            _ = self.pending_validations.orderedRemove(index);
            self.markValidationSubmitted(task.lease.id);
        }
    }

    fn markValidationSubmitted(self: *Engine, session_id: u64) void {
        self.validation_inflight += 1;
        if (self.validation_inflight_by_session.getPtr(session_id)) |count| count.* += 1;
    }

    fn findActiveValidation(self: *const Engine, evidence: ValidationEvidence) ?ActiveValidation {
        for (self.active_validations.items) |active| {
            if (active.evidence.matches(evidence)) return active;
        }
        return null;
    }

    /// Callers are the two places an attempt leaves worker accounting
    /// (completion collection, pending retirement) and admission rollback.
    /// Each removes a record it knows exists, so a miss is an internal
    /// accounting violation. Stale observations never reach this function:
    /// they are judged at delivery, after their record is already gone.
    fn removeActiveValidation(self: *Engine, attempt_id: u64) void {
        std.debug.assert(attempt_id != 0);
        for (self.active_validations.items, 0..) |active, index| {
            if (active.attempt_id != attempt_id) continue;
            self.allocator.free(active.evidence.path);
            _ = self.active_validations.orderedRemove(index);
            return;
        }
        @panic("validation accounting has no active record for this attempt");
    }

    fn discardPendingValidations(self: *Engine, session_id: u64) void {
        var index: usize = 0;
        while (index < self.pending_validations.items.len) {
            if (self.pending_validations.items[index].lease.id == session_id) {
                self.retirePendingValidation(index, true);
            } else {
                index += 1;
            }
        }
    }

    fn discardPendingSubtree(self: *Engine, session_id: u64, root: []const u8) void {
        if (self.pending_directory) |*directory| {
            if (directory.session_id == session_id and pathWithin(root, directory.path)) {
                directory.deinit(self.allocator);
                self.pending_directory = null;
            }
        }

        var index: usize = 0;
        while (index < self.pending_continuations.items.len) {
            const task = self.pending_continuations.items[index];
            const path = task.path orelse {
                index += 1;
                continue;
            };
            if (task.lease.id == session_id and pathWithin(root, path)) {
                var stale = self.pending_continuations.orderedRemove(index);
                stale.deinit(self.allocator);
            } else {
                index += 1;
            }
        }

        index = 0;
        while (index < self.pending_validations.items.len) {
            const task = self.pending_validations.items[index];
            const path = task.path orelse {
                index += 1;
                continue;
            };
            if (task.lease.id == session_id and pathWithin(root, path)) {
                self.retirePendingValidation(index, task.lease.isCancelled());
            } else {
                index += 1;
            }
        }
    }

    /// Stops dispatching new work for a session without discarding queued
    /// directories or worker continuations. Already-running workers finish
    /// their bounded batches; their results remain available to the UI.
    pub fn pauseSession(self: *Engine, session_id: u64) !void {
        if (!self.session_inflight.contains(session_id)) return error.UnknownSession;
        if (self.session_paused_started_ns.contains(session_id)) return;
        const now_ns = monotonicNs();
        try self.session_paused_started_ns.put(self.allocator, session_id, now_ns);
    }

    /// Resumes a paused session and immediately fills available worker slots.
    /// Paused time is excluded from the session's active-work time budget.
    pub fn resumeSession(self: *Engine, session_id: u64) void {
        const paused_at = self.session_paused_started_ns.fetchRemove(session_id) orelse return;
        const now_ns = monotonicNs();
        if (self.session_paused_total_ns.getPtr(session_id)) |total| {
            total.* +|= now_ns -| paused_at.value;
        }
        self.pump() catch {};
    }

    /// Closes a window and removes its session identity.
    pub fn closeSession(self: *Engine, session_id: u64) void {
        self.cancel(session_id);
        self.sessions.closeSession(session_id);
        _ = self.session_inflight.fetchRemove(session_id);
        _ = self.session_scanned_entries.fetchRemove(session_id);
        _ = self.session_started_ns.fetchRemove(session_id);
        _ = self.session_paused_total_ns.fetchRemove(session_id);
        _ = self.session_paused_started_ns.fetchRemove(session_id);
        _ = self.validation_inflight_by_session.fetchRemove(session_id);
        _ = self.session_validation_work.fetchRemove(session_id);
    }

    /// Dispatches queued directories while bounded worker capacity remains.
    ///
    /// A failed nonblocking submission retains the task for the next pump;
    /// it never loses a directory or waits for a worker.
    fn acceptsTask(self: *Engine, task: worker.Task) bool {
        const path = task.path orelse return false;
        return self.sessions.accepts(task.lease) and
            self.scheduler.acceptsRevision(task.lease.id, task.lease.generation, path, task.revision);
    }

    fn acceptsResult(self: *Engine, result: worker.Result) bool {
        const path = result.directory_path orelse return false;
        return self.sessions.accepts(result.lease) and
            self.scheduler.acceptsRevision(result.lease.id, result.lease.generation, path, result.revision);
    }

    pub fn pump(self: *Engine) !void {
        while (self.inflight < self.capacity) {
            var continuation_index: usize = 0;
            var submitted_continuation = false;
            while (continuation_index < self.pending_continuations.items.len) {
                const task = self.pending_continuations.items[continuation_index];
                if (!self.acceptsTask(task)) {
                    var stale = self.pending_continuations.orderedRemove(continuation_index);
                    stale.deinit(self.allocator);
                    continue;
                }
                if (!sessionCanDispatch(@ptrCast(self), task.lease.id)) {
                    continuation_index += 1;
                    continue;
                }
                if (!self.pool.trySubmit(task)) break;
                _ = self.pending_continuations.orderedRemove(continuation_index);
                self.inflight += 1;
                self.markSubmitted(task.lease.id);
                submitted_continuation = true;
                break;
            }
            if (submitted_continuation) continue;

            var directory = if (self.pending_directory) |pending| blk: {
                if (sessionCanDispatch(@ptrCast(self), pending.session_id)) {
                    self.pending_directory = null;
                    break :blk pending;
                }
                break :blk self.scheduler.takeNextEligible(
                    @ptrCast(self),
                    sessionCanDispatch,
                ) orelse return;
            } else self.scheduler.takeNextEligible(
                @ptrCast(self),
                sessionCanDispatch,
            ) orelse return;

            const lease = self.leases.get(directory.session_id) orelse {
                directory.deinit(self.allocator);
                continue;
            };

            if (lease.generation != directory.generation or
                !self.sessions.accepts(lease) or
                !self.scheduler.acceptsRevision(directory.session_id, directory.generation, directory.path, directory.revision))
            {
                directory.deinit(self.allocator);
                continue;
            }

            var task = worker.Task.initPath(
                self.allocator,
                lease,
                directory.path,
                directory.depth,
            ) catch |err| {
                // The scheduler has dispatched this path. Retain ownership
                // locally so the next pump can retry without losing it.
                self.pending_directory = directory;
                return err;
            };
            task.revision = directory.revision;
            directory.deinit(self.allocator);

            if (!self.pool.trySubmit(task)) {
                self.pending_continuations.append(self.allocator, task) catch {
                    var dropped = task;
                    dropped.deinit(self.allocator);
                    return error.OutOfMemory;
                };
                return;
            }

            self.inflight += 1;
            self.markSubmitted(task.lease.id);
        }
    }

    /// Collects at most max_results completions.
    ///
    /// The callback receives ownership of each accepted Result and must
    /// eventually call Result.deinit(). Stale generations are discarded.
    pub fn drainResults(
        self: *Engine,
        max_results: usize,
        context: ?*anyopaque,
        callback: ResultCallback,
    ) usize {
        const limit = @min(max_results, max_results_per_drain);
        var processed: usize = 0;

        while (processed < limit) {
            var result = self.pool.tryPopResult() orelse break;
            self.inflight -= 1;
            if (self.session_inflight.getPtr(result.lease.id)) |count| {
                std.debug.assert(count.* > 0);
                count.* -= 1;
            }
            processed += 1;

            if (!self.acceptsResult(result)) {
                result.deinit();
                continue;
            }

            // Enforce a per-generation entry budget before fanning out more
            // work or handing a large batch to the UI. The final batch is
            // trimmed so the limit is exact, not one batch-size approximate.
            const scanned = self.session_scanned_entries.getPtr(result.lease.id) orelse {
                result.failed = true;
                self.cancel(result.lease.id);
                callback(context, result);
                continue;
            };
            const remaining = self.entry_limit -| scanned.*;
            if (result.batch.entries.items.len > remaining) {
                for (result.batch.entries.items[remaining..]) |*entry| {
                    entry.deinit(result.batch.allocator);
                }
                result.batch.entries.items.len = remaining;
                result.truncated = true;
                self.cancel(result.lease.id);
            } else {
                scanned.* += result.batch.entries.items.len;
            }

            // Enforce an active-work time budget as well as the entry budget.
            // User think time while results are paused does not consume it. Keep
            // the already discovered batch, but do not fan out any more work.
            const started_ns = self.session_started_ns.get(result.lease.id) orelse 0;
            const now_ns = monotonicNs();
            const paused_total = self.session_paused_total_ns.get(result.lease.id) orelse 0;
            const paused_current = if (self.session_paused_started_ns.get(result.lease.id)) |paused_at|
                now_ns -| paused_at
            else
                0;
            const active_elapsed = (now_ns -| started_ns) -| paused_total -| paused_current;
            const duration_ns = self.duration_limit_ms * std.time.ns_per_ms;
            if (!result.truncated and started_ns != 0 and active_elapsed > duration_ns) {
                result.truncated = true;
                self.cancel(result.lease.id);
            }

            // Discover child directories before transferring the batch to
            // the UI. Directory count, depth and path limits are enforced by
            // the scheduler. Any limit failure terminates this generation:
            // partially enqueued work must never masquerade as a full search.
            if (!result.truncated) {
                if (result.directory_path) |directory_path| {
                    _ = self.scheduler.enqueueChildren(
                        result.lease,
                        directory_path,
                        result.depth,
                        &result.batch,
                    ) catch |err| blk: {
                        // enqueueChildren returns the number added on success.
                        // On failure, terminate the generation because some
                        // children may already have been queued.
                        switch (err) {
                            error.SearchDepthLimit, error.SearchPathTooLong, error.SessionDirectoryLimit, error.ProcessDirectoryLimit, error.SessionQueueFull, error.QueueFull, error.SessionPathMemoryLimit, error.ProcessPathMemoryLimit, error.SessionQueueMemoryLimit, error.ProcessQueueMemoryLimit => result.truncated = true,
                            else => result.failed = true,
                        }
                        self.cancel(result.lease.id);
                        break :blk 0;
                    };
                }
            }

            // Detach the current directory cursor before transferring the
            // result to the UI. The callback may pause or cancel this session,
            // so dispatch the continuation only after it has run.
            var continuation: ?worker.Task = null;
            if (!result.truncated and !result.failed) {
                continuation = result.takeContinuation() catch blk: {
                    result.failed = true;
                    self.cancel(result.lease.id);
                    break :blk null;
                };
            }

            callback(context, result);

            if (continuation) |task| {
                if (!self.acceptsTask(task)) {
                    var stale = task;
                    stale.deinit(self.allocator);
                } else if (sessionCanDispatch(@ptrCast(self), task.lease.id) and
                    self.pool.trySubmit(task))
                {
                    self.inflight += 1;
                    self.markSubmitted(task.lease.id);
                } else {
                    self.pending_continuations.append(self.allocator, task) catch {
                        var dropped = task;
                        dropped.deinit(self.allocator);
                        self.cancel(task.lease.id);
                    };
                }
            }
            self.pump() catch {};
        }

        self.pump() catch {};
        return processed;
    }

    /// A session is finished when all queued, running and uncollected work
    /// has drained. The caller must first drain worker completions.
    pub fn isIdle(self: *Engine) bool {
        return self.inflight == 0 and
            self.scheduler.queuedCount() == 0 and
            self.pending_directory == null and
            self.pending_continuations.items.len == 0 and
            self.pool.isIdle() and
            self.validation_inflight == 0 and
            self.validation_observations.count == 0 and
            self.pending_validations.items.len == 0 and
            self.active_validations.items.len == 0 and
            self.validation_pool.isIdle();
    }

    pub fn wakeFd(self: *const Engine) std.posix.fd_t {
        return self.pool.wakeFd();
    }

    pub fn drainWake(self: *Engine) u64 {
        return self.pool.drainWake();
    }

    pub fn grow(self: *Engine, stuck_after_ms: i64) usize {
        return self.pool.grow(stuck_after_ms) + self.validation_pool.grow(stuck_after_ms);
    }

    pub fn sessionIsIdle(self: *const Engine, session_id: u64) bool {
        const inflight = self.session_inflight.get(session_id) orelse return false;
        return inflight == 0 and
            self.scheduler.sessionQueuedCount(session_id) == 0 and
            (self.pending_directory == null or self.pending_directory.?.session_id != session_id) and
            !hasPendingContinuation(self, session_id) and
            (self.validation_inflight_by_session.get(session_id) orelse 0) == 0 and
            !hasPendingValidation(self, session_id) and
            !hasActiveValidationForSession(self, session_id) and
            !self.validation_observations.hasSession(session_id);
    }

    fn markSubmitted(self: *Engine, session_id: u64) void {
        if (self.session_inflight.getPtr(session_id)) |count| count.* += 1;
    }
};

fn pathWithin(root: []const u8, path: []const u8) bool {
    if (root.len == 0 or root[0] != '/' or path.len == 0 or path[0] != '/') return false;
    const trimmed = std.mem.trimEnd(u8, root, "/");
    if (trimmed.len == 0) return true;
    return std.mem.eql(u8, trimmed, path) or
        (path.len > trimmed.len and std.mem.startsWith(u8, path, trimmed) and path[trimmed.len] == '/');
}

fn hasPendingContinuation(self: *const Engine, session_id: u64) bool {
    for (self.pending_continuations.items) |task| {
        if (task.lease.id == session_id) return true;
    }
    return false;
}

fn hasActiveValidationForSession(self: *const Engine, session_id: u64) bool {
    for (self.active_validations.items) |active| {
        if (active.evidence.session_id == session_id) return true;
    }
    return false;
}

fn hasPendingValidation(self: *const Engine, session_id: u64) bool {
    for (self.pending_validations.items) |task| {
        if (task.lease.id == session_id) return true;
    }
    return false;
}

fn sessionCanDispatch(raw: ?*anyopaque, session_id: u64) bool {
    const self: *Engine = @ptrCast(@alignCast(raw.?));
    if (self.session_paused_started_ns.contains(session_id)) return false;
    const count = self.session_inflight.get(session_id) orelse return false;
    return count < max_session_inflight;
}

const monotonicNs = @import("platform").clock.monotonicNs;

const RecoveryTestContext = struct {
    new_child_seen: bool = false,
    existing_child_count: usize = 0,
};

fn collectRecoveryTestResult(raw: ?*anyopaque, result: worker.Result) void {
    const context: *RecoveryTestContext = @ptrCast(@alignCast(raw.?));
    for (result.batch.entries.items) |entry| {
        if (std.mem.eql(u8, entry.name, "new-child.txt")) context.new_child_seen = true;
        if (std.mem.eql(u8, entry.name, "child.txt")) context.existing_child_count += 1;
    }
    var owned = result;
    owned.deinit();
}

const ValidationTestContext = struct {
    last_attempt: u64 = 0,
    results: usize = 0,
    superseded: usize = 0,
    cancelled: usize = 0,
    present: usize = 0,
    absent: usize = 0,
};

fn collectValidationTestResult(raw: ?*anyopaque, result: validation.Result) void {
    const context: *ValidationTestContext = @ptrCast(@alignCast(raw.?));
    context.last_attempt = result.attempt_id;
    context.results += 1;
    switch (result.outcome) {
        .superseded => context.superseded += 1,
        .cancelled => context.cancelled += 1,
        .present => context.present += 1,
        .absent => context.absent += 1,
        else => {},
    }
    var owned = result;
    owned.deinit();
}

const TestContext = struct {
    results: usize = 0,
    entries: usize = 0,
    directories: usize = 0,
    other: usize = 0,
    failures: usize = 0,
    truncated: bool = false,
};

fn collectTestResult(raw: ?*anyopaque, result: worker.Result) void {
    const context: *TestContext = @ptrCast(@alignCast(raw.?));
    context.results += 1;
    if (result.failed) context.failures += 1;
    if (result.truncated) context.truncated = true;

    for (result.batch.entries.items) |entry| {
        context.entries += 1;
        switch (entry.kind) {
            .directory => context.directories += 1,
            .other => context.other += 1,
            .unavailable => context.failures += 1,
        }
    }

    var owned = result;
    owned.deinit();
}

const PauseTestContext = struct {
    engine: *Engine,
    session_id: u64,
    collected: TestContext = .{},
    paused: bool = false,
};

fn pauseTestResult(raw: ?*anyopaque, result: worker.Result) void {
    const context: *PauseTestContext = @ptrCast(@alignCast(raw.?));
    context.engine.pauseSession(context.session_id) catch {
        collectTestResult(@ptrCast(&context.collected), result);
        return;
    };
    context.paused = true;
    collectTestResult(@ptrCast(&context.collected), result);
}

fn createTestTree(allocator: Allocator) ![:0]u8 {
    const c = @import("c_gfx");
    var buffer: [256]u8 = undefined;
    const template = "/tmp/rediwm_search_engine_XXXXXX\x00";
    @memcpy(buffer[0..template.len], template);

    const root_ptr = c.mkdtemp(@ptrCast(&buffer)) orelse
        return error.MkdtempFailed;
    const root = try allocator.dupeSentinel(u8, std.mem.span(root_ptr), 0);
    errdefer allocator.free(root);

    const child = try std.fmt.allocPrintSentinel(
        allocator,
        "{s}/nested",
        .{root},
        0,
    );
    defer allocator.free(child);

    if (c.mkdir(child, 0o700) != 0) return error.DirectoryCreateFailed;

    const paths = [_][]const u8{
        "root.txt",
        "nested/child.txt",
    };

    for (paths) |relative| {
        const path = try std.fmt.allocPrintSentinel(
            allocator,
            "{s}/{s}",
            .{ root, relative },
            0,
        );
        defer allocator.free(path);

        const fd = c.open(
            path,
            c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC,
            @as(c_uint, 0o600),
        );
        if (fd < 0) return error.FileCreateFailed;
        _ = c.close(fd);
    }

    return root;
}

fn destroyTestTree(allocator: Allocator, root: [:0]const u8) void {
    const c = @import("c_gfx");

    const paths = [_][]const u8{
        "root.txt",
        "nested/child.txt",
        "nested",
    };

    for (paths) |relative| {
        const path = std.fmt.allocPrintSentinel(
            allocator,
            "{s}/{s}",
            .{ root, relative },
            0,
        ) catch continue;
        defer allocator.free(path);

        if (std.mem.eql(u8, relative, "nested")) {
            _ = c.rmdir(path);
        } else {
            _ = c.unlink(path);
        }
    }

    _ = c.rmdir(root);
    allocator.free(root);
}

fn createWideTestTree(
    allocator: Allocator,
    child_count: usize,
) ![:0]u8 {
    const c = @import("c_gfx");
    var buffer: [256]u8 = undefined;
    const template = "/tmp/rediwm_search_wide_XXXXXX\x00";
    @memcpy(buffer[0..template.len], template);

    const root_ptr = c.mkdtemp(@ptrCast(&buffer)) orelse
        return error.MkdtempFailed;
    const root = try allocator.dupeSentinel(u8, std.mem.span(root_ptr), 0);

    var created: usize = 0;
    errdefer {
        for (0..created) |i| {
            const path = std.fmt.allocPrintSentinel(
                allocator,
                "{s}/child-{d}",
                .{ root, i },
                0,
            ) catch continue;
            defer allocator.free(path);
            _ = c.rmdir(path);
        }
        _ = c.rmdir(root);
        allocator.free(root);
    }

    for (0..child_count) |i| {
        const path = try std.fmt.allocPrintSentinel(
            allocator,
            "{s}/child-{d}",
            .{ root, i },
            0,
        );
        defer allocator.free(path);

        if (c.mkdir(path, 0o700) != 0)
            return error.DirectoryCreateFailed;
        created += 1;
    }

    return root;
}

fn destroyWideTestTree(
    allocator: Allocator,
    root: [:0]const u8,
    child_count: usize,
) void {
    const c = @import("c_gfx");
    for (0..child_count) |i| {
        const path = std.fmt.allocPrintSentinel(
            allocator,
            "{s}/child-{d}",
            .{ root, i },
            0,
        ) catch continue;
        defer allocator.free(path);
        _ = c.rmdir(path);
    }
    _ = c.rmdir(root);
    allocator.free(root);
}

fn drainUntilIdle(
    engine: *Engine,
    context: *TestContext,
) !void {
    const start_ns = monotonicNs();

    while (true) {
        _ = engine.drainResults(
            max_results_per_drain,
            @ptrCast(context),
            collectTestResult,
        );

        if (engine.isIdle()) return;

        if (monotonicNs() - start_ns > 10 * std.time.ns_per_s)
            return error.SearchTimedOut;

        var delay: c_api.struct_timespec = .{
            .tv_sec = 0,
            .tv_nsec = 1_000_000,
        };
        _ = c_api.nanosleep(&delay, null);
    }
}

test "search engine recursively traverses independent sessions" {
    const allocator = std.testing.allocator;
    const first_root = try createTestTree(allocator);
    defer destroyTestTree(allocator, first_root);
    const second_root = try createTestTree(allocator);
    defer destroyTestTree(allocator, second_root);

    var engine = try Engine.init(allocator);
    defer engine.deinit();

    const first_id = try engine.createSession();
    const second_id = try engine.createSession();

    _ = try engine.start(first_id, first_root);
    _ = try engine.start(second_id, second_root);

    var context: TestContext = .{};
    try drainUntilIdle(&engine, &context);

    // Each tree produces one root batch and one nested-directory batch.
    try std.testing.expectEqual(@as(usize, 4), context.results);
    try std.testing.expectEqual(@as(usize, 6), context.entries);
    try std.testing.expectEqual(@as(usize, 2), context.directories);
    try std.testing.expectEqual(@as(usize, 4), context.other);
    try std.testing.expectEqual(@as(usize, 0), context.failures);
}

test "search engine cancellation discards late worker results" {
    const allocator = std.testing.allocator;
    const root = try createTestTree(allocator);
    defer destroyTestTree(allocator, root);

    var engine = try Engine.init(allocator);
    defer engine.deinit();

    const session_id = try engine.createSession();
    _ = try engine.start(session_id, root);

    // Cancellation must not wait for the worker or deliver its result.
    engine.cancel(session_id);

    var context: TestContext = .{};
    try drainUntilIdle(&engine, &context);

    try std.testing.expectEqual(@as(usize, 0), context.results);
    try std.testing.expectEqual(@as(usize, 0), context.entries);
    try std.testing.expect(engine.isIdle());
}

test "search engine replacement delivers only the latest generation" {
    const allocator = std.testing.allocator;
    const old_root = try createTestTree(allocator);
    defer destroyTestTree(allocator, old_root);
    const new_root = try createTestTree(allocator);
    defer destroyTestTree(allocator, new_root);

    var engine = try Engine.init(allocator);
    defer engine.deinit();

    const session_id = try engine.createSession();
    const old_generation = try engine.start(session_id, old_root);
    const new_generation = try engine.start(session_id, new_root);

    try std.testing.expect(new_generation > old_generation);

    var context: TestContext = .{};
    try drainUntilIdle(&engine, &context);

    try std.testing.expectEqual(@as(usize, 2), context.results);
    try std.testing.expectEqual(@as(usize, 3), context.entries);
    try std.testing.expectEqual(@as(usize, 1), context.directories);
    try std.testing.expectEqual(@as(usize, 2), context.other);
    try std.testing.expectEqual(@as(usize, 0), context.failures);
    try std.testing.expect(engine.isIdle());
}

test "search engine reports an inaccessible root and becomes idle" {
    const allocator = std.testing.allocator;
    const c = @import("c_gfx");

    var buffer: [256]u8 = undefined;
    const template = "/tmp/rediwm_search_missing_XXXXXX\x00";
    @memcpy(buffer[0..template.len], template);
    const base = c.mkdtemp(@ptrCast(&buffer)) orelse
        return error.MkdtempFailed;
    defer _ = c.rmdir(base);

    const missing = try std.fmt.allocPrintSentinel(
        allocator,
        "{s}/missing",
        .{std.mem.span(base)},
        0,
    );
    defer allocator.free(missing);

    var engine = try Engine.init(allocator);
    defer engine.deinit();

    const session_id = try engine.createSession();
    _ = try engine.start(session_id, missing);

    var context: TestContext = .{};
    try drainUntilIdle(&engine, &context);

    try std.testing.expectEqual(@as(usize, 1), context.results);
    try std.testing.expectEqual(@as(usize, 0), context.entries);
    try std.testing.expectEqual(@as(usize, 1), context.failures);
    try std.testing.expect(engine.isIdle());
}

test "search engine drains recursive work beyond pool capacity" {
    const allocator = std.testing.allocator;
    const child_count = 40;
    const root = try createWideTestTree(allocator, child_count);
    defer destroyWideTestTree(allocator, root, child_count);

    var engine = try Engine.init(allocator);
    defer engine.deinit();

    const session_id = try engine.createSession();
    _ = try engine.start(session_id, root);

    var context: TestContext = .{};
    try drainUntilIdle(&engine, &context);

    // One root batch plus one completion for every child directory.
    try std.testing.expectEqual(child_count + 1, context.results);
    try std.testing.expectEqual(child_count, context.entries);
    try std.testing.expectEqual(child_count, context.directories);
    try std.testing.expectEqual(@as(usize, 0), context.other);
    try std.testing.expectEqual(@as(usize, 0), context.failures);
    try std.testing.expect(engine.isIdle());
}

test "search engine cancellation discards recursive work under load" {
    const allocator = std.testing.allocator;
    const child_count = 40;
    const root = try createWideTestTree(allocator, child_count);
    defer destroyWideTestTree(allocator, root, child_count);

    var engine = try Engine.init(allocator);
    defer engine.deinit();

    const session_id = try engine.createSession();
    _ = try engine.start(session_id, root);

    var context: TestContext = .{};

    // Wait until the root result has been accepted. Processing it schedules
    // child directories and fills the bounded worker queue.
    const started = monotonicNs();

    while (context.results == 0) {
        _ = engine.drainResults(1, @ptrCast(&context), collectTestResult);

        if (context.results != 0) break;

        if (monotonicNs() - started > 10 * std.time.ns_per_s)
            return error.SearchTimedOut;

        var delay: c_api.struct_timespec = .{
            .tv_sec = 0,
            .tv_nsec = 1_000_000,
        };
        _ = c_api.nanosleep(&delay, null);
    }

    // The root has fanned out into child work. Cancellation must discard
    // both queued directories and any worker results that arrive later.
    engine.cancel(session_id);
    try drainUntilIdle(&engine, &context);

    try std.testing.expectEqual(@as(usize, 1), context.results);
    try std.testing.expectEqual(child_count, context.directories);
    try std.testing.expectEqual(@as(usize, 0), context.failures);
    try std.testing.expect(engine.isIdle());
}

test "search engine trims the final batch at the per-session entry limit" {
    const allocator = std.testing.allocator;
    const root = try createTestTree(allocator);
    defer destroyTestTree(allocator, root);

    var engine = try Engine.init(allocator);
    defer engine.deinit();
    engine.entry_limit = 1;

    const session_id = try engine.createSession();
    _ = try engine.start(session_id, root);

    var context: TestContext = .{};
    try drainUntilIdle(&engine, &context);

    try std.testing.expectEqual(@as(usize, 1), context.results);
    try std.testing.expectEqual(@as(usize, 1), context.entries);
    try std.testing.expect(context.truncated);
    try std.testing.expectEqual(@as(usize, 0), context.failures);
    try std.testing.expect(engine.isIdle());
}

test "search engine stops a generation when its time budget expires" {
    const allocator = std.testing.allocator;
    const root = try createTestTree(allocator);
    defer destroyTestTree(allocator, root);

    var engine = try Engine.init(allocator);
    defer engine.deinit();
    engine.duration_limit_ms = 0;

    const session_id = try engine.createSession();
    _ = try engine.start(session_id, root);

    var context: TestContext = .{};
    try drainUntilIdle(&engine, &context);

    try std.testing.expectEqual(@as(usize, 1), context.results);
    try std.testing.expectEqual(@as(usize, 2), context.entries);
    try std.testing.expect(context.truncated);
    try std.testing.expect(engine.isIdle());
}

test "closing a search session discards in-flight recursive completions" {
    const allocator = std.testing.allocator;
    const child_count = 40;
    const root = try createWideTestTree(allocator, child_count);
    defer destroyWideTestTree(allocator, root, child_count);

    var engine = try Engine.init(allocator);
    defer engine.deinit();

    const session_id = try engine.createSession();
    _ = try engine.start(session_id, root);

    var context: TestContext = .{};
    const started = monotonicNs();

    while (context.results == 0) {
        _ = engine.drainResults(1, @ptrCast(&context), collectTestResult);

        if (context.results != 0) break;

        if (monotonicNs() - started > 10 * std.time.ns_per_s)
            return error.SearchTimedOut;

        var delay: c_api.struct_timespec = .{
            .tv_sec = 0,
            .tv_nsec = 1_000_000,
        };
        _ = c_api.nanosleep(&delay, null);
    }

    // The root completion has queued and submitted child work. Closing the
    // window must invalidate the session without waiting for those workers.
    engine.closeSession(session_id);
    try std.testing.expect(!engine.sessionIsIdle(session_id));

    try drainUntilIdle(&engine, &context);

    // Only the root completion was delivered; all late child completions
    // were rejected after the session identity was removed.
    try std.testing.expectEqual(@as(usize, 1), context.results);
    try std.testing.expect(engine.isIdle());
}

test "search engine limits one session without starving another" {
    const allocator = std.testing.allocator;
    const first_root = try createWideTestTree(allocator, 40);
    defer destroyWideTestTree(allocator, first_root, 40);
    const second_root = try createTestTree(allocator);
    defer destroyTestTree(allocator, second_root);

    var engine = try Engine.init(allocator);
    defer engine.deinit();

    const first_id = try engine.createSession();
    const second_id = try engine.createSession();
    _ = try engine.start(first_id, first_root);

    var context: TestContext = .{};
    const started = monotonicNs();
    while (context.results == 0) {
        _ = engine.drainResults(1, @ptrCast(&context), collectTestResult);
        if (context.results != 0) break;
        const now = monotonicNs();
        if (now -| started > 10 * std.time.ns_per_s)
            return error.SearchTimedOut;
        var delay: c_api.struct_timespec = .{
            .tv_sec = 0,
            .tv_nsec = 1_000_000,
        };
        _ = c_api.nanosleep(&delay, null);
    }

    // The first search has many queued child directories, but may occupy no
    // more than its two in-flight slots.
    try std.testing.expectEqual(
        max_session_inflight,
        engine.session_inflight.get(first_id).?,
    );

    _ = try engine.start(second_id, second_root);

    // The scheduler skips the saturated first session and dispatches the
    // second session's root instead of letting the first fill the whole pool.
    try std.testing.expectEqual(
        max_session_inflight,
        engine.session_inflight.get(first_id).?,
    );
    try std.testing.expectEqual(@as(usize, 1), engine.session_inflight.get(second_id).?);

    try drainUntilIdle(&engine, &context);

    try std.testing.expectEqual(@as(usize, 43), context.results);
    try std.testing.expectEqual(@as(usize, 43), context.entries);
    try std.testing.expectEqual(@as(usize, 0), context.failures);
    try std.testing.expect(engine.isIdle());
}

test "search engine pauses queued work and resumes it on demand" {
    const allocator = std.testing.allocator;
    const child_count = 40;
    const root = try createWideTestTree(allocator, child_count);
    defer destroyWideTestTree(allocator, root, child_count);

    var engine = try Engine.init(allocator);
    defer engine.deinit();

    const session_id = try engine.createSession();
    _ = try engine.start(session_id, root);

    var context: PauseTestContext = .{
        .engine = &engine,
        .session_id = session_id,
    };
    const started = monotonicNs();
    while (!context.paused) {
        _ = engine.drainResults(1, @ptrCast(&context), pauseTestResult);
        if (context.paused) break;
        const now = monotonicNs();
        if (now -| started > 10 * std.time.ns_per_s)
            return error.SearchTimedOut;
        var delay: c_api.struct_timespec = .{
            .tv_sec = 0,
            .tv_nsec = 1_000_000,
        };
        _ = c_api.nanosleep(&delay, null);
    }

    // The root result has queued child directories. Pausing prevents those
    // queued tasks from consuming worker capacity.
    try std.testing.expect(context.paused);
    try std.testing.expectEqual(@as(usize, 0), engine.session_inflight.get(session_id).?);
    try std.testing.expect(engine.scheduler.sessionQueuedCount(session_id) > 0);
    try std.testing.expect(!engine.sessionIsIdle(session_id));

    engine.resumeSession(session_id);
    try drainUntilIdle(&engine, &context.collected);

    try std.testing.expectEqual(child_count + 1, context.collected.results);
    try std.testing.expectEqual(child_count, context.collected.entries);
    try std.testing.expectEqual(@as(usize, 0), context.collected.failures);
    try std.testing.expect(engine.isIdle());
}


test "search engine replaces directories and recovers a parent without duplicate traversal" {
    const allocator = std.testing.allocator;
    const root = try createTestTree(allocator);
    defer destroyTestTree(allocator, root);
    const nested = try std.fmt.allocPrintSentinel(allocator, "{s}/nested", .{root}, 0);
    defer allocator.free(nested);

    var engine = try Engine.init(allocator);
    defer engine.deinit();
    const session_id = try engine.createSession();
    _ = try engine.start(session_id, root);

    var context: TestContext = .{};
    try drainUntilIdle(&engine, &context);
    try std.testing.expectEqual(@as(usize, 2), context.results);
    try std.testing.expectEqual(@as(usize, 3), context.entries);

    context = .{};
    try engine.replaceDirectory(session_id, nested, 1);
    try drainUntilIdle(&engine, &context);
    try std.testing.expectEqual(@as(usize, 1), context.results);
    try std.testing.expectEqual(@as(usize, 1), context.entries);
    try std.testing.expectEqual(@as(usize, 0), context.failures);

    try std.testing.expectEqual(@as(usize, 1), try engine.invalidateSubtree(session_id, nested));
    try std.testing.expect(engine.sessionIsIdle(session_id));

    context = .{};
    try std.testing.expect(try engine.reopenDirectory(session_id, root));
    try drainUntilIdle(&engine, &context);
    try std.testing.expectEqual(@as(usize, 2), context.results);
    try std.testing.expectEqual(@as(usize, 3), context.entries);
    try std.testing.expectEqual(@as(usize, 0), context.failures);
    try std.testing.expect(engine.sessionIsIdle(session_id));
}


test "validation workers reject results after the parent traversal revision changes" {
    const allocator = std.testing.allocator;
    const root = try createTestTree(allocator);
    defer destroyTestTree(allocator, root);
    const file_path = try std.fmt.allocPrintSentinel(allocator, "{s}/root.txt", .{root}, 0);
    defer allocator.free(file_path);

    var engine = try Engine.init(allocator);
    defer engine.deinit();
    const session_id = try engine.createSession();
    _ = try engine.start(session_id, root);
    var traversal: TestContext = .{};
    try drainUntilIdle(&engine, &traversal);

    var root_cursor = try @import("io_discovery.zig").Cursor.open(root);
    defer root_cursor.deinit();
    var root_stat: c_api.struct_stat = undefined;
    if (c_api.fstat(root_cursor.fd, &root_stat) != 0) return error.StatFailed;
    var file_stat: c_api.struct_stat = undefined;
    if (c_api.fstatat(root_cursor.fd, "root.txt", &file_stat, c_api.AT_SYMLINK_NOFOLLOW) != 0)
        return error.StatFailed;

    const expected: validation.Identity = .{
        .device = @intCast(file_stat.st_dev),
        .inode = @intCast(file_stat.st_ino),
        .ctime_sec = @intCast(file_stat.st_ctim.tv_sec),
        .ctime_nsec = @intCast(file_stat.st_ctim.tv_nsec),
    };
    const parent: validation.Identity = .{
        .device = @intCast(root_stat.st_dev),
        .inode = @intCast(root_stat.st_ino),
        .ctime_sec = @intCast(root_stat.st_ctim.tv_sec),
        .ctime_nsec = @intCast(root_stat.st_ctim.tv_nsec),
    };
    const lease = engine.leases.get(session_id).?;
    const parent_revision = engine.scheduler.revisionForPath(lease, root).?;

    try engine.validatePath(
        session_id,
        file_path,
        expected,
        false,
        parent,
        parent.ctime_sec,
        parent.ctime_nsec,
        parent_revision,
        null,
    );
    try engine.validatePath(
        session_id,
        file_path,
        expected,
        false,
        parent,
        parent.ctime_sec,
        parent.ctime_nsec,
        parent_revision,
        null,
    );
    try std.testing.expectEqual(@as(usize, 1), engine.active_validations.items.len);
    // Identical traversal evidence at a new mutation revision needs new work.
    try engine.validatePathAtMutationRevision(session_id, file_path, expected, false, parent, parent.ctime_sec, parent.ctime_nsec, parent_revision, null, 42);
    try engine.validatePathAtMutationRevision(session_id, file_path, expected, false, parent, parent.ctime_sec, parent.ctime_nsec, parent_revision, null, 42);
    try std.testing.expectEqual(@as(usize, 2), engine.active_validations.items.len);
    try std.testing.expectEqual(@as(usize, 2), engine.session_validation_work.get(session_id).?);
    // Exercise exact retirement independently of worker completion order.
    const original = engine.active_validations.items[0];
    const active_path = try allocator.dupe(u8, original.evidence.path);
    var restored = original;
    restored.evidence.path = active_path;
    engine.removeActiveValidation(original.attempt_id);
    var evidence = original.evidence;
    evidence.path = file_path;
    try std.testing.expect(engine.findActiveValidation(evidence) == null);
    evidence.mutation_revision = 42;
    try std.testing.expect(engine.findActiveValidation(evidence) != null);
    // Restore the record for the actual worker completion below.
    engine.active_validations.appendAssumeCapacity(restored);
    for (2..max_session_validation_inflight) |offset| {
        var distinct_expected = expected;
        distinct_expected.ctime_sec += @intCast(offset);
        try engine.validatePath(
            session_id,
            file_path,
            distinct_expected,
            false,
            parent,
            parent.ctime_sec,
            parent.ctime_nsec,
            parent_revision,
            null,
        );
    }
    try std.testing.expectEqual(max_session_validation_inflight, engine.active_validations.items.len);
    try std.testing.expectEqual(max_session_validation_inflight, engine.session_validation_work.get(session_id).?);
    var over_limit = expected;
    over_limit.ctime_sec += 100;
    try std.testing.expectError(error.ValidationQueueFull, engine.validatePath(
        session_id,
        file_path,
        over_limit,
        false,
        parent,
        parent.ctime_sec,
        parent.ctime_nsec,
        parent_revision,
        null,
    ));

    // This advances the parent revision after submission but before result
    // publication. Whether the worker has completed or not, the old result
    // must be surfaced as superseded.
    try std.testing.expect(try engine.reopenDirectory(session_id, root));
    var validation_context: ValidationTestContext = .{};
    const started = monotonicNs();
    while (validation_context.results < max_session_validation_inflight) {
        _ = engine.drainValidationResults(
            validation_capacity,
            @ptrCast(&validation_context),
            collectValidationTestResult,
        );
        if (validation_context.results >= max_session_validation_inflight) break;
        if (monotonicNs() - started > 10 * std.time.ns_per_s) return error.ValidationTimedOut;
        var delay: c_api.struct_timespec = .{ .tv_sec = 0, .tv_nsec = 1_000_000 };
        _ = c_api.nanosleep(&delay, null);
    }
    try std.testing.expectEqual(max_session_validation_inflight, validation_context.results);
    try std.testing.expectEqual(max_session_validation_inflight, validation_context.superseded);
    try std.testing.expectEqual(@as(usize, 0), validation_context.present);
    try std.testing.expectEqual(@as(usize, 0), validation_context.absent);

    var recovered: TestContext = .{};
    try drainUntilIdle(&engine, &recovered);
    try std.testing.expect(engine.sessionIsIdle(session_id));
}


test "reopening a parent discovers new children without losing existing traversal" {
    const allocator = std.testing.allocator;
    const root = try createTestTree(allocator);
    defer destroyTestTree(allocator, root);
    const nested = try std.fmt.allocPrintSentinel(allocator, "{s}/nested", .{root}, 0);
    defer allocator.free(nested);
    const new_path = try std.fmt.allocPrintSentinel(allocator, "{s}/new-child.txt", .{nested}, 0);
    defer allocator.free(new_path);

    var engine = try Engine.init(allocator);
    defer engine.deinit();
    const session_id = try engine.createSession();
    _ = try engine.start(session_id, root);
    var initial: TestContext = .{};
    try drainUntilIdle(&engine, &initial);

    const fd = c_api.open(new_path, c_api.O_WRONLY | c_api.O_CREAT | c_api.O_EXCL | c_api.O_CLOEXEC, @as(c_uint, 0o600));
    if (fd < 0) return error.FileCreateFailed;
    _ = c_api.close(fd);
    defer _ = c_api.unlink(new_path);

    try std.testing.expect(try engine.reopenDirectory(session_id, nested));
    var recovered: RecoveryTestContext = .{};
    const started = monotonicNs();
    while (!engine.sessionIsIdle(session_id)) {
        _ = engine.drainResults(16, @ptrCast(&recovered), collectRecoveryTestResult);
        try engine.pump();
        if (monotonicNs() - started > 10 * std.time.ns_per_s) return error.SearchTimedOut;
        var delay: c_api.struct_timespec = .{ .tv_sec = 0, .tv_nsec = 1_000_000 };
        _ = c_api.nanosleep(&delay, null);
    }
    _ = engine.drainResults(16, @ptrCast(&recovered), collectRecoveryTestResult);
    try std.testing.expect(recovered.new_child_seen);
    try std.testing.expectEqual(@as(usize, 1), recovered.existing_child_count);
    try std.testing.expect(engine.sessionIsIdle(session_id));
}


test "directory validation rejects results after the target directory revision changes" {
    const allocator = std.testing.allocator;
    const root = try createTestTree(allocator);
    defer destroyTestTree(allocator, root);
    const nested = try std.fmt.allocPrintSentinel(allocator, "{s}/nested", .{root}, 0);
    defer allocator.free(nested);

    var engine = try Engine.init(allocator);
    defer engine.deinit();
    const session_id = try engine.createSession();
    _ = try engine.start(session_id, root);
    var initial: TestContext = .{};
    try drainUntilIdle(&engine, &initial);

    try engine.validateDirectoryPath(session_id, nested);
    try std.testing.expect(try engine.reopenDirectory(session_id, nested));

    var context: ValidationTestContext = .{};
    const started = monotonicNs();
    while (context.results == 0) {
        _ = engine.drainValidationResults(
            validation_capacity,
            @ptrCast(&context),
            collectValidationTestResult,
        );
        if (context.results != 0) break;
        if (monotonicNs() - started > 10 * std.time.ns_per_s) return error.ValidationTimedOut;
        var delay: c_api.struct_timespec = .{ .tv_sec = 0, .tv_nsec = 1_000_000 };
        _ = c_api.nanosleep(&delay, null);
    }
    try std.testing.expectEqual(@as(usize, 1), context.results);
    try std.testing.expectEqual(@as(usize, 1), context.superseded);

    var recovered: TestContext = .{};
    try drainUntilIdle(&engine, &recovered);
    try std.testing.expect(engine.sessionIsIdle(session_id));
}

test "validation attempt IDs deduplicate and never wrap" {
    const allocator = std.testing.allocator;
    const root = try createTestTree(allocator);
    defer destroyTestTree(allocator, root);
    var engine = try Engine.init(allocator);
    defer engine.deinit();
    const session_id = try engine.createSession();
    _ = try engine.start(session_id, root);
    var traversal: TestContext = .{};
    try drainUntilIdle(&engine, &traversal);

    const lease = engine.leases.get(session_id).?;
    const identity: validation.Identity = .{ .device = 1, .inode = 2, .ctime_sec = 3, .ctime_nsec = 4 };
    // Use a non-directory path with the root as parent. A valid admission
    // remains owned until its worker result or pending retirement is delivered.
    const root_identity = lease.rootIdentity() orelse return error.RootIdentityUnavailable;
    const root_time = lease.rootChangeTime() orelse [2]i64{ 0, 0 };
    const expected_parent: validation.Identity = .{
        .device = root_identity.device, .inode = root_identity.inode,
        .ctime_sec = root_time[0], .ctime_nsec = root_time[1],
        .birthtime_sec = root_identity.birthtime_sec,
        .birthtime_nsec = root_identity.birthtime_nsec,
        .birthtime_valid = root_identity.birthtime_valid,
    };
    const parent_revision = engine.scheduler.revisionForPath(lease, root) orelse return error.UnknownParentDirectory;
    const path = try std.fmt.allocPrint(allocator, "{s}/unseen", .{root});
    defer allocator.free(path);
    const first = try engine.admitValidationPathAtMutationRevision(
        session_id, path, identity, false, expected_parent,
        expected_parent.ctime_sec, expected_parent.ctime_nsec,
        parent_revision, null, 11,
    );
    try std.testing.expect(first != 0);
    try std.testing.expectEqual(first, try engine.admitValidationPathAtMutationRevision(
        session_id, path, identity, false, expected_parent,
        expected_parent.ctime_sec, expected_parent.ctime_nsec,
        parent_revision, null, 11,
    ));
    const second = try engine.admitValidationPathAtMutationRevision(
        session_id, path, identity, false, expected_parent,
        expected_parent.ctime_sec, expected_parent.ctime_nsec,
        parent_revision, null, 12,
    );
    try std.testing.expect(second > first);
    try std.testing.expectEqual(@as(usize, 2), engine.active_validations.items.len);

    engine.next_validation_attempt_id = std.math.maxInt(u64);
    const last = try engine.admitValidationPathAtMutationRevision(
        session_id, path, identity, false, expected_parent,
        expected_parent.ctime_sec, expected_parent.ctime_nsec,
        parent_revision, null, 13,
    );
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64)), last);
    try std.testing.expectEqual(@as(u64, 0), engine.next_validation_attempt_id);
    try std.testing.expectEqual(last, try engine.admitValidationPathAtMutationRevision(
        session_id, path, identity, false, expected_parent,
        expected_parent.ctime_sec, expected_parent.ctime_nsec,
        parent_revision, null, 13,
    ));
    try std.testing.expectError(error.ValidationAttemptIdExhausted,
        engine.admitValidationPathAtMutationRevision(
            session_id, path, identity, false, expected_parent,
            expected_parent.ctime_sec, expected_parent.ctime_nsec,
            parent_revision, null, 14,
        ));
    var outcomes: ValidationTestContext = .{};
    const started = monotonicNs();
    while (outcomes.results != 3) {
        _ = engine.drainValidationResults(validation_capacity, @ptrCast(&outcomes), collectValidationTestResult);
        if (monotonicNs() - started > 10 * std.time.ns_per_s) return error.ValidationTimedOut;
        var delay: c_api.struct_timespec = .{ .tv_sec = 0, .tv_nsec = 1_000_000 };
        _ = c_api.nanosleep(&delay, null);
    }
    try std.testing.expectEqual(@as(usize, 0), engine.active_validations.items.len);
}


test "late attempt retirement cannot remove newer identical evidence" {
    const allocator = std.testing.allocator;
    const root = try createTestTree(allocator);
    defer destroyTestTree(allocator, root);
    var engine = try Engine.init(allocator);
    defer engine.deinit();
    const session_id = try engine.createSession();
    _ = try engine.start(session_id, root);
    var traversal: TestContext = .{};
    try drainUntilIdle(&engine, &traversal);
    try queuePendingValidationForTest(&engine, session_id, 5);
    const old_id = engine.active_validations.items[0].attempt_id;
    engine.discardPendingValidations(session_id);
    // Retirement ends worker accounting at once; the observation stays owned.
    try std.testing.expectEqual(@as(usize, 0), engine.active_validations.items.len);
    try std.testing.expect(engine.validation_observations.containsAttempt(old_id));
    try queuePendingValidationForTest(&engine, session_id, 5);
    const new_id = engine.active_validations.items[0].attempt_id;
    try std.testing.expect(old_id != new_id);
    var outcomes: ValidationTestContext = .{};
    try std.testing.expectEqual(@as(usize, 1), engine.drainValidationResults(1, @ptrCast(&outcomes), collectValidationTestResult));
    try std.testing.expectEqual(old_id, outcomes.last_attempt);
    try std.testing.expect(engine.validation_observations.containsAttempt(new_id));
    try std.testing.expectEqual(@as(usize, 1), engine.drainValidationResults(1, @ptrCast(&outcomes), collectValidationTestResult));
    try std.testing.expectEqual(new_id, outcomes.last_attempt);
    try std.testing.expectEqual(@as(usize, 0), engine.active_validations.items.len);
    try std.testing.expectEqual(@as(usize, 0), engine.validation_observations.count);
}

test "pending validation retirement retains evidence and drains within budget" {
    const allocator = std.testing.allocator;
    const root = try createTestTree(allocator);
    defer destroyTestTree(allocator, root);
    var engine = try Engine.init(allocator);
    defer engine.deinit();
    const session_id = try engine.createSession();
    _ = try engine.start(session_id, root);
    var traversal: TestContext = .{};
    try drainUntilIdle(&engine, &traversal);
    for (0..3) |revision| try queuePendingValidationForTest(&engine, session_id, revision);
    engine.discardPendingValidations(session_id);
    try std.testing.expectEqual(@as(usize, 3), engine.validation_observations.count);
    try std.testing.expect(!engine.sessionIsIdle(session_id));
    var context: ValidationTestContext = .{};
    try std.testing.expectEqual(@as(usize, 1), engine.drainValidationResults(1, @ptrCast(&context), collectValidationTestResult));
    try std.testing.expectEqual(@as(usize, 2), engine.validation_observations.count);
    try std.testing.expectEqual(@as(usize, 1), context.cancelled);
    try std.testing.expectEqual(@as(usize, 2), engine.drainValidationResults(2, @ptrCast(&context), collectValidationTestResult));
    try std.testing.expectEqual(@as(usize, 3), context.cancelled);
    try std.testing.expect(engine.sessionIsIdle(session_id));
    try std.testing.expectEqual(@as(usize, 0), engine.drainValidationResults(1, @ptrCast(&context), collectValidationTestResult));
}

fn queuePendingValidationForTest(engine: *Engine, session_id: u64, revision: u64) !void {
    const allocator = engine.allocator;
    const lease = engine.leases.get(session_id).?;
    const identity: validation.Identity = .{ .device = 1, .inode = 2, .ctime_sec = 3, .ctime_nsec = 4 };
    var task = try validation.Task.init(lease, "/pending", identity, identity, false, 3, 4, 1, null);
    errdefer task.deinit(allocator);
    task.mutation_revision = revision;
    if (engine.next_validation_attempt_id == 0) return error.ValidationAttemptIdExhausted;
    task.attempt_id = engine.next_validation_attempt_id;
    engine.next_validation_attempt_id = if (task.attempt_id == std.math.maxInt(u64)) 0 else task.attempt_id + 1;
    const path = try allocator.dupe(u8, "/pending");
    errdefer allocator.free(path);
    try engine.pending_validations.ensureUnusedCapacity(allocator, 1);
    try engine.active_validations.ensureUnusedCapacity(allocator, 1);
    engine.pending_validations.appendAssumeCapacity(task);
    engine.active_validations.appendAssumeCapacity(.{
        .attempt_id = task.attempt_id,
        .evidence = .{
            .session_id = session_id,
            .generation = lease.generation,
            .mutation_revision = revision,
            .parent_revision = 1,
            .target_revision = null,
            .expected = identity,
            .expected_parent = identity,
            .expected_is_directory = false,
            .parent_ctime_sec = 3,
            .parent_ctime_nsec = 4,
            .path = path,
        },
    });
}

fn startedTestSession(engine: *Engine, root: []const u8) !u64 {
    const session_id = try engine.createSession();
    _ = try engine.start(session_id, root);
    // Other sessions may hold retained observations, so wait for this one.
    var traversal: TestContext = .{};
    const started = monotonicNs();
    while (!engine.sessionIsIdle(session_id)) {
        _ = engine.drainResults(max_results_per_drain, @ptrCast(&traversal), collectTestResult);
        try engine.pump();
        if (monotonicNs() - started > 10 * std.time.ns_per_s) return error.SearchTimedOut;
        var delay: c_api.struct_timespec = .{ .tv_sec = 0, .tv_nsec = 1_000_000 };
        _ = c_api.nanosleep(&delay, null);
    }
    return session_id;
}

/// Collects without delivering (budget zero) until `expected` completions
/// are retained or the deadline passes.
fn collectUntilRetained(engine: *Engine, expected: usize) !void {
    var ignored: ValidationTestContext = .{};
    const started = monotonicNs();
    while (engine.validation_observations.count < expected) {
        _ = engine.drainValidationResults(0, @ptrCast(&ignored), collectValidationTestResult);
        if (engine.validation_observations.count >= expected) break;
        if (monotonicNs() - started > 10 * std.time.ns_per_s) return error.ValidationTimedOut;
        var delay: c_api.struct_timespec = .{ .tv_sec = 0, .tv_nsec = 1_000_000 };
        _ = c_api.nanosleep(&delay, null);
    }
    try std.testing.expectEqual(@as(usize, 0), ignored.results);
}

test "observation budget stays charged until delivery and shutdown releases every owner" {
    const allocator = std.testing.allocator;
    const root = try createTestTree(allocator);
    defer destroyTestTree(allocator, root);
    const nested = try std.fmt.allocPrintSentinel(allocator, "{s}/nested", .{root}, 0);
    defer allocator.free(nested);
    var engine = try Engine.init(allocator);
    defer engine.deinit();
    const session_id = try startedTestSession(&engine, root);
    for (0..max_session_validation_inflight) |revision| try queuePendingValidationForTest(&engine, session_id, revision);
    engine.discardPendingValidations(session_id);
    const identity: validation.Identity = .{ .device = 1, .inode = 2, .ctime_sec = 3, .ctime_nsec = 4 };
    try std.testing.expectError(error.ValidationQueueFull, engine.validatePathAtMutationRevision(session_id, "/pending", identity, false, identity, 3, 4, 1, null, 100));
    var context: ValidationTestContext = .{};
    try std.testing.expectEqual(@as(usize, 1), engine.drainValidationResults(1, @ptrCast(&context), collectValidationTestResult));
    try std.testing.expectEqual(@as(usize, max_session_validation_inflight - 1), engine.validation_observations.count);
    try queuePendingValidationForTest(&engine, session_id, 100);
    // A second session leaves a worker-owned attempt for shutdown as well.
    const other_id = try startedTestSession(&engine, root);
    try engine.validateDirectoryPath(other_id, nested);
    // Leave pending, worker-owned and retained ownership for engine.deinit;
    // the testing allocator reports any leaked active-record path.
}

test "worker completion remains an independently owned observation after accounting ends" {
    const allocator = std.testing.allocator;
    const root = try createTestTree(allocator);
    defer destroyTestTree(allocator, root);
    const nested = try std.fmt.allocPrintSentinel(allocator, "{s}/nested", .{root}, 0);
    defer allocator.free(nested);
    var engine = try Engine.init(allocator);
    defer engine.deinit();
    const session_id = try startedTestSession(&engine, root);
    const attempt_id = try engine.admitDirectoryPathAtMutationRevision(session_id, nested, 0);

    try collectUntilRetained(&engine, 1);
    try std.testing.expectEqual(@as(usize, 0), engine.validation_inflight);
    try std.testing.expectEqual(@as(usize, 0), engine.validation_inflight_by_session.get(session_id).?);
    try std.testing.expectEqual(@as(usize, 0), engine.active_validations.items.len);
    try std.testing.expect(engine.validation_observations.containsAttempt(attempt_id));
    try std.testing.expect(engine.hasRetainedValidationObservations());
    try std.testing.expect(!engine.sessionIsIdle(session_id));
    try std.testing.expect(!engine.isIdle());

    var context: ValidationTestContext = .{};
    try std.testing.expectEqual(@as(usize, 1), engine.drainValidationResults(validation_capacity, @ptrCast(&context), collectValidationTestResult));
    try std.testing.expectEqual(attempt_id, context.last_attempt);
    try std.testing.expectEqual(@as(usize, 1), context.present);
    try std.testing.expectEqual(@as(usize, 0), engine.drainValidationResults(validation_capacity, @ptrCast(&context), collectValidationTestResult));
    try std.testing.expectEqual(@as(usize, 1), context.results);
    try std.testing.expect(engine.sessionIsIdle(session_id));
}

test "bounded delivery collects every ready completion so a consumed wake cannot strand one" {
    const allocator = std.testing.allocator;
    const root = try createTestTree(allocator);
    defer destroyTestTree(allocator, root);
    const nested = try std.fmt.allocPrintSentinel(allocator, "{s}/nested", .{root}, 0);
    defer allocator.free(nested);
    var engine = try Engine.init(allocator);
    defer engine.deinit();
    const session_id = try startedTestSession(&engine, root);
    _ = try engine.admitDirectoryPathAtMutationRevision(session_id, nested, 1);
    _ = try engine.admitDirectoryPathAtMutationRevision(session_id, nested, 2);
    var woken: u64 = 0;
    const started = monotonicNs();
    while (woken < 2) {
        woken += engine.drainValidationWake();
        if (woken >= 2) break;
        if (monotonicNs() - started > 10 * std.time.ns_per_s) return error.ValidationTimedOut;
        var delay: c_api.struct_timespec = .{ .tv_sec = 0, .tv_nsec = 1_000_000 };
        _ = c_api.nanosleep(&delay, null);
    }
    // Both wakes are consumed. A one-result budget must still take both
    // completions out of the pool, leaving the remainder visibly retained.
    var context: ValidationTestContext = .{};
    try std.testing.expectEqual(@as(usize, 1), engine.drainValidationResults(1, @ptrCast(&context), collectValidationTestResult));
    try std.testing.expectEqual(@as(usize, 0), engine.validation_inflight);
    try std.testing.expectEqual(@as(usize, 1), engine.validation_observations.count);
    try std.testing.expect(engine.hasRetainedValidationObservations());
    try std.testing.expectEqual(@as(usize, 1), engine.drainValidationResults(1, @ptrCast(&context), collectValidationTestResult));
    try std.testing.expect(!engine.hasRetainedValidationObservations());
}

test "generation replacement retires old observations without touching the new generation" {
    const allocator = std.testing.allocator;
    const root = try createTestTree(allocator);
    defer destroyTestTree(allocator, root);
    var engine = try Engine.init(allocator);
    defer engine.deinit();
    const session_id = try startedTestSession(&engine, root);
    for (0..3) |revision| try queuePendingValidationForTest(&engine, session_id, revision);
    engine.discardPendingValidations(session_id);
    try std.testing.expectEqual(@as(usize, 3), engine.validation_observations.count);

    const generation = try engine.start(session_id, root);
    try std.testing.expectEqual(@as(usize, 0), engine.validation_observations.count);
    var traversal: TestContext = .{};
    try drainUntilIdle(&engine, &traversal);
    try queuePendingValidationForTest(&engine, session_id, 0);
    const current_id = engine.active_validations.items[0].attempt_id;
    engine.discardPendingValidations(session_id);
    // Replacing again at the same generation boundary keeps current work.
    try std.testing.expectEqual(@as(usize, 0), engine.validation_observations.retireBeforeGeneration(session_id, generation));
    var context: ValidationTestContext = .{};
    try std.testing.expectEqual(@as(usize, 1), engine.drainValidationResults(1, @ptrCast(&context), collectValidationTestResult));
    try std.testing.expectEqual(current_id, context.last_attempt);
}

test "session cancellation retires all of its observations and no other session's" {
    const allocator = std.testing.allocator;
    const root = try createTestTree(allocator);
    defer destroyTestTree(allocator, root);
    var engine = try Engine.init(allocator);
    defer engine.deinit();
    const cancelled_id = try startedTestSession(&engine, root);
    const surviving_id = try startedTestSession(&engine, root);
    for (0..4) |revision| try queuePendingValidationForTest(&engine, cancelled_id, revision);
    engine.discardPendingValidations(cancelled_id);
    try queuePendingValidationForTest(&engine, surviving_id, 0);
    const surviving_attempt = engine.active_validations.items[0].attempt_id;
    engine.discardPendingValidations(surviving_id);
    // A pending attempt of the cancelled session also retires, not leaks.
    try queuePendingValidationForTest(&engine, cancelled_id, 9);

    engine.cancel(cancelled_id);
    try std.testing.expect(!engine.validation_observations.hasSession(cancelled_id));
    try std.testing.expectEqual(@as(usize, 1), engine.validation_observations.count);
    try std.testing.expectEqual(@as(usize, 0), engine.active_validations.items.len);
    var context: ValidationTestContext = .{};
    try std.testing.expectEqual(@as(usize, 1), engine.drainValidationResults(validation_capacity, @ptrCast(&context), collectValidationTestResult));
    try std.testing.expectEqual(surviving_attempt, context.last_attempt);
}

test "global observation saturation refuses admission, keeps obligations and delivers fairly" {
    const obligations_mod = @import("search_validation_obligations.zig");
    const allocator = std.testing.allocator;
    const root = try createTestTree(allocator);
    defer destroyTestTree(allocator, root);
    var engine = try Engine.init(allocator);
    defer engine.deinit();
    const session_count = max_validation_attempts / max_session_validation_inflight;
    var ids: [session_count]u64 = undefined;
    for (&ids) |*id| {
        id.* = try startedTestSession(&engine, root);
        for (0..max_session_validation_inflight) |revision| try queuePendingValidationForTest(&engine, id.*, revision);
        engine.discardPendingValidations(id.*);
    }
    try std.testing.expect(engine.validation_observations.isFull());

    // A fresh session is under its own limit, so only the global budget refuses.
    const late_id = try startedTestSession(&engine, root);
    var obligations: obligations_mod.Store = .{};
    defer obligations.deinit(allocator);
    const key: obligations_mod.Key = .{
        .session_id = late_id, .generation = engine.leases.get(late_id).?.generation,
        .mutation_revision = 1, .parent_revision = 1, .path = "/pending", .kind = .indexed,
    };
    try obligations.reserve(allocator, key);
    const identity: validation.Identity = .{ .device = 1, .inode = 2, .ctime_sec = 3, .ctime_nsec = 4 };
    try std.testing.expectError(error.ValidationQueueFull, engine.validatePathAtMutationRevision(late_id, "/pending", identity, false, identity, 3, 4, 1, null, 1));
    try std.testing.expect(obligations.nextReserved(late_id, key.generation) != null);

    // One delivery round gives every saturated session exactly one turn.
    var served: [session_count]usize = @splat(0);
    const Collector = struct {
        ids: []const u64,
        served: []usize,
        fn collect(raw: ?*anyopaque, result: validation.Result) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            for (self.ids, 0..) |id, index| {
                if (id == result.lease.id) self.served[index] += 1;
            }
            var owned = result;
            owned.deinit();
        }
    };
    var collector: Collector = .{ .ids = &ids, .served = &served };
    try std.testing.expectEqual(session_count, engine.drainValidationResults(session_count, @ptrCast(&collector), Collector.collect));
    for (served) |count| try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expect(!engine.validation_observations.isFull());
    // Freed budget admits the retained obligation's work (here retired at once
    // because the fixture path is untraversed); the obligation is still owned.
    try queuePendingValidationForTest(&engine, late_id, 1);
    try std.testing.expectEqual(@as(usize, 1), obligations.count);
}

test "admission deduplicates only on complete evidence" {
    const allocator = std.testing.allocator;
    const root = try createTestTree(allocator);
    defer destroyTestTree(allocator, root);
    var engine = try Engine.init(allocator);
    defer engine.deinit();
    const session_id = try startedTestSession(&engine, root);
    const lease = engine.leases.get(session_id).?;
    const root_identity = lease.rootIdentity() orelse return error.RootIdentityUnavailable;
    const root_time = lease.rootChangeTime() orelse [2]i64{ 0, 0 };
    const parent: validation.Identity = .{
        .device = root_identity.device, .inode = root_identity.inode,
        .ctime_sec = root_time[0], .ctime_nsec = root_time[1],
        .birthtime_sec = 7, .birthtime_nsec = 8, .birthtime_valid = true,
    };
    const parent_revision = engine.scheduler.revisionForPath(lease, root) orelse return error.UnknownParentDirectory;
    const path = try std.fmt.allocPrint(allocator, "{s}/unseen", .{root});
    defer allocator.free(path);
    // Birth time is valid, so Identity.eql ignores ctime; dedup must not.
    const identity: validation.Identity = .{
        .device = 1, .inode = 2, .ctime_sec = 3, .ctime_nsec = 4,
        .birthtime_sec = 5, .birthtime_nsec = 6, .birthtime_valid = true,
    };
    var changed_ctime = identity;
    changed_ctime.ctime_sec += 1;
    try std.testing.expect(identity.eql(changed_ctime));

    const base = try engine.admitValidationPathAtMutationRevision(session_id, path, identity, false, parent, parent.ctime_sec, parent.ctime_nsec, parent_revision, null, 1);
    try std.testing.expectEqual(base, try engine.admitValidationPathAtMutationRevision(session_id, path, identity, false, parent, parent.ctime_sec, parent.ctime_nsec, parent_revision, null, 1));
    const by_ctime = try engine.admitValidationPathAtMutationRevision(session_id, path, changed_ctime, false, parent, parent.ctime_sec, parent.ctime_nsec, parent_revision, null, 1);
    const by_type = try engine.admitValidationPathAtMutationRevision(session_id, path, identity, true, parent, parent.ctime_sec, parent.ctime_nsec, parent_revision, null, 1);
    const by_parent_time = try engine.admitValidationPathAtMutationRevision(session_id, path, identity, false, parent, parent.ctime_sec, parent.ctime_nsec + 1, parent_revision, null, 1);
    const attempts = [_]u64{ base, by_ctime, by_type, by_parent_time };
    for (attempts, 0..) |attempt, i| {
        for (attempts[i + 1 ..]) |other| try std.testing.expect(attempt != other);
    }
    var context: ValidationTestContext = .{};
    const started = monotonicNs();
    while (context.results < attempts.len) {
        _ = engine.drainValidationResults(validation_capacity, @ptrCast(&context), collectValidationTestResult);
        if (context.results >= attempts.len) break;
        if (monotonicNs() - started > 10 * std.time.ns_per_s) return error.ValidationTimedOut;
        var delay: c_api.struct_timespec = .{ .tv_sec = 0, .tv_nsec = 1_000_000 };
        _ = c_api.nanosleep(&delay, null);
    }
    try std.testing.expectEqual(@as(usize, 0), engine.active_validations.items.len);
}
