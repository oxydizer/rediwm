//! Dedicated process thread for Files Runtime ownership and I/O scheduling.
//!
//! The coordinator is the only consumer of the process Service command queue.
//! It owns all access to Runtime after startup; windows retain only Service
//! handles and immutable updates.
const std = @import("std");
const builtin = @import("builtin");
const io_thread_guard = @import("io_thread_guard.zig");
const stalls_mod = @import("io_coordinator_stalls.zig");
const io_service_tasks = @import("io_service_tasks.zig");
const resources = @import("io_coordinator_resources.zig");
const lifecycle = @import("io_coordinator_lifecycle.zig");
const deletions = @import("io_coordinator_deletions.zig");
const policy = @import("io_coordinator_policy.zig");
const job_views = @import("io_coordinator_views.zig");
const coordinator_requests = @import("io_coordinator_requests.zig");
const notify = @import("io_coordinator_notify.zig");
const archives = @import("io_coordinator_archives.zig");
const io_deletion = @import("io_deletion.zig");
const Allocator = std.mem.Allocator;
const c = @import("c_gfx");
const io_runtime = @import("io_runtime.zig");
const io_service = @import("io_service.zig");
const io_manager = @import("io_manager.zig");
const io_resource_ledger = @import("io_resource_ledger.zig");
const ops_mod = @import("ops.zig");

const JobId = io_service.JobId;

pub const WindowHeld = struct {
    /// Owned.
    path: []u8,
};

/// A staging resource whose deletion must remain retryable independently
/// of the archive job that originally created it.
pub const StagingCleanup = struct {
    handle: io_resource_ledger.Handle,
    /// Owned path retained by the coordinator across worker attempts.
    path: []u8,
    attempts: u8 = 0,
    /// CLOCK_MONOTONIC milliseconds; zero means immediately eligible.
    retry_at_ms: i64 = 0,
    last_error: ?anyerror = null,
    in_flight: bool = false,
    /// A consuming copy can outlive the window that supplied the staging.
    consuming_job: ?JobId = null,
};

/// A submit whose plan is being prepared on a worker.
const Preparing = struct {
    mode: io_service.TransferMode,
    canceled: bool = false,
};

/// The last record written for a job, and when progress and the speed
/// history were last written.
pub const Published = struct {
    record: io_service.JobRecord,
    last_progress_ms: i64 = 0,
    last_sample_ms: i64 = 0,
    retirement_requested: bool = false,
    staged_source: ?u64 = null,
    terminal_decided: bool = false,
    terminal_publication_failures: u8 = 0,
    terminal_publication_abandoned: bool = false,
    terminal_finished_at_ms: i64 = 0,

    /// The job's first source and its destination, owned: where a stuck
    /// task may be waiting (`io_coordinator_stalls.zig`). Null when unknown.
    source_path: ?[]u8 = null,
    destination_path: ?[]u8 = null,
    /// Held in the Manager: the job touches a suspect mount.
    held: bool = false,
    /// Marked stalled in the Manager: a task of it is stuck.
    stalled: bool = false,
    /// How the job's conflicts are answered (`io_coordinator_policy.zig`).
    conflict_policy: io_service.ConflictPolicy = .ask,
    /// Submitted by an endpoint client: its per-source results are built
    /// when it ends (`io_coordinator_results.zig`).
    report_results: bool = false,
    report_cut_results: bool = false,
    /// Clipboard spellings in planned root order; execution may use resolved paths.
    cut_sources: ?[][]u8 = null,

    /// Permit one retry before explicitly abandoning a missing terminal record.
    fn noteTerminalPublicationFailure(self: *Published) bool {
        self.terminal_publication_failures += 1;
        self.terminal_publication_abandoned = self.terminal_publication_failures >= 2;
        return self.terminal_publication_abandoned;
    }

    /// Claim terminal side effects independently of record publication.
    fn claimTerminal(self: *Published, next: *io_service.JobRecord, now: i64) bool {
        if (!next.state.isTerminal()) return false;
        if (self.terminal_decided) {
            next.finished_at_ms = self.terminal_finished_at_ms;
            return false;
        }
        self.terminal_decided = true;
        self.terminal_finished_at_ms = if (next.finished_at_ms != 0) next.finished_at_ms else now;
        const first = next.finished_at_ms == 0;
        next.finished_at_ms = self.terminal_finished_at_ms;
        return first;
    }

    pub fn setPaths(self: *Published, allocator: std.mem.Allocator, source: ?[]const u8, destination: ?[]const u8) void {
        if (source) |path| self.source_path = allocator.dupe(u8, path) catch null;
        if (destination) |path| self.destination_path = allocator.dupe(u8, path) catch null;
    }

    pub fn freePaths(self: *Published, allocator: std.mem.Allocator) void {
        if (self.source_path) |path| allocator.free(path);
        if (self.destination_path) |path| allocator.free(path);
        self.source_path = null;
        self.destination_path = null;
        if (self.cut_sources) |sources| {
            for (sources) |source| allocator.free(source);
            allocator.free(sources);
            self.cut_sources = null;
        }
    }
};

