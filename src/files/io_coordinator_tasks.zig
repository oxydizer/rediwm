//! Service tasks on the coordinator: handing blocking work to its lane's
//! pool and applying what comes back (threading §8). Methods of
//! `Coordinator`, aliased there.
const std = @import("std");
const io_manager = @import("io_manager.zig");
const io_tree = @import("io_tree.zig");
const io_transfer_plan = @import("io_transfer_plan.zig");
const io_service_tasks = @import("io_service_tasks.zig");
const io_resource_ledger = @import("io_resource_ledger.zig");
const io_service = @import("io_service.zig");
const io_runtime = @import("io_runtime.zig");
const io_workers = @import("io_workers.zig");
const ops = @import("ops.zig");
const support = @import("io_coordinator_test_support.zig");
const Coordinator = @import("io_coordinator.zig").Coordinator;
const stalls = @import("io_coordinator_stalls.zig");
const policy = @import("io_coordinator_policy.zig");
const JobId = io_service.JobId;

const cleanup_retry_initial_ms: i64 = 1_000;
const cleanup_retry_max_ms: i64 = 30_000;

fn stagingCleanupRetryDelayMs(attempts: u8) i64 {
    var delay = cleanup_retry_initial_ms;
    var attempt: u8 = 1;
    while (attempt < attempts and delay < cleanup_retry_max_ms) : (attempt += 1) {
        delay = @min(delay * 2, cleanup_retry_max_ms);
    }
    return delay;
}

/// Retains a staging cleanup obligation independently of its worker task.
/// The caller keeps ownership of `path`; the coordinator stores a copy.
pub fn retainStagingCleanup(
    self: *Coordinator,
    handle: io_resource_ledger.Handle,
    path: []const u8,
) !void {
    if (self.staging_cleanups.contains(handle.id))
        return error.DuplicateStagingCleanup;

    try self.staging_cleanups.ensureUnusedCapacity(self.allocator, 1);
    const owned_path = try self.allocator.dupe(u8, path);
    errdefer self.allocator.free(owned_path);

    self.staging_cleanups.putAssumeCapacity(handle.id, .{
        .handle = handle,
        .path = owned_path,
    });
}

/// Removes a cleanup obligation after successful deletion or a confirmed
/// ownership rollback. The caller must have resolved the ledger ownership.
pub fn forgetStagingCleanup(
    self: *Coordinator,
    handle: io_resource_ledger.Handle,
) bool {
    const removed = self.staging_cleanups.fetchRemove(handle.id) orelse
        return false;
    self.allocator.free(removed.value.path);
    return true;
}

/// Transfers a retained staging cleanup to a worker.
/// The task owns a separate path copy; the coordinator retains its record.
/// Failed admission leaves both the record and ledger ownership unchanged.
pub fn scheduleStagingCleanup(
    self: *Coordinator,
    handle: io_resource_ledger.Handle,
    expected_owner: io_resource_ledger.Owner,
) !void {
    const record = self.staging_cleanups.getPtr(handle.id) orelse
        return error.UnknownStagingCleanup;
    if (record.in_flight) return error.StagingCleanupAlreadyInFlight;

    const task_path = try self.allocator.dupe(u8, record.path);
    errdefer self.allocator.free(task_path);

    const task_index = self.staging_backlog.items.len;
    try self.staging_backlog.append(self.allocator, .{
        .delete_tree = .{
            .handle = handle,
            .path = task_path,
            .root = self.runtime.resource_ledger.stagingRoot(handle),
        },
    });
    errdefer {
        const removed = self.staging_backlog.orderedRemove(task_index);
        std.debug.assert(removed == .delete_tree);
    }

    try self.runtime.resource_ledger.transfer(
        handle,
        expected_owner,
        .operation_worker,
    );

    record.in_flight = true;
    record.retry_at_ms = 0;
    submitBacklogs(self);
}

/// Schedules every due cleanup and returns the next retry deadline.
/// Admission failures remain coordinator-owned and are retried after a
/// short delay rather than spinning on allocation or queue pressure.
pub fn pumpStagingCleanups(self: *Coordinator, now_ms: i64) ?i64 {
    var next_deadline: ?i64 = null;
    var iterator = self.staging_cleanups.iterator();

    while (iterator.next()) |entry| {
        const record = entry.value_ptr;
        if (record.in_flight) continue;

        if (record.retry_at_ms > now_ms) {
            next_deadline = if (next_deadline) |current|
                @min(current, record.retry_at_ms)
            else
                record.retry_at_ms;
            continue;
        }

        const handle = record.handle;
        self.scheduleStagingCleanup(handle, .coordinator) catch |err| {
            record.last_error = err;
            record.retry_at_ms = now_ms + cleanup_retry_initial_ms;
            next_deadline = if (next_deadline) |current|
                @min(current, record.retry_at_ms)
            else
                record.retry_at_ms;
        };
    }

    return next_deadline;
}

