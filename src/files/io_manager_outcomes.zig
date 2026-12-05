//! How each source root of a Job ended, for the results an endpoint client
//! gets with a job's final record (`io_coordinator_results.zig`). Methods of
//! `Manager`, aliased there.
const std = @import("std");
const io_manager = @import("io_manager.zig");
const io_tree = @import("io_tree.zig");
const Manager = io_manager.Manager;

pub const RootOutcome = struct {
    root_id: io_tree.EntryId,
    /// The root's own operation (a file's copy, a folder's creation or
    /// move), null when it was never planned.
    own: ?io_manager.OperationState,
    /// Some operation in the root's subtree failed or was cancelled.
    any_failed: bool = false,
    any_cancelled: bool = false,
};

/// One outcome per root, in the order the roots were added. One pass over
/// the job's operations: each is charged to its entry's root. The caller
/// owns the slice.
pub fn rootOutcomes(self: *const Manager, allocator: std.mem.Allocator, job_id: io_manager.JobId) ![]RootOutcome {
    const job = self.findJobConst(job_id) orelse return error.UnknownJob;
    const roots = job.tree.roots();
    const outcomes = try allocator.alloc(RootOutcome, roots.len);
    errdefer allocator.free(outcomes);
    var index_of: std.AutoHashMapUnmanaged(io_tree.EntryId, usize) = .empty;
    defer index_of.deinit(allocator);
    try index_of.ensureTotalCapacity(allocator, @intCast(roots.len));
    for (roots, outcomes, 0..) |root_id, *outcome, i| {
        const own = if (job.entry_operation_indices.get(root_id)) |index| job.operations.items[index].state else null;
        outcome.* = .{ .root_id = root_id, .own = own };
        index_of.putAssumeCapacity(root_id, i);
    }
    for (job.operations.items) |operation| {
        const entry_id = operation.entry_id orelse continue;
        const root_id = job.tree.rootForEntry(entry_id) orelse continue;
        const outcome = &outcomes[index_of.get(root_id) orelse continue];
        switch (operation.state) {
            .failed => outcome.any_failed = true,
            .cancelled => outcome.any_cancelled = true,
            else => {},
        }
    }
    return outcomes;
}