/// Progress-only changes are written at most this often per job; state,
/// cancellation and conflict changes are written at once (threading §6).
const progress_interval_ms = 50;
const rate_sample_interval_ms = 1000;

/// Ids for submits that failed before a Manager job existed. The high bit
/// keeps them apart from Manager job ids, which count up from 1.
const failed_submit_id_base: JobId = 1 << 63;
comptime {
    // Their controls go to the coordinator, never the torrent bridge.
    std.debug.assert(!io_service.isTorrentJob(deletions.id_base));
    std.debug.assert(!io_service.isTorrentJob(failed_submit_id_base));
}

const monotonicMs = @import("platform").clock.monotonicMs;

pub fn wallClockMs() i64 {
    var timespec: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_REALTIME, &timespec);
    return @as(i64, @intCast(timespec.tv_sec)) * 1000 + @divTrunc(@as(i64, @intCast(timespec.tv_nsec)), 1_000_000);
}

/// Manager and record states share names and order; the record has more
/// after them (`seeding`, a download's, not the Manager's).
fn recordState(state: io_manager.JobState) io_service.JobState {
    comptime {
        const first = @typeInfo(io_manager.JobState).@"enum";
        const second = @typeInfo(io_service.JobState).@"enum";
        std.debug.assert(first.field_names.len <= second.field_names.len);
        for (first.field_names, second.field_names[0..first.field_names.len], first.field_values, second.field_values[0..first.field_values.len]) |x, y, first_value, second_value|
            std.debug.assert(std.mem.eql(u8, x, y) and first_value == second_value);
    }
    return @fromBackingInt(@intCast(@backingInt(state)));
}

const codes = @import("io_coordinator_codes.zig");
pub const RejectionCode = codes.RejectionCode;
pub const rejectionCode = codes.rejectionCode;

/// Test-only callbacks observe each attempted boundary and may inject an error.
/// Returning null delegates to the real service/runtime. Fixture owns context.
pub const PublicationTestHooks = struct {
    context: *anyopaque,
    before_update: *const fn (*anyopaque, io_service.JobRecord) ?anyerror,
    before_retirement: *const fn (*anyopaque, JobId) ?anyerror,
};

