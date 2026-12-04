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
const c = @import("c.zig").api;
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
/// Not started twice in this window: a Files that failed once fails again.
const restart_after_ms = 15000;

/// A submitted request, until its job ends.
const Job = struct {
    request_id: u64,
    /// 0 until the answer to `SubmitJob` arrives.
    job_id: u64 = 0,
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
    /// `index` answers when the path was normalised.
    fn placeFor(self: *const Job, source: ?[]const u8, index: usize) ?grid.Cell {
        if (source) |path| for (self.targets) |target| {
            if (std.mem.eql(u8, target.source, path)) return target.place;
        };
        return if (index < self.targets.len) self.targets[index].place else null;
    }
};

fn makeTargets(r: Request) []Target {
    const places = r.places orelse return &.{};
    if (places.len != r.sources.len) return &.{};
    const out = a.alloc(Target, places.len) catch return &.{};
    for (out, r.sources, places, 0..) |*target, source, place, i| {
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
    notice_buf: [256]u8 = undefined,
    notice_len: usize = 0,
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
                self.setNoticeLocked("Could not start file operations");
                return;
            };
        }
        self.queue.append(a, request) catch {
            self.completeDrop(request.tracked_drop, false);
            request.deinit();
            return;
        };
        signal(self.wake);
    }

    /// Main thread: what landed where a drop asked; the caller frees paths.
    pub fn takeLanded(self: *Transfers, out: []Landed) usize {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        const n = @min(out.len, self.landed.items.len);
        @memcpy(out[0..n], self.landed.items[0..n]);
        self.landed.replaceRangeAssumeCapacity(0, n, &.{});
        return n;
    }

    /// Main thread: a message for the user, once.
    pub fn takeNotice(self: *Transfers, out: []u8) usize {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        const n = @min(out.len, self.notice_len);
        @memcpy(out[0..n], self.notice_buf[0..n]);
        self.notice_len = 0;
        return n;
    }

    fn setNoticeLocked(self: *Transfers, text: []const u8) void {
        const n = @min(text.len, self.notice_buf.len);
        @memcpy(self.notice_buf[0..n], text[0..n]);
        self.notice_len = n;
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
        var env = self.childEnv() orelse return self.failQueued("Files cannot be reached: no Wayland display");
        defer env.deinit();
        var path_buf: [256]u8 = undefined;
        const path = socketPath(&path_buf, env.get("XDG_RUNTIME_DIR") orelse "", env.get("WAYLAND_DISPLAY") orelse "") orelse
            return self.failQueued("Files cannot be reached: no runtime directory");
        if (connectSocket(path)) |fd| {
            self.fd = fd;
            self.starting_until = 0;
            self.write("{\"version\":1,\"id\":\"s\",\"command\":\"Subscribe\",\"params\":{\"scope\":\"own\"}}\n");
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

    fn sendQueued(self: *Transfers) void {
        while (true) {
            _ = c.pthread_mutex_lock(&self.mutex);
            const request = if (self.queue.items.len > 0) self.queue.orderedRemove(0) else null;
            _ = c.pthread_mutex_unlock(&self.mutex);
            const r = request orelse return;
            defer r.deinit();
            const id = self.next_request_id;
            self.next_request_id += 1;
            const line = formatSubmit(a, id, r) catch {
                self.completeDrop(r.tracked_drop, false);
                self.notice("Could not start the file operation", .{});
                continue;
            };
            defer a.free(line);
            var job: Job = .{ .request_id = id, .targets = makeTargets(r), .tracked_drop = r.tracked_drop, .source_count = r.sources.len };
            const name = std.fs.path.basename(r.sources[0]);
            job.label_len = @min(name.len, job.label_buf.len);
            @memcpy(job.label_buf[0..job.label_len], name[0..job.label_len]);
            self.jobs.append(a, job) catch {
                self.completeDrop(job.tracked_drop, false);
                job.deinit();
                continue;
            };
            self.write(line);
            if (self.fd < 0) return;
        }
    }

    fn write(self: *Transfers, bytes: []const u8) void {
        var sent: usize = 0;
        while (sent < bytes.len) {
            const n = c.send(self.fd, bytes[sent..].ptr, bytes.len - sent, c.MSG_NOSIGNAL);
            if (n <= 0) {
                if (n < 0 and std.c._errno().* == c.EAGAIN) {
                    var p = c.struct_pollfd{ .fd = self.fd, .events = c.POLLOUT, .revents = 0 };
                    if (c.poll(&p, 1, 2000) > 0) continue;
                }
                return self.lost();
            }
            sent += @intCast(n);
        }
    }

    fn receive(self: *Transfers) void {
        var buf: [16384]u8 = undefined;
        var disconnected = false;
        while (true) {
            const n = c.recv(self.fd, &buf, buf.len, c.MSG_DONTWAIT);
            if (n == 0) {
                disconnected = true;
                break;
            }
            if (n < 0) {
                if (std.c._errno().* == c.EAGAIN) break;
                return self.lost();
            }
            self.input.appendSlice(a, buf[0..@intCast(n)]) catch return self.lost();
            // A Files answer is never this long: it is not one.
            if (self.input.items.len > 4 * 1024 * 1024) return self.lost();
        }
        while (std.mem.indexOfScalar(u8, self.input.items, '\n')) |end| {
            self.handleLine(self.input.items[0..end]);
            self.input.replaceRangeAssumeCapacity(0, end + 1, &.{});
            if (self.fd < 0) return;
        }
        if (disconnected) self.lost();
    }

    fn handleLine(self: *Transfers, line: []const u8) void {
        var parsed = std.json.parseFromSlice(std.json.Value, a, line, .{}) catch return;
        defer parsed.deinit();
        const object = switch (parsed.value) {
            .object => |o| o,
            else => return,
        };
        // An answer to a submit: its job id, or why it was refused.
        if (object.get("id")) |id_value| if (id_value == .string and id_value.string.len > 1 and id_value.string[0] == 'r') {
            const request_id = std.fmt.parseInt(u64, id_value.string[1..], 10) catch return;
            const index = self.jobIndex(.request, request_id) orelse return;
            if (object.get("result")) |result| if (result == .object) if (result.object.get("job_id")) |job_id| if (job_id == .integer and job_id.integer > 0) {
                self.jobs.items[index].job_id = @intCast(job_id.integer);
                return;
            };
            self.notice("Could not change {s}: {s}", .{ self.jobs.items[index].label(), errorMessage(object) });
            const rejected = self.jobs.orderedRemove(index);
            self.completeDrop(rejected.tracked_drop, false);
            rejected.deinit();
            return;
        };
        const jobs = object.get("jobs") orelse return;
        if (jobs != .array) return;
        for (jobs.array.items) |job| if (job == .object) self.jobChanged(job.object);
    }

    fn jobChanged(self: *Transfers, job: std.json.ObjectMap) void {
        const id = job.get("id") orelse return;
        if (id != .integer or id.integer <= 0) return;
        const index = self.jobIndex(.job, @intCast(id.integer)) orelse return;
        const state = if (job.get("state")) |s| if (s == .string) s.string else "" else "";
        const ended = std.mem.eql(u8, state, "completed") or std.mem.eql(u8, state, "completed_with_errors") or
            std.mem.eql(u8, state, "failed") or std.mem.eql(u8, state, "cancelled");
        if (!ended) return;
        const entry = self.jobs.orderedRemove(index);
        defer entry.deinit();
        const success = std.mem.eql(u8, state, "completed") and allResultsDone(job.get("results"), entry.source_count);
        self.completeDrop(entry.tracked_drop, success);
        if ((entry.tracked_drop and !success) or std.mem.eql(u8, state, "failed") or std.mem.eql(u8, state, "completed_with_errors"))
            self.notice("Some items of {s} could not be changed", .{entry.label()});
        if (entry.targets.len == 0) return;
        const results = job.get("results") orelse return;
        if (results != .array) return;
        for (results.array.items, 0..) |result, i| {
            if (result != .object) continue;
            if (!resultDone(result)) continue;
            const path = result.object.get("path") orelse continue;
            if (path != .string) continue;
            const source: ?[]const u8 = if (result.object.get("source")) |v| if (v == .string) v.string else null else null;
            // Each copy at its own cell; the desktop moves it to the nearest
            // free one if that is taken.
            const place = entry.placeFor(source, i) orelse continue;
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

    /// The connection dropped: jobs already accepted carry on in Files.
    fn lost(self: *Transfers) void {
        self.closeConnection();
        for (self.jobs.items) |job| {
            self.completeDrop(job.tracked_drop, false);
            job.deinit();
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
            self.completeDrop(request.tracked_drop, false);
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

fn allResultsDone(value: ?std.json.Value, count: usize) bool {
    const results = value orelse return false;
    if (count == 0 or results != .array or results.array.items.len != count) return false;
    for (results.array.items) |result| if (!resultDone(result)) return false;
    return true;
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
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(i64, ts.tv_sec) * 1000 + @divTrunc(@as(i64, ts.tv_nsec), 1_000_000);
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
    try std.testing.expectEqual(grid.Cell{ .col = 3, .row = 2 }, job.placeFor("/d/B", 0).?);
    try std.testing.expectEqual(grid.Cell{ .col = 3, .row = 1 }, job.placeFor(null, 0).?);
    try std.testing.expectEqual(grid.Cell{ .col = 3, .row = 2 }, job.placeFor("/elsewhere/B", 1).?);
    try std.testing.expect(job.placeFor(null, 2) == null);
}

test "desktop transfers: submit reply and running job do not acknowledge a drop" {
    var worker: Worker = undefined;
    worker.drop_done = .init(false);
    worker.drop_success = .init(false);
    worker.wake_main = -1;
    var transfers: Transfers = undefined;
    try transfers.init(&worker);
    defer transfers.deinit();
    try transfers.jobs.append(a, .{ .request_id = 7, .tracked_drop = true, .source_count = 1 });
    transfers.handleLine("{\"id\":\"r7\",\"result\":{\"job_id\":42}}");
    try std.testing.expectEqual(@as(u64, 42), transfers.jobs.items[0].job_id);
    transfers.handleLine("{\"jobs\":[{\"id\":42,\"state\":\"running\"}]}");
    try std.testing.expect(!worker.drop_done.load(.acquire));
    transfers.handleLine("{\"jobs\":[{\"id\":42,\"state\":\"completed\",\"results\":[{\"status\":\"done\"}]}]}");
    try std.testing.expect(worker.drop_done.load(.acquire));
    try std.testing.expect(worker.drop_success.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), transfers.jobs.items.len);
    worker.drop_done.store(false, .release);
    transfers.handleLine("{\"jobs\":[{\"id\":42,\"state\":\"completed\"}]}");
    try std.testing.expect(!worker.drop_done.load(.acquire));
}

test "desktop transfers: unsuccessful terminal records never acknowledge success" {
    const records = [_][]const u8{
        "{\"jobs\":[{\"id\":42,\"state\":\"failed\"}]}",
        "{\"jobs\":[{\"id\":42,\"state\":\"cancelled\"}]}",
        "{\"jobs\":[{\"id\":42,\"state\":\"completed_with_errors\",\"results\":[{\"status\":\"done\"},{\"status\":\"failed\"}]}]}",
        "{\"jobs\":[{\"id\":42,\"state\":\"completed\",\"results\":[{\"status\":\"done\"},{\"status\":\"skipped\"}]}]}",
        "{\"jobs\":[{\"id\":42,\"state\":\"completed\",\"results\":[{\"status\":\"done\"}]}]}",
        "{\"jobs\":[{\"id\":42,\"state\":\"completed\"}]}",
        "{\"jobs\":[{\"id\":42,\"state\":\"completed\",\"results\":[{\"status\":\"done\"},{}]}]}",
    };
    var worker: Worker = undefined;
    worker.wake_main = -1;
    var transfers: Transfers = undefined;
    try transfers.init(&worker);
    defer transfers.deinit();
    for (records) |record| {
        worker.drop_done = .init(false);
        worker.drop_success = .init(true);
        try transfers.jobs.append(a, .{ .request_id = 7, .job_id = 42, .tracked_drop = true, .source_count = 2 });
        transfers.handleLine(record);
        try std.testing.expect(worker.drop_done.load(.acquire));
        try std.testing.expect(!worker.drop_success.load(.acquire));
        try std.testing.expectEqual(@as(usize, 0), transfers.jobs.items.len);
    }
}

test "desktop transfers: rejection and disconnect release tracked drop only" {
    var worker: Worker = undefined;
    worker.drop_done = .init(false);
    worker.drop_success = .init(true);
    worker.wake_main = -1;
    var transfers: Transfers = undefined;
    try transfers.init(&worker);
    defer transfers.deinit();
    try transfers.jobs.append(a, .{ .request_id = 6 });
    transfers.handleLine("{\"id\":\"r6\",\"error\":{\"message\":\"refused\"}}");
    try std.testing.expect(!worker.drop_done.load(.acquire));
    try transfers.jobs.append(a, .{ .request_id = 7, .tracked_drop = true });
    transfers.handleLine("{\"id\":\"r7\",\"error\":{\"message\":\"refused\"}}");
    try std.testing.expect(worker.drop_done.load(.acquire));
    try std.testing.expect(!worker.drop_success.load(.acquire));
    worker.drop_done.store(false, .release);
    worker.drop_success.store(true, .release);
    try transfers.jobs.append(a, .{ .request_id = 8, .job_id = 42, .tracked_drop = true });
    transfers.lost();
    try std.testing.expect(worker.drop_done.load(.acquire));
    try std.testing.expect(!worker.drop_success.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), transfers.jobs.items.len);
}
