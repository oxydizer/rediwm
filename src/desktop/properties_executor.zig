//! Bounded, independently owned Desktop Properties request executor.
//! The host owns presentation and tags; this thread owns accepted requests.
const std = @import("std");
const c = @import("c_gfx");
const requests = @import("../files/io_requests.zig");
const reaping = @import("../files/reaper.zig");
const a = std.heap.c_allocator;

pub const Completion = struct {
    tag: u64,
    reply: ?*requests.Reply,

    pub fn deinit(self: Completion) void {
        if (self.reply) |reply| reply.destroy();
    }
};

const Pending = struct {
    tag: u64,
    owned: requests.Owned,
};

pub const Executor = struct {
    io: std.Io,
    reaper: *reaping.Reaper,
    wake: c_int,
    mutex: c.pthread_mutex_t = undefined,
    cond: c.pthread_cond_t = undefined,
    thread: std.Thread = undefined,
    stopping: bool = false,
    running: bool = false,
    // Test-only queue barrier, controlled under mutex.
    paused: bool = false,
    // Models an in-flight request blocked in a non-cancellable operation.
    test_hold_running_until_release: bool = false,
    test_release_running: bool = false,
    test_running_held: bool = false,
    pending: ?Pending = null,
    completed: ?Completion = null,

    /// The io provider and reaper must outlive all retired executors.
    pub fn start(io: std.Io, reaper: *reaping.Reaper) !*Executor {
        try reaper.reserve();
        errdefer reaper.releaseReservation();
        const self = try a.create(Executor);
        errdefer a.destroy(self);
        const wake = c.eventfd(0, c.EFD_CLOEXEC | c.EFD_NONBLOCK);
        if (wake < 0) return error.EventFdFailed;
        errdefer _ = c.close(wake);
        self.* = .{ .io = io, .reaper = reaper, .wake = wake };
        if (c.pthread_mutex_init(&self.mutex, null) != 0) return error.MutexInitFailed;
        errdefer _ = c.pthread_mutex_destroy(&self.mutex);
        if (c.pthread_cond_init(&self.cond, null) != 0) return error.CondInitFailed;
        errdefer _ = c.pthread_cond_destroy(&self.cond);
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }

    /// Hold a request after it has left the queue, until explicitly released.
    /// Retirement must not release this barrier or join the worker on its caller.
    pub fn holdRunningUntilTestRelease(self: *Executor) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        self.test_hold_running_until_release = true;
        _ = c.pthread_mutex_unlock(&self.mutex);
    }

    pub fn releaseRunningForTest(self: *Executor) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        self.test_release_running = true;
        _ = c.pthread_cond_broadcast(&self.cond);
        _ = c.pthread_mutex_unlock(&self.mutex);
    }

    pub fn testWorkerIsHeld(self: *Executor) bool {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        return self.test_running_held;
    }

    /// One outstanding request/completion, plus a replaceable queued read.
    /// A mutation is never replaced. Busy is explicit, not a wait.
    pub fn submit(self: *Executor, tag: u64, request: requests.Request) !void {
        if (request != .properties and request != .change_permissions) return error.UnsupportedRequest;
        if (request == .properties and request.properties.paths.len == 0) return error.EmptySelection;
        if (request == .change_permissions and request.change_permissions.targets.len == 0) return error.EmptySelection;
        var owned = try requests.create(a, request);
        errdefer owned.deinit();
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        if (self.stopping) return error.Stopping;
        if (self.pending) |*old| {
            if (old.owned.request != .properties or request != .properties) return error.Busy;
            old.owned.deinit();
        } else if (request == .change_permissions and (self.running or self.completed != null)) {
            return error.Busy;
        }
        self.pending = .{ .tag = tag, .owned = owned };
        _ = c.pthread_cond_signal(&self.cond);
    }

    pub fn take(self: *Executor) ?Completion {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        const result = self.completed;
        self.completed = null;
        _ = c.pthread_cond_signal(&self.cond);
        return result;
    }

    /// Remove the host event source before calling this. Never joins here.
    pub fn retire(self: *Executor) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        self.stopping = true;
        if (self.pending) |*pending| {
            if (pending.owned.request == .properties) {
                pending.owned.deinit();
                self.pending = null;
            }
        }
        _ = c.pthread_cond_signal(&self.cond);
        _ = c.pthread_mutex_unlock(&self.mutex);
        self.reaper.handReserved(reaping.Item.of(self, finish));
    }

    fn finish(self: *Executor) void {
        self.thread.join();
        if (self.completed) |completion| completion.deinit();
        _ = c.close(self.wake);
        _ = c.pthread_cond_destroy(&self.cond);
        _ = c.pthread_mutex_destroy(&self.mutex);
        a.destroy(self);
    }

    fn run(self: *Executor) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        while (true) {
            if (self.stopping and self.pending == null) break;
            if (self.pending == null or self.completed != null or (self.paused and !self.stopping)) {
                _ = c.pthread_cond_wait(&self.cond, &self.mutex);
                continue;
            }
            var pending = self.pending.?;
            self.pending = null;
            self.running = true;
            const hold_for_test = self.test_hold_running_until_release;
            _ = c.pthread_mutex_unlock(&self.mutex);
            if (hold_for_test) {
                _ = c.pthread_mutex_lock(&self.mutex);
                self.test_running_held = true;
                _ = c.pthread_cond_broadcast(&self.cond);
                while (!self.test_release_running) {
                    _ = c.pthread_cond_wait(&self.cond, &self.mutex);
                }
                _ = c.pthread_mutex_unlock(&self.mutex);
            }
            const reply = requests.execute(a, self.io, pending.tag, &pending.owned.request);
            pending.owned.deinit();
            _ = c.pthread_mutex_lock(&self.mutex);
            self.running = false;
            self.completed = .{ .tag = pending.tag, .reply = reply };
            const one: u64 = 1;
            _ = c.write(self.wake, &one, @sizeOf(u64));
        }
        _ = c.pthread_mutex_unlock(&self.mutex);
    }
};

