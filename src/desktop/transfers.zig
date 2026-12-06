//! Desktop's file operations, done by the Files I/O service
//! (docs/plans/files-io-api.md §3): one engine for the session, with its
//! conflict dialog, progress in the Transfers panel and no-overwrite rules.
//!
//! A thread of its own, so a long copy, or a conflict waiting for the user,
//! never holds the worker that scans, launches and renames. It connects to
//! Files when there is something to submit, starting `rediwm-files --service`
//! when no Files serves the display (its pid goes to the main loop for
//! `app_scope.place` like any launch), follows its own jobs, and closes the
//! connection once they have ended so Files can exit. Like the worker, it
//! never calls the host.
const std = @import("std");
const c = @import("c_gfx");
const grid = @import("grid.zig");
const Worker = @import("watcher.zig").Worker;
const a = std.heap.c_allocator;

pub const Operation = enum { copy, move, duplicate, trash, delete };

pub const Request = struct {
    operation: Operation,
    /// Owned by the request once submitted.
    sources: []const []const u8,
    destination: ?[]const u8 = null,
    /// Where what each source lands as should appear on the grid, one cell
    /// per source (owned); null for wherever the desktop puts new icons.
    places: ?[]const grid.Cell = null,
    tracked_drop: bool = false,
    drop_token: u64 = 0,

    fn deinit(self: Request) void {
        for (self.sources) |source| a.free(source);
        a.free(self.sources);
        if (self.destination) |destination| a.free(destination);
        if (self.places) |places| a.free(places);
    }
};

/// A source of a job and the cell its result should appear at.
const Target = struct { source: []u8, place: grid.Cell };

/// Something a request with `places` landed as.
pub const Landed = struct { path: []u8, place: grid.Cell };

/// How long a started Files gets to serve before its requests fail.
const start_timeout_ms = 5000;
/// Not started twice in this window: a Files that failed once fails again.
const restart_after_ms = 15000;
const write_timeout_ms = 2000;
const submit_ack_timeout_ms = 5000;
const max_reply_bytes = 4 * 1024 * 1024;
const notice_capacity = 16;

const Notice = struct {
    bytes: [256]u8 = undefined,
    len: usize = 0,
    critical: bool = false,
};

/// A submitted request, until its job ends.
const Job = struct {
    request_id: u64,
    /// 0 until the answer to `SubmitJob` arrives.
    job_id: u64 = 0,
    submit_sent: bool = false,
    ack_deadline_ms: ?i64 = null,
    tracked_drop: bool = false,
    drop_token: u64 = 0,
    source_count: usize = 0,
    /// Owned source identities in SubmitJob order, independent of grid placement.
    sources: []const []const u8 = &.{},
    /// Owned; empty when the request had no `places`.
    targets: []Target = &.{},
    label_buf: [64]u8 = undefined,
    label_len: usize = 0,

    fn label(self: *const Job) []const u8 {
        return self.label_buf[0..self.label_len];
    }

    fn deinit(self: Job) void {
        for (self.sources) |source| a.free(source);
        if (self.sources.len > 0) a.free(self.sources);
        for (self.targets) |target| a.free(target.source);
        if (self.targets.len > 0) a.free(self.targets);
    }

    /// A result must identify its submitted source before it can place an icon.
    fn placeFor(self: *const Job, source: []const u8) ?grid.Cell {
        for (self.targets) |target| {
            if (std.mem.eql(u8, target.source, source)) return target.place;
        }
        return null;
    }
};

fn dupeSources(sources: []const []const u8) ![]const []const u8 {
    const copy = try a.alloc([]const u8, sources.len);
    errdefer a.free(copy);
    var initialized: usize = 0;
    errdefer for (copy[0..initialized]) |source| a.free(source);
    for (sources) |source| {
        copy[initialized] = try a.dupe(u8, source);
        initialized += 1;
    }
    return copy;
}

fn makeTargets(request: Request) []Target {
    const places = request.places orelse return &.{};
    if (places.len != request.sources.len) return &.{};
    const out = a.alloc(Target, places.len) catch return &.{};
    for (out, request.sources, places, 0..) |*target, source, place, i| {
        target.* = .{ .source = a.dupe(u8, source) catch {
            for (out[0..i]) |done| a.free(done.source);
            a.free(out);
            return &.{};
        }, .place = place };
    }
    return out;
}

