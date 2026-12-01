//! Process-owned orchestration for recursive Files searches.
//!
//! The UI thread owns this engine. Filesystem work is performed exclusively
//! by search_worker.Pool. Results are returned to the UI in bounded batches.
const std = @import("std");
const sessions = @import("search_sessions.zig");
const scheduler_mod = @import("search_scheduler.zig");
const worker = @import("search_worker.zig");
const Allocator = std.mem.Allocator;

pub const default_workers = 2;
pub const maximum_workers = 4;
pub const work_capacity = 16;
pub const max_results_per_drain = 32;

pub const ResultCallback = *const fn (?*anyopaque, worker.Result) void;

pub const Engine = struct {
    allocator: Allocator,
    sessions: sessions.Service,
    scheduler: scheduler_mod.Scheduler,
    pool: worker.Pool,
    leases: std.AutoHashMapUnmanaged(u64, sessions.SessionLease) = .empty,
    pending_directory: ?scheduler_mod.Directory = null,
    pending_continuation: ?worker.Task = null,
    inflight: usize = 0,
    capacity: usize = work_capacity,

    pub fn init(allocator: Allocator) !Engine {
        return .{
            .allocator = allocator,
            .sessions = sessions.Service.init(allocator),
            .scheduler = scheduler_mod.Scheduler.init(allocator),
            .pool = try worker.Pool.init(
                allocator,
                default_workers,
                maximum_workers,
                work_capacity,
            ),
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
        if (self.pending_continuation) |*task| {
            task.deinit(self.allocator);
        }

        // Outstanding workers retain their own cancellation leases.
        // Joining here is safe: this is process shutdown, not window teardown.
        self.pool.deinit();
        self.scheduler.deinit();

        iterator = self.leases.iterator();
        while (iterator.next()) |entry| {
            entry.value_ptr.release();
        }
        self.leases.deinit(self.allocator);
        self.sessions.deinit();
        self.* = undefined;
    }

    /// Registers a Files window. IDs are never reused during this process.
    pub fn createSession(self: *Engine) !u64 {
        return self.sessions.createSession();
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

        try self.scheduler.begin(lease);

        if (self.leases.fetchRemove(session_id)) |previous| {
            var old = previous.value;
            old.release();
        }

        try self.leases.put(
            self.allocator,
            session_id,
            lease.retain(),
        );

        errdefer self.cancel(session_id);

        _ = try self.scheduler.enqueueRoot(lease, root);
        try self.pump();
        return lease.generation;
    }

    /// Invalidates the active generation without waiting for workers.
    pub fn cancel(self: *Engine, session_id: u64) void {
        self.sessions.cancel(session_id);
        self.scheduler.cancel(session_id);

        if (self.pending_directory) |*directory| {
            if (directory.session_id == session_id) {
                directory.deinit(self.allocator);
                self.pending_directory = null;
            }
        }

        if (self.pending_continuation) |*task| {
            if (task.lease.id == session_id) {
                task.deinit(self.allocator);
                self.pending_continuation = null;
            }
        }

        if (self.leases.fetchRemove(session_id)) |previous| {
            var lease = previous.value;
            lease.release();
        }
    }

    /// Closes a window and removes its session identity.
    pub fn closeSession(self: *Engine, session_id: u64) void {
        self.cancel(session_id);
        self.sessions.closeSession(session_id);
    }

    /// Dispatches queued directories while bounded worker capacity remains.
    ///
    /// A failed nonblocking submission retains the task for the next pump;
    /// it never loses a directory or waits for a worker.
    pub fn pump(self: *Engine) !void {
        while (self.inflight < self.capacity) {
            if (self.pending_continuation) |task| {
                if (!self.sessions.accepts(task.lease)) {
                    var stale = task;
                    stale.deinit(self.allocator);
                    self.pending_continuation = null;
                    continue;
                }

                if (!self.pool.trySubmit(task)) return;
                self.pending_continuation = null;
                self.inflight += 1;
                continue;
            }

            var directory = if (self.pending_directory) |pending| pending else (self.scheduler.takeNext() orelse return);
            self.pending_directory = null;

            const lease = self.leases.get(directory.session_id) orelse {
                directory.deinit(self.allocator);
                continue;
            };

            if (lease.generation != directory.generation or
                !self.sessions.accepts(lease))
            {
                directory.deinit(self.allocator);
                continue;
            }

            const task = try worker.Task.initPath(
                self.allocator,
                lease,
                directory.path,
            );
            directory.deinit(self.allocator);

            if (!self.pool.trySubmit(task)) {
                self.pending_continuation = task;
                return;
            }

            self.inflight += 1;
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
            processed += 1;

            if (!self.sessions.accepts(result.lease)) {
                result.deinit();
                continue;
            }

            // Discover child directories before transferring the batch to
            // the UI. The scheduler deduplicates paths across continuations.
            if (result.directory_path) |directory_path| {
                self.scheduler.enqueueChildren(
                    result.lease,
                    directory_path,
                    &result.batch,
                ) catch {
                    result.truncated = true;
                };
            }

            // Continue the current directory using its already-open cursor.
            // The just-collected completion has released a pool capacity slot.
            if (result.takeContinuation()) |continuation| {
                if (self.pool.trySubmit(continuation)) {
                    self.inflight += 1;
                } else {
                    self.pending_continuation = continuation;
                }
            }

            callback(context, result);
            self.pump() catch {};
        }

        self.pump() catch {};
        return processed;
    }

    /// A session is finished when all queued, running and uncollected work
    /// has drained. The caller must first drain worker completions.
    pub fn isIdle(self: *const Engine) bool {
        return self.inflight == 0 and
            self.scheduler.queuedCount() == 0 and
            self.pending_directory == null and
            self.pending_continuation == null and
            self.pool.isIdle();
    }

    pub fn wakeFd(self: *const Engine) std.posix.fd_t {
        return self.pool.wakeFd();
    }

    pub fn drainWake(self: *Engine) u64 {
        return self.pool.drainWake();
    }

    pub fn grow(self: *Engine, stuck_after_ms: i64) usize {
        return self.pool.grow(stuck_after_ms);
    }
};
