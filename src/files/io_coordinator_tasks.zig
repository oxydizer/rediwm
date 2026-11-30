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
const Coordinator = @import("io_coordinator.zig").Coordinator;
const stalls = @import("io_coordinator_stalls.zig");
const JobId = io_service.JobId;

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
            .prepared => |*prepared| {
                self.prepares_in_pool -= 1;
                applyPrepared(self, prepared.job_id, &prepared.plan);
            },
            .deleted => |deleted| {
                if (deleted.failed) |err| std.log.err(
                    "Files could not delete {s}: {s}",
                    .{ deleted.path, @errorName(err) },
                );
                self.finishCleanupResult(
                    deleted.handle,
                    deleted.path,
                    deleted.failed,
                );
            },
            .replied => |replied| if (replied.reply) |reply|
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

        if (!self.staging_cleanups.contains(handle.id)) {
            self.retainStagingCleanup(handle, path) catch |retain_err| {
                std.log.err(
                    "Files could not retain cleanup path for resource {d}: {s}",
                    .{ handle.id, @errorName(retain_err) },
                );
                return;
            };
        }

        if (self.staging_cleanups.getPtr(handle.id)) |record| {
            record.attempts +|= 1;
            record.last_error = err;
            record.in_flight = false;
            record.retry_at_ms = 0;
        }
        return;
    }

    ledger.release(handle, .operation_worker) catch |err| {
        std.log.err(
            "Files cleanup release of resource {d} failed: {s}",
            .{ handle.id, @errorName(err) },
        );
        return;
    };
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

fn discardBacklog(self: *Coordinator, backlog: *std.ArrayList(io_service_tasks.Task)) void {
    for (backlog.items) |task| switch (task) {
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