pub const Transfers = struct {
    worker: *Worker,
    mutex: c.pthread_mutex_t = undefined,
    wake: c_int = -1,
    thread: ?std.Thread = null,
    stop: std.atomic.Value(bool) = .init(false),
    // Guarded by the mutex.
    queue: std.ArrayList(Request) = .empty,
    landed: std.ArrayList(Landed) = .empty,
    notices: [notice_capacity]Notice = undefined,
    notice_count: usize = 0,
    // The thread's own.
    fd: c_int = -1,
    input: std.ArrayList(u8) = .empty,
    jobs: std.ArrayList(Job) = .empty,
    next_request_id: u64 = 1,
    started_at: i64 = -restart_after_ms,
    /// While a started Files gets ready: when to give up.
    starting_until: i64 = 0,

    pub fn init(self: *Transfers, worker: *Worker) !void {
        self.* = .{ .worker = worker };
        if (c.pthread_mutex_init(&self.mutex, null) != 0) return error.MutexFailed;
        self.wake = c.eventfd(0, c.EFD_CLOEXEC | c.EFD_NONBLOCK);
        if (self.wake < 0) {
            _ = c.pthread_mutex_destroy(&self.mutex);
            return error.EventFdFailed;
        }
    }

    pub fn deinit(self: *Transfers) void {
        self.stop.store(true, .release);
        signal(self.wake);
        if (self.thread) |thread| thread.join();
        self.thread = null;
        self.closeConnection();
        for (self.queue.items) |request| request.deinit();
        self.queue.deinit(a);
        for (self.landed.items) |landed| a.free(landed.path);
        self.landed.deinit(a);
        self.input.deinit(a);
        for (self.jobs.items) |job| job.deinit();
        self.jobs.deinit(a);
        if (self.wake >= 0) _ = c.close(self.wake);
        _ = c.pthread_mutex_destroy(&self.mutex);
    }

    fn completeDrop(self: *Transfers, token: u64, success: bool) void {
        self.worker.completeDrop(token, success);
    }

    /// Takes ownership of `request`'s strings, also on failure.
    pub fn submit(self: *Transfers, request: Request) void {
        if (request.sources.len == 0) {
            self.completeDrop(request.drop_token, false);
            return request.deinit();
        }
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        if (self.stop.load(.acquire)) {
            self.completeDrop(request.drop_token, false);
            return request.deinit();
        }
        if (self.thread == null) {
            self.thread = std.Thread.spawn(.{}, run, .{self}) catch {
                self.completeDrop(request.drop_token, false);
                request.deinit();
                self.setNoticeLocked("Could not start file operations");
                return;
            };
        }
        self.queue.append(a, request) catch {
            self.completeDrop(request.drop_token, false);
            request.deinit();
            return;
        };
        signal(self.wake);
    }

    /// Main thread: what landed where a drop asked; the caller frees paths.
    pub fn takeLanded(self: *Transfers, out: []Landed) usize {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        const count = @min(out.len, self.landed.items.len);
        @memcpy(out[0..count], self.landed.items[0..count]);
        self.landed.replaceRangeAssumeCapacity(0, count, &.{});
        return count;
    }

    /// Main thread: a message for the user, once.
    pub fn takeNotice(self: *Transfers, out: []u8) usize {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        if (self.notice_count == 0) return 0;
        const first = self.notices[0];
        const length = @min(out.len, first.len);
        @memcpy(out[0..length], first.bytes[0..length]);
        if (self.notice_count > 1) {
            std.mem.copyForwards(Notice, self.notices[0 .. self.notice_count - 1], self.notices[1..self.notice_count]);
        }
        self.notice_count -= 1;
        return length;
    }

    fn setNoticeLocked(self: *Transfers, message: []const u8) void {
        // The observation warning must survive subsequent errors, including
        // bursts that fill the bounded queue before the main loop reads it.
        const critical = std.mem.eql(u8, message, unknown_outcome_notice);
        if (self.notice_count == notice_capacity) {
            var evict: ?usize = null;
            for (self.notices[0..self.notice_count], 0..) |notice_entry, i| {
                if (!notice_entry.critical) {
                    evict = i;
                    break;
                }
            }
            if (evict) |i| {
                std.mem.copyForwards(Notice, self.notices[i .. self.notice_count - 1], self.notices[i + 1 .. self.notice_count]);
                self.notice_count -= 1;
            } else {
                // All pending messages warn about uncertain filesystem state.
                // Preserve them rather than replacing one with a later notice.
                return;
            }
        }
        const entry = &self.notices[self.notice_count];
        entry.len = @min(message.len, entry.bytes.len);
        @memcpy(entry.bytes[0..entry.len], message[0..entry.len]);
        entry.critical = critical;
        self.notice_count += 1;
        signal(self.worker.wake_main);
    }

    fn notice(self: *Transfers, comptime fmt: []const u8, args: anytype) void {
        var buf: [256]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        self.setNoticeLocked(text);
    }

    fn run(self: *Transfers) void {
        while (!self.stop.load(.acquire)) {
            var fds = [_]c.struct_pollfd{
                .{ .fd = self.wake, .events = c.POLLIN, .revents = 0 },
                .{ .fd = self.fd, .events = c.POLLIN, .revents = 0 },
            };
            const timeout = self.pollTimeout(nowMs());
            _ = c.poll(&fds, if (self.fd >= 0) 2 else 1, timeout);
            if (self.stop.load(.acquire)) return;
            drain(self.wake);
            if (self.fd >= 0 and fds[1].revents & (c.POLLIN | c.POLLHUP | c.POLLERR) != 0) self.receive();
            if (self.stop.load(.acquire)) return;
            self.expireAcknowledgments(nowMs());
            if (self.fd < 0 and self.hasQueued()) self.connect();
            if (self.stop.load(.acquire)) return;
            if (self.fd >= 0) self.sendOne();
            // Give replies and expired acknowledgments a turn between writes.
            if (self.starting_until == 0 and self.hasQueued()) signal(self.wake);
            // Done: Files may exit once nothing of ours is left.
            if (self.fd >= 0 and self.jobs.items.len == 0 and !self.hasQueued()) self.closeConnection();
        }
    }

    fn pollTimeout(self: *const Transfers, now: i64) c_int {
        // Poll briefly while waiting for a newly started Files service.
        var timeout: c_int = if (self.starting_until != 0) 100 else -1;
        for (self.jobs.items) |job| {
            const deadline = job.ack_deadline_ms orelse continue;
            const delay: c_int = @intCast(std.math.clamp(deadline - now, 0, submit_ack_timeout_ms));
            timeout = if (timeout < 0) delay else @min(timeout, delay);
        }
        return timeout;
    }

    fn expireAcknowledgments(self: *Transfers, now: i64) void {
        var kept: usize = 0;
        for (self.jobs.items) |job| {
            if (job.ack_deadline_ms) |deadline| {
                if (now >= deadline) {
                    self.finishUnobserved(job);
                    continue;
                }
            }
            self.jobs.items[kept] = job;
            kept += 1;
        }
        self.jobs.items.len = kept;
    }

    fn hasQueued(self: *Transfers) bool {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        return self.queue.items.len > 0;
    }

    /// Connects, starting Files first if nothing serves the display.
    fn connect(self: *Transfers) void {
        var env = self.childEnv() orelse return self.failQueued("Files cannot be reached: no Wayland display");
        defer env.deinit();
        var path_buf: [256]u8 = undefined;
        const path = socketPath(&path_buf, env.get("XDG_RUNTIME_DIR") orelse "", env.get("WAYLAND_DISPLAY") orelse "") orelse
            return self.failQueued("Files cannot be reached: no runtime directory");
        if (connectSocket(path)) |fd| {
            self.fd = fd;
            self.starting_until = 0;
            if (!self.write("{\"version\":1,\"id\":\"s\",\"command\":\"Subscribe\",\"params\":{\"scope\":\"own\"}}\n")) self.lost();
            return;
        }
        const now = nowMs();
        if (self.starting_until != 0) {
            if (now >= self.starting_until) {
                self.starting_until = 0;
                self.failQueued("Files did not start; nothing was changed");
            }
            return;
        }
        if (now - self.started_at < restart_after_ms) return self.failQueued("Files is not available; nothing was changed");
        self.started_at = now;
        self.startFiles(&env) catch return self.failQueued("Could not start Files; nothing was changed");
        self.starting_until = now + start_timeout_ms;
    }

    fn startFiles(self: *Transfers, env: *std.process.Environ.Map) !void {
        const child = try std.process.spawn(self.worker.io, .{ .argv = &.{ "rediwm-files", "--service" }, .environ_map = env });
        try self.worker.adoptStarted(child.id orelse return, "rediwm-files");
    }

    /// The worker's environment for children, copied under its mutex.
    fn childEnv(self: *Transfers) ?std.process.Environ.Map {
        return self.worker.cloneChildEnv() catch null;
    }

    fn sendOne(self: *Transfers) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        const request = if (self.queue.items.len > 0) self.queue.orderedRemove(0) else null;
        _ = c.pthread_mutex_unlock(&self.mutex);
        const owned = request orelse return;
        defer owned.deinit();
        const id = self.next_request_id;
        self.next_request_id += 1;
        const line = formatSubmit(a, id, owned) catch {
            self.completeDrop(owned.drop_token, false);
            self.notice("Could not start the file operation", .{});
            return;
        };
        defer a.free(line);
        const sources = dupeSources(owned.sources) catch {
            self.completeDrop(owned.drop_token, false);
            self.notice("Could not track the file operation", .{});
            return;
        };
        var job: Job = .{
            .request_id = id,
            .sources = sources,
            .targets = makeTargets(owned),
            .tracked_drop = owned.tracked_drop,
            .drop_token = owned.drop_token,
            .source_count = owned.sources.len,
        };
        const name = std.fs.path.basename(owned.sources[0]);
        job.label_len = @min(name.len, job.label_buf.len);
        @memcpy(job.label_buf[0..job.label_len], name[0..job.label_len]);
        self.jobs.append(a, job) catch {
            self.completeDrop(job.drop_token, false);
            job.deinit();
            return;
        };
        if (!self.write(line)) return self.lost();
        const submitted = &self.jobs.items[self.jobs.items.len - 1];
        submitted.submit_sent = true;
        submitted.ack_deadline_ms = nowMs() + submit_ack_timeout_ms;
    }

    /// A submit can be admitted only after its final newline is sent.
    fn write(self: *Transfers, bytes: []const u8) bool {
        const deadline = nowMs() + write_timeout_ms;
        var sent: usize = 0;
        while (sent < bytes.len and !self.stop.load(.acquire)) {
            if (nowMs() >= deadline) return false;
            const wrote = c.send(self.fd, bytes[sent..].ptr, bytes.len - sent, c.MSG_NOSIGNAL);
            if (wrote < 0) {
                const err = std.c._errno().*;
                if (err == c.EINTR) continue;
                if (err == c.EAGAIN) {
                    const remaining = deadline - nowMs();
                    if (remaining <= 0) return false;
                    var poll_fd = c.struct_pollfd{ .fd = self.fd, .events = c.POLLOUT, .revents = 0 };
                    const ready = c.poll(&poll_fd, 1, @intCast(@min(remaining, 100)));
                    if (ready == 0) continue;
                    if (ready > 0 or (ready < 0 and std.c._errno().* == c.EINTR)) continue;
                }
                return false;
            }
            if (wrote == 0) return false;
            sent += @intCast(wrote);
        }
        return sent == bytes.len;
    }

    fn receive(self: *Transfers) void {
        var buf: [16384]u8 = undefined;
        // Yield to the worker loop between batches of ready socket data.
        var remaining: usize = max_reply_bytes;
        while (remaining > 0 and !self.stop.load(.acquire)) {
            const got = c.recv(self.fd, &buf, @min(buf.len, remaining), c.MSG_DONTWAIT);
            if (got == 0) return self.lost();
            if (got < 0) {
                const err = std.c._errno().*;
                if (err == c.EAGAIN) return;
                if (err == c.EINTR) continue;
                return self.lost();
            }
            const count: usize = @intCast(got);
            remaining -= count;
            if (!self.receiveBytes(buf[0..count])) return self.lost();
        }
    }

    fn receiveBytes(self: *Transfers, bytes: []const u8) bool {
        var offset: usize = 0;
        while (offset < bytes.len) {
            const newline = std.mem.indexOfScalarPos(u8, bytes, offset, '\n');
            const end = newline orelse bytes.len;
            const part = bytes[offset..end];
            if (part.len > max_reply_bytes - self.input.items.len) return false;
            if (newline != null and self.input.items.len == 0) {
                self.handleLine(part);
            } else {
                self.input.appendSlice(a, part) catch return false;
                if (newline != null) {
                    self.handleLine(self.input.items);
                    self.input.clearRetainingCapacity();
                }
            }
            offset = end + 1;
        }
        return true;
    }

    fn handleLine(self: *Transfers, line: []const u8) void {
        var parsed = std.json.parseFromSlice(std.json.Value, a, line, .{}) catch return;
        defer parsed.deinit();
        const object = switch (parsed.value) {
            .object => |object| object,
            else => return,
        };
        // An answer to a submit: its job id, or why it was refused.
        if (object.get("id")) |id_value| if (id_value == .string and id_value.string.len > 1 and id_value.string[0] == 'r') {
            const request_id = std.fmt.parseInt(u64, id_value.string[1..], 10) catch return;
            const index = self.jobIndex(.request, request_id) orelse return;
            const job = &self.jobs.items[index];
            switch (submitReply(object, job.job_id)) {
                .accepted => |job_id| {
                    if (self.jobIndex(.job, job_id)) |other| {
                        if (other != index) {
                            self.finishUnobserved(self.jobs.orderedRemove(index));
                            return;
                        }
                    }
                    job.job_id = job_id;
                    job.ack_deadline_ms = null;
                },
                .rejected => |message| {
                    const rejected = self.jobs.orderedRemove(index);
                    defer rejected.deinit();
                    self.notice("Could not change {s}: {s}", .{ rejected.label(), message });
                    self.completeDrop(rejected.drop_token, false);
                },
                .unknown => self.finishUnobserved(self.jobs.orderedRemove(index)),
            }
            return;
        };
        if (!versionOne(object)) return;
        const event = object.get("event") orelse return;
        if (event != .string or
            (!std.mem.eql(u8, event.string, "snapshot") and !std.mem.eql(u8, event.string, "jobs"))) return;
        const jobs = object.get("jobs") orelse return;
        if (jobs != .array) return;
        for (jobs.array.items) |job| if (job == .object) self.jobChanged(job.object);
    }

    fn jobChanged(self: *Transfers, job: std.json.ObjectMap) void {
        const id = job.get("id") orelse return;
        if (id != .integer or id.integer <= 0) return;
        const index = self.jobIndex(.job, @intCast(id.integer)) orelse return;
        const state = if (job.get("state")) |state_value| if (state_value == .string) state_value.string else "" else "";
        const ended = std.mem.eql(u8, state, "completed") or std.mem.eql(u8, state, "completed_with_errors") or
            std.mem.eql(u8, state, "failed") or std.mem.eql(u8, state, "cancelled");
        if (!ended) return;
        const entry = self.jobs.orderedRemove(index);
        defer entry.deinit();
        const completed = std.mem.eql(u8, state, "completed");
        const success = completed and resultsMatchSources(job.get("results"), entry.sources);
        if (entry.tracked_drop and completed and !success) {
            self.notice("{s}", .{unknown_outcome_notice});
        } else if (!completed and (entry.tracked_drop or !std.mem.eql(u8, state, "cancelled"))) {
            self.notice("Files did not complete the operation on {s}. Some items may have changed.", .{entry.label()});
        }
        self.completeDrop(entry.drop_token, success);
        if (entry.targets.len == 0) return;
        const results = job.get("results") orelse return;
        if (results != .array) return;
        // Never place a result whose identity is missing, duplicated or
        // inconsistent with the submitted selection.
        if (!resultsHaveUniqueSources(job.get("results"), entry.sources)) return;
        for (results.array.items) |result| {
            if (!resultDone(result)) continue;
            const path = result.object.get("path") orelse continue;
            if (path != .string) continue;
            const source = resultSource(result) orelse continue;
            const place = entry.placeFor(source) orelse continue;
            const owned = a.dupe(u8, path.string) catch continue;
            _ = c.pthread_mutex_lock(&self.mutex);
            defer _ = c.pthread_mutex_unlock(&self.mutex);
            self.landed.append(a, .{ .path = owned, .place = place }) catch {
                a.free(owned);
                continue;
            };
        }
        signal(self.worker.wake_main);
    }

    fn jobIndex(self: *Transfers, by: enum { request, job }, id: u64) ?usize {
        for (self.jobs.items, 0..) |job, i| {
            if ((by == .request and job.request_id == id) or (by == .job and job.job_id == id)) return i;
        }
        return null;
    }

    fn finishUnobserved(self: *Transfers, job: Job) void {
        defer job.deinit();
        self.notice("{s}", .{if (job.submit_sent)
            unknown_outcome_notice
        else
            "The file operation was not submitted to Files."});
        self.completeDrop(job.drop_token, false);
    }

    /// Files can continue jobs it accepted before the connection closed.
    fn lost(self: *Transfers) void {
        self.closeConnection();
        // Report an unknown outcome last so an incomplete write cannot hide it.
        for (self.jobs.items) |job| {
            if (!job.submit_sent) self.finishUnobserved(job);
        }
        for (self.jobs.items) |job| {
            if (job.submit_sent) self.finishUnobserved(job);
        }
        self.jobs.clearRetainingCapacity();
    }

    fn closeConnection(self: *Transfers) void {
        if (self.fd >= 0) _ = c.close(self.fd);
        self.fd = -1;
        self.input.clearRetainingCapacity();
    }

    fn failQueued(self: *Transfers, text: []const u8) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        for (self.queue.items) |request| {
            self.completeDrop(request.drop_token, false);
            request.deinit();
        }
        self.queue.clearRetainingCapacity();
        self.setNoticeLocked(text);
    }
};

