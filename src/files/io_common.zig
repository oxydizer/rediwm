//! What more than one Files I/O executor needs.
const std = @import("std");
const c = @import("c.zig").api;
const JobId = @import("io_manager.zig").JobId;

/// `fsync`, tried again when a signal interrupts it.
pub fn syncDescriptor(fd: c_int) bool {
    while (true) {
        if (c.fsync(fd) == 0) return true;
        if (std.c._errno().* != c.EINTR) return false;
    }
}

/// How many work items of each job the workers hold. A job with none has no
/// entry.
pub const InFlightByJob = struct {
    counts: std.AutoHashMapUnmanaged(JobId, usize) = .empty,

    pub fn deinit(self: *InFlightByJob, allocator: std.mem.Allocator) void {
        self.counts.deinit(allocator);
    }

    pub fn contains(self: *const InFlightByJob, job_id: JobId) bool {
        return self.counts.contains(job_id);
    }

    /// Makes room, so that the next `addAssumeCapacity` of this job cannot fail.
    pub fn reserve(self: *InFlightByJob, allocator: std.mem.Allocator, job_id: JobId) !void {
        if (!self.counts.contains(job_id)) try self.counts.ensureUnusedCapacity(allocator, 1);
    }

    pub fn addAssumeCapacity(self: *InFlightByJob, job_id: JobId) void {
        if (self.counts.getPtr(job_id)) |count| {
            count.* += 1;
        } else {
            self.counts.putAssumeCapacity(job_id, 1);
        }
    }

    pub fn finish(self: *InFlightByJob, job_id: JobId) void {
        const count = self.counts.getPtr(job_id) orelse unreachable;
        if (count.* == 1) {
            _ = self.counts.remove(job_id);
        } else {
            count.* -= 1;
        }
    }
};
