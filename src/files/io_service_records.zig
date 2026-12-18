//! The job table's writer side: records the coordinator creates, updates and
//! retires, and the speed samples it appends. Coordinator thread only (the
//! UI thread's bridge for downloads too). Methods of `Service`, aliased there.
const io_service = @import("io_service.zig");
const Service = io_service.Service;
const JobRecord = io_service.JobRecord;
const JobId = io_service.JobId;
const io_job_results = @import("io_job_results.zig");

/// Keeps a finished job's results for its submitting connection; takes
/// ownership.
pub fn storeResults(self: *Service, results: *io_job_results.Results) void {
    self.lock();
    defer self.unlock();
    self.results.put(results);
}

/// Keeps cut results only while the submitting window is still open.
pub fn storeCutResults(self: *Service, results: *io_job_results.Results) void {
    self.lock();
    defer self.unlock();
    if (self.findSlot(results.origin) == null) return results.destroy();
    self.cut_results.put(results);
}

/// Creates a job's record. `from_reservation` consumes the live slot that
/// `submit_job` admission reserved.
pub fn createJobRecord(self: *Service, record: JobRecord, from_reservation: bool) !void {
    self.lock();
    defer self.unlock();
    try self.table.create(record, from_reservation);
    Service.signalWake(self.update_wake_fd);
    Service.signalWake(self.external_wake_fd);
}

pub fn updateJobRecord(self: *Service, record: JobRecord) !void {
    self.lock();
    defer self.unlock();
    try self.table.update(record);
    Service.signalWake(self.update_wake_fd);
    Service.signalWake(self.external_wake_fd);
}

pub fn retireJobRecord(self: *Service, job_id: JobId) !void {
    self.lock();
    defer self.unlock();
    try self.table.retire(job_id);
    Service.signalWake(self.update_wake_fd);
    Service.signalWake(self.external_wake_fd);
}

/// A live job's record, from any thread.
pub fn getJobRecord(self: *Service, job_id: JobId) ?JobRecord {
    self.lock();
    defer self.unlock();
    return self.table.get(job_id);
}

pub fn appendRateSample(self: *Service, job_id: JobId, bytes_per_second: u64) void {
    self.lock();
    defer self.unlock();
    self.table.appendRateSample(job_id, bytes_per_second);
    Service.signalWake(self.external_wake_fd);
}
