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
const i18n = @import("i18n");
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
/// Throttle repeated startup attempts until a connection succeeds.
const restart_after_ms = 15000;

/// A submitted request, until its job ends.
const Job = struct {
    request_id: u64,
    /// 0 until the answer to `SubmitJob` arrives.
    job_id: u64 = 0,
    files_notifies: bool = false,
    tracked_drop: bool = false,
    source_count: usize = 0,
    /// Owned; empty when the request had no `places`.
    targets: []Target = &.{},
    label_buf: [64]u8 = undefined,
    label_len: usize = 0,

    fn label(self: *const Job) []const u8 {
        return self.label_buf[0..self.label_len];
    }

    fn deinit(self: Job) void {
        for (self.targets) |target| a.free(target.source);
        if (self.targets.len > 0) a.free(self.targets);
    }

    /// The cell for the result of `source`; results are in source order, so
    /// `index` answers when the path was normalized.
    fn placeFor(self: *const Job, source: ?[]const u8, index: usize) ?grid.Cell {
        if (source) |path| for (self.targets) |target| {
            if (std.mem.eql(u8, target.source, path)) return target.place;
        };
        return if (index < self.targets.len) self.targets[index].place else null;
    }
};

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
    notifications: @import("notification_queue.zig").Queue = .{},
    // The thread's own.
    fd: c_int = -1,
    input: std.ArrayList(u8) = .empty,
    jobs: std.ArrayList(Job) = .empty,
    next_request_id: u64 = 1,
    started_at: ?i64 = null,
    /// While a started Files gets ready: when to give up.
    starting_until: i64 = 0,

    pub fn init(self: *Transfers, worker: *Worker) !void {
        self.* = .{ .worker = worker };
        if (c.pthread_mutex_init(&self.mutex, null) != 0) return error.MutexFailed;
        self.wake = c.eventfd(0, c.EFD_CLOEXEC | c.EFD_NONBLOCK);
        if (self.wake < 0) return error.EventFdFailed;
    }

    pub fn deinit(self: *Transfers) void {
        self.stop.store(true, .release);
        signal(self.wake);
        if (self.thread) |thread| thread.join();
        self.thread = null;
        self.closeConnection();
        for (self.queue.items) |request| request.deinit();
        self.queue.deinit(a);
        self.notifications.deinit(a);
        for (self.landed.items) |landed| a.free(landed.path);
        self.landed.deinit(a);
        self.input.deinit(a);
        for (self.jobs.items) |job| job.deinit();
        self.jobs.deinit(a);
        if (self.wake >= 0) _ = c.close(self.wake);
        _ = c.pthread_mutex_destroy(&self.mutex);
    }

    fn completeDrop(self: *Transfers, tracked: bool, success: bool) void {
        if (!tracked) return;
        self.worker.drop_success.store(success, .release);
        self.worker.drop_done.store(true, .release);
        signal(self.worker.wake_main);
    }

    /// Takes ownership of `request`'s strings, also on failure.
    pub fn submit(self: *Transfers, request: Request) void {
        if (request.sources.len == 0) {
            self.completeDrop(request.tracked_drop, false);
            return request.deinit();
        }
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        if (self.thread == null) {
            self.thread = std.Thread.spawn(.{}, run, .{self}) catch {
                self.completeDrop(request.tracked_drop, false);
                request.deinit();
                self.setNoticeLocked(i18n.tr("Could not start file operations"));
                return;
            };
        }
        self.queue.append(a, request) catch {
            self.completeDrop(request.tracked_drop, false);
            request.deinit();
            self.setNoticeLocked(i18n.tr("Could not start the file operation"));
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

    /// Main thread: detach pending messages, then publish outside the mutex.
    pub fn takeNotifications(self: *Transfers) @import("notification_queue.zig").Queue {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        return self.notifications.detach();
    }

    fn setNoticeLocked(self: *Transfers, message: []const u8) void {
        self.notifications.append(a, message) catch |err| {
            std.log.err("desktop transfer notification queue: {}: {s}", .{ err, message });
            return;
        };
        signal(self.worker.wake_main);
    }

    fn notice(self: *Transfers, message: []const u8) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        self.setNoticeLocked(message);
    }

    fn run(self: *Transfers) void {
        while (!self.stop.load(.acquire)) {
            var fds = [_]c.struct_pollfd{
                .{ .fd = self.wake, .events = c.POLLIN, .revents = 0 },
                .{ .fd = self.fd, .events = c.POLLIN, .revents = 0 },
            };
            // Waiting for a Files just started: look again shortly.
            const timeout: c_int = if (self.starting_until != 0) 100 else -1;
            _ = c.poll(&fds, if (self.fd >= 0) 2 else 1, timeout);
            if (self.stop.load(.acquire)) return;
            drain(self.wake);
            if (self.fd >= 0 and fds[1].revents & (c.POLLIN | c.POLLHUP | c.POLLERR) != 0) self.receive();
            if (self.fd < 0 and self.hasQueued()) self.connect();
            if (self.fd >= 0) self.sendQueued();
            // Done: Files may exit once nothing of ours is left.
            if (self.fd >= 0 and self.jobs.items.len == 0 and !self.hasQueued()) self.closeConnection();
        }
    }

    fn hasQueued(self: *Transfers) bool {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        return self.queue.items.len > 0;
    }

    /// Connects, starting Files first if nothing serves the display.
    fn connect(self: *Transfers) void {
        var env = self.childEnv() orelse return self.failQueued(i18n.tr("Files cannot be reached: no Wayland display"));
        defer env.deinit();
        var path_buf: [256]u8 = undefined;
        const path = socketPath(&path_buf, env.get("XDG_RUNTIME_DIR") orelse "", env.get("WAYLAND_DISPLAY") orelse "") orelse
            return self.failQueued(i18n.tr("Files cannot be reached: no runtime directory"));
        if (connectSocket(path)) |fd| {
            self.fd = fd;
            self.starting_until = 0;
            // A successful connection ends startup failure throttling.
            // Files may exit normally after the last job.
            self.started_at = null;
            self.write("{\"version\":1,\"id\":\"s\",\"command\":\"Subscribe\",\"params\":{\"scope\":\"own\"}}\n");
            return;
        }
        const now = nowMs();
        if (self.starting_until != 0) {
            if (now >= self.starting_until) {
                self.starting_until = 0;
                self.failQueued(i18n.tr("Files did not start; nothing was changed"));
            }
            return;
        }
        if (self.started_at) |started| {
            if (now - started < restart_after_ms) return self.failQueued(i18n.tr("Files is not available; nothing was changed"));
        }
        self.started_at = now;
        self.startFiles(&env) catch return self.failQueued(i18n.tr("Could not start Files; nothing was changed"));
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

    fn sendQueued(self: *Transfers) void {
        while (true) {
            _ = c.pthread_mutex_lock(&self.mutex);
            const request = if (self.queue.items.len > 0) self.queue.orderedRemove(0) else null;
            _ = c.pthread_mutex_unlock(&self.mutex);
            const owned = request orelse return;
            defer owned.deinit();
            const id = self.next_request_id;
            self.next_request_id += 1;
            const line = formatSubmit(a, id, owned) catch {
                self.completeDrop(owned.tracked_drop, false);
                self.notice(i18n.tr("Could not start the file operation"));
                continue;
            };
            defer a.free(line);
            var job: Job = .{
                .request_id = id,
                .targets = makeTargets(owned),
                .tracked_drop = owned.tracked_drop,
                .source_count = owned.sources.len,
            };
            const name = std.fs.path.basename(owned.sources[0]);
            job.label_len = @min(name.len, job.label_buf.len);
            @memcpy(job.label_buf[0..job.label_len], name[0..job.label_len]);
            self.jobs.append(a, job) catch {
                self.completeDrop(job.tracked_drop, false);
                job.deinit();
                self.notice(i18n.tr("Could not start the file operation"));
                continue;
            };
            self.write(line);
            if (self.fd < 0) return;
        }
    }

    fn write(self: *Transfers, bytes: []const u8) void {
        var sent: usize = 0;
        while (sent < bytes.len) {
            const wrote = c.send(self.fd, bytes[sent..].ptr, bytes.len - sent, c.MSG_NOSIGNAL);
            if (wrote <= 0) {
                if (wrote < 0 and std.c._errno().* == c.EAGAIN) {
                    var poll_fd = c.struct_pollfd{ .fd = self.fd, .events = c.POLLOUT, .revents = 0 };
                    if (c.poll(&poll_fd, 1, 2000) > 0) continue;
                }
                return self.lost();
            }
            sent += @intCast(wrote);
        }
    }

    fn receive(self: *Transfers) void {
        var buf: [16384]u8 = undefined;
        var disconnected = false;
        while (true) {
            const got = c.recv(self.fd, &buf, buf.len, c.MSG_DONTWAIT);
            if (got == 0) {
                disconnected = true;
                break;
            }
            if (got < 0) {
                if (std.c._errno().* == c.EAGAIN) break;
                return self.lost();
            }
            self.input.appendSlice(a, buf[0..@intCast(got)]) catch return self.lost();
            // A Files answer is never this long: it is not one.
            if (self.input.items.len > 4 * 1024 * 1024) return self.lost();
        }
        while (std.mem.indexOfScalar(u8, self.input.items, '\n')) |end| {
            self.handleLine(self.input.items[0..end]);
            if (self.fd < 0) return;
            self.input.replaceRangeAssumeCapacity(0, end + 1, &.{});
        }
        if (disconnected) self.lost();
    }

    fn handleLine(self: *Transfers, line: []const u8) void {
        var parsed = std.json.parseFromSlice(std.json.Value, a, line, .{}) catch return self.lost();
        defer parsed.deinit();
        const object = switch (parsed.value) {
            .object => |object| object,
            else => return self.lost(),
        };
        const version = object.get("version") orelse return self.lost();
        if (version != .integer or version.integer != 1) return self.lost();
        // A failed subscription cannot provide correlated job results.
        if (object.get("id")) |id| {
            if (id == .string and std.mem.eql(u8, id.string, "s")) {
                if (object.get("error") != null or object.get("result") == null) self.lost();
                return;
            }
        }
        // An answer to a submit: its job id, or why it was refused.
        if (object.get("id")) |id_value| if (id_value == .string and id_value.string.len > 1 and id_value.string[0] == 'r') {
            const request_id = std.fmt.parseInt(u64, id_value.string[1..], 10) catch return;
            const index = self.jobIndex(.request, request_id) orelse return;
            switch (classifyReceipt(object, self.jobs.items[index].job_id, self.jobs.items[index].files_notifies)) {
                .duplicate => return,
                .unknown => return self.lost(),
                .accepted => |receipt| {
                    if (self.jobIndex(.job, receipt.job_id) != null) return self.lost();
                    self.jobs.items[index].job_id = receipt.job_id;
                    self.jobs.items[index].files_notifies = receipt.files_notifies;
                    return;
                },
                .refused => {},
            }
            var message: [1024]u8 = undefined;
            self.notice(i18n.fmt(&message, i18n.tr("Could not change {item}: {error}"), .{ .item = self.jobs.items[index].label(), .@"error" = errorMessage(object) }) catch i18n.tr("File operation failed"));
            const rejected = self.jobs.orderedRemove(index);
            self.completeDrop(rejected.tracked_drop, false);
            rejected.deinit();
            return;
        };
        const event = object.get("event") orelse return;
        if (event != .string) return self.lost();
        const snapshot = std.mem.eql(u8, event.string, "snapshot");
        if (!snapshot and !std.mem.eql(u8, event.string, "jobs")) return;
        const jobs = object.get("jobs") orelse return self.lost();
        if (jobs != .array) return self.lost();
        // Validate the entire event before consuming results or omissions.
        for (jobs.array.items) |job| {
            if (eventJobId(job) == null) return self.lost();
        }
        for (jobs.array.items) |job| self.jobChanged(job.object);
        if (snapshot) self.reconcileSnapshot(jobs.array.items);
    }

    /// A complete own-scope snapshot can omit a retired admitted job.
    /// A pending receipt has no job identity yet and cannot be reconciled.
    fn reconcileSnapshot(self: *Transfers, records: []const std.json.Value) void {
        var index: usize = 0;
        while (index < self.jobs.items.len) {
            const id = self.jobs.items[index].job_id;
            if (id != 0 and !snapshotContains(records, id)) {
                self.retireUnknown(index);
            } else {
                index += 1;
            }
        }
    }

    fn jobChanged(self: *Transfers, job: std.json.ObjectMap) void {
        const id = job.get("id") orelse return;
        if (id != .integer or id.integer <= 0) return;
        const index = self.jobIndex(.job, @intCast(id.integer)) orelse return;
        const state = if (job.get("state")) |state_value| if (state_value == .string) state_value.string else "" else "";
        const ended = std.mem.eql(u8, state, "completed") or std.mem.eql(u8, state, "completed_with_errors") or
            std.mem.eql(u8, state, "failed") or std.mem.eql(u8, state, "cancelled");
        if (!ended) {
            if (job.get("removed")) |removed| {
                if (removed == .bool and removed.bool) self.retireUnknown(index);
            }
            return;
        }
        const entry = self.jobs.orderedRemove(index);
        defer entry.deinit();
        const success = std.mem.eql(u8, state, "completed") and
            allResultsDone(job.get("results"), entry.source_count);
        self.completeDrop(entry.tracked_drop, success);
        if (!entry.files_notifies and ((entry.tracked_drop and !success) or
            std.mem.eql(u8, state, "failed") or
            std.mem.eql(u8, state, "completed_with_errors"))) {
            var message: [1024]u8 = undefined;
            self.notice(i18n.fmt(&message, i18n.tr("Some items of {item} could not be changed"), .{ .item = entry.label() }) catch i18n.tr("File operation failed"));
        }
        if (entry.targets.len == 0) return;
        const results = job.get("results") orelse return;
        if (results != .array) return;
        for (results.array.items, 0..) |result, i| {
            if (result != .object) continue;
            if (!resultDone(result)) continue;
            const path = result.object.get("path") orelse continue;
            if (path != .string) continue;
            const source: ?[]const u8 = if (result.object.get("source")) |source_value| if (source_value == .string) source_value.string else null else null;
            // Each copy at its own cell; the desktop moves it to the nearest
            // free one if that is taken.
            const place = entry.placeFor(source, i) orelse continue;
            self.recordLanded(path.string, place);
        }
        signal(self.worker.wake_main);
    }

    /// Publish placement only after a filesystem operation succeeds.
    pub fn recordLanded(self: *Transfers, path: []const u8, place: grid.Cell) void {
        const owned = a.dupe(u8, path) catch return;
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        self.landed.append(a, .{ .path = owned, .place = place }) catch a.free(owned);
    }

    fn jobIndex(self: *Transfers, by: enum { request, job }, id: u64) ?usize {
        for (self.jobs.items, 0..) |job, i| {
            if ((by == .request and job.request_id == id) or (by == .job and job.job_id == id)) return i;
        }
        return null;
    }

    /// Retire local tracking without claiming a filesystem result.
    fn retireUnknown(self: *Transfers, index: usize) void {
        const entry = self.jobs.orderedRemove(index);
        defer entry.deinit();
        self.notice(i18n.tr("Unknown transfer outcome, check device connection"));
        self.completeDrop(entry.tracked_drop, false);
    }

    /// The connection dropped: jobs already accepted carry on in Files.
    fn lost(self: *Transfers) void {
        self.closeConnection();
        while (self.jobs.items.len != 0) self.retireUnknown(0);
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
            self.completeDrop(request.tracked_drop, false);
            request.deinit();
        }
        self.queue.clearRetainingCapacity();
        self.setNoticeLocked(text);
    }
};

