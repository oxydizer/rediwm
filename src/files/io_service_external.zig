//! The Service's side of external subscribers (stage S6): the endpoint's
//! shell panel clients. They read the job table like a window, by cursor
//! (`fetchChanges`), with their own wake (`externalWakeFd`), and may pause,
//! resume and cancel jobs through a small queue of their own. Every call
//! here comes from the endpoint thread, never the UI thread, so it may take
//! the Service mutex.
const std = @import("std");
const io_service = @import("io_service.zig");
const Service = io_service.Service;
const JobRecord = io_service.JobRecord;
const JobId = io_service.JobId;
const FetchResult = io_service.FetchResult;
const StagingPlan = @import("io_staging_submit.zig").Plan;

/// Registers a subscriber that is not a window.
pub fn registerExternal(self: *Service) !ExternalHandle {
    self.lock();
    defer self.unlock();
    if (self.stopping.load(.acquire)) return error.ServiceStopping;
    for (&self.external_ids, 0..) |*slot_id, i| {
        if (slot_id.* != 0) continue;
        const id = self.next_window_id.fetchAdd(1, .monotonic);
        if (id > io_service.max_window_id) return error.WindowIdExhausted;
        slot_id.* = id;
        self.table.attach(io_service.max_windows + i, id, false);
        return .{ .service = self, .index = i, .id = id };
    }
    return error.TooManyConsumers;
}

/// Readable after any job record changed; shared by every subscriber, so the
/// endpoint drains it once and then fetches for each.
pub fn externalWakeFd(self: *const Service) std.posix.fd_t {
    return self.external_wake_fd;
}

pub fn drainExternalWake(self: *Service) u64 {
    return io_service.drainWake(self.external_wake_fd);
}

pub const Control = enum { pause, @"resume", cancel };

/// Queues pause, resume or cancel for a live job, from any endpoint client.
/// Accepted is not done: the record shows what the coordinator made of it.
pub fn sendControl(self: *Service, control: Control, job_id: JobId) error{ JobNotFound, InvalidState, QueueFull, ServiceStopping }!void {
    self.lock();
    defer self.unlock();
    if (self.stopping.load(.acquire)) return error.ServiceStopping;
    const record = self.table.get(job_id) orelse {
        if (control == .cancel and self.staging.cancelQueuedJob(job_id)) return;
        return error.JobNotFound;
    };
    if (io_service.isTorrentJob(job_id)) {
        // A failed download is still the helper's until it is removed.
        const torrent_control: io_service.TorrentControlKind = switch (control) {
            .pause => .pause,
            .@"resume" => .@"resume",
            .cancel => .remove_keep,
        };
        if (!self.torrent_controls.push(.{ .control = torrent_control, .job_id = job_id })) return error.QueueFull;
        Service.signalWake(self.update_wake_fd);
        return;
    }
    if (record.state.isTerminal()) return error.InvalidState;
    const command: io_service.Command = .{
        .kind = switch (control) {
            .pause => .pause_job,
            .@"resume" => .resume_job,
            .cancel => .cancel_job,
        },
        .job_id = job_id,
    };
    if (!self.external_controls.push(command)) return error.QueueFull;
    Service.signalWake(self.command_wake_fd);
}

/// Queues a torrent-specific operation. Ordinary file jobs are rejected.
pub fn sendTorrentControl(
    self: *Service,
    control: io_service.TorrentControlKind,
    job_id: JobId,
) error{ JobNotFound, InvalidJobKind, QueueFull, ServiceStopping }!void {
    self.lock();
    defer self.unlock();

    if (self.stopping.load(.acquire)) return error.ServiceStopping;

    const record = self.table.get(job_id) orelse return error.JobNotFound;
    if (!io_service.isTorrentJob(job_id) or record.kind != .download)
        return error.InvalidJobKind;

    if (!self.torrent_controls.push(.{ .control = control, .job_id = job_id }))
        return error.QueueFull;

    Service.signalWake(self.update_wake_fd);
}

/// Admits a submit from endpoint client `handle`: `command` is a
/// `submit_job` with an owned payload. On success the queue owns the payload
/// (`command.payload` is cleared) and the job's id is returned at once; the
/// job is routed with the client's consumer id as its origin, which is never
/// a window, so any window may answer its conflicts. On failure the caller
/// keeps the payload.
pub fn submitExternal(self: *Service, handle: ExternalHandle, command: *io_service.Command) error{ QueueFull, TooManyJobs, ServiceStopping, NotASubmit, ConsumerClosed }!JobId {
    return submitWithPlan(self, handle, command, null) catch |err| switch (err) {
        error.QueueFull => error.QueueFull,
        error.TooManyJobs, error.WindowOutcomesFull => error.TooManyJobs,
        error.ServiceStopping => error.ServiceStopping,
        error.NotASubmit => error.NotASubmit,
        error.ConsumerClosed => error.ConsumerClosed,
        else => unreachable,
    };
}