const Lane = struct { pool: *io_service_tasks.Pool, backlog: *std.ArrayList(io_service_tasks.Task) };

fn lane(self: *Coordinator, which: io_service_tasks.Lane) Lane {
    return switch (which) {
        .tasks => .{ .pool = self.tasks, .backlog = &self.task_backlog },
        .staging => .{ .pool = self.staging_tasks, .backlog = &self.staging_backlog },
    };
}

/// Every task enters its lane's backlog and goes to the pool from there
/// (`submitBacklogs`), in order, except that:
///
/// * requests go before prepares (worker-pools §4.6): a person waits on each
///   request, while a prepare only delays a job already shown as planning. At
///   most `worker_count` prepares are in the pool; the rest wait here, so a
///   request never queues behind a prepare that has not started;
/// * a task for a suspect mount waits while the ones behind it pass
///   (`io_coordinator_stalls.taskHeld`, §4.2).
pub fn submitTask(self: *Coordinator, task: io_service_tasks.Task) void {
    const backlog = if (task == .prepare_transfer)
        &self.prepare_backlog
    else
        lane(self, io_service_tasks.laneOf(task)).backlog;
    backlog.append(self.allocator, task) catch return dropTask(self, task);
    submitBacklogs(self);
}

/// Admits archive staging cleanup without consuming the task on failure.
/// The caller retains the detached staging lease unless this returns true.
pub fn submitStagingCleanup(
    self: *Coordinator,
    task: io_service_tasks.Task,
) bool {
    if (task != .delete_tree) unreachable;
    self.staging_backlog.append(self.allocator, task) catch return false;
    submitBacklogs(self);
    return true;
}

fn submitBacklogs(self: *Coordinator) void {
    submitBacklog(self, lane(self, .tasks));
    submitBacklog(self, lane(self, .staging));
    // Queued requests went first; prepares take what room is left.
    if (self.prepare_backlog.items.len == 0) return;
    const allowed = io_service_tasks.worker_count + stalls.stuckPrepares(self);
    var i: usize = 0;
    while (i < self.prepare_backlog.items.len and self.prepares_in_pool < allowed) {
        const task = self.prepare_backlog.items[i];
        if (stalls.taskHeld(self, task)) {
            i += 1;
            continue;
        }
        if (!self.tasks.trySubmit(task)) break;
        _ = self.prepare_backlog.orderedRemove(i);
        self.prepares_in_pool += 1;
    }
}

fn submitBacklog(self: *Coordinator, into: Lane) void {
    var i: usize = 0;
    while (i < into.backlog.items.len) {
        const task = into.backlog.items[i];
        if (stalls.taskHeld(self, task)) {
            i += 1;
            continue;
        }
        if (!into.pool.trySubmit(task)) break;
        _ = into.backlog.orderedRemove(i);
    }
}

/// Out of memory with a full pool: give the work up visibly.
fn dropTask(self: *Coordinator, task: io_service_tasks.Task) void {
    std.log.err("Files service task dropped: out of memory", .{});
    switch (task) {
        .preflight, .conflict_rename => unreachable, // submitted directly to the bounded pool
        .prepare_transfer => |prepare| {
            prepare.payload.deinit();
            _ = self.preparing.remove(prepare.job_id);
            self.endPlanningJob(prepare.job_id, .failed, error.OutOfMemory);
        },
        .delete_tree => |delete| {
            self.finishCleanupResult(
                delete.handle,
                delete.path,
                error.OutOfMemory,
            );
            self.allocator.free(delete.path);
        },
        .request => |request| {
            request.payload.deinit();
            if (request.window_id == policy.policy_window_id)
                self.finishPolicyRename(null, request.tag)
            else
                self.service.cancelReplyReservation(request.window_id);
        },
        .scan_staging => |scan| {
            self.allocator.free(scan.path);
            var failed: anyerror!io_service_tasks.Scan = error.OutOfMemory;
            self.finishScan(scan.token, &failed);
        },
    }
}

pub fn pumpTasks(self: *Coordinator) void {
    collect(self, lane(self, .tasks));
    collect(self, lane(self, .staging));
    submitBacklogs(self);
}

