//! Conflicts answered by a job's policy (`io_service.ConflictPolicy`), for
//! jobs an endpoint client submitted with `conflicts` other than `ask`.
//! Methods of `Coordinator`, aliased there.
//!
//! Only the head of the Manager's conflict queue can be answered. Skip and
//! cancel are answered on this thread. Rename needs a free name, which is a
//! filesystem lookup the coordinator must not make (threading §8), so it
//! asks a worker with the same `unique_name` request a window uses for its
//! dialog's Rename, addressed to `policy_window_id` instead of a window.
//! While that answer is out, the conflict is the coordinator's: windows do
//! not show it (`hidesConflict`) and the no-window cancellation leaves it
//! alone.
const std = @import("std");
const io_service = @import("io_service.zig");
const io_requests = @import("io_requests.zig");
const Coordinator = @import("io_coordinator.zig").Coordinator;

/// Where the coordinator's own requests are "delivered": never a window
/// (window ids stop at `io_service.max_window_id`).
pub const policy_window_id: io_service.WindowId = std.math.maxInt(io_service.WindowId);

comptime {
    std.debug.assert(policy_window_id > io_service.max_window_id);
}

/// Conflicts answered in one pass at most, so a job skipping a thousand
/// conflicts cannot hold the loop; the rest are answered next pass.
const answers_per_pass = 64;

/// The policy a conflict's job was submitted with; `ask` for windows' jobs
/// and for jobs the coordinator does not know.
pub fn policyOf(self: *const Coordinator, job_id: io_service.JobId) io_service.ConflictPolicy {
    const entry = self.published.getPtr(job_id) orelse return .ask;
    return entry.conflict_policy;
}

/// Whether the head conflict of `job_id` is left to its policy, and so is
/// never shown in a window's dialog.
pub fn hidesConflict(self: *const Coordinator, job_id: io_service.JobId) bool {
    return policyOf(self, job_id) != .ask;
}

/// Whether the conflict of `job_id` waits for a person although no window
/// may be open: an endpoint client's job that asks. The Files process then
/// opens a window that shows only the conflict dialog (`main.zig`,
/// `app_conflict_host.zig`), instead of cancelling it for want of one.
pub fn waitsForHost(self: *const Coordinator, job_id: io_service.JobId) bool {
    const entry = self.published.getPtr(job_id) orelse return false;
    return entry.report_results and entry.conflict_policy == .ask;
}

/// A conflict waits for a window and none is open (`waitsForHost`).
pub fn conflictHostWanted(self: *const Coordinator) bool {
    if (self.draining or self.service.anyWindowOpen()) return false;
    const head = self.runtime.manager.nextConflict() orelse return false;
    return waitsForHost(self, head.job_id);
}

/// Answers the head of the conflict queue while it belongs to a job with a
/// policy. Returns whether another pass is wanted (the per-pass bound was
/// reached).
pub fn answerPolicyConflicts(self: *Coordinator) bool {
    const manager = &self.runtime.manager;
    var answered: usize = 0;
    while (manager.nextConflict()) |conflict| {
        if (answered == answers_per_pass) return true;
        const policy = policyOf(self, conflict.job_id);
        switch (policy) {
            .ask => return false,
            .skip => manager.skipConflict(conflict.id) catch |err| {
                std.log.err("Files could not skip conflict {d} by policy: {s}", .{ conflict.id, @errorName(err) });
                return false;
            },
            .cancel => manager.cancelConflict(conflict.id) catch |err| {
                std.log.err("Files could not cancel conflict {d} by policy: {s}", .{ conflict.id, @errorName(err) });
                return false;
            },
            .rename => {
                if (self.policy_rename_pending == conflict.id) return false;
                askFreeName(self, conflict.id, conflict.destination_path);
                return false;
            },
        }
        answered += 1;
    }
    return false;
}

/// Sends the worker a `unique_name` request for the conflict's destination.
/// If it cannot be sent, the conflict is cancelled: a job must never wait
/// for an answer nobody is getting.
fn askFreeName(self: *Coordinator, conflict_id: u64, destination: []const u8) void {
    const dir = std.fs.path.dirname(destination) orelse return cancelUnnamed(self, conflict_id, error.InvalidConflictDestinationPath);
    const payload = io_service.OwnedPayload.createRequest(self.allocator, .{ .unique_name = .{
        .dir = dir,
        .name = std.fs.path.basename(destination),
    } }) catch |err| return cancelUnnamed(self, conflict_id, err);
    self.policy_rename_pending = conflict_id;
    self.submitTask(.{ .request = .{ .window_id = policy_window_id, .tag = conflict_id, .payload = payload } });
}

/// A `unique_name` reply for `policy_window_id`: rename the conflict's item
/// to the free name. A conflict no longer at the head (cancelled meanwhile)
/// takes no answer. The caller owns `reply`.
pub fn finishPolicyRename(self: *Coordinator, reply: ?*io_requests.Reply, conflict_id: u64) void {
    if (self.policy_rename_pending == conflict_id) self.policy_rename_pending = null;
    const manager = &self.runtime.manager;
    const head = manager.nextConflict() orelse return;
    if (head.id != conflict_id) return;
    const answer = reply orelse return cancelUnnamed(self, conflict_id, error.RequestDropped);
    const name = switch (answer.data) {
        .unique_name => |result| result catch |err| return cancelUnnamed(self, conflict_id, err),
        else => return cancelUnnamed(self, conflict_id, error.UnexpectedReply),
    };
    const dir = std.fs.path.dirname(head.destination_path) orelse return cancelUnnamed(self, conflict_id, error.InvalidConflictDestinationPath);
    const path = std.fs.path.join(self.allocator, &.{ dir, name }) catch |err| return cancelUnnamed(self, conflict_id, err);
    defer self.allocator.free(path);
    manager.renameConflict(conflict_id, path) catch |err| return cancelUnnamed(self, conflict_id, err);
}

/// No free name could be had: cancel, the one answer that cannot lose data
/// or leave the job waiting.
fn cancelUnnamed(self: *Coordinator, conflict_id: u64, err: anyerror) void {
    if (self.policy_rename_pending == conflict_id) self.policy_rename_pending = null;
    std.log.warn("Files could not rename conflict {d} by policy ({s}); cancelling it", .{ conflict_id, @errorName(err) });
    self.runtime.manager.cancelConflict(conflict_id) catch |cancel_err| {
        std.log.err("Files could not cancel conflict {d}: {s}", .{ conflict_id, @errorName(cancel_err) });
    };
}
