//! One-batch-at-a-time recursive-search workers.
//!
//! A task owns its session lease and either a new directory path or a
//! previously opened cursor. A result owns the cursor continuation, if any.
//! No task or result contains a window or App pointer.
const std = @import("std");
const discovery = @import("io_discovery.zig");
const sessions = @import("search_sessions.zig");
const workers = @import("io_workers.zig");
const Allocator = std.mem.Allocator;
const c = @import("c_gfx");

pub const batch_size: usize = 128;
const BirthTime = struct {
    sec: i64 = 0,
    nsec: i64 = 0,
    valid: bool = false,
};

fn birthTimeFd(fd: c_int) BirthTime {
    if (comptime @hasDecl(c, "struct_statx")) {
        var extended: c.struct_statx = undefined;
        if (c.statx(fd, "", c.AT_EMPTY_PATH | c.AT_SYMLINK_NOFOLLOW, c.STATX_BTIME, &extended) == 0 and
            extended.stx_mask & c.STATX_BTIME != 0)
        {
            return .{
                .sec = @intCast(extended.stx_btime.tv_sec),
                .nsec = @intCast(extended.stx_btime.tv_nsec),
                .valid = true,
            };
        }
    }
    return .{};
}


pub const Task = struct {
    lease: sessions.SessionLease,
    path_allocator: Allocator = std.heap.c_allocator,
    path: ?[:0]u8 = null,
    cursor: ?*discovery.Cursor = null,
    depth: usize = 0,
    revision: u64 = 0,

    pub fn initPath(
        allocator: Allocator,
        lease: sessions.SessionLease,
        path: []const u8,
        depth: usize,
    ) !Task {
        _ = allocator;
        const owned_path = try std.heap.c_allocator.dupeSentinel(u8, path, 0);
        return .{
            .lease = lease.retain(),
            .path_allocator = std.heap.c_allocator,
            .path = owned_path,
            .depth = depth,
        };
    }

    pub fn stallKey(self: Task) u64 {
        return self.lease.id;
    }

    /// Releases an unsubmitted task.
    pub fn deinit(self: *Task, _: Allocator) void {
        if (self.path) |path| self.path_allocator.free(path);
        if (self.cursor) |cursor| {
            cursor.deinit();
            std.heap.c_allocator.destroy(cursor);
        }
        self.lease.release();
        self.* = undefined;
    }
};

pub const Result = struct {
    allocator: Allocator,
    lease: sessions.SessionLease,
    owns_lease: bool = true,
    batch: discovery.SearchBatch,
    directory_path: ?[:0]u8 = null,
    cursor: ?*discovery.Cursor = null,
    depth: usize = 0,
    revision: u64 = 0,
    directory_device_id: u64 = 0,
    directory_inode_id: u64 = 0,
    directory_ctime_sec: i64 = 0,
    directory_ctime_nsec: i64 = 0,
    directory_birthtime_sec: i64 = 0,
    directory_birthtime_nsec: i64 = 0,
    directory_birthtime_valid: bool = false,
    directory_identity_valid: bool = false,
    complete: bool = false,
    failed: bool = false,
    truncated: bool = false,

    /// Moves the unfinished directory to another task. The caller must
    /// submit the returned task or deinit it if submission is rejected.
    pub fn takeContinuation(self: *Result) !?Task {
        const cursor = self.cursor orelse return null;
        const directory_path = self.directory_path orelse return error.MissingDirectoryPath;
        const path = try std.heap.c_allocator.dupeSentinel(u8, directory_path, 0);
        self.cursor = null;

        const task: Task = .{
            .lease = self.lease,
            .path_allocator = std.heap.c_allocator,
            .path = path,
            .cursor = cursor,
            .depth = self.depth,
            .revision = self.revision,
        };
        self.owns_lease = false;
        return task;
    }

    pub fn deinit(self: *Result) void {
        self.batch.deinit();
        if (self.directory_path) |path| {
            self.allocator.free(path);
        }
        if (self.cursor) |cursor| {
            cursor.deinit();
            self.allocator.destroy(cursor);
        }
        if (self.owns_lease) self.lease.release();
        self.* = undefined;
    }
};