fn eventJobId(value: std.json.Value) ?u64 {
    if (value != .object) return null;
    const id = value.object.get("id") orelse return null;
    if (id != .integer or id.integer <= 0) return null;
    return @intCast(id.integer);
}

fn snapshotContains(records: []const std.json.Value, id: u64) bool {
    for (records) |record| {
        if (eventJobId(record) == id) return true;
    }
    return false;
}

fn resultDone(result: std.json.Value) bool {
    if (result != .object) return false;
    const status = result.object.get("status") orelse return false;
    return status == .string and std.mem.eql(u8, status.string, "done");
}

fn allResultsDone(value: ?std.json.Value, count: usize) bool {
    const results = value orelse return false;
    if (count == 0 or results != .array or results.array.items.len != count) return false;
    for (results.array.items) |result| {
        if (!resultDone(result)) return false;
    }
    return true;
}

const Receipt = union(enum) {
    accepted: struct { job_id: u64, files_notifies: bool },
    refused,
    duplicate,
    unknown,
};

/// A receipt cannot replace an already recorded admission.
fn classifyReceipt(object: std.json.ObjectMap, admitted: u64, files_notifies: bool) Receipt {
    const result = object.get("result");
    const failure = object.get("error");
    if (result != null and failure != null) return .unknown;
    if (result) |value| {
        if (value != .object) return .unknown;
        const id = value.object.get("job_id") orelse return .unknown;
        if (id != .integer or id.integer <= 0) return .unknown;
        const job_id: u64 = @intCast(id.integer);
        const owns = if (value.object.get("notification_origin")) |origin| blk: {
            if (origin != .string or !std.mem.eql(u8, origin.string, "desktop")) return .unknown;
            break :blk true;
        } else false;
        if (admitted != 0) return if (admitted == job_id and files_notifies == owns) .duplicate else .unknown;
        return .{ .accepted = .{ .job_id = job_id, .files_notifies = owns } };
    }
    if (failure) |value| {
        if (admitted != 0 or value != .object) return .unknown;
        const message = value.object.get("message") orelse return .unknown;
        if (message != .string) return .unknown;
        return .refused;
    }
    return .unknown;
}