fn resultDone(result: std.json.Value) bool {
    if (result != .object) return false;
    const status = result.object.get("status") orelse return false;
    return status == .string and std.mem.eql(u8, status.string, "done");
}

fn resultSource(result: std.json.Value) ?[]const u8 {
    if (result != .object) return null;
    const source = result.object.get("source") orelse return null;
    if (source != .string) return null;
    return source.string;
}

fn resultsHaveUniqueSources(value: ?std.json.Value, sources: []const []const u8) bool {
    const results = value orelse return false;
    if (sources.len == 0 or results != .array or results.array.items.len != sources.len) return false;
    // The same result must not stand in for two submitted roots. Fail closed
    // rather than trusting array order or a destination path.
    for (results.array.items, 0..) |result, index| {
        const source = resultSource(result) orelse return false;
        var found = false;
        for (sources) |expected| {
            if (std.mem.eql(u8, source, expected)) {
                found = true;
                break;
            }
        }
        if (!found) return false;
        for (results.array.items[0..index]) |prior| {
            if (std.mem.eql(u8, source, resultSource(prior) orelse return false)) return false;
        }
    }
    return true;
}

fn resultsMatchSources(value: ?std.json.Value, sources: []const []const u8) bool {
    if (!resultsHaveUniqueSources(value, sources)) return false;
    for (value.?.array.items) |result| {
        if (!resultDone(result)) return false;
    }
    return true;
}

