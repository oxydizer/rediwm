//! Downloads in the job table: the process's own connection to the transfer
//! helper (`rediwm-transfers`), mirroring each torrent as a `download` job,
//! so windows and the shell's Transfers panel see downloads as they see
//! copies. A torrent is a folder that has not materialized yet; its job is
//! the materializing.
//!
//! Runs on the UI thread, in the main loop (`main.zig`), with or without
//! windows: while the helper downloads or seeds, Files stays up headless so
//! the panel keeps seeing it. It never starts the helper (a window does when
//! it adds a torrent); it connects when the helper is already up at start
//! and whenever a window has connected since.
//!
//! States: fetching the file list is `planning`; waiting for files to be
//! chosen is `queued` with `choose_files`; a finished download that shares
//! is `seeding`; a finished, stopped one has completed and retires. An
//! error is `failed`, kept live for retry or removal. Pause,
//! resume and cancel (remove, keeping what was downloaded) come back
//! through the Service (`takeTorrentControl`).
const std = @import("std");
const io_service = @import("io_service.zig");
const torrents = @import("torrents.zig");
const JobRecord = io_service.JobRecord;
const JobId = io_service.JobId;

const max_entries = 64;

const Entry = struct {
    used: bool = false,
    id_buf: [64]u8 = undefined,
    id_len: u8 = 0,
    job: JobId = 0,
    /// The job retired; the helper may still list the download (stopped),
    /// which does not bring it back.
    retired: bool = false,
    /// Seen in the latest snapshot.
    seen: bool = false,

    fn id(self: *const Entry) []const u8 {
        return self.id_buf[0..self.id_len];
    }
};

pub const Bridge = struct {
    service: *io_service.Service,
    client: torrents.Client = .{},
    entries: [max_entries]Entry = @splat(.{}),
    next_job: JobId = io_service.torrent_job_base,
    last_sample_ms: i64 = 0,
    /// Set once the first snapshot after connecting is in: downloads already
    /// stopped then are history, not new jobs.
    synced: bool = false,

    pub fn deinit(self: *Bridge) void {
        self.retireAll();
        self.client.deinit();
    }

    pub fn connected(self: *const Bridge) bool {
        return self.client.fd >= 0;
    }

    /// The descriptor to poll, or -1.
    pub fn fd(self: *const Bridge) c_int {
        return self.client.fd;
    }

    /// Connects to a running helper and asks for its list.
    pub fn connect(self: *Bridge, runtime: []const u8) void {
        if (self.connected()) return;
        if (!self.client.connect(runtime)) return;
        if (self.client.snapshot) |*snapshot| snapshot.deinit();
        self.client.snapshot = null;
        self.synced = false;
        _ = self.client.send(.{ .op = "list" });
    }

    /// Whether the helper has work this process should stay up for.
    pub fn active(self: *const Bridge) bool {
        if (!self.connected()) return false;
        for (self.client.items()) |transfer| switch (state(transfer)) {
            .paused, .completed => continue,
            // Keep the endpoint available for Resume even with no windows.
            .failed => if (transfer.canResume()) return true,
            else => return true,
        };
        return false;
    }

    /// Reads the helper, mirrors its snapshot and sends queued controls.
    pub fn step(self: *Bridge, now_ms: i64) void {
        if (self.connected()) {
            const before = self.client.generation;
            self.client.drain();
            if (!self.connected()) return self.retireAll();
            if (self.client.generation != before) self.mirror(now_ms);
        }
        while (self.service.takeTorrentControl()) |queued| self.control(queued);
    }

    fn control(self: *Bridge, command: io_service.TorrentControl) void {
        const entry = self.byJob(command.job_id) orelse return;
        const operation = switch (command.control) {
            .pause => "pause",
            .@"resume" => "resume",
            .remove_keep => "remove",
            .move_to_trash => "delete_trash",
            .delete_permanently => "delete_permanent",
        };
        _ = self.client.send(.{ .op = operation, .id = entry.id() });
    }

    /// The download job `job` mirrors, by its transfer id, while it is live.
    pub fn transferOf(self: *const Bridge, job: JobId) ?[]const u8 {
        for (&self.entries) |*entry| if (entry.used and !entry.retired and entry.job == job) return entry.id();
        return null;
    }

    fn byJob(self: *Bridge, job: JobId) ?*Entry {
        for (&self.entries) |*entry| if (entry.used and entry.job == job) return entry;
        return null;
    }

    fn byId(self: *Bridge, id: []const u8) ?*Entry {
        for (&self.entries) |*entry| if (entry.used and std.mem.eql(u8, entry.id(), id)) return entry;
        return null;
    }

    /// Mirrors the client's latest snapshot into the job table.
    pub fn mirror(self: *Bridge, now_ms: i64) void {
        const sample = now_ms - self.last_sample_ms >= 1000;
        if (sample) self.last_sample_ms = now_ms;
        for (&self.entries) |*entry| entry.seen = false;
        for (self.client.items()) |transfer| {
            if (transfer.id.len == 0 or transfer.id.len > 64) continue;
            const stopped = state(transfer) == .completed;
            var entry = self.byId(transfer.id);
            if (entry == null) {
                // Stopped before this process saw it: history, not a job.
                if (stopped and !self.synced) {
                    if (self.add(transfer.id)) |added| {
                        added.retired = true;
                        added.seen = true;
                    }
                    continue;
                }
                entry = self.add(transfer.id) orelse continue;
                entry.?.job = self.next_job;
                self.next_job += 1;
                self.service.createJobRecord(record(entry.?.job, transfer), false) catch {
                    entry.?.used = false;
                    continue;
                };
            }
            const found = entry.?;
            found.seen = true;
            if (found.retired) {
                // Resumed after it stopped: a new job from here on.
                if (stopped) continue;
                found.retired = false;
                found.job = self.next_job;
                self.next_job += 1;
                self.service.createJobRecord(record(found.job, transfer), false) catch {
                    found.retired = true;
                    continue;
                };
            }
            const updated = record(found.job, transfer);
            self.service.updateJobRecord(updated) catch {};
            if (sample and !updated.state.isTerminal()) self.service.appendRateSample(found.job, updated.rate_bytes_per_second);
            if (stopped) {
                self.service.retireJobRecord(found.job) catch {};
                found.retired = true;
            }
        }
        // Removed from the helper: cancelled, and gone.
        for (&self.entries) |*entry| {
            if (!entry.used or entry.seen) continue;
            if (!entry.retired) self.finish(entry.job, .cancelled);
            entry.used = false;
        }
        self.synced = true;
    }

    fn add(self: *Bridge, id: []const u8) ?*Entry {
        for (&self.entries) |*entry| if (!entry.used) {
            entry.* = .{ .used = true, .id_len = @intCast(id.len) };
            @memcpy(entry.id_buf[0..id.len], id);
            return entry;
        };
        return null;
    }

    /// Ends a live job with `state`, then retires it.
    fn finish(self: *Bridge, job: JobId, outcome: io_service.JobState) void {
        if (self.service.getJobRecord(job)) |current| {
            var final = current;
            final.state = outcome;
            final.rate_bytes_per_second = 0;
            final.finished_at_ms = @import("io_coordinator.zig").wallClockMs();
            self.service.updateJobRecord(final) catch {};
        }
        self.service.retireJobRecord(job) catch {};
    }

    /// The helper went away: its downloads have no outcome here.
    fn retireAll(self: *Bridge) void {
        for (&self.entries) |*entry| {
            if (entry.used and !entry.retired) self.finish(entry.job, .cancelled);
            entry.* = .{};
        }
    }
};