pub const Pool = struct {
    const Inner = workers.WorkerPool(Task, Result);
    inner: *Inner,

    pub fn init(
        allocator: Allocator,
        target_workers: usize,
        max_workers: usize,
        capacity: usize,
    ) !Pool {
        return .{
            .inner = try Inner.initElastic(
                allocator,
                target_workers,
                max_workers,
                capacity,
                null,
                execute,
                discard,
            ),
        };
    }

    pub fn deinit(self: *Pool) void {
        self.inner.deinit();
        self.* = undefined;
    }

    /// False means the pool is stopping or full. On false, ownership of
    /// task remains with the caller.
    pub fn trySubmit(self: *Pool, task: Task) bool {
        return self.inner.trySubmit(task);
    }

    pub fn tryPopResult(self: *Pool) ?Result {
        return self.inner.tryPopResult();
    }

    pub fn wakeFd(self: *const Pool) std.posix.fd_t {
        return self.inner.wakeFd();
    }

    pub fn drainWake(self: *Pool) u64 {
        return self.inner.drainWake();
    }

    pub fn grow(self: *Pool, stuck_after_ms: i64) usize {
        return self.inner.grow(stuck_after_ms);
    }

    pub fn isIdle(self: *Pool) bool {
        return self.inner.isIdle();
    }

    fn execute(_: ?*anyopaque, task: Task) Result {
        return runTask(task);
    }

    fn discard(_: ?*anyopaque, result: Result) void {
        var owned = result;
        owned.deinit();
    }
};

fn relativeToRoot(root: []const u8, path: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, root, path)) return "";

    if (std.mem.eql(u8, root, "/")) {
        if (!std.mem.startsWith(u8, path, "/")) return null;
        return path[1..];
    }

    if (!std.mem.startsWith(u8, path, root)) return null;
    if (path.len <= root.len or path[root.len] != '/') return null;
    return path[root.len + 1 ..];
}

fn runTask(input: Task) Result {
    var task = input;
    const allocator = std.heap.c_allocator;

    var result: Result = .{
        .allocator = allocator,
        .lease = task.lease,
        .directory_path = task.path,
        .depth = task.depth,
        .revision = task.revision,
        .batch = .{ .allocator = allocator },
    };
    task.lease = undefined;
    task.path = null;

    defer {
        if (task.cursor) |cursor| {
            cursor.deinit();
            allocator.destroy(cursor);
        }
        task.cursor = null;
    }

    if (result.lease.isCancelled()) {
        result.complete = true;
        return result;
    }

    if (task.cursor) |cursor| {
        result.cursor = cursor;
        task.cursor = null;
    } else {
        const path = result.directory_path orelse {
            result.failed = true;
            result.complete = true;
            return result;
        };
        const cursor = allocator.create(discovery.Cursor) catch {
            result.failed = true;
            result.complete = true;
            return result;
        };
        const root_path = result.lease.rootPath() orelse {
            allocator.destroy(cursor);
            result.failed = true;
            result.complete = true;
            return result;
        };
        const relative_path = relativeToRoot(root_path, path) orelse {
            allocator.destroy(cursor);
            result.failed = true;
            result.complete = true;
            return result;
        };

        // Open the selected root without following symlinks in any ancestor
        // component. The first worker pins its device/inode and available
        // birth-time incarnation in the generation lease; every later task
        // verifies that same root before resolving a descendant beneath it.
        var root_cursor = discovery.Cursor.openRelativeCancellable(
            "/",
            root_path[1..],
            result.lease.cancellationFlag(),
        ) catch |err| {
            allocator.destroy(cursor);
            if (err == error.Cancelled) {
                result.complete = true;
            } else {
                result.failed = true;
                result.complete = true;
            }
            return result;
        };
        if (result.lease.isCancelled()) {
            root_cursor.deinit();
            allocator.destroy(cursor);
            result.complete = true;
            return result;
        }
        var root_stat: c.struct_stat = undefined;
        if (c.fstat(root_cursor.fd, &root_stat) != 0) {
            root_cursor.deinit();
            allocator.destroy(cursor);
            result.failed = true;
            result.complete = true;
            return result;
        }
        const root_birthtime = birthTimeFd(root_cursor.fd);
        if (!result.lease.setOrCheckRootIdentity(
            @intCast(root_stat.st_dev),
            @intCast(root_stat.st_ino),
            root_birthtime.sec,
            root_birthtime.nsec,
            root_birthtime.valid,
        )) {
            root_cursor.deinit();
            allocator.destroy(cursor);
            result.failed = true;
            result.complete = true;
            return result;
        }

        result.lease.updateRootChangeTime(
            @intCast(root_stat.st_ctim.tv_sec),
            @intCast(root_stat.st_ctim.tv_nsec),
        );

        if (relative_path.len == 0) {
            cursor.* = root_cursor;
        } else {
            cursor.* = discovery.Cursor.openRelativeAtCancellable(
                root_cursor.fd,
                relative_path,
                result.lease.cancellationFlag(),
            ) catch |err| {
                root_cursor.deinit();
                allocator.destroy(cursor);
                if (err == error.Cancelled) {
                    result.complete = true;
                } else {
                    result.failed = true;
                    result.complete = true;
                }
                return result;
            };
            root_cursor.deinit();
        }
        result.cursor = cursor;
    }

    if (result.lease.isCancelled()) {
        result.complete = true;
        return result;
    }

    var directory_stat: c.struct_stat = undefined;
    if (c.fstat(result.cursor.?.fd, &directory_stat) != 0) {
        result.cursor.?.deinit();
        allocator.destroy(result.cursor.?);
        result.cursor = null;
        result.failed = true;
        result.complete = true;
        return result;
    }
    result.directory_device_id = @intCast(directory_stat.st_dev);
    result.directory_inode_id = @intCast(directory_stat.st_ino);
    result.directory_ctime_sec = @intCast(directory_stat.st_ctim.tv_sec);
    result.directory_ctime_nsec = @intCast(directory_stat.st_ctim.tv_nsec);
    const directory_birthtime = birthTimeFd(result.cursor.?.fd);
    result.directory_birthtime_sec = directory_birthtime.sec;
    result.directory_birthtime_nsec = directory_birthtime.nsec;
    result.directory_birthtime_valid = directory_birthtime.valid;
    result.directory_identity_valid = true;

    result.batch = result.cursor.?.nextSearchBatch(
        allocator,
        batch_size,
        result.lease.cancellationFlag(),
    ) catch {
        result.cursor.?.deinit();
        allocator.destroy(result.cursor.?);
        result.cursor = null;
        result.failed = true;
        result.complete = true;
        return result;
    };

    if (result.lease.isCancelled()) {
        result.batch.deinit();
        result.batch = .{ .allocator = allocator };
        result.complete = true;
        return result;
    }

    if (result.batch.complete) {
        result.cursor.?.deinit();
        allocator.destroy(result.cursor.?);
        result.cursor = null;
        result.complete = true;
    }

    return result;
}