fn collect(self: *Coordinator, from: Lane) void {
    _ = from.pool.drainWake();
    while (from.pool.tryPopResult()) |result_value| {
        var result = result_value;
        defer result.deinit(self.allocator);
        switch (result) {
            .inspected => |*inspected| self.finishPreflight(&inspected.routed, if (inspected.plan) |*plan| plan else |err| err),
            .checked_rename => |checked| self.finishConflictRename(checked.routed, checked.checked),
            .prepared => |*prepared| {
                self.prepares_in_pool -= 1;
                applyPrepared(self, prepared.job_id, &prepared.plan);
            },
            .deleted => |deleted| {
                if (deleted.failed) |err| std.log.warn(
                    "Files staging cleanup for {s} failed: {s}",
                    .{ deleted.path, @errorName(err) },
                );
                self.finishCleanupResult(
                    deleted.handle,
                    deleted.path,
                    deleted.failed,
                );
            },
            .replied => |replied| if (replied.window_id == policy.policy_window_id) {
                // The coordinator's own question (a free name for a
                // conflict answered by policy), not a window's.
                self.finishPolicyRename(replied.reply, replied.tag);
                if (replied.reply) |reply| reply.destroy();
            } else if (replied.reply) |reply|
                self.service.deliverReply(replied.window_id, reply)
            else
                self.service.cancelReplyReservation(replied.window_id),
            .scanned => |*scanned| self.finishScan(scanned.token, &scanned.scan),
        }
    }
}

/// Applies a prepared plan to its planning job, unless the job was
/// cancelled meanwhile or the plan failed.
fn applyPrepared(self: *Coordinator, job_id: JobId, plan_result: *anyerror!io_transfer_plan.TransferPlan) void {
    const entry = self.preparing.fetchRemove(job_id) orelse return;
    if (entry.value.cancelled) return self.endPlanningJob(job_id, .cancelled, null);
    const plan = if (plan_result.*) |*plan| plan else |err| return self.endPlanningJob(job_id, .failed, err);
    self.applyTransferPlan(job_id, entry.value.mode, plan) catch |err|
        return self.endPlanningJob(job_id, .failed, err);
}

/// Turns a prepared plan into the roots and operations of a planning
/// job and queues it. Touches only the Manager. On error the job stays in
/// `planning` for the caller to discard.
pub fn applyTransferPlan(
    self: *Coordinator,
    job_id: JobId,
    mode: io_service.TransferMode,
    plan: *const io_transfer_plan.TransferPlan,
) !void {
    const manager = &self.runtime.manager;

    var discovery_roots: std.ArrayList(io_manager.DiscoveryRoot) = .empty;
    defer discovery_roots.deinit(self.allocator);
    var directory_root_ids: std.ArrayList(io_tree.EntryId) = .empty;
    defer directory_root_ids.deinit(self.allocator);

    const create_destination = if (plan.create_destination) create: {
        try manager.setRenameOnly(job_id);
        break :create try manager.addOperation(job_id, .create_transfer_destination);
    } else null;
    for (plan.sources.items) |source| {
        const root_id = try manager.addTreeRoot(
            job_id,
            source.destination_name,
            source.kind,
            source.metadata,
            source.symlink_target,
        );
        if (create_destination) |mkdir| {
            try manager.setRootSourcePath(job_id, root_id, source.path);
            const move = try manager.addEntryOperation(job_id, root_id, .move_entry);
            try manager.addDependency(job_id, move, mkdir);
            continue;
        }
        switch (source.kind) {
            .directory => {
                if (mode == .move and source.same_device and
                    @import("platform").fs.hasAtomicRenameNoReplace())
                {
                    // A same-filesystem directory move is a single atomic
                    // rename. Do not scan or recreate its subtree.
                    try manager.setRootSourcePath(job_id, root_id, source.path);
                    _ = try manager.addEntryOperation(job_id, root_id, .move_entry);
                } else {
                    // Cross-device moves retain the recursive
                    // copy-and-detach pipeline. Copies always discover.
                    try discovery_roots.append(self.allocator, .{
                        .root_id = root_id,
                        .path = source.path,
                    });
                    try directory_root_ids.append(self.allocator, root_id);
                }
            },
            .regular_file, .symlink => {
                try manager.setRootSourcePath(job_id, root_id, source.path);
                const copy_kind: io_manager.OperationKind =
                    if (source.kind == .regular_file) .copy_file else .copy_symlink;
                if (mode == .move and source.same_device) {
                    _ = try manager.addEntryOperation(job_id, root_id, .move_entry);
                } else {
                    _ = try manager.addEntryOperation(job_id, root_id, copy_kind);
                    if (mode == .move)
                        _ = try manager.addEntryOperation(job_id, root_id, .detach_source);
                }
            },
            .other => unreachable,
        }
    }

    @import("io_coordinator_disks.zig").limitDisks(self, job_id, plan);
    try manager.setDestinationDirectory(job_id, plan.destination_path);
    // A copy syncs once at its end; a move keeps syncing each file, since
    // its source goes away right after (the user's choice, 2026-11-26).
    if (mode == .copy) try manager.setDeferredSync(job_id);
    if (mode == .move)
        try manager.setDestinationDeviceId(job_id, plan.destination_device_id);

    if (directory_root_ids.items.len == 0) {
        try manager.queueJob(job_id);
        return;
    }

    if (mode == .move) {
        for (directory_root_ids.items) |root_id| {
            _ = try manager.addEntryOperation(job_id, root_id, .create_directory);
            _ = try manager.addEntryOperation(job_id, root_id, .detach_source);
        }
        try manager.enableDiscoveredEntryMoves(job_id);
    } else {
        try manager.enableDiscoveredEntryOperations(job_id);
        for (directory_root_ids.items) |root_id| {
            _ = try manager.addEntryOperation(job_id, root_id, .create_directory);
        }
    }
    // Atomically commits the job and all discovery roots.
    try manager.queueJobWithDiscoveryRoots(job_id, discovery_roots.items);
}