test "executor rejects unsupported and empty requests" {
    var reaper: reaping.Reaper = undefined;
    try reaper.start();
    defer reaper.deinit();
    const executor = try Executor.start(std.testing.io, &reaper);
    defer executor.retire();
    try std.testing.expectError(error.UnsupportedRequest, executor.submit(1, .{ .toggle_permission = .{ .path = "/", .bit = 0 } }));
    try std.testing.expectError(error.EmptySelection, executor.submit(2, .{ .properties = .{ .paths = &.{} } }));
}

test "permission request owns its duplicated descriptor through dialog teardown" {
    const fd = c.open("/dev/null", c.O_RDONLY | c.O_CLOEXEC);
    if (fd < 0) return error.OpenFailed;
    var original_open = true;
    defer if (original_open) {
        _ = c.close(fd);
    };

    const target = @import("../files/properties.zig").PermissionTarget{
        .path = "/dev/null",
        .identity = null,
    };
    var owned = try requests.create(a, .{ .change_permissions = .{
        .targets = &.{target},
        .bit = 0,
        .enabled = true,
        .fd = fd,
    } });
    const duplicate = owned.request.change_permissions.fd orelse return error.MissingOwnedFd;

    // Closing the dialog closes its pinned descriptor. The accepted request
    // must retain its independent duplicate until the worker finishes.
    _ = c.close(fd);
    original_open = false;
    try std.testing.expect(c.fcntl(duplicate, c.F_GETFD, @as(c_int, 0)) >= 0);

    owned.deinit();
    try std.testing.expectEqual(@as(c_int, -1), c.fcntl(duplicate, c.F_GETFD, @as(c_int, 0)));
}

test "executor returns tagged metadata and retires" {
    var reaper: reaping.Reaper = undefined;
    try reaper.start();
    defer reaper.deinit();
    const executor = try Executor.start(std.testing.io, &reaper);
    defer executor.retire();
    try executor.submit(42, .{ .properties = .{ .paths = &.{"/"} } });
    var pollfd: c.struct_pollfd = .{ .fd = executor.wake, .events = c.POLLIN, .revents = 0 };
    try std.testing.expectEqual(@as(c_int, 1), c.poll(&pollfd, 1, 5000));
    const completion = executor.take() orelse return error.MissingCompletion;
    defer completion.deinit();
    try std.testing.expectEqual(@as(u64, 42), completion.tag);
    const reply = completion.reply orelse return error.MissingReply;
    try std.testing.expect((try reply.data.properties).isDirectory());
}