const unknown_outcome_notice = "Files could not confirm the transfer result. Some items may have changed.";

fn versionOne(object: std.json.ObjectMap) bool {
    const version = object.get("version") orelse return false;
    return version == .integer and version.integer == 1;
}

const SubmitReply = union(enum) {
    accepted: u64,
    rejected: []const u8,
    unknown,
};

fn submitReply(object: std.json.ObjectMap, bound_job: u64) SubmitReply {
    if (!versionOne(object)) return .unknown;
    const refusal = object.get("error");
    if (object.get("result")) |result| {
        if (refusal != null or result != .object) return .unknown;
        const job_id = result.object.get("job_id") orelse return .unknown;
        if (job_id != .integer or job_id.integer <= 0) return .unknown;
        const id: u64 = @intCast(job_id.integer);
        if (bound_job != 0 and bound_job != id) return .unknown;
        return .{ .accepted = id };
    }
    const err = refusal orelse return .unknown;
    if (bound_job != 0 or err != .object) return .unknown;
    const code = err.object.get("code") orelse return .unknown;
    const message = err.object.get("message") orelse return .unknown;
    if (code != .string or code.string.len == 0 or message != .string) return .unknown;
    return .{ .rejected = message.string };
}

/// `$XDG_RUNTIME_DIR/files-io-<hash of WAYLAND_DISPLAY>.sock`, as Files
/// names it (`files/io_endpoint.zig` `Paths`).
pub fn socketPath(buf: []u8, runtime: []const u8, display: []const u8) ?[:0]const u8 {
    if (runtime.len == 0 or runtime[0] != '/' or display.len == 0) return null;
    return std.fmt.bufPrintSentinel(buf, "{s}/files-io-{x}.sock", .{ runtime, std.hash.Wyhash.hash(0, display) }, 0) catch null;
}