pub const Coordinator = struct {
    allocator: Allocator,
    service: *io_service.Service,
    runtime: *io_runtime.Runtime,
    publication_test_hooks: if (builtin.is_test) ?PublicationTestHooks else void = if (builtin.is_test) null else {},
    /// Delete, trash and empty-trash jobs (`io_coordinator_deletions.zig`).
    deletion_pool: *io_deletion.Pool = undefined,
    deletion_context: io_deletion.Context = undefined,
    deletions: std.AutoHashMapUnmanaged(JobId, deletions.Deletion) = .empty,
    next_deletion_id: JobId = deletions.id_base,
    /// Levels of job trees that windows watch, by window and view slot.
    watching: std.AutoHashMapUnmanaged(u64, job_views.Watching) = .empty,
    /// Desktop notifications for jobs that end with no window open.
    notifier: notify.Notifier = undefined,
    thread: ?std.Thread = null,
    published: std.AutoHashMapUnmanaged(JobId, Published) = .empty,
    next_failed_submit_id: JobId = failed_submit_id_base,
    /// The conflict a policy Rename asked a worker a free name for, while
    /// the answer is out (`io_coordinator_policy.zig`).
    policy_rename_pending: ?u64 = null,
    /// Blocking filesystem work handed off by this thread (threading §8).
    tasks: *io_service_tasks.Pool = undefined,
    task_context: io_service_tasks.Context = undefined,
    /// Tasks the pool had no room for, submitted in order as room frees.
    task_backlog: std.ArrayList(io_service_tasks.Task) = .empty,
    /// The disk behind each filesystem seen, null for none (network,
    /// virtual), so sysfs is read once per filesystem (`io_coordinator_disks.zig`).
    disks: std.AutoHashMapUnmanaged(u64, ?@import("platform").mounts.Disk) = .empty,
    /// Operations at a time on a serial disk (0: no limit).
    serial_limit: u32 = @import("io_coordinator_disks.zig").serial_limit,
    /// Suspect mounts and what waits on them (`io_coordinator_stalls.zig`).
    stalls: stalls_mod.State = .{},
    /// Prepares that wait for room so requests go first (`submitTask`).
    prepare_backlog: std.ArrayList(io_service_tasks.Task) = .empty,
    prepares_in_pool: usize = 0,
    /// The staging lane: scans and deletes of extraction staging.
    staging_tasks: *io_service_tasks.Pool = undefined,
    staging_backlog: std.ArrayList(io_service_tasks.Task) = .empty,
    /// Failed or pending archive staging cleanup obligations.
    staging_cleanups: std.AutoHashMapUnmanaged(u64, StagingCleanup) = .empty,
    /// Jobs whose submit is being prepared on a worker.
    preparing: std.AutoHashMapUnmanaged(JobId, Preparing) = .empty,
    /// Set once shutdown has begun: no new submits; accepted ordinary work
    /// finishes (threading §10).
    draining: bool = false,
    /// A second quit: cancel everything, ordinary jobs included.
    abort_requested: std.atomic.Value(bool) = .init(false),
    aborting: bool = false,
    /// What disposing a window-owned resource needs, by ledger handle id.
    window_held: std.AutoHashMapUnmanaged(u64, WindowHeld) = .empty,
    /// Archive jobs until their staging is published, handed off or gone.
    archives: std.AutoHashMapUnmanaged(JobId, archives.Archive) = .empty,
    /// Member and export staging waiting for its window to take it.
    handoffs: std.AutoHashMapUnmanaged(JobId, archives.Handoff) = .empty,

    /// Initialize at a stable address. The Runtime is allocated separately
    /// because its executors retain pointers into it and into its Manager.
    pub fn init(
        self: *Coordinator,
        allocator: Allocator,
        io: std.Io,
        service: *io_service.Service,
    ) !void {
        return self.initWithAddress(allocator, io, service, "");
    }

    pub fn initWithAddress(
        self: *Coordinator,
        allocator: Allocator,
        io: std.Io,
        service: *io_service.Service,
        notification_bus_address: []const u8,
    ) !void {
        self.* = .{
            .allocator = allocator,
            .service = service,
            .runtime = undefined,
        };

        const runtime = try allocator.create(io_runtime.Runtime);
        errdefer allocator.destroy(runtime);
        runtime.* = io_runtime.Runtime.init(allocator);
        errdefer runtime.deinit();

        // Keep the existing bounded worker-pool sizes. Creating both pools
        // before the thread starts gives its poll set stable wake descriptors.
        _ = try runtime.ensureDiscoveryExecutor();
        _ = try runtime.ensureOperationExecutor();

        self.task_context = .{
            .allocator = allocator,
            .io = io,
            .on_discard_delete = discardDeleteResult,
            .owner = self,
        };
        self.tasks = try io_service_tasks.create(&self.task_context, .tasks);
        errdefer self.tasks.deinit();
        self.staging_tasks = try io_service_tasks.create(&self.task_context, .staging);
        errdefer self.staging_tasks.deinit();
        self.deletion_context = .{ .allocator = allocator, .io = io };
        self.notifier = .{ .client = @import("dbus").NotifyClient.init(notification_bus_address) };
        errdefer self.notifier.deinit();
        self.deletion_pool = try io_deletion.create(&self.deletion_context);
        errdefer self.deletion_pool.deinit();

        self.runtime = runtime;
        self.thread = try std.Thread.spawn(.{}, threadMain, .{self});
    }

    /// Begins the drain and waits for it: no new submits, accepted ordinary
    /// work finishes, archive extractions and jobs no one can answer are
    /// canceled, then the thread tears the Runtime down and exits. The
    /// caller is the process owner after every window is gone (threading §10).
    pub fn deinit(self: *Coordinator) void {
        self.service.beginShutdown();
        if (self.thread) |thread| thread.join();
        // After the last job can enqueue a notice, give the transport one
        // bounded drain before tearing down the process.
        self.notifier.finish();
        var published = self.published.valueIterator();
        while (published.next()) |entry| entry.freePaths(self.allocator);
        self.published.deinit(self.allocator);
        self.preparing.deinit(self.allocator);
        var remaining = self.deletions.valueIterator();
        while (remaining.next()) |entry| self.allocator.destroy(entry.control);
        self.deletions.deinit(self.allocator);
        job_views.deinitWatching(self);
        archives.deinitArchives(self);
        var cleanups = self.staging_cleanups.valueIterator();
        while (cleanups.next()) |entry| self.allocator.free(entry.path);
        self.staging_cleanups.deinit(self.allocator);
        var held = self.window_held.valueIterator();
        while (held.next()) |entry| self.allocator.free(entry.path);
        self.window_held.deinit(self.allocator);
        self.task_backlog.deinit(self.allocator);
        self.staging_backlog.deinit(self.allocator);
        self.prepare_backlog.deinit(self.allocator);
        self.stalls.deinit(self.allocator);
        self.disks.deinit(self.allocator);
        self.* = undefined;
    }

    fn threadMain(self: *Coordinator) void {
        io_thread_guard.markCurrent(.coordinator);
        defer {
            // Tasks first: finishing or discarding them may release ledger
            // entries the Runtime still owns.
            self.tasks.deinit();
            self.staging_tasks.deinit();
            self.discardTaskBacklog();
            self.deletion_pool.deinit();
            self.runtime.deinit();
            self.allocator.destroy(self.runtime);
        }

        while (true) {
            _ = self.service.drainCommandWake();
            var batch: [io_service.command_quota]io_service.RoutedCommand = undefined;
            const taken = self.service.receiveCommands(&batch);
            for (batch[0..taken]) |routed| self.handleCommand(routed);
            // The quota was hit: more may be queued, and their wake is drained.
            const more_commands = taken == batch.len;

            self.sweepClosedWindows();
            self.pumpTasks();
            self.pumpDeletions();
            self.pumpExecutors();
            // Archive steps can give the executors work: dispatch it now.
            if (self.pumpArchives()) self.pumpExecutors();

            // Decisions the coordinator makes on its own come before
            // publication, so their results reach the table in this pass.
            if (self.service.isStopping()) {
                if (!self.draining) self.beginDraining();
                if (self.abort_requested.load(.acquire) and !self.aborting) self.abortAll();
            }
            // Conflicts a policy answers go first: they are never anyone's
            // to cancel for want of a window.
            const more_answers = self.answerPolicyConflicts();
            if (!self.service.anyWindowOpen() or self.draining) self.cancelUnanswerableConflicts();
            self.service.setConflictHostWanted(self.conflictHostWanted());

            const now = monotonicMs();
            var deadline = self.publishRecords(now);
            if (self.publishDeletions(now)) |at| deadline = earliest(deadline, at);
            if (self.publishViews(now)) |at| deadline = earliest(deadline, at);
            if (self.watchStalls(now)) |at| deadline = earliest(deadline, at);
            self.retireReadyJobs();
            if (self.pumpStagingCleanups(now)) |at| deadline = earliest(deadline, at);
            self.service.setWorkIdle(self.isIdle());
            // A hold set or lifted: dispatch again before sleeping.
            if (self.stalls.changed) {
                self.stalls.changed = false;
                continue;
            }
            if (self.draining and self.isIdle()) break;
            // While draining, re-check progress at least every 50 ms: the
            // phase is short, and some transitions raise no wake of their own.
            if (more_commands or more_answers) continue;
            self.waitForWork(if (self.draining) earliest(deadline, monotonicMs() + 50) else deadline);
        }
    }

    pub const requestAbort = lifecycle.requestAbort;
    const beginDraining = lifecycle.beginDraining;
    const abortAll = lifecycle.abortAll;
    const cancelUnanswerableConflicts = lifecycle.cancelUnanswerableConflicts;
    const isIdle = lifecycle.isIdle;
    const retireReadyJobs = lifecycle.retireReadyJobs;
    const submitDeletion = deletions.submitDeletion;
    const cancelDeletion = deletions.cancelDeletion;
    pub const cancelAllDeletions = deletions.cancelAllDeletions;
    const pumpDeletions = deletions.pumpDeletions;
    const publishDeletions = deletions.publishDeletions;
    const watchView = job_views.watchView;
    const unwatchView = job_views.unwatchView;
    const publishViews = job_views.publishViews;
    const watchStalls = stalls_mod.watchStalls;
    const handleRequest = coordinator_requests.handleRequest;
    const submitArchive = archives.submitArchive;
    const submitArchiveCreate = archives.submitArchiveCreate;
    const pumpArchives = archives.pumpArchives;
    pub const finishScan = archives.finishScan;
    pub const takeHandoff = archives.takeHandoff;
    pub const dropWindowHandoffs = archives.dropWindowHandoffs;

    /// Waits for a command, a completion, or `deadline` (monotonic ms) when
    /// throttled progress or a speed sample is still due.
    fn waitForWork(self: *Coordinator, deadline: ?i64) void {
        const discovery = if (self.runtime.discovery_executor) |*executor|
            executor
        else
            unreachable;
        const operation = if (self.runtime.operation_executor) |*executor|
            executor
        else
            unreachable;
        var fds = [_]std.posix.pollfd{
            .{
                .fd = self.service.commandWakeFd(),
                .events = std.posix.POLL.IN,
                .revents = 0,
            },
            .{
                .fd = discovery.wakeFd(),
                .events = std.posix.POLL.IN,
                .revents = 0,
            },
            .{
                .fd = operation.wakeFd(),
                .events = std.posix.POLL.IN,
                .revents = 0,
            },
            .{
                .fd = self.tasks.wakeFd(),
                .events = std.posix.POLL.IN,
                .revents = 0,
            },
            .{
                .fd = self.staging_tasks.wakeFd(),
                .events = std.posix.POLL.IN,
                .revents = 0,
            },
            .{
                .fd = self.deletion_pool.wakeFd(),
                .events = std.posix.POLL.IN,
                .revents = 0,
            },
        };

        const timeout: i32 = if (deadline) |at|
            @intCast(std.math.clamp(at - monotonicMs(), 0, std.math.maxInt(i32)))
        else
            -1;
        while (true) {
            const result = std.posix.system.poll(&fds, fds.len, timeout);
            switch (std.posix.errno(result)) {
                .SUCCESS => return,
                .INTR => continue,
                else => std.debug.panic(
                    "Files I/O coordinator poll failed: {s}",
                    .{@tagName(std.posix.errno(result))},
                ),
            }
        }
    }

    fn pumpExecutors(self: *Coordinator) void {
        if (self.runtime.discovery_executor) |*executor| {
            _ = executor.drainWake();
            _ = executor.drainCompletions(&self.runtime.manager) catch |err| blk: {
                std.log.err("Files discovery completion reconciliation failed: {s}", .{@errorName(err)});
                break :blk 0;
            };
            _ = executor.dispatchReady(&self.runtime.manager) catch |err| blk: {
                std.log.err("Files discovery scheduling failed: {s}", .{@errorName(err)});
                break :blk 0;
            };
        }

        if (self.runtime.operation_executor) |*executor| {
            _ = executor.drainWake();
            _ = executor.drainCompletions() catch |err| blk: {
                std.log.err("Files operation completion reconciliation failed: {s}", .{@errorName(err)});
                break :blk 0;
            };
            _ = executor.dispatchReady() catch |err| blk: {
                std.log.err("Files operation scheduling failed: {s}", .{@errorName(err)});
                break :blk 0;
            };
        }
    }

    fn handleCommand(
        self: *Coordinator,
        routed_value: io_service.RoutedCommand,
    ) void {
        var routed = routed_value;
        defer routed.command.deinitPayload();
        if (routed.command.kind == .submit_job) return self.handleSubmit(&routed);
        if (routed.command.kind == .request) return self.handleRequest(&routed);
        // There is no reply channel: a command that cannot apply changes
        // nothing; the job table shows what did happen (threading §5).
        self.applyCommand(routed) catch |err| {
            std.log.info("Files I/O command {s} for job {d} not applied: {s}", .{
                @tagName(routed.command.kind), routed.command.job_id, @errorName(err),
            });
        };
    }

    /// Every admitted submit ends up as a record: the job's, or a `failed`
    /// one carrying the rejection code, so the window always learns the
    /// outcome through its submit_tag.
    ///
    /// Accept is bounded and does no I/O: the job is created in `planning`,
    /// its record appears at once, and the request moves into a prepare
    /// task. `applyPrepared` finishes the submit when the plan returns.
    fn handleSubmit(self: *Coordinator, routed: *io_service.RoutedCommand) void {
        var record: io_service.JobRecord = .{
            // Assigned at admission (`Service.takeJobId`); 0 only for
            // commands built without the Service, in tests.
            .id = routed.command.job_id,
            .origin_window_id = routed.window_id,
            .desktop_notification = routed.command.desktop_notification,
            .submit_tag = routed.command.submit_tag,
            .started_at_ms = wallClockMs(),
        };
        const payload = routed.command.payload orelse
            return self.failSubmit(&record, error.MissingTransferPayload);
        record.setClientTag(payload.clientTag());
        if (payload.data == .deletion) return self.submitDeletion(routed, record);
        if (payload.data == .archive) return self.submitArchive(routed, record);
        if (payload.data == .archive_create)
            return self.submitArchiveCreate(routed, record);
        const request = switch (payload.data) {
            .transfer => |*request| request,
            else => return self.failSubmit(&record, error.UnexpectedTransferPayload),
        };
        record.kind = if (request.mode == .move) .move else .copy;
        record.source_count = @intCast(@min(request.sources.len, std.math.maxInt(u32)));
        if (request.sources.len > 0) record.setLabel(std.fs.path.basename(request.sources[0].path));
        record.setDestination(request.destination_path);

        const manager = &self.runtime.manager;
        const job_id = self.createManagerJob(routed) catch |err|
            return self.failSubmit(&record, err);
        record.id = job_id;
        record.state = .planning;
        self.preparing.ensureUnusedCapacity(self.allocator, 1) catch |err| {
            std.debug.assert(manager.discardPlanningJob(job_id));
            return self.failSubmit(&record, err);
        };
        self.published.ensureUnusedCapacity(self.allocator, 1) catch |err| {
            std.debug.assert(manager.discardPlanningJob(job_id));
            return self.failSubmit(&record, err);
        };
        if (request.staging_resource_id) |resource_id| {
            resources.adoptStagedCopy(self, routed.window_id, job_id, request, resource_id) catch |err| {
                std.debug.assert(manager.discardPlanningJob(job_id));
                return self.failSubmit(&record, err);
            };
        }
        self.service.createJobRecord(record, true) catch |err| {
            if (request.staging_resource_id) |resource_id| self.staging_cleanups.getPtr(resource_id).?.consuming_job = null;
            std.log.err("Files job record for job {d} failed: {s}", .{ job_id, @errorName(err) });
            std.debug.assert(manager.discardPlanningJob(job_id));
            record.state = .failed;
            record.error_code = @backingInt(rejectionCode(err));
            record.finished_at_ms = wallClockMs();
            if (record.desktop_notification) notify.jobEnded(self, record);
            return;
        };
        self.published.putAssumeCapacity(job_id, .{
            .record = record,
            .conflict_policy = request.conflict_policy,
            .report_results = payload.report_results,
            .report_cut_results = payload.report_cut_results,
            .staged_source = request.staging_resource_id,
        });
        self.published.getPtr(job_id).?.setPaths(self.allocator, if (request.sources.len > 0) request.sources[0].path else null, request.destination_path);
        self.preparing.putAssumeCapacity(job_id, .{ .mode = request.mode });

        // The task owns the payload from here on.
        routed.command.payload = null;
        self.submitTask(.{ .prepare_transfer = .{ .job_id = job_id, .payload = payload } });
    }

    /// A submit that failed before any Manager job existed.
    /// The Manager job of a submit, under the id it was admitted with.
    pub fn createManagerJob(self: *Coordinator, routed: *const io_service.RoutedCommand) !JobId {
        const manager = &self.runtime.manager;
        const given = routed.command.job_id;
        return if (given != 0) manager.createJobWithId(given, routed.window_id) else manager.createJob(routed.window_id);
    }

    pub fn failSubmit(self: *Coordinator, record: *io_service.JobRecord, err: anyerror) void {
        // The submitter was told its admission id: the failure is reported
        // under it.
        if (record.id == 0) {
            record.id = self.next_failed_submit_id;
            self.next_failed_submit_id += 1;
        }
        record.state = .failed;
        record.error_code = @backingInt(rejectionCode(err));
        record.finished_at_ms = record.started_at_ms;
        self.service.createJobRecord(record.*, true) catch |create_err| {
            std.log.err("Files failed-submit record failed: {s}", .{@errorName(create_err)});
            if (record.desktop_notification) notify.jobEnded(self, record.*);
            return;
        };
        self.service.retireJobRecord(record.id) catch {};
        if (record.desktop_notification) notify.jobEnded(self, record.*);
    }

    /// Ends a job that never left `planning`: discards it and retires its
    /// record as canceled or failed.
    pub fn endPlanningJob(self: *Coordinator, job_id: JobId, state: io_service.JobState, err: ?anyerror) void {
        _ = self.runtime.manager.discardPlanningJob(job_id);
        var entry = self.published.fetchRemove(job_id) orelse return;
        entry.value.freePaths(self.allocator);
        var record = entry.value.record;
        record.state = state;
        record.error_code = if (err) |failure| @backingInt(rejectionCode(failure)) else 0;
        record.finished_at_ms = wallClockMs();
        self.service.updateJobRecord(record) catch {};
        self.service.retireJobRecord(job_id) catch {};
        if (record.desktop_notification) notify.jobEnded(self, record);
    }

    const coordinator_policy = @import("io_coordinator_policy.zig");
    pub const answerPolicyConflicts = coordinator_policy.answerPolicyConflicts;
    pub const finishPolicyRename = coordinator_policy.finishPolicyRename;
    pub const storeResults = @import("io_coordinator_results.zig").storeResults;

    pub const conflictHostWanted = coordinator_policy.conflictHostWanted;

    const coordinator_tasks = @import("io_coordinator_tasks.zig");
    pub const submitTask = coordinator_tasks.submitTask;
    pub const submitStagingCleanup = coordinator_tasks.submitStagingCleanup;
    pub const retainStagingCleanup = coordinator_tasks.retainStagingCleanup;
    pub const forgetStagingCleanup = coordinator_tasks.forgetStagingCleanup;
    pub const scheduleStagingCleanup = coordinator_tasks.scheduleStagingCleanup;
    pub const pumpTasks = coordinator_tasks.pumpTasks;
    pub const pumpStagingCleanups = coordinator_tasks.pumpStagingCleanups;
    pub const finishCleanup = coordinator_tasks.finishCleanup;
    pub const finishCleanupResult = coordinator_tasks.finishCleanupResult;
    const discardDeleteResult = coordinator_tasks.discardDeleteResult;
    const discardTaskBacklog = coordinator_tasks.discardTaskBacklog;

    fn applyCommand(
        self: *Coordinator,
        routed: io_service.RoutedCommand,
    ) anyerror!void {
        const command = routed.command;
        switch (command.kind) {
            .pause_job => try self.runtime.manager.pauseJob(command.job_id),
            .resume_job => try self.runtime.manager.resumeJob(command.job_id),
            .cancel_job => if (self.cancelDeletion(command.job_id)) {} else if (self.preparing.getPtr(command.job_id)) |preparing| {
                // Still being prepared: the plan is discarded on return.
                preparing.canceled = true;
                if (self.published.getPtr(command.job_id)) |entry| {
                    entry.record.cancel_requested = true;
                    self.service.updateJobRecord(entry.record) catch {};
                }
            } else try self.runtime.cancelJob(command.job_id),
            .submit_job => unreachable, // handleSubmit
            .request => unreachable, // handleRequest
            .watch_view => try self.watchView(routed.window_id, command.payload),
            .unwatch_view => self.unwatchView(routed.window_id, command.submit_tag),
            // A hovered ghost: copy it next. A hovered ghost folder: sooner.
            .prioritize_entry => if (!self.runtime.manager.prioritizeEntryOperation(command.job_id, command.resource_id))
                return error.NotPrioritized,
            .promote_subtree => try self.runtime.manager.promoteDiscoverySubtree(command.job_id, command.resource_id),
            .start_discovery => try self.startDiscovery(command.job_id, command.payload),
            .prioritize_discovery => try self.prioritizeDiscovery(command.job_id, command.payload),
            .resolve_conflict => try self.resolveConflict(
                routed.window_id,
                command.payload,
            ),
            .release_borrow => try self.runtime.resource_ledger.releaseBorrow(
                .{ .id = command.resource_id },
                routed.window_id,
            ),
            .dispose_resource => try self.disposeWindowResource(
                .{ .id = command.resource_id },
                routed.window_id,
            ),
        }
    }

    pub const handResourceToWindow = resources.handResourceToWindow;
    pub const disposeWindowResource = resources.disposeWindowResource;
    pub const sweepClosedWindows = resources.sweepClosedWindows;

    fn startDiscovery(
        self: *Coordinator,
        job_id: JobId,
        payload: ?*io_service.OwnedPayload,
    ) !void {
        const owned = payload orelse return error.MissingDiscoveryPayload;
        const request = switch (owned.data) {
            .discovery => |*discovery| discovery,
            else => return error.UnexpectedDiscoveryPayload,
        };
        const root_path = request.root_path orelse
            return error.MissingDiscoveryRootPath;
        try self.runtime.manager.startRootDiscovery(
            job_id,
            request.root_entry_id,
            root_path,
        );
    }

    fn prioritizeDiscovery(
        self: *Coordinator,
        job_id: JobId,
        payload: ?*io_service.OwnedPayload,
    ) !void {
        const owned = payload orelse return error.MissingDiscoveryPayload;
        const request = switch (owned.data) {
            .discovery => |*discovery| discovery,
            else => return error.UnexpectedDiscoveryPayload,
        };
        try self.runtime.manager.prioritizeDiscovery(
            job_id,
            request.root_entry_id,
        );
    }

    fn resolveConflict(
        self: *Coordinator,
        window_id: io_service.WindowId,
        payload: ?*io_service.OwnedPayload,
    ) !void {
        const owned = payload orelse return error.MissingConflictResolutionPayload;
        const request = switch (owned.data) {
            .conflict_resolution => |*resolution| resolution,
            else => return error.UnexpectedConflictResolutionPayload,
        };
        const manager = &self.runtime.manager;
        const conflict = manager.nextConflict() orelse
            return error.ConflictNotAtQueueHead;
        if (conflict.id != request.conflict_id)
            return error.ConflictNotAtQueueHead;

        // Any window may resolve any conflict (architecture §4).
        _ = window_id;

        switch (request.action) {
            .retry => try manager.resolveConflict(request.conflict_id),
            .replace => try manager.replaceConflict(request.conflict_id),
            .merge => try manager.mergeConflict(request.conflict_id),
            .rename => try manager.renameConflict(
                request.conflict_id,
                request.destination_path orelse return error.MissingConflictDestinationPath,
            ),
            .skip => try manager.skipConflict(request.conflict_id),
            .cancel => try manager.cancelConflict(request.conflict_id),
        }
    }

    pub const applyTransferPlan = @import("io_coordinator_tasks.zig").applyTransferPlan;

    /// Writes each job's record from its O(1) Manager summary. State,
    /// cancellation and conflict changes are written at once; progress at
    /// most every `progress_interval_ms`; a speed sample every second.
    /// Returns the next time throttled work is due, if any.
    fn updatePublishedRecord(self: *Coordinator, record: io_service.JobRecord) anyerror!void {
        if (builtin.is_test) {
            if (self.publication_test_hooks) |hooks| {
                if (hooks.before_update(hooks.context, record)) |err| return err;
            }
        }
        return self.service.updateJobRecord(record);
    }

    fn requestPublishedRetirement(self: *Coordinator, job_id: JobId) anyerror!void {
        if (builtin.is_test) {
            if (self.publication_test_hooks) |hooks| {
                if (hooks.before_retirement(hooks.context, job_id)) |err| return err;
            }
        }
        return self.runtime.requestJobRetirement(job_id);
    }

    /// Drive the actual publication and retirement passes without a thread.
    /// The fixture owns the coordinator, runtime, service and notifier.
    pub fn testPublicationPass(self: *Coordinator, now: i64) ?i64 {
        if (!builtin.is_test) @compileError("test fixture only");
        const deadline = self.publishRecords(now);
        self.retireReadyJobs();
        return deadline;
    }

    fn publishRecords(self: *Coordinator, now: i64) ?i64 {
        const manager = &self.runtime.manager;
        const head = manager.nextConflict();
        var deadline: ?i64 = null;

        for (0..manager.jobCount()) |index| {
            const summary = manager.jobSummaryAt(index);
            const entry = self.published.getPtr(summary.id) orelse continue;
            var next = entry.record;
            applySummary(&next, summary);
            if (next.state == .failed) {
                if (manager.groupDestination(summary.id)) |state| {
                    const code = state.error_code.load(.acquire);
                    if (code != 0) next.error_code = code;
                }
            }
            next.borrow_count = @intCast(@min(self.runtime.resource_ledger.jobBorrowCount(summary.id), 255));
            // A conflict its policy answers is never offered to a window.
            next.pending_conflict = if (head) |conflict|
                (if (conflict.job_id == summary.id and !policy.hidesConflict(self, summary.id)) conflict.id else 0)
            else
                0;
            next.conflict_orphaned = next.pending_conflict != 0 and
                !self.service.isWindowOpen(next.origin_window_id);
            if (next.pending_conflict != entry.record.pending_conflict and next.pending_conflict != 0)
                std.log.info("Files job {d} waits on conflict {d}{s}", .{ summary.id, next.pending_conflict, if (next.conflict_orphaned) " (its window is gone)" else "" });
            if (entry.claimTerminal(&next, wallClockMs())) {
                // Before the final record is written, so the submitter
                // finds them when it reads that record.
                if (entry.report_results) self.storeResults(summary.id, next.origin_window_id);
                if (entry.cut_sources) |sources|
                    @import("io_coordinator_results.zig").storeCutResults(self, summary.id, next.origin_window_id, sources);
                notify.jobEnded(self, next);
            }
            const previous = entry.record;
            const structural = next.finished_at_ms != previous.finished_at_ms or
                next.state != previous.state or
                next.error_code != previous.error_code or
                next.cancel_requested != previous.cancel_requested or
                next.borrow_count != previous.borrow_count or
                next.pending_conflict != previous.pending_conflict or
                next.conflict_orphaned != previous.conflict_orphaned;
            const progressed = next.completed_bytes != previous.completed_bytes or
                next.total_bytes != previous.total_bytes or
                next.completed_items != previous.completed_items or
                next.total_items != previous.total_items or
                next.rate_bytes_per_second != previous.rate_bytes_per_second;

            if (!entry.terminal_publication_abandoned and (structural or (progressed and now - entry.last_progress_ms >= progress_interval_ms))) {
                if (self.updatePublishedRecord(next)) |_| {
                    entry.record = next;
                    entry.last_progress_ms = now;
                    entry.terminal_publication_failures = 0;
                } else |err| {
                    std.log.err("Files job record update for job {d} failed: {s}", .{ summary.id, @errorName(err) });
                    if (!next.state.isTerminal() or !entry.noteTerminalPublicationFailure()) {
                        deadline = earliest(deadline, now + progress_interval_ms);
                        continue;
                    }
                    // A missing record cannot be repaired by replaying effects.
                    // Bound retries and explicitly abandon presentation only.
                    std.log.err("Files terminal record publication abandoned for job {d}", .{summary.id});
                }
            } else if (progressed and !entry.terminal_publication_abandoned) {
                deadline = earliest(deadline, entry.last_progress_ms + progress_interval_ms);
            }

            // Request retirement only after terminal publication or explicit
            // abandonment. A failed request retains ownership for retry.
            if (next.state.isTerminal() and !entry.retirement_requested) {
                if (self.requestPublishedRetirement(summary.id)) |_| {
                    entry.retirement_requested = true;
                } else |err| {
                    std.log.err("Files job {d} retirement request failed: {s}", .{ summary.id, @errorName(err) });
                    deadline = earliest(deadline, now + progress_interval_ms);
                }
            }

            // Only moving jobs are sampled: a paused job or one waiting on a
            // conflict must not wake the coordinator every second.
            if (next.state == .running or next.state == .finalizing) {
                if (now - entry.last_sample_ms >= rate_sample_interval_ms) {
                    self.service.appendRateSample(summary.id, summary.rate_bytes_per_second);
                    entry.last_sample_ms = now;
                }
                deadline = earliest(deadline, entry.last_sample_ms + rate_sample_interval_ms);
            }
        }
        return deadline;
    }
};