fn waitCompletion(executor: *Executor) !Completion {
    var pollfd: c.struct_pollfd = .{ .fd = executor.wake, .events = c.POLLIN, .revents = 0 };
    if (c.poll(&pollfd, 1, 5000) != 1) return error.CompletionTimeout;
    var count: u64 = 0;
    if (c.read(executor.wake, &count, @sizeOf(u64)) != @sizeOf(u64)) return error.WakeReadFailed;
    return executor.take() orelse error.MissingCompletion;
}

fn pause(executor: *Executor, value: bool) void {
    _ = c.pthread_mutex_lock(&executor.mutex);
    executor.paused = value;
    _ = c.pthread_cond_signal(&executor.cond);
    _ = c.pthread_mutex_unlock(&executor.mutex);
}

test "queued metadata is superseded and owns its path" {
    var reaper: reaping.Reaper = undefined;
    try reaper.start();
    defer reaper.deinit();
    const executor = try Executor.start(std.testing.io, &reaper);
    defer executor.retire();
    pause(executor, true);
    try executor.submit(1, .{ .properties = .{ .paths = &.{"/nonexistent"} } });
    var path = [_]u8{'/'};
    try executor.submit(2, .{ .properties = .{ .paths = &.{&path} } });
    path[0] = 'x';
    pause(executor, false);
    const completion = try waitCompletion(executor);
    defer completion.deinit();
    try std.testing.expectEqual(@as(u64, 2), completion.tag);
    try std.testing.expect((try completion.reply.?.data.properties).isDirectory());
}

test "completion backpressure rejects mutation and retains newest queued read" {
    var reaper: reaping.Reaper = undefined;
    try reaper.start();
    defer reaper.deinit();
    const executor = try Executor.start(std.testing.io, &reaper);
    defer executor.retire();
    try executor.submit(1, .{ .properties = .{ .paths = &.{"/"} } });
    var pollfd: c.struct_pollfd = .{ .fd = executor.wake, .events = c.POLLIN, .revents = 0 };
    try std.testing.expectEqual(@as(c_int, 1), c.poll(&pollfd, 1, 5000));
    const target = @import("../files/properties.zig").PermissionTarget{ .path = "/", .identity = null };
    try std.testing.expectError(error.Busy, executor.submit(2, .{ .change_permissions = .{ .targets = &.{target}, .bit = 0, .enabled = true } }));
    try executor.submit(3, .{ .properties = .{ .paths = &.{"/"} } });
    try executor.submit(4, .{ .properties = .{ .paths = &.{"/"} } });
    const first = try waitCompletion(executor);
    defer first.deinit();
    try std.testing.expectEqual(@as(u64, 1), first.tag);
    const last = try waitCompletion(executor);
    defer last.deinit();
    try std.testing.expectEqual(@as(u64, 4), last.tag);
}