/// The `SubmitJob` line for `request`, conflicts asked in Files' dialog.
pub fn formatSubmit(allocator: std.mem.Allocator, id: u64, request: Request) ![]u8 {
    var id_buf: [24]u8 = undefined;
    const Params = struct {
        operation: []const u8,
        sources: []const []const u8,
        destination: ?[]const u8,
        conflicts: ?[]const u8,
    };
    const transfer = request.operation != .trash and request.operation != .delete;
    const json = try std.json.Stringify.valueAlloc(allocator, .{
        .version = 1,
        .id = try std.fmt.bufPrint(&id_buf, "r{d}", .{id}),
        .command = "SubmitJob",
        .params = Params{
            .operation = @tagName(request.operation),
            .sources = request.sources,
            .destination = request.destination,
            .conflicts = if (transfer) "ask" else null,
        },
    }, .{ .emit_null_optional_fields = false });
    defer allocator.free(json);
    const line = try allocator.alloc(u8, json.len + 1);
    @memcpy(line[0..json.len], json);
    line[json.len] = '\n';
    return line;
}

fn connectSocket(path: [:0]const u8) ?c_int {
    const fd = c.socket(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC | c.SOCK_NONBLOCK, 0);
    if (fd < 0) return null;
    var address: c.struct_sockaddr_un = std.mem.zeroes(c.struct_sockaddr_un);
    address.sun_family = c.AF_UNIX;
    if (path.len >= address.sun_path.len) {
        _ = c.close(fd);
        return null;
    }
    @memcpy(address.sun_path[0..path.len], path);
    if (std.c.connect(fd, @ptrCast(&address), @sizeOf(c.struct_sockaddr_un)) != 0) {
        _ = c.close(fd);
        return null;
    }
    return fd;
}