test "desktop transfers: admission receipt classification" {
    const Case = struct { json: []const u8, admitted: u64, owns: bool = false, expected: std.meta.Tag(Receipt) };
    const cases = [_]Case{
        .{ .json = "{\"result\":{\"job_id\":7,\"notification_origin\":\"desktop\"}}", .admitted = 0, .expected = .accepted },
        .{ .json = "{\"result\":{\"job_id\":7,\"notification_origin\":\"desktop\"}}", .admitted = 7, .owns = true, .expected = .duplicate },
        .{ .json = "{\"result\":{\"job_id\":7}}", .admitted = 7, .owns = true, .expected = .unknown },
        .{ .json = "{\"result\":{\"job_id\":7,\"notification_origin\":\"other\"}}", .admitted = 0, .expected = .unknown },
        .{ .json = "{\"result\":{\"job_id\":7}}", .admitted = 0, .expected = .accepted },
        .{ .json = "{\"result\":{\"job_id\":7}}", .admitted = 7, .expected = .duplicate },
        .{ .json = "{\"result\":{\"job_id\":8}}", .admitted = 7, .expected = .unknown },
        .{ .json = "{\"error\":{\"message\":\"refused\"}}", .admitted = 0, .expected = .refused },
        .{ .json = "{\"error\":{\"message\":\"refused\"}}", .admitted = 7, .expected = .unknown },
        .{ .json = "{\"result\":{}}", .admitted = 0, .expected = .unknown },
        .{ .json = "{\"result\":{\"job_id\":0}}", .admitted = 0, .expected = .unknown },
        .{ .json = "{\"error\":{}}", .admitted = 0, .expected = .unknown },
        .{ .json = "{\"result\":{\"job_id\":7},\"error\":{\"message\":\"refused\"}}", .admitted = 0, .expected = .unknown },
        .{ .json = "{}", .admitted = 0, .expected = .unknown },
    };
    for (cases) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, case.json, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(case.expected, std.meta.activeTag(classifyReceipt(parsed.value.object, case.admitted, case.owns)));
    }
}

