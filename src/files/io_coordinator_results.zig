//! The results of a transfer an endpoint client submitted
//! (`io_job_results.zig`), built when the job ends, before it can retire,
//! and handed to the Service for the submitting connection. Methods of
//! `Coordinator`, aliased there.
const std = @import("std");
const io_service = @import("io_service.zig");
const io_job_results = @import("io_job_results.zig");
const Coordinator = @import("io_coordinator.zig").Coordinator;

/// Nothing is reported for a job the Manager does not know (refused before
/// planning: its record says why), and a failure here only costs the
/// client its results, never the job.
pub fn storeResults(self: *Coordinator, job_id: io_service.JobId, origin: io_service.WindowId) void {
    const results = build(self, job_id, origin) catch |err| {
        if (err != error.UnknownJob)
            std.log.warn("Files could not report the results of job {d}: {s}", .{ job_id, @errorName(err) });
        return;
    };
    self.service.storeResults(results);
}

fn build(self: *Coordinator, job_id: io_service.JobId, origin: io_service.WindowId) !*io_job_results.Results {
    const manager = &self.runtime.manager;
    const outcomes = try manager.rootOutcomes(self.allocator, job_id);
    defer self.allocator.free(outcomes);
    const results = try io_job_results.Results.create(self.allocator, job_id, origin);
    errdefer results.destroy();
    const arena = results.allocator();
    const items = try arena.alloc(io_job_results.Result, outcomes.len);
    for (outcomes, items) |outcome, *item| {
        const status: io_job_results.Status = if (outcome.any_failed)
            .failed
        else if (outcome.any_cancelled)
            .cancelled
        else if (outcome.own) |own| switch (own) {
            .completed => .done,
            .skipped => .skipped,
            .failed => .failed,
            // Never finished: the job ended around it.
            else => .cancelled,
        } else .failed;
        item.* = .{
            .source = try manager.sourcePath(arena, job_id, outcome.root_id),
            .status = status,
            // After a rename by policy or in the dialog, the new name.
            .path = if (status == .done) try manager.destinationPath(arena, job_id, outcome.root_id) else null,
        };
    }
    results.items = items;
    return results;
}