/// What a download shows as a job.
pub fn record(job: JobId, transfer: torrents.Transfer) JobRecord {
    var job_record: JobRecord = .{ .id = job, .kind = .download, .source_count = 1 };
    job_record.setLabel(transfer.name);
    job_record.setDestination(transfer.download_directory);
    job_record.state = state(transfer);
    job_record.choose_files = job_record.state == .queued;
    if (job_record.state == .failed) {
        job_record.retryable = transfer.canResume();
        job_record.setDownloadError(transfer.@"error");
    }
    job_record.completed_bytes = @intCast(@max(0, transfer.done));
    job_record.total_bytes = @intCast(@max(0, transfer.total));
    const down: u64 = @intCast(@max(0, transfer.download_rate));
    const up: u64 = @intCast(@max(0, transfer.upload_rate));
    // A seeding download's speed is what it shares.
    job_record.rate_bytes_per_second = if (job_record.state == .seeding) up else if (job_record.state == .running) down else 0;
    job_record.upload_rate_bytes_per_second = up;
    job_record.uploaded_bytes = @intCast(@max(0, transfer.uploaded));
    job_record.ratio_limit = @intCast(std.math.clamp(transfer.ratio, 0, 255));
    job_record.peers = @intCast(@max(0, transfer.peers));
    return job_record;
}

fn state(transfer: torrents.Transfer) io_service.JobState {
    if (transfer.@"error".len > 0) return .failed;
    if (transfer.pending) return if (transfer.metadata) .queued else .planning;
    // The helper pauses disk activity before publishing. A collision can
    // still fail here, so keep the same live job until the rename succeeds.
    if (transfer.finished and !transfer.published) return .finalizing;
    if (transfer.finished) return if (transfer.paused) .completed else .seeding;
    if (transfer.paused) return .paused;
    return .running;
}

test {
    _ = @import("io_torrent_bridge_tests.zig");
}