fn nowMs() i64 {
    var timespec: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &timespec);
    return @as(i64, timespec.tv_sec) * 1000 + @divTrunc(@as(i64, timespec.tv_nsec), 1_000_000);
}

fn signal(fd: c_int) void {
    if (fd < 0) return;
    const one: u64 = 1;
    _ = c.write(fd, &one, @sizeOf(u64));
}

fn drain(fd: c_int) void {
    var value: u64 = 0;
    _ = c.read(fd, &value, @sizeOf(u64));
}

test "desktop transfers: the socket path is Files' own" {
    var buf: [256]u8 = undefined;
    const path = socketPath(&buf, "/run/user/1000", "wayland-1").?;
    var expected_buf: [256]u8 = undefined;
    const expected = try std.fmt.bufPrint(&expected_buf, "/run/user/1000/files-io-{x}.sock", .{std.hash.Wyhash.hash(0, "wayland-1")});
    try std.testing.expectEqualStrings(expected, path);
    try std.testing.expect(socketPath(&buf, "", "wayland-1") == null);
    try std.testing.expect(socketPath(&buf, "relative", "wayland-1") == null);
}

test "desktop transfers: a submit asks about conflicts for transfers only" {
    const allocator = std.testing.allocator;
    const sources = [_][]const u8{ "/home/u/Desktop/a b.txt", "/home/u/Desktop/\"q\"" };
    const copy = try formatSubmit(allocator, 7, .{ .operation = .copy, .sources = &sources, .destination = "/home/u" });
    defer allocator.free(copy);
    try std.testing.expectEqualStrings(
        \\{"version":1,"id":"r7","command":"SubmitJob","params":{"operation":"copy","sources":["/home/u/Desktop/a b.txt","/home/u/Desktop/\"q\""],"destination":"/home/u","conflicts":"ask"}}
    ++ "\n", copy);
    const trash = try formatSubmit(allocator, 8, .{ .operation = .trash, .sources = sources[0..1] });
    defer allocator.free(trash);
    try std.testing.expectEqualStrings(
        \\{"version":1,"id":"r8","command":"SubmitJob","params":{"operation":"trash","sources":["/home/u/Desktop/a b.txt"]}}
    ++ "\n", trash);
}

