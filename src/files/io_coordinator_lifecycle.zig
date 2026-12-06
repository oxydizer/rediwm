//! Coordinator lifecycle: the draining shutdown, abort, and conflicts no
//! window can answer (docs/plans/files-io-threading-and-ownership.md §10).
//! Methods of `Coordinator`, aliased there.
const std = @import("std");
const io_manager = @import("io_manager.zig");
const io_resource_ledger = @import("io_resource_ledger.zig");
const io_coordinator = @import("io_coordinator.zig");
const io_runtime = @import("io_runtime.zig");
const io_service = @import("io_service.zig");
const io_service_tasks = @import("io_service_tasks.zig");
const Coordinator = io_coordinator.Coordinator;
const policy = @import("io_coordinator_policy.zig");
const JobId = io_manager.JobId;

/// A second quit request, or an explicit abort: cancels every job,
/// ordinary ones included. Callable from any thread.
pub fn requestAbort(self: *Coordinator) void {
    self.abort_requested.store(true, .release);
    self.service.beginShutdown();
}

pub fn beginDraining(self: *Coordinator) void {
    self.draining = true;
    const manager = &self.runtime.manager;
    for (0..manager.jobCount()) |index| {
        const summary = manager.jobSummaryAt(index);
        if (summary.state.isTerminal()) continue;
        // Archive extraction is cancelled cooperatively and its staging
        // cleaned. A paused job cannot finish with no one to resume it.
        if (manager.jobHasArchiveOperation(summary.id) or summary.state == .paused) {
            cancelForShutdown(self, summary.id);
        }
    }
    var preparing = self.preparing.valueIterator();
    while (preparing.next()) |entry| entry.cancelled = true;
}

pub fn abortAll(self: *Coordinator) void {
    self.aborting = true;
    self.cancelAllDeletions();
    const manager = &self.runtime.manager;
    for (0..manager.jobCount()) |index| {
        const summary = manager.jobSummaryAt(index);
        if (!summary.state.isTerminal()) {
            std.log.warn("Files is aborting job {d}", .{summary.id});
            cancelForShutdown(self, summary.id);
        }
    }
    var preparing = self.preparing.valueIterator();
    while (preparing.next()) |entry| entry.cancelled = true;
}

pub fn cancelForShutdown(self: *Coordinator, job_id: JobId) void {
    self.runtime.cancelJob(job_id) catch |err| {
        std.log.err("Files could not cancel job {d} at shutdown: {s}", .{ job_id, @errorName(err) });
    };
}

test "staging cleanup obligations prevent idle during drain and abort" {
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
        coordinator.task_backlog.deinit(allocator);
        coordinator.prepare_backlog.deinit(allocator);
        coordinator.staging_backlog.deinit(allocator);
    }

    var context: io_service_tasks.Context = .{
        .allocator = allocator,
        .io = std.testing.io,
    };
    coordinator.tasks = try io_service_tasks.create(&context, .tasks);
    defer coordinator.tasks.deinit();
    coordinator.staging_tasks = try io_service_tasks.create(&context, .staging);
    defer coordinator.staging_tasks.deinit();

    const handle = try runtime.resource_ledger.register(
        99,
        .archive_staging,
        .coordinator,
    );
    try coordinator.retainStagingCleanup(
        handle,
        "/tmp/rediwm-pending-staging-cleanup",
    );

    beginDraining(&coordinator);
    try std.testing.expect(coordinator.draining);
    try std.testing.expect(!isIdle(&coordinator));

    abortAll(&coordinator);
    try std.testing.expect(coordinator.aborting);
    try std.testing.expect(coordinator.staging_cleanups.contains(handle.id));
    try std.testing.expectEqual(
        io_resource_ledger.Owner.coordinator,
        runtime.resource_ledger.ownerOf(handle).?,
    );
    try std.testing.expect(!isIdle(&coordinator));

    // Once the independent cleanup obligation is resolved, normal idle
    // detection can complete.
    try runtime.resource_ledger.release(handle, .coordinator);
    try std.testing.expect(coordinator.forgetStagingCleanup(handle));
    try runtime.resource_ledger.releaseJob(99);
    try std.testing.expect(isIdle(&coordinator));
}

/// With no window to answer, a conflict cancels its job. It can never
/// overwrite data unasked, nor leave the process waiting forever.
pub fn cancelUnanswerableConflicts(self: *Coordinator) void {
    const manager = &self.runtime.manager;
    var last: ?io_manager.ConflictId = null;
    while (manager.nextConflict()) |conflict| {
        if (last == conflict.id) break; // could not be cancelled; retry next pass
        // Its policy answers it (a free name is on its way): not unanswerable.
        if (policy.hidesConflict(self, conflict.job_id)) break;
        // A window that shows only the dialog is on its way, unless the
        // process is ending.
        if (!self.draining and policy.waitsForHost(self, conflict.job_id)) break;
        last = conflict.id;
        manager.cancelConflict(conflict.id) catch |err| {
            std.log.err("Files could not cancel unanswered conflict {d}: {s}", .{ conflict.id, @errorName(err) });
            break;
        };
    }
}

/// Draining is done when no job is left (finished jobs retire on their
/// own once their executors and resources are released; deletions are
/// ordinary work and finish), nothing is being prepared or cleaned up, and
/// no accepted command is queued.
pub fn isIdle(self: *Coordinator) bool {
    return self.runtime.manager.jobCount() == 0 and
        self.preparing.count() == 0 and
        self.deletions.count() == 0 and
        self.archives.count() == 0 and
        self.staging_cleanups.count() == 0 and
        self.task_backlog.items.len == 0 and
        self.prepare_backlog.items.len == 0 and
        self.tasks.isIdle() and
        self.staging_backlog.items.len == 0 and
        self.staging_tasks.isIdle() and
        !self.service.hasQueuedCommands();
}

/// Retires every finished job whose executors and resources are released.
pub fn retireReadyJobs(self: *Coordinator) void {
    while (true) {
        var candidate: ?JobId = null;
        var iterator = self.runtime.retirement_requests.keyIterator();
        while (iterator.next()) |job_id| {
            if (self.runtime.isJobRetirementReady(job_id.*)) {
                candidate = job_id.*;
                break;
            }
        }

        const job_id = candidate orelse return;
        if (!self.runtime.retireJobIfReady(job_id)) return;
        if (self.published.fetchRemove(job_id)) |removed| {
            var gone = removed;
            gone.value.freePaths(self.allocator);
            self.service.retireJobRecord(job_id) catch |err| {
                std.log.err("Files job record retirement for job {d} failed: {s}", .{ job_id, @errorName(err) });
            };
            // Service retirement drops the final admission reservation.
            // A window may already have requested disposal while that hold
            // was live. Re-evaluate sealed cleanup after releasing it.
            self.pumpPendingWindowDisposals();
        }
    }
}