/// A worker finished destroying a resource it held: release its entry.
/// A failed delete is released too; it is under a known staging root
/// that a later start sweeps (roadmap phase 5).
pub fn finishCleanup(self: *Coordinator, handle: io_resource_ledger.Handle) void {
    self.runtime.resource_ledger.release(handle, .operation_worker) catch |err| {
        std.log.err("Files cleanup release of resource {d} failed: {s}", .{ handle.id, @errorName(err) });
    };
}

pub fn finishCleanupResult(
    self: *Coordinator,
    handle: io_resource_ledger.Handle,
    path: []const u8,
    failure: ?anyerror,
) void {
    const ledger = &self.runtime.resource_ledger;

    // Window-owned staging uses ordinary disposal, not the archive retry
    // scheduler. Preserve its original worker-release lifecycle.
    const record = self.staging_cleanups.getPtr(handle.id) orelse {
        self.finishCleanup(handle);
        return;
    };

    if (!std.mem.eql(u8, record.path, path)) {
        // The retained path is authoritative. A mismatched worker result
        // must not strand the cleanup lease or replace the path we retry.
        ledger.transfer(
            handle,
            .operation_worker,
            .coordinator,
        ) catch |transfer_err| {
            std.log.err(
                "Files cleanup ownership recovery after path mismatch for resource {d} failed: {s}",
                .{ handle.id, @errorName(transfer_err) },
            );
            return;
        };

        std.log.warn(
            "Files cleanup result path mismatch: resource={d}, expected='{s}', received='{s}', attempts={d}, in_flight={}",
            .{
                handle.id,
                record.path,
                path,
                record.attempts,
                record.in_flight,
            },
        );
        record.attempts +|= 1;
        record.last_error = error.CleanupPathMismatch;
        record.in_flight = false;
        record.retry_at_ms = io_workers.monotonicMs() +
            stagingCleanupRetryDelayMs(record.attempts);
        return;
    }

    if (failure) |err| {
        ledger.transfer(
            handle,
            .operation_worker,
            .coordinator,
        ) catch |transfer_err| {
            std.log.err(
                "Files cleanup ownership recovery for resource {d} failed: {s}",
                .{ handle.id, @errorName(transfer_err) },
            );
            return;
        };

        record.attempts +|= 1;
        record.last_error = err;
        record.in_flight = false;
        record.retry_at_ms = io_workers.monotonicMs() +
            stagingCleanupRetryDelayMs(record.attempts);
        return;
    }

    ledger.release(handle, .operation_worker) catch |err| {
        std.log.err(
            "Files cleanup release of resource {d} failed: {s}",
            .{ handle.id, @errorName(err) },
        );
        ledger.transfer(
            handle,
            .operation_worker,
            .coordinator,
        ) catch |transfer_err| {
            std.log.err(
                "Files cleanup ownership recovery for resource {d} failed: {s}",
                .{ handle.id, @errorName(transfer_err) },
            );
            return;
        };
        record.attempts +|= 1;
        record.last_error = err;
        record.in_flight = false;
        record.retry_at_ms = io_workers.monotonicMs() +
            stagingCleanupRetryDelayMs(record.attempts);
        return;
    };
    self.service.retireStaging(handle.id);
    _ = self.forgetStagingCleanup(handle);
}