test "search worker returns a bounded directory batch and continuation" {
    const allocator = std.testing.allocator;
    var temp: [256]u8 = undefined;
    const template = "/tmp/rediwm_search_worker_XXXXXX\x00";
    @memcpy(temp[0..template.len], template);
    const root = std.mem.span(c.mkdtemp(@ptrCast(&temp)) orelse
        return error.MkdtempFailed);
    defer _ = c.rmdir(root);

    for (0..batch_size + 1) |i| {
        const path = try std.fmt.allocPrintSentinel(
            allocator,
            "{s}/file-{d}",
            .{ root, i },
            0,
        );
        defer allocator.free(path);
        const fd = c.open(
            path,
            c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC,
            @as(c_uint, 0o600),
        );
        if (fd < 0) return error.FileCreateFailed;
        _ = c.close(fd);
    }

    // Clean up the generated files independently of directory iteration
    // order.
    defer {
        if (c.opendir(root)) |dir| {
            defer _ = c.closedir(dir);
            while (c.readdir(dir)) |entry| {
                const name: [*:0]const u8 = @ptrCast(&entry.*.d_name);
                const span = std.mem.span(name);
                if (std.mem.eql(u8, span, ".") or std.mem.eql(u8, span, ".."))
                    continue;
                const path = std.fmt.allocPrintSentinel(
                    allocator,
                    "{s}/{s}",
                    .{ root, span },
                    0,
                ) catch continue;
                defer allocator.free(path);
                _ = c.unlink(path);
            }
        }
    }

    var service = sessions.Service.init(allocator);
    defer service.deinit();
    const id = try service.createSession();
    var lease = try service.begin(id);
    defer lease.release();

    try lease.setRootPath(root);
    var task = try Task.initPath(allocator, lease, root, 7);
    task.revision = 42;
    var result = runTask(task);
    task = undefined;
    defer result.deinit();

    try std.testing.expect(!result.failed);
    try std.testing.expect(!result.complete);
    try std.testing.expectEqual(batch_size, result.batch.entries.items.len);
    try std.testing.expect(result.cursor != null);

    // The cursor and lease move to the next task without reopening the root.
    var continuation = (try result.takeContinuation()) orelse return error.MissingContinuation;
    defer continuation.deinit(allocator);
    try std.testing.expect(continuation.cursor != null);
    try std.testing.expectEqual(lease.generation, continuation.lease.generation);
    try std.testing.expectEqual(@as(usize, 7), continuation.depth);
    try std.testing.expectEqual(@as(u64, 42), continuation.revision);
}