test "accepted permission survives dialog close and path replacement" {
    // A paused executor models the time between acceptance and execution.
    // The request must pin the old inode even after its original dialog
    // closes and the pathname begins referring to a replacement.
    const properties = @import("../files/properties.zig");
    var storage = "/tmp/rediwm_properties_XXXXXX".*;
    const root_ptr = c.mkdtemp(&storage) orelse return error.MkdtempFailed;
    const root = std.mem.span(@as([*:0]const u8, @ptrCast(root_ptr)));
    defer _ = c.rmdir(root.ptr);

    const original = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/original", .{root}, 0);
    defer std.testing.allocator.free(original);
    const moved = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/moved", .{root}, 0);
    defer std.testing.allocator.free(moved);

    defer _ = c.unlink(original);
    defer _ = c.unlink(moved);
    const original_fd = c.open(original, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC, @as(c_uint, 0o600));
    if (original_fd < 0) return error.OpenFailed;
    _ = c.close(original_fd);
    try std.testing.expectEqual(@as(c_int, 0), c.chmod(original, 0o600));
    var dialog = try properties.State.init(std.testing.allocator, original, null);
    var dialog_closed = false;
    defer if (!dialog_closed) dialog.deinit();

    var reaper: reaping.Reaper = undefined;
    try reaper.start();
    defer reaper.deinit();
    const executor = try Executor.start(std.testing.io, &reaper);
    defer executor.retire();
    pause(executor, true);

    const target = dialog.singleTarget();
    try executor.submit(73, .{ .change_permissions = .{
        .targets = &.{target},
        .bit = 2,
        .enabled = true,
        .fd = dialog.fd,
    } });

    // This is the lifetime boundary: the source fd and snapshot are gone,
    // but the accepted request still owns its duplicated fd and identity.
    dialog.deinit();
    dialog_closed = true;
    try std.testing.expectEqual(@as(c_int, 0), c.rename(original, moved));
    const replacement_fd = c.open(original, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC, @as(c_uint, 0o600));
    if (replacement_fd < 0) return error.OpenFailed;
    _ = c.close(replacement_fd);
    try std.testing.expectEqual(@as(c_int, 0), c.chmod(original, 0o600));

    pause(executor, false);
    const completion = try waitCompletion(executor);
    defer completion.deinit();
    try std.testing.expectEqual(@as(u64, 73), completion.tag);
    const reply = completion.reply orelse return error.MissingReply;
    const results = try reply.data.permissions;
    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expect(results[0].failure == null);
    try std.testing.expect(results[0].changed);

    var old_stat: c.struct_stat = undefined;
    var new_stat: c.struct_stat = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.lstat(moved, &old_stat));
    try std.testing.expectEqual(@as(c_int, 0), c.lstat(original, &new_stat));
    try std.testing.expect(old_stat.st_ino != new_stat.st_ino or old_stat.st_dev != new_stat.st_dev);
    try std.testing.expectEqual(@as(c.mode_t, 0o700), old_stat.st_mode & 0o7777);
    try std.testing.expectEqual(@as(c.mode_t, 0o600), new_stat.st_mode & 0o7777);
}

test "queued permission is not superseded by metadata" {
    var reaper: reaping.Reaper = undefined;
    try reaper.start();
    defer reaper.deinit();
    const executor = try Executor.start(std.testing.io, &reaper);
    defer executor.retire();
    pause(executor, true);
    const target = @import("../files/properties.zig").PermissionTarget{ .path = "/", .identity = null };
    try executor.submit(1, .{ .change_permissions = .{ .targets = &.{target}, .bit = 0, .enabled = true } });
    try std.testing.expectError(error.Busy, executor.submit(2, .{ .properties = .{ .paths = &.{"/"} } }));
    pause(executor, false);
    const completion = try waitCompletion(executor);
    defer completion.deinit();
    try std.testing.expectEqual(@as(u64, 1), completion.tag);
    const results = try completion.reply.?.data.permissions;
    try std.testing.expectEqual(error.StatFailed, results[0].failure.?);
}

test "retirement discards queued metadata and drains accepted permission" {
    var reaper: reaping.Reaper = undefined;
    try reaper.start();
    var reaper_stopped = false;
    errdefer if (!reaper_stopped) reaper.deinit();
    const reader = try Executor.start(std.testing.io, &reaper);
    pause(reader, true);
    reader.submit(1, .{ .properties = .{ .paths = &.{"/"} } }) catch |err| {
        reader.retire();
        return err;
    };
    reader.retire();
    const writer = try Executor.start(std.testing.io, &reaper);
    pause(writer, true);
    const target = @import("../files/properties.zig").PermissionTarget{ .path = "/", .identity = null };
    writer.submit(2, .{ .change_permissions = .{ .targets = &.{target}, .bit = 0, .enabled = true } }) catch |err| {
        writer.retire();
        return err;
    };
    writer.retire();

    // Reaper FIFO gives us a completion barrier: reaching this marker proves
    // both retired executors (including the accepted permission job) finished.
    var drained = false;
    reaper.hand(reaping.Item.of(&drained, struct {
        fn mark(value: *bool) void {
            value.* = true;
        }
    }.mark));
    reaper.deinit();
    reaper_stopped = true;
    try std.testing.expect(drained);
}