pub fn discardDeleteResult(
    raw: ?*anyopaque,
    handle: io_resource_ledger.Handle,
    path: []const u8,
    failure: ?anyerror,
) void {
    const self: *Coordinator = @ptrCast(@alignCast(raw.?));
    self.finishCleanupResult(handle, path, failure);
}

pub fn discardTaskBacklog(self: *Coordinator) void {
    discardBacklog(self, &self.task_backlog);
    discardBacklog(self, &self.prepare_backlog);
    discardBacklog(self, &self.staging_backlog);
}

test "coordinator retains and releases staging cleanup records" {
    const allocator = std.testing.allocator;
    var coordinator: Coordinator = .{
        .allocator = allocator,
        .service = undefined,
        .runtime = undefined,
    };
    defer {
        var iterator = coordinator.staging_cleanups.valueIterator();
        while (iterator.next()) |entry| allocator.free(entry.path);
        coordinator.staging_cleanups.deinit(allocator);
    }

    const handle: io_resource_ledger.Handle = .{ .id = 42 };
    const path = "/tmp/rediwm-archive-cleanup";

    try retainStagingCleanup(&coordinator, handle, path);

    const retained = coordinator.staging_cleanups.get(handle.id) orelse
        return error.MissingCleanupRecord;
    try std.testing.expectEqual(handle.id, retained.handle.id);
    try std.testing.expectEqualStrings(path, retained.path);
    try std.testing.expectEqual(@as(u8, 0), retained.attempts);
    try std.testing.expect(!retained.in_flight);

    try std.testing.expectError(
        error.DuplicateStagingCleanup,
        retainStagingCleanup(&coordinator, handle, path),
    );

    try std.testing.expect(forgetStagingCleanup(&coordinator, handle));
    try std.testing.expect(!forgetStagingCleanup(&coordinator, handle));
    try std.testing.expectEqual(@as(usize, 0), coordinator.staging_cleanups.count());
}

test "staging cleanup retry delay grows exponentially and caps" {
    try std.testing.expectEqual(@as(i64, 1_000), stagingCleanupRetryDelayMs(1));
    try std.testing.expectEqual(@as(i64, 2_000), stagingCleanupRetryDelayMs(2));
    try std.testing.expectEqual(@as(i64, 4_000), stagingCleanupRetryDelayMs(3));
    try std.testing.expectEqual(@as(i64, 8_000), stagingCleanupRetryDelayMs(4));
    try std.testing.expectEqual(@as(i64, 16_000), stagingCleanupRetryDelayMs(5));
    try std.testing.expectEqual(@as(i64, 30_000), stagingCleanupRetryDelayMs(6));
    try std.testing.expectEqual(@as(i64, 30_000), stagingCleanupRetryDelayMs(255));
}

test "mismatched staging cleanup result recovers ownership and retries retained path" {
    const allocator = std.testing.allocator;
    var runtime = io_runtime.Runtime.init(allocator);
    defer runtime.deinit();

    var coordinator: Coordinator = .{
        .allocator = allocator,
        .service = undefined,
        .runtime = &runtime,
    };
    defer {
        var iterator = coordinator.staging_cleanups.valueIterator();
        while (iterator.next()) |entry| allocator.free(entry.path);
        coordinator.staging_cleanups.deinit(allocator);
    }

    const handle = try runtime.resource_ledger.register(
        44,
        .archive_staging,
        .operation_worker,
    );
    const retained_path = "/tmp/rediwm-authoritative-staging-path";
    try retainStagingCleanup(&coordinator, handle, retained_path);
    coordinator.staging_cleanups.getPtr(handle.id).?.in_flight = true;

    const before = io_workers.monotonicMs();
    finishCleanupResult(
        &coordinator,
        handle,
        "/tmp/rediwm-mismatched-worker-path",
        null,
    );

    const record = coordinator.staging_cleanups.get(handle.id) orelse
        return error.MissingCleanupRecord;
    try std.testing.expectEqualStrings(retained_path, record.path);
    try std.testing.expectEqual(
        io_resource_ledger.Owner.coordinator,
        runtime.resource_ledger.ownerOf(handle).?,
    );
    try std.testing.expectEqual(@as(u8, 1), record.attempts);
    try std.testing.expect(record.last_error.? == error.CleanupPathMismatch);
    try std.testing.expect(!record.in_flight);
    try std.testing.expect(record.retry_at_ms >= before + cleanup_retry_initial_ms);
    try std.testing.expectEqual(@as(usize, 1), runtime.resource_ledger.jobResourceCount(44));

    try runtime.resource_ledger.release(handle, .coordinator);
    try std.testing.expect(forgetStagingCleanup(&coordinator, handle));
}