test "desktop transfers: each result lands at its own source's cell" {
    var places = [_]grid.Cell{ .{ .col = 3, .row = 1 }, .{ .col = 3, .row = 2 } };
    var sources = [_][]const u8{ "/d/A", "/d/B" };
    const job: Job = .{ .request_id = 1, .targets = makeTargets(.{ .operation = .duplicate, .sources = &sources, .places = &places }) };
    defer job.deinit();
    try std.testing.expectEqual(grid.Cell{ .col = 3, .row = 2 }, job.placeFor("/d/B").?);
    try std.testing.expectEqual(grid.Cell{ .col = 3, .row = 1 }, job.placeFor("/d/A").?);
    try std.testing.expect(job.placeFor("/elsewhere/B") == null);
}

test "desktop transfers: fragmented completion survives connection loss" {
    var worker: Worker = undefined;
    worker.wake_main = -1;
    try std.testing.expectEqual(@as(c_int, 0), c.pthread_mutex_init(&worker.drop_mutex, null));
    defer _ = c.pthread_mutex_destroy(&worker.drop_mutex);
    worker.drop_active_token = 0;
    worker.drop_completed_token = 0;
    worker.drop_completed_success = false;
    worker.drop_next_token = 1;
    var transfers: Transfers = undefined;
    try transfers.init(&worker);
    defer transfers.deinit();

    try transfers.jobs.append(a, .{ .request_id = 7, .submit_sent = true, .tracked_drop = true, .drop_token = worker.beginDrop(), .sources = try dupeSources(&.{"/d/A"}), .source_count = 1 });
    try std.testing.expect(transfers.receiveBytes("{\"version\":1,\"id\":\"r7\",\"result\":"));
    try std.testing.expect((worker.drop_completed_token == 0));
    try std.testing.expect(transfers.receiveBytes(
        "{\"job_id\":18}}\n" ++
            "{\"version\":1,\"event\":\"jobs\",\"jobs\":[{\"id\":18,\"state\":\"completed\",\"results\":[{\"source\":\"/d/A\",\"status\":\"done\"}]}]}\n",
    ));
    transfers.lost();
    try std.testing.expect((worker.drop_completed_token != 0));
    try std.testing.expect(worker.drop_completed_success);
    var notice_buffer: [256]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), transfers.takeNotice(&notice_buffer));
}

test "desktop transfers: disconnect distinguishes incomplete submit from unknown outcome" {
    var worker: Worker = undefined;
    worker.wake_main = -1;
    try std.testing.expectEqual(@as(c_int, 0), c.pthread_mutex_init(&worker.drop_mutex, null));
    defer _ = c.pthread_mutex_destroy(&worker.drop_mutex);
    worker.drop_active_token = 0;
    worker.drop_completed_token = 0;
    worker.drop_completed_success = false;
    worker.drop_next_token = 1;
    var transfers: Transfers = undefined;
    try transfers.init(&worker);
    defer transfers.deinit();

    for ([_]bool{ false, true }) |sent| {
        const token = worker.beginDrop();
        try transfers.jobs.append(a, .{ .request_id = 7, .submit_sent = sent, .tracked_drop = true, .drop_token = token });
        transfers.lost();
        try std.testing.expect((worker.drop_completed_token != 0));
        try std.testing.expect(!worker.drop_completed_success);
        try std.testing.expectEqual(@as(usize, 0), transfers.jobs.items.len);
        var notice_buffer: [256]u8 = undefined;
        const len = transfers.takeNotice(&notice_buffer);
        try std.testing.expectEqualStrings(
            if (sent) unknown_outcome_notice else "The file operation was not submitted to Files.",
            notice_buffer[0..len],
        );
    }
}

test "desktop transfers: conflicting acknowledgment cannot rebind a job" {
    var worker: Worker = undefined;
    worker.wake_main = -1;
    try std.testing.expectEqual(@as(c_int, 0), c.pthread_mutex_init(&worker.drop_mutex, null));
    defer _ = c.pthread_mutex_destroy(&worker.drop_mutex);
    worker.drop_active_token = 0;
    worker.drop_completed_token = 0;
    worker.drop_completed_success = false;
    worker.drop_next_token = 1;
    var transfers: Transfers = undefined;
    try transfers.init(&worker);
    defer transfers.deinit();

    try transfers.jobs.append(a, .{ .request_id = 7, .submit_sent = true, .tracked_drop = true, .drop_token = worker.beginDrop() });
    const ack = "{\"version\":1,\"id\":\"r7\",\"result\":{\"job_id\":18}}";
    transfers.handleLine(ack);
    transfers.handleLine(ack);
    try std.testing.expectEqual(@as(u64, 18), transfers.jobs.items[0].job_id);
    try std.testing.expect((worker.drop_completed_token == 0));

    transfers.handleLine("{\"version\":1,\"id\":\"r7\",\"result\":{\"job_id\":19}}");
    try std.testing.expect((worker.drop_completed_token != 0));
    try std.testing.expect(!worker.drop_completed_success);
    try std.testing.expectEqual(@as(usize, 0), transfers.jobs.items.len);

    var notice_buffer: [256]u8 = undefined;
    const len = transfers.takeNotice(&notice_buffer);
    try std.testing.expectEqualStrings(unknown_outcome_notice, notice_buffer[0..len]);
}