/// The `message` of an answer's `error`, or "".
fn errorMessage(object: std.json.ObjectMap) []const u8 {
    const err = object.get("error") orelse return "";
    if (err != .object) return "";
    const message = err.object.get("message") orelse return "";
    return if (message == .string) message.string else "";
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
        notification_origin: []const u8 = "desktop",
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
        \\{"version":1,"id":"r7","command":"SubmitJob","params":{"operation":"copy","sources":["/home/u/Desktop/a b.txt","/home/u/Desktop/\"q\""],"destination":"/home/u","conflicts":"ask","notification_origin":"desktop"}}
    ++ "\n", copy);
    const trash = try formatSubmit(allocator, 8, .{ .operation = .trash, .sources = sources[0..1] });
    defer allocator.free(trash);
    try std.testing.expectEqualStrings(
        \\{"version":1,"id":"r8","command":"SubmitJob","params":{"operation":"trash","sources":["/home/u/Desktop/a b.txt"],"notification_origin":"desktop"}}
    ++ "\n", trash);
}

test "desktop transfers: each result lands at its own source's cell" {
    var places = [_]grid.Cell{ .{ .col = 3, .row = 1 }, .{ .col = 3, .row = 2 } };
    var sources = [_][]const u8{ "/d/A", "/d/B" };
    const job: Job = .{ .request_id = 1, .targets = makeTargets(.{ .operation = .duplicate, .sources = &sources, .places = &places }) };
    defer job.deinit();
    try std.testing.expectEqual(grid.Cell{ .col = 3, .row = 2 }, job.placeFor("/d/B", 0).?);
    try std.testing.expectEqual(grid.Cell{ .col = 3, .row = 1 }, job.placeFor(null, 0).?);
    try std.testing.expectEqual(grid.Cell{ .col = 3, .row = 2 }, job.placeFor("/elsewhere/B", 1).?);
    try std.testing.expect(job.placeFor(null, 2) == null);
}