fn earliest(current: ?i64, candidate: i64) i64 {
    return if (current) |value| @min(value, candidate) else candidate;
}

fn applySummary(record: *io_service.JobRecord, summary: io_manager.JobSummary) void {
    record.state = recordState(summary.state);
    record.error_code = summary.error_code;
    // A cancel request never goes back; it may also come from the
    // coordinator for a job still being prepared.
    record.cancel_requested = record.cancel_requested or summary.cancel_requested;
    record.completed_bytes = summary.completed_bytes;
    record.total_bytes = summary.total_bytes;
    record.rate_bytes_per_second = summary.rate_bytes_per_second;
    record.completed_items = summary.completed_items;
    record.total_items = summary.total_items;
}

test "terminal claim survives failed record publication without consuming retry" {
    var entry: Published = .{ .record = .{ .id = 1, .state = .running } };
    var next = entry.record;
    next.state = .completed;
    try std.testing.expect(entry.claimTerminal(&next, 100));
    try std.testing.expectEqual(@as(i64, 100), next.finished_at_ms);
    // Simulate an unsuccessful update: the published record is unchanged.
    next = entry.record;
    next.state = .completed;
    try std.testing.expect(!entry.claimTerminal(&next, 200));
    try std.testing.expectEqual(@as(i64, 100), next.finished_at_ms);
    try std.testing.expectEqual(@as(i64, 0), entry.record.finished_at_ms);
    try std.testing.expect(next.state != entry.record.state);
    var other: Published = .{ .record = .{ .id = 2, .state = .running } };
    var other_next = other.record;
    other_next.state = .canceled;
    try std.testing.expect(other.claimTerminal(&other_next, 300));
}

test "terminal publication failure permits retry then bounded abandonment" {
    var entry: Published = .{ .record = .{ .id = 1, .state = .running } };
    try std.testing.expect(!entry.noteTerminalPublicationFailure());
    try std.testing.expect(!entry.retirement_requested);
    try std.testing.expect(!entry.terminal_publication_abandoned);
    try std.testing.expect(entry.noteTerminalPublicationFailure());
    try std.testing.expect(entry.terminal_publication_abandoned);
    try std.testing.expect(!entry.retirement_requested);
}