test "failed staging cleanup returns ownership and schedules retry" {
    const allocator = std.testing.allocator;
    var runtime = io_runtime.Runtime.init(allocator);
    defer runtime.deinit();

    var coordinator: Coordinator = .{
        .allocator = allocator,
        .service = undefined,
        .runtime = &runtime,
    };
    defer {
        var iterator = coordinator.staging_cleanups.valueIterator();
        while (iterator.next()) |entry| allocator.free(entry.path);
        coordinator.staging_cleanups.deinit(allocator);
    }

    const handle = try runtime.resource_ledger.register(
        42,
        .archive_staging,
        .operation_worker,
    );
    const path = "/tmp/rediwm-failed-staging-cleanup";
    try retainStagingCleanup(&coordinator, handle, path);
    coordinator.staging_cleanups.getPtr(handle.id).?.in_flight = true;

    const before = io_workers.monotonicMs();
    finishCleanupResult(&coordinator, handle, path, error.AccessDenied);

    const record = coordinator.staging_cleanups.get(handle.id) orelse
        return error.MissingCleanupRecord;
    try std.testing.expectEqual(
        io_resource_ledger.Owner.coordinator,
        runtime.resource_ledger.ownerOf(handle).?,
    );
    try std.testing.expectEqual(@as(u8, 1), record.attempts);
    try std.testing.expectEqual(error.AccessDenied, record.last_error.?);
    try std.testing.expect(!record.in_flight);
    try std.testing.expect(record.retry_at_ms >= before + cleanup_retry_initial_ms);
    try std.testing.expectEqual(@as(usize, 1), runtime.resource_ledger.jobResourceCount(42));

    try runtime.resource_ledger.release(handle, .coordinator);
    try std.testing.expect(forgetStagingCleanup(&coordinator, handle));
}

test "successful staging cleanup releases ownership and forgets obligation" {
    const allocator = std.testing.allocator;
    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();
    var runtime = io_runtime.Runtime.init(allocator);
    defer runtime.deinit();

    var coordinator: Coordinator = .{
        .allocator = allocator,
        .service = &service,
        .runtime = &runtime,
    };
    defer {
        var iterator = coordinator.staging_cleanups.valueIterator();
        while (iterator.next()) |entry| allocator.free(entry.path);
        coordinator.staging_cleanups.deinit(allocator);
    }

    const handle = try runtime.resource_ledger.register(
        43,
        .archive_staging,
        .operation_worker,
    );
    const path = "/tmp/rediwm-successful-staging-cleanup";
    try retainStagingCleanup(&coordinator, handle, path);
    coordinator.staging_cleanups.getPtr(handle.id).?.in_flight = true;

    finishCleanupResult(&coordinator, handle, path, null);

    try std.testing.expectEqual(
        @as(?io_resource_ledger.Owner, null),
        runtime.resource_ledger.ownerOf(handle),
    );
    try std.testing.expectEqual(@as(usize, 0), coordinator.staging_cleanups.count());
    try std.testing.expectEqual(@as(usize, 0), runtime.resource_ledger.jobResourceCount(43));
}