test "desktop transfers: removed nonterminal and snapshot omission retire only admitted jobs" {
    var worker: Worker = undefined;
    worker.wake_main = -1;
    worker.drop_done = .init(false);
    worker.drop_success = .init(true);
    var transfers: Transfers = .{ .worker = &worker };
    try std.testing.expectEqual(@as(c_int, 0), c.pthread_mutex_init(&transfers.mutex, null));
    defer transfers.deinit();
    try transfers.jobs.append(a, .{ .request_id = 1, .job_id = 7, .tracked_drop = true, .files_notifies = true });
    try transfers.jobs.append(a, .{ .request_id = 2, .job_id = 8 });
    try transfers.jobs.append(a, .{ .request_id = 3 });
    transfers.handleLine("{\"version\":1,\"event\":\"jobs\",\"jobs\":[{\"id\":7,\"state\":\"running\",\"removed\":true}]}");
    try std.testing.expectEqual(@as(usize, 2), transfers.jobs.items.len);
    try std.testing.expect(worker.drop_done.load(.acquire));
    try std.testing.expect(!worker.drop_success.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), transfers.landed.items.len);
    transfers.handleLine("{\"version\":1,\"event\":\"jobs\",\"jobs\":[{\"id\":7,\"state\":\"running\",\"removed\":true}]}");
    try std.testing.expectEqual(@as(usize, 1), transfers.notifications.messages.items.len);
    transfers.handleLine("{\"version\":1,\"event\":\"snapshot\",\"jobs\":[]}");
    try std.testing.expectEqual(@as(usize, 1), transfers.jobs.items.len);
    try std.testing.expectEqual(@as(u64, 3), transfers.jobs.items[0].request_id);
    try std.testing.expectEqual(@as(usize, 2), transfers.notifications.messages.items.len);
    transfers.lost();
    try std.testing.expectEqual(@as(usize, 0), transfers.jobs.items.len);
    try std.testing.expectEqual(@as(usize, 3), transfers.notifications.messages.items.len);
    // A new connection may reuse a numeric job ID, but no old job survives.
    try transfers.jobs.append(a, .{ .request_id = 4 });
    transfers.handleLine("{\"version\":1,\"id\":\"r3\",\"result\":{\"job_id\":7}}");
    try std.testing.expectEqual(@as(u64, 0), transfers.jobs.items[0].job_id);
    transfers.handleLine("{\"version\":1,\"id\":\"r4\",\"result\":{\"job_id\":7,\"notification_origin\":\"desktop\"}}");
    try std.testing.expectEqual(@as(u64, 7), transfers.jobs.items[0].job_id);
    try std.testing.expect(transfers.jobs.items[0].files_notifies);
    transfers.handleLine("{\"version\":1,\"event\":\"snapshot\",\"jobs\":[{\"id\":7,\"state\":\"running\"}]}");
    try std.testing.expectEqual(@as(usize, 1), transfers.jobs.items.len);
}