test "search worker rejects a replaced search root" {
    const c_api = @import("c_gfx");
    const allocator = std.testing.allocator;

    var temp: [256]u8 = undefined;
    const template = "/tmp/rediwm_search_root_identity_XXXXXX\x00";
    @memcpy(temp[0..template.len], template);
    const base = std.mem.span(c_api.mkdtemp(@ptrCast(&temp)) orelse
        return error.MkdtempFailed);

    const root = try std.fmt.allocPrintSentinel(
        allocator,
        "{s}/root",
        .{base},
        0,
    );
    defer allocator.free(root);
    const moved = try std.fmt.allocPrintSentinel(
        allocator,
        "{s}/moved",
        .{base},
        0,
    );
    defer allocator.free(moved);

    try std.testing.expectEqual(@as(c_int, 0), c_api.mkdir(root, 0o700));
    defer {
        _ = c_api.rmdir(root);
        _ = c_api.rmdir(moved);
        _ = c_api.rmdir(base);
    }

    var service = sessions.Service.init(allocator);
    defer service.deinit();
    const id = try service.createSession();
    var lease = try service.begin(id);
    defer lease.release();
    try lease.setRootPath(root);

    var first_task = try Task.initPath(allocator, lease, root, 0);
    var first_result = runTask(first_task);
    first_task = undefined;
    defer first_result.deinit();
    try std.testing.expect(!first_result.failed);
    try std.testing.expect(first_result.complete);

    // Replace the selected root at the same pathname. A later directory
    // task must not silently switch to the replacement tree.
    try std.testing.expectEqual(@as(c_int, 0), c_api.rename(root, moved));
    try std.testing.expectEqual(@as(c_int, 0), c_api.mkdir(root, 0o700));

    var second_task = try Task.initPath(allocator, lease, root, 0);
    var second_result = runTask(second_task);
    second_task = undefined;
    defer second_result.deinit();

    try std.testing.expect(second_result.failed);
    try std.testing.expect(second_result.complete);
    try std.testing.expectEqual(@as(usize, 0), second_result.batch.entries.items.len);
}

test "cancelled search task does not open its directory" {
    const allocator = std.testing.allocator;
    var service = sessions.Service.init(allocator);
    defer service.deinit();
    const id = try service.createSession();
    var lease = try service.begin(id);
    defer lease.release();

    var task = try Task.initPath(allocator, lease, "/path/that/does/not/exist", 0);
    service.cancel(id);

    var result = runTask(task);
    task = undefined;
    defer result.deinit();

    try std.testing.expect(result.complete);
    try std.testing.expect(!result.failed);
    try std.testing.expectEqual(@as(usize, 0), result.batch.entries.items.len);
}

test "search worker rejects a symlink in an ancestor path component" {
    const allocator = std.testing.allocator;

    var temp: [256]u8 = undefined;
    const template = "/tmp/rediwm_search_symlink_XXXXXX\x00";
    @memcpy(temp[0..template.len], template);
    const base = std.mem.span(c.mkdtemp(@ptrCast(&temp)) orelse
        return error.MkdtempFailed);

    const real_parent = try std.fmt.allocPrintSentinel(
        allocator,
        "{s}/real-parent",
        .{base},
        0,
    );
    defer allocator.free(real_parent);

    const real_child = try std.fmt.allocPrintSentinel(
        allocator,
        "{s}/child",
        .{real_parent},
        0,
    );
    defer allocator.free(real_child);

    const linked_parent = try std.fmt.allocPrintSentinel(
        allocator,
        "{s}/linked-parent",
        .{base},
        0,
    );
    defer allocator.free(linked_parent);

    const search_path = try std.fmt.allocPrintSentinel(
        allocator,
        "{s}/child",
        .{linked_parent},
        0,
    );
    defer allocator.free(search_path);

    try std.testing.expectEqual(@as(c_int, 0), c.mkdir(real_parent, 0o700));
    try std.testing.expectEqual(@as(c_int, 0), c.mkdir(real_child, 0o700));
    try std.testing.expectEqual(
        @as(c_int, 0),
        c.symlink(real_parent, linked_parent),
    );

    defer {
        _ = c.unlink(linked_parent);
        _ = c.rmdir(real_child);
        _ = c.rmdir(real_parent);
        _ = c.rmdir(base);
    }

    var service = sessions.Service.init(allocator);
    defer service.deinit();
    const id = try service.createSession();
    var lease = try service.begin(id);
    defer lease.release();

    try lease.setRootPath(search_path);
    var task = try Task.initPath(allocator, lease, search_path, 1);
    var result = runTask(task);
    task = undefined;
    defer result.deinit();

    try std.testing.expect(result.complete);
    try std.testing.expect(result.failed);
    try std.testing.expectEqual(@as(usize, 0), result.batch.entries.items.len);
    try std.testing.expect(result.cursor == null);
}