test "staging cleanup preserves a replacement and retries the recorded directory" {
    const allocator = std.testing.allocator;
    const c = @import("c.zig").api;
    var temp_buffer: [256]u8 = undefined;
    const temp = try support.makeTempDir(&temp_buffer);
    defer ops.deleteRecursive(allocator, temp) catch {};

    const stage = try @import("io_staging_fs.zig").createTemporary(allocator, temp);
    const path = stage.path;
    defer allocator.free(path);
    var root_transferred = false;
    defer if (!root_transferred) stage.root.deinit();
    const child = try support.join(allocator, path, "payload");
    defer allocator.free(child);
    try support.writeFile(child, "retry payload");
    const basename = try support.allocZ(allocator, std.fs.path.basename(path));
    defer allocator.free(basename);
    try std.testing.expectEqual(@as(c_int, 0), c.renameat(stage.root.parent_fd, basename, stage.root.parent_fd, "saved"));
    try support.makeDirectory(path);
    try support.writeFile(child, "replacement payload");
    const saved = try support.join(allocator, temp, "saved/payload");
    defer allocator.free(saved);

    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();

    var runtime = io_runtime.Runtime.init(allocator);
    defer runtime.deinit();

    var coordinator: Coordinator = .{
        .allocator = allocator,
        .service = &service,
        .runtime = &runtime,
    };
    defer {
        var iterator = coordinator.staging_cleanups.valueIterator();
        while (iterator.next()) |entry| allocator.free(entry.path);
        coordinator.staging_cleanups.deinit(allocator);
        coordinator.task_backlog.deinit(allocator);
        coordinator.prepare_backlog.deinit(allocator);
        coordinator.staging_backlog.deinit(allocator);
    }

    var context: io_service_tasks.Context = .{
        .allocator = allocator,
        .io = std.testing.io,
        .on_discard_delete = discardDeleteResult,
        .owner = &coordinator,
    };
    coordinator.tasks = try io_service_tasks.create(&context, .tasks);
    defer coordinator.tasks.deinit();
    coordinator.staging_tasks = try io_service_tasks.create(&context, .staging);
    defer coordinator.staging_tasks.deinit();

    const handle = try runtime.resource_ledger.register(
        42,
        .archive_staging,
        .operation_executor,
    );
    runtime.resource_ledger.setStagingRoot(handle, stage.root);
    root_transferred = true;
    try runtime.resource_ledger.transfer(handle, .operation_executor, .coordinator);
    try retainStagingCleanup(&coordinator, handle, path);

    try std.testing.expect(pumpStagingCleanups(&coordinator, 0) == null);
    try std.testing.expect(support.waitReadable(coordinator.staging_tasks.wakeFd(), 2000));
    pumpTasks(&coordinator);
    try std.testing.expect(coordinator.staging_cleanups.get(handle.id).?.last_error.? == error.StagingIdentityChanged);
    const replacement_bytes = try support.readFile(allocator, child);
    defer allocator.free(replacement_bytes);
    try std.testing.expectEqualStrings("replacement payload", replacement_bytes);
    const original_bytes = try support.readFile(allocator, saved);
    defer allocator.free(original_bytes);
    try std.testing.expectEqualStrings("retry payload", original_bytes);
    try ops.deleteRecursive(allocator, path);
    try std.testing.expectEqual(@as(c_int, 0), c.renameat(stage.root.parent_fd, "saved", stage.root.parent_fd, basename));
    const retry_at = coordinator.staging_cleanups.get(handle.id).?.retry_at_ms;
    try std.testing.expectEqual(
        io_resource_ledger.Owner.coordinator,
        runtime.resource_ledger.ownerOf(handle).?,
    );
    try std.testing.expect(!coordinator.staging_cleanups.get(handle.id).?.in_flight);

    // A cleanup must not dispatch before its recorded deadline.
    const early_deadline = pumpStagingCleanups(&coordinator, retry_at - 1);
    try std.testing.expectEqual(retry_at, early_deadline.?);
    try std.testing.expectEqual(
        io_resource_ledger.Owner.coordinator,
        runtime.resource_ledger.ownerOf(handle).?,
    );

    // Advancing to the deadline must dispatch the retained path.
    try std.testing.expect(pumpStagingCleanups(&coordinator, retry_at) == null);
    try std.testing.expectEqual(
        io_resource_ledger.Owner.operation_worker,
        runtime.resource_ledger.ownerOf(handle).?,
    );
    try std.testing.expect(coordinator.staging_cleanups.get(handle.id).?.in_flight);

    try std.testing.expect(support.waitReadable(coordinator.staging_tasks.wakeFd(), 2000));
    pumpTasks(&coordinator);
    try std.testing.expect(!coordinator.staging_cleanups.contains(handle.id));

    try std.testing.expect(!support.pathExists(path));
    try std.testing.expectEqual(@as(?io_resource_ledger.Owner, null), runtime.resource_ledger.ownerOf(handle));
    try std.testing.expectEqual(@as(usize, 0), runtime.resource_ledger.jobResourceCount(42));
}