test "desktop transfers: socket EOF before and after receipt never resubmits" {
    var worker: Worker = undefined;
    worker.wake_main = -1;
    worker.drop_done = .init(false);
    worker.drop_success = .init(false);
    var transfers: Transfers = .{ .worker = &worker };
    try std.testing.expectEqual(@as(c_int, 0), c.pthread_mutex_init(&transfers.mutex, null));
    defer transfers.deinit();
    for (0..2) |epoch| {
        var pair: [2]c_int = undefined;
        try std.testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC, 0, &pair));
        transfers.fd = pair[0];
        defer _ = c.close(pair[1]);
        const request_id: u64 = @intCast(epoch + 1);
        try transfers.jobs.append(a, .{ .request_id = request_id, .tracked_drop = true });
        if (epoch == 1) {
            const receipt = "{\"version\":1,\"id\":\"r2\",\"result\":{\"job_id\":7,\"notification_origin\":\"desktop\"}}\n";
            try std.testing.expectEqual(@as(isize, receipt.len), c.send(pair[1], receipt.ptr, receipt.len, c.MSG_NOSIGNAL));
            transfers.receive();
            try std.testing.expectEqual(@as(u64, 7), transfers.jobs.items[0].job_id);
            try std.testing.expect(transfers.jobs.items[0].files_notifies);
        }
        try std.testing.expectEqual(@as(c_int, 0), c.shutdown(pair[1], c.SHUT_WR));
        transfers.receive();
        try std.testing.expectEqual(@as(c_int, -1), transfers.fd);
        try std.testing.expectEqual(@as(usize, 0), transfers.jobs.items.len);
        try std.testing.expectEqual(@as(usize, 0), transfers.queue.items.len);
        try std.testing.expectEqual(@as(usize, 0), transfers.input.items.len);
        try std.testing.expectEqual(@as(usize, epoch + 1), transfers.notifications.messages.items.len);
        try std.testing.expect(worker.drop_done.load(.acquire));
        try std.testing.expect(!worker.drop_success.load(.acquire));
    }
}