fn submitWithPlan(self: *Service, handle: ExternalHandle, command: *io_service.Command, plan: ?*const StagingPlan) !JobId {
    if (command.kind != .submit_job or command.payload == null) return error.NotASubmit;
    self.lock();
    defer self.unlock();
    if (self.stopping.load(.acquire)) return error.ServiceStopping;
    if (self.external_ids[handle.index] != handle.id) return error.ConsumerClosed;
    if (self.external_submits.count == io_service.external_submit_capacity) return error.QueueFull;
    command.job_id = try self.reserveSubmission(io_service.max_windows + handle.index, plan);
    command.staging_prepared = plan != null;
    std.debug.assert(self.external_submits.push(.{ .window_id = handle.id, .command = command.* }));
    command.payload = null;
    // Busy until the coordinator says otherwise (as for a window's submit).
    self.work_idle.store(false, .release);
    Service.signalWake(self.command_wake_fd);
    return command.job_id;
}

/// A subscriber's capability on the job table.
pub const ExternalHandle = struct {
    service: *Service,
    index: usize,
    id: u64,

    pub fn fetchChanges(self: ExternalHandle, out: []JobRecord) FetchResult {
        self.service.lock();
        defer self.service.unlock();
        return self.service.table.fetch(io_service.max_windows + self.index, out);
    }

    /// The job's speed samples, oldest first (one a second, at most
    /// `rate_history_len`). Zero for a job that is gone.
    pub fn rateHistory(self: ExternalHandle, job_id: JobId, out: []u64) usize {
        self.service.lock();
        defer self.service.unlock();
        return self.service.table.copyRateHistory(job_id, out);
    }

    /// The results of a job this connection submitted, once; the caller
    /// owns them.
    pub fn takeResults(self: ExternalHandle, job_id: JobId) ?*@import("io_job_results.zig").Results {
        self.service.lock();
        defer self.service.unlock();
        return self.service.results.take(job_id, self.id);
    }

    /// See `submitExternal`.
    pub fn submit(self: ExternalHandle, command: *io_service.Command) !JobId {
        return submitExternal(self.service, self, command);
    }

    pub fn submitPrepared(self: ExternalHandle, command: *io_service.Command, plan: *const StagingPlan) !JobId {
        return submitWithPlan(self.service, self, command, plan);
    }

    pub fn beginPreflight(self: ExternalHandle, command: *io_service.Command) !void {
        const service = self.service;
        service.lock();
        defer service.unlock();
        if (service.stopping.load(.acquire)) return error.ServiceStopping;
        if (service.external_ids[self.index] != self.id) return error.ConsumerClosed;
        const slot = &service.external_preflight[self.index];
        if (slot.waiting or service.external_submits.count == io_service.external_submit_capacity)
            return error.QueueFull;
        var queued = command.*;
        queued.needs_preflight = true;
        queued.external_preflight_index = self.index;
        if (!service.external_submits.push(.{ .window_id = self.id, .command = queued })) unreachable;
        slot.waiting = true;
        command.payload = null;
        service.work_idle.store(false, .release);
        Service.signalWake(service.command_wake_fd);
    }

    pub fn takePreflight(self: ExternalHandle) ?anyerror!JobId {
        const service = self.service;
        service.lock();
        defer service.unlock();
        if (service.external_ids[self.index] != self.id) return null;
        const slot = &service.external_preflight[self.index];
        const result = slot.result orelse return null;
        slot.* = .{};
        return result;
    }

    pub fn close(self: *ExternalHandle) void {
        const service = self.service;
        const index = self.index;
        self.* = undefined;
        service.lock();
        defer service.unlock();
        service.table.detach(io_service.max_windows + index);
        // Nobody else may take this connection's results.
        service.results.dropOrigin(service.external_ids[index]);
        service.external_preflight[index] = .{};
        service.external_ids[index] = 0;
    }
};

pub fn finishExternalPreflight(self: *Service, routed: *io_service.RoutedCommand, inspected: anyerror!*const StagingPlan) bool {
    self.lock();
    defer self.unlock();
    const index = routed.command.external_preflight_index.?;
    const slot = &self.external_preflight[index];
    if (self.external_ids[index] != routed.window_id or !slot.waiting) return false;
    const result = if (self.stopping.load(.acquire)) error.ServiceStopping else if (inspected) |plan|
        self.reserveSubmission(io_service.max_windows + index, plan)
    else |err|
        err;
    slot.result = result;
    Service.signalWake(self.external_wake_fd);
    routed.command.job_id = result catch return false;
    routed.command.staging_prepared = true;
    return true;
}