test "desktop transfers: acknowledgment timeout retires only the expired request" {
    var worker: Worker = undefined;
    worker.wake_main = -1;
    try std.testing.expectEqual(@as(c_int, 0), c.pthread_mutex_init(&worker.drop_mutex, null));
    defer _ = c.pthread_mutex_destroy(&worker.drop_mutex);
    worker.drop_active_token = 0;
    worker.drop_completed_token = 0;
    worker.drop_completed_success = false;
    worker.drop_next_token = 1;
    var transfers: Transfers = undefined;
    try transfers.init(&worker);
    defer transfers.deinit();

    try transfers.jobs.append(a, .{ .request_id = 7, .submit_sent = true, .tracked_drop = true, .drop_token = worker.beginDrop(), .ack_deadline_ms = 100 });
    try transfers.jobs.append(a, .{ .request_id = 8, .submit_sent = true, .ack_deadline_ms = 110 });
    transfers.handleLine("{\"version\":1,\"id\":\"r8\",\"result\":{\"job_id\":18}}");

    try std.testing.expectEqual(@as(c_int, 1), transfers.pollTimeout(99));
    transfers.expireAcknowledgments(99);
    try std.testing.expect((worker.drop_completed_token == 0));
    transfers.expireAcknowledgments(100);
    try std.testing.expect((worker.drop_completed_token != 0));
    try std.testing.expect(!worker.drop_completed_success);

    transfers.handleLine("{\"version\":1,\"id\":\"r7\",\"result\":{\"job_id\":19}}");
    transfers.expireAcknowledgments(120);
    try std.testing.expectEqual(@as(usize, 1), transfers.jobs.items.len);
    try std.testing.expectEqual(@as(u64, 18), transfers.jobs.items[0].job_id);
    try std.testing.expectEqual(@as(c_int, -1), transfers.pollTimeout(120));

    var notice_buffer: [256]u8 = undefined;
    const len = transfers.takeNotice(&notice_buffer);
    try std.testing.expectEqualStrings(unknown_outcome_notice, notice_buffer[0..len]);
}


test "desktop transfers: unknown outcome survives later notices" {
    var worker: Worker = undefined;
    worker.wake_main = -1;
    var transfers: Transfers = undefined;
    try transfers.init(&worker);
    defer transfers.deinit();

    transfers.notice("{s}", .{unknown_outcome_notice});
    transfers.notice("Files operation refused", .{});
    var out: [256]u8 = undefined;
    var len = transfers.takeNotice(&out);
    try std.testing.expectEqualStrings(unknown_outcome_notice, out[0..len]);
    len = transfers.takeNotice(&out);
    try std.testing.expectEqualStrings("Files operation refused", out[0..len]);
    try std.testing.expectEqual(@as(usize, 0), transfers.takeNotice(&out));
}

test "desktop transfers: full notice queue retains unknown outcome" {
    var worker: Worker = undefined;
    worker.wake_main = -1;
    var transfers: Transfers = undefined;
    try transfers.init(&worker);
    defer transfers.deinit();

    transfers.notice("{s}", .{unknown_outcome_notice});
    for (0..notice_capacity + 5) |_| transfers.notice("Later noncritical event", .{});
    try std.testing.expectEqual(notice_capacity, transfers.notice_count);
    var out: [256]u8 = undefined;
    const len = transfers.takeNotice(&out);
    try std.testing.expectEqualStrings(unknown_outcome_notice, out[0..len]);
}


test "desktop transfers: results require unique submitted source identities" {
    const sources = [_][]const u8{ "/d/A", "/d/B" };
    const valid = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"results":[{"source":"/d/B","status":"done"},{"source":"/d/A","status":"done"}]}
    , .{});
    defer valid.deinit();
    try std.testing.expect(resultsMatchSources(valid.value.object.get("results"), &sources));

    const duplicated = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"results":[{"source":"/d/A","status":"done"},{"source":"/d/A","status":"done"}]}
    , .{});
    defer duplicated.deinit();
    try std.testing.expect(!resultsMatchSources(duplicated.value.object.get("results"), &sources));

    const foreign = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"results":[{"source":"/d/A","status":"done"},{"source":"/d/C","status":"done"}]}
    , .{});
    defer foreign.deinit();
    try std.testing.expect(!resultsMatchSources(foreign.value.object.get("results"), &sources));

    const missing = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"results":[{"status":"done"},{"source":"/d/B","status":"done"}]}
    , .{});
    defer missing.deinit();
    try std.testing.expect(!resultsMatchSources(missing.value.object.get("results"), &sources));

    const failed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"results":[{"source":"/d/A","status":"done"},{"source":"/d/B","status":"skipped"}]}
    , .{});
    defer failed.deinit();
    try std.testing.expect(resultsHaveUniqueSources(failed.value.object.get("results"), &sources));
    try std.testing.expect(!resultsMatchSources(failed.value.object.get("results"), &sources));
}