test "staging cleanup backlog preserves ownership while the worker pool is full" {
    const allocator = std.testing.allocator;
    const Gate = struct {
        allocator: std.mem.Allocator,
        coordinator: *Coordinator,
        started: std.atomic.Value(bool) = .init(false),
        released: std.atomic.Value(bool) = .init(false),

        fn execute(raw: ?*anyopaque, task: io_service_tasks.Task) io_service_tasks.Result {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const deletion = task.delete_tree;
            self.started.store(true, .release);
            while (!self.released.load(.acquire)) {
                _ = std.posix.system.poll(&.{}, 0, 1);
            }
            var failure: ?anyerror = null;
            ops.deleteRecursive(self.allocator, deletion.path) catch |err| {
                failure = err;
            };
            return .{ .deleted = .{
                .handle = deletion.handle,
                .path = deletion.path,
                .failed = failure,
            } };
        }

        fn discard(raw: ?*anyopaque, result: io_service_tasks.Result) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (result == .deleted) {
                const deletion = result.deleted;
                finishCleanupResult(
                    self.coordinator,
                    deletion.handle,
                    deletion.path,
                    deletion.failed,
                );
            }
            var owned = result;
            owned.deinit(self.allocator);
        }
    };

    var temp_buffer: [256]u8 = undefined;
    const temp = try support.makeTempDir(&temp_buffer);
    defer ops.deleteRecursive(allocator, temp) catch {};
    const first_path = try support.join(allocator, temp, "first");
    defer allocator.free(first_path);
    const second_path = try support.join(allocator, temp, "second");
    defer allocator.free(second_path);
    try support.makeDirectory(first_path);
    try support.makeDirectory(second_path);

    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();

    var runtime = io_runtime.Runtime.init(allocator);
    defer runtime.deinit();

    var coordinator: Coordinator = .{
        .allocator = allocator,
        .service = &service,
        .runtime = &runtime,
    };
    defer {
        var iterator = coordinator.staging_cleanups.valueIterator();
        while (iterator.next()) |entry| allocator.free(entry.path);
        coordinator.staging_cleanups.deinit(allocator);
        coordinator.task_backlog.deinit(allocator);
        coordinator.prepare_backlog.deinit(allocator);
        coordinator.staging_backlog.deinit(allocator);
    }

    var task_context: io_service_tasks.Context = .{
        .allocator = allocator,
        .io = std.testing.io,
        .on_discard_delete = discardDeleteResult,
        .owner = &coordinator,
    };
    coordinator.tasks = try io_service_tasks.create(&task_context, .tasks);
    defer coordinator.tasks.deinit();

    var gate: Gate = .{
        .allocator = allocator,
        .coordinator = &coordinator,
    };
    coordinator.staging_tasks = try io_service_tasks.Pool.initElastic(
        allocator,
        1,
        1,
        1,
        @ptrCast(&gate),
        Gate.execute,
        Gate.discard,
    );
    defer coordinator.staging_tasks.deinit();
    defer gate.released.store(true, .release);

    const first = try runtime.resource_ledger.register(51, .archive_staging, .coordinator);
    const second = try runtime.resource_ledger.register(52, .archive_staging, .coordinator);
    try retainStagingCleanup(&coordinator, first, first_path);
    try retainStagingCleanup(&coordinator, second, second_path);

    try scheduleStagingCleanup(&coordinator, first, .coordinator);
    for (0..2000) |_| {
        if (gate.started.load(.acquire)) break;
        _ = std.posix.system.poll(&.{}, 0, 1);
    } else return error.StagingWorkerDidNotStart;

    // The only worker and its single outstanding slot are occupied.
    // The second obligation stays queued with its path and lease intact.
    try scheduleStagingCleanup(&coordinator, second, .coordinator);
    try std.testing.expectEqual(@as(usize, 1), coordinator.staging_backlog.items.len);
    try std.testing.expect(coordinator.staging_cleanups.get(second.id).?.in_flight);
    try std.testing.expectEqual(
        io_resource_ledger.Owner.operation_worker,
        runtime.resource_ledger.ownerOf(second).?,
    );

    gate.released.store(true, .release);
    for (0..2000) |_| {
        pumpTasks(&coordinator);
        if (coordinator.staging_cleanups.count() == 0) break;
        _ = std.posix.system.poll(&.{}, 0, 1);
    } else return error.StagingBacklogDidNotDrain;

    try std.testing.expect(!support.pathExists(first_path));
    try std.testing.expect(!support.pathExists(second_path));
    try std.testing.expectEqual(@as(?io_resource_ledger.Owner, null), runtime.resource_ledger.ownerOf(first));
    try std.testing.expectEqual(@as(?io_resource_ledger.Owner, null), runtime.resource_ledger.ownerOf(second));
}

fn discardBacklog(self: *Coordinator, backlog: *std.ArrayList(io_service_tasks.Task)) void {
    for (backlog.items) |task| switch (task) {
        .preflight, .conflict_rename => unreachable,
        .prepare_transfer => |prepare| prepare.payload.deinit(),
        .delete_tree => |delete| {
            self.finishCleanupResult(
                delete.handle,
                delete.path,
                error.ShutdownBeforeCleanup,
            );
            self.allocator.free(delete.path);
        },
        .request => |request| request.payload.deinit(),
        .scan_staging => |scan| self.allocator.free(scan.path),
    };
    backlog.clearRetainingCapacity();
}
