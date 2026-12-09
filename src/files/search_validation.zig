//! Bounded asynchronous validation for uncertain live-search namespace paths.
const std = @import("std");
const discovery = @import("io_discovery.zig");
const sessions = @import("search_sessions.zig");
const workers = @import("io_workers.zig");
const c = @import("c_gfx");
const io_thread_guard = @import("io_thread_guard.zig");
const Allocator = std.mem.Allocator;

pub const max_validation_path_bytes: usize = 4096;

pub const Identity = struct {
    device: u64,
    inode: u64,
    ctime_sec: i64,
    ctime_nsec: i64,
    birthtime_sec: i64 = 0,
    birthtime_nsec: i64 = 0,
    birthtime_valid: bool = false,

    pub fn eql(self: Identity, other: Identity) bool {
        if (self.device != other.device or self.inode != other.inode) return false;
        if (self.birthtime_valid != other.birthtime_valid) return false;
        if (self.birthtime_valid) {
            return self.birthtime_sec == other.birthtime_sec and
                self.birthtime_nsec == other.birthtime_nsec;
        }
        return self.ctime_sec == other.ctime_sec and self.ctime_nsec == other.ctime_nsec;
    }
};

pub const Failure = struct {
    errno: c_int,
};

pub const NamespaceEvidence = struct {
    root: Identity,
    parent: ?Identity = null,
};

pub const Observation = struct {
    identity: Identity,
    size: u64,
    mode: u32,
    mtime_sec: i64,
    mtime_nsec: i64,
    parent: Identity,
    parent_changed: bool,
    target_changed: bool = false,
};

pub const ReplacementScope = enum { root, parent, entry };

pub const Replacement = struct {
    scope: ReplacementScope,
    observed: ?Identity = null,
    observation: ?Observation = null,
};

pub const Outcome = union(enum) {
    absent: NamespaceEvidence,
    present: Observation,
    replaced: Replacement,
    inaccessible: Failure,
    transient_failure: Failure,
    cancelled: void,
    superseded: void,
};

pub const Task = struct {
    lease: sessions.SessionLease,
    path: ?[:0]u8 = null,
    parent_path: ?[:0]u8 = null,
    expected: Identity,
    expected_parent: Identity,
    expected_is_directory: bool,
    expected_parent_ctime_sec: i64,
    expected_parent_ctime_nsec: i64,
    parent_revision: u64,
    target_revision: ?u64,
    mutation_revision: u64 = 0,
    attempt_id: u64 = 0,

    pub fn init(
        lease: sessions.SessionLease,
        path: []const u8,
        expected: Identity,
        expected_parent: Identity,
        expected_is_directory: bool,
        parent_ctime_sec: i64,
        parent_ctime_nsec: i64,
        parent_revision: u64,
        target_revision: ?u64,
    ) !Task {
        if (path.len == 0 or path[0] != '/') return error.InvalidValidationPath;
        if (path.len > max_validation_path_bytes) return error.ValidationPathTooLong;
        const separator = std.mem.lastIndexOfScalar(u8, path, '/') orelse return error.InvalidValidationPath;
        const parent = if (separator == 0) "/" else path[0..separator];
        const owned_path = try std.heap.c_allocator.dupeSentinel(u8, path, 0);
        errdefer std.heap.c_allocator.free(owned_path);
        const owned_parent = try std.heap.c_allocator.dupeSentinel(u8, parent, 0);
        return .{
            .lease = lease.retain(),
            .path = owned_path,
            .parent_path = owned_parent,
            .expected = expected,
            .expected_parent = expected_parent,
            .expected_is_directory = expected_is_directory,
            .expected_parent_ctime_sec = parent_ctime_sec,
            .expected_parent_ctime_nsec = parent_ctime_nsec,
            .parent_revision = parent_revision,
            .target_revision = target_revision,
        };
    }

    pub fn stallKey(self: Task) u64 {
        return self.lease.id;
    }

    pub fn deinit(self: *Task, _: Allocator) void {
        if (self.path) |path| std.heap.c_allocator.free(path);
        if (self.parent_path) |path| std.heap.c_allocator.free(path);
        self.lease.release();
        self.* = undefined;
    }
};

/// Transfer an admitted, unsubmitted task into its terminal result.
pub fn retirePending(task: Task, outcome: enum { cancelled, superseded }) Result {
    return .{
        .lease = task.lease,
        .path = task.path orelse unreachable,
        .parent_path = task.parent_path orelse unreachable,
        .parent_revision = task.parent_revision,
        .target_revision = task.target_revision,
        .mutation_revision = task.mutation_revision,
        .attempt_id = task.attempt_id,
        .expected = task.expected,
        .expected_parent = task.expected_parent,
        .expected_is_directory = task.expected_is_directory,
        .outcome = switch (outcome) {
            .cancelled => .cancelled,
            .superseded => .superseded,
        },
    };
}

pub const Result = struct {
    lease: sessions.SessionLease,
    path: [:0]u8,
    parent_path: [:0]u8,
    parent_revision: u64,
    target_revision: ?u64,
    mutation_revision: u64 = 0,
    attempt_id: u64 = 0,
    expected: Identity,
    expected_parent: Identity,
    expected_is_directory: bool,
    outcome: Outcome,

    pub fn deinit(self: *Result) void {
        std.heap.c_allocator.free(self.path);
        std.heap.c_allocator.free(self.parent_path);
        self.lease.release();
        self.* = undefined;
    }
};

pub const Pool = struct {
    const Inner = workers.WorkerPool(Task, Result);
    inner: *Inner,

    pub fn init(allocator: Allocator, target_workers: usize, max_workers: usize, capacity: usize) !Pool {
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

    /// False leaves task ownership with the caller.
    pub fn trySubmit(self: *Pool, task: Task) bool {
        return self.inner.trySubmit(task);
    }

    pub fn tryPopResult(self: *Pool) ?Result {
        return self.inner.tryPopResult();
    }

    pub fn wakeFd(self: *const Pool) std.posix.fd_t {
        return self.inner.wakeFd();
    }

    pub fn drainWake(self: *const Pool) u64 {
        return self.inner.drainWake();
    }

    pub fn grow(self: *Pool, stuck_after_ms: i64) usize {
        return self.inner.grow(stuck_after_ms);
    }

    pub fn isIdle(self: *const Pool) bool {
        return self.inner.isIdle();
    }

    fn execute(_: ?*anyopaque, task: Task) Result {
        return validate(task);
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

fn birthTimeAt(dir_fd: c_int, name: [*:0]const u8) BirthTime {
    if (comptime @hasDecl(c, "struct_statx")) {
        var extended: c.struct_statx = undefined;
        if (c.statx(dir_fd, name, c.AT_SYMLINK_NOFOLLOW, c.STATX_BTIME, &extended) == 0 and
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

fn identityFromStat(stat: c.struct_stat, birthtime: BirthTime) Identity {
    return .{
        .device = @intCast(stat.st_dev),
        .inode = @intCast(stat.st_ino),
        .ctime_sec = @intCast(stat.st_ctim.tv_sec),
        .ctime_nsec = @intCast(stat.st_ctim.tv_nsec),
        .birthtime_sec = birthtime.sec,
        .birthtime_nsec = birthtime.nsec,
        .birthtime_valid = birthtime.valid,
    };
}

fn sameDirectoryIncarnation(current: Identity, expected: Identity) bool {
    if (current.device != expected.device or current.inode != expected.inode) return false;
    if (current.birthtime_valid != expected.birthtime_valid) return false;
    if (current.birthtime_valid) {
        return current.birthtime_sec == expected.birthtime_sec and
            current.birthtime_nsec == expected.birthtime_nsec;
    }
    return true;
}

fn classifyFailure(errno: c_int) Outcome {
    if (errno == c.EACCES or errno == c.EPERM) return .{ .inaccessible = .{ .errno = errno } };
    return .{ .transient_failure = .{ .errno = errno } };
}

fn validate(input: Task) Result {
    var task = input;
    const path = task.path orelse unreachable;
    const parent_path = task.parent_path orelse unreachable;
    var result: Result = .{
        .lease = task.lease,
        .path = path,
        .parent_path = parent_path,
        .parent_revision = task.parent_revision,
        .target_revision = task.target_revision,
        .mutation_revision = task.mutation_revision,
        .attempt_id = task.attempt_id,
        .expected = task.expected,
        .expected_parent = task.expected_parent,
        .expected_is_directory = task.expected_is_directory,
        .outcome = .cancelled,
    };
    task.lease = undefined;
    task.path = null;
    task.parent_path = null;

    io_thread_guard.blocking("search_validation.validate");
    if (result.lease.isCancelled()) return result;

    const root_path = result.lease.rootPath() orelse {
        result.outcome = .{ .transient_failure = .{ .errno = c.EINVAL } };
        return result;
    };
    var root_cursor = discovery.Cursor.openRelativeCancellable(
        "/",
        root_path[1..],
        result.lease.cancellationFlag(),
    ) catch |err| {
        if (err == error.Cancelled) {
            result.outcome = .cancelled;
        } else if (err == error.OutOfMemory) {
            result.outcome = .{ .transient_failure = .{ .errno = c.ENOMEM } };
        } else if (err == error.InvalidRelativePath) {
            result.outcome = .{ .transient_failure = .{ .errno = c.EINVAL } };
        } else {
            const errno = std.c._errno().*;
            result.outcome = if (errno == c.ENOENT or errno == c.ENOTDIR)
                .{ .replaced = .{ .scope = .root } }
            else
                classifyFailure(errno);
        }
        return result;
    };
    defer root_cursor.deinit();
    if (result.lease.isCancelled()) return result;

    var root_stat: c.struct_stat = undefined;
    if (c.fstat(root_cursor.fd, &root_stat) != 0) {
        result.outcome = classifyFailure(std.c._errno().*);
        return result;
    }
    const root_identity = identityFromStat(root_stat, birthTimeFd(root_cursor.fd));
    if (!result.lease.setOrCheckRootIdentity(
        root_identity.device,
        root_identity.inode,
        root_identity.birthtime_sec,
        root_identity.birthtime_nsec,
        root_identity.birthtime_valid,
    )) {
        result.outcome = .{ .replaced = .{ .scope = .root, .observed = root_identity } };
        return result;
    }
    result.lease.updateRootChangeTime(
        root_identity.ctime_sec,
        root_identity.ctime_nsec,
    );

    const relative = relativeToRoot(root_path, result.path) orelse {
        result.outcome = .{ .replaced = .{ .scope = .root, .observed = root_identity } };
        return result;
    };
    if (relative.len == 0) {
        const expected_root = task.expected;
        result.outcome = if (root_identity.device == expected_root.device and root_identity.inode == expected_root.inode)
            .{ .present = .{
                .identity = root_identity,
                .size = @intCast(@max(root_stat.st_size, 0)),
                .mode = @intCast(root_stat.st_mode),
                .mtime_sec = @intCast(root_stat.st_mtim.tv_sec),
                .mtime_nsec = @intCast(root_stat.st_mtim.tv_nsec),
                .parent = root_identity,
                .parent_changed = false,
                .target_changed = root_identity.ctime_sec != expected_root.ctime_sec or root_identity.ctime_nsec != expected_root.ctime_nsec,
            } }
        else
            .{ .replaced = .{ .scope = .root, .observed = root_identity } };
        return result;
    }

    const separator = std.mem.lastIndexOfScalar(u8, relative, '/');
    const parent_relative = if (separator) |index| relative[0..index] else "";
    const basename = if (separator) |index| relative[index + 1 ..] else relative;
    if (basename.len == 0 or std.mem.eql(u8, basename, ".") or std.mem.eql(u8, basename, "..")) {
        result.outcome = .{ .transient_failure = .{ .errno = c.EINVAL } };
        return result;
    }

    var parent_cursor = discovery.Cursor.openRelativeAtCancellable(
        root_cursor.fd,
        parent_relative,
        result.lease.cancellationFlag(),
    ) catch |err| {
        if (err == error.Cancelled) {
            result.outcome = .cancelled;
        } else if (err == error.OutOfMemory) {
            result.outcome = .{ .transient_failure = .{ .errno = c.ENOMEM } };
        } else if (err == error.InvalidRelativePath) {
            result.outcome = .{ .transient_failure = .{ .errno = c.EINVAL } };
        } else {
            const errno = std.c._errno().*;
            if (errno == c.ENOENT) {
                result.outcome = .{ .absent = .{ .root = root_identity } };
            } else if (errno == c.ENOTDIR) {
                result.outcome = .{ .replaced = .{ .scope = .parent } };
            } else {
                result.outcome = classifyFailure(errno);
            }
        }
        return result;
    };
    defer parent_cursor.deinit();
    if (result.lease.isCancelled()) return result;

    var parent_stat: c.struct_stat = undefined;
    if (c.fstat(parent_cursor.fd, &parent_stat) != 0) {
        result.outcome = classifyFailure(std.c._errno().*);
        return result;
    }
    if (result.lease.isCancelled()) return result;
    const parent_identity = identityFromStat(parent_stat, birthTimeFd(parent_cursor.fd));
    if (!sameDirectoryIncarnation(parent_identity, task.expected_parent)) {
        result.outcome = .{ .replaced = .{ .scope = .parent, .observed = parent_identity } };
        return result;
    }

    const basename_z = std.heap.c_allocator.dupeSentinel(u8, basename, 0) catch {
        result.outcome = .{ .transient_failure = .{ .errno = c.ENOMEM } };
        return result;
    };
    defer std.heap.c_allocator.free(basename_z);

    const target_stat = discovery.inspectStatAt(parent_cursor.fd, basename_z) orelse {
        const errno = std.c._errno().*;
        if (errno == c.ENOENT) {
            result.outcome = .{ .absent = .{ .root = root_identity, .parent = parent_identity } };
        } else if (errno == c.ENOTDIR) {
            result.outcome = .{ .replaced = .{ .scope = .parent, .observed = parent_identity } };
        } else {
            result.outcome = classifyFailure(errno);
        }
        return result;
    };
    if (result.lease.isCancelled()) return result;

    const target_identity: Identity = .{
        .device = target_stat.device_id,
        .inode = target_stat.inode_id,
        .ctime_sec = target_stat.ctime_sec,
        .ctime_nsec = target_stat.ctime_nsec,
        .birthtime_sec = target_stat.birthtime_sec,
        .birthtime_nsec = target_stat.birthtime_nsec,
        .birthtime_valid = target_stat.birthtime_valid,
    };
    const target_is_directory = (target_stat.mode & c.S_IFMT) == c.S_IFDIR;
    // Birth time is the preferred incarnation discriminator because ctime
    // changes during ordinary writes and directory-content updates. On
    // filesystems without birth-time support, Identity.eql() falls back to
    // ctime and conservatively classifies such changes as replacements.
    const same_object = target_identity.eql(task.expected) and
        target_is_directory == task.expected_is_directory;
    const observation: Observation = .{
        .identity = target_identity,
        .size = target_stat.size,
        .mode = target_stat.mode,
        .mtime_sec = target_stat.mtime_sec,
        .mtime_nsec = target_stat.mtime_nsec,
        .parent = parent_identity,
        .parent_changed = parent_stat.st_ctim.tv_sec != task.expected_parent_ctime_sec or
            parent_stat.st_ctim.tv_nsec != task.expected_parent_ctime_nsec,
        .target_changed = target_stat.ctime_sec != task.expected.ctime_sec or
            target_stat.ctime_nsec != task.expected.ctime_nsec,
    };
    result.outcome = if (same_object)
        .{ .present = observation }
    else
        .{ .replaced = .{ .scope = .entry, .observed = target_identity, .observation = observation } };
    return result;
}

test "validation path matching respects component boundaries" {
    try std.testing.expectEqualStrings("child/file", relativeToRoot("/root", "/root/child/file").?);
    try std.testing.expect(relativeToRoot("/root", "/rooted/file") == null);
    try std.testing.expectEqualStrings("child", relativeToRoot("/", "/child").?);
}


test "validation distinguishes present entries from verified absence" {
    const allocator = std.testing.allocator;
    var buffer: [256]u8 = undefined;
    const template = "/tmp/rediwm_search_validation_XXXXXX\x00";
    @memcpy(buffer[0..template.len], template);
    const root_ptr = c.mkdtemp(@ptrCast(&buffer)) orelse return error.MkdtempFailed;
    const root = try allocator.dupeSentinel(u8, std.mem.span(root_ptr), 0);
    defer allocator.free(root);
    defer _ = c.rmdir(root);

    const file_path = try std.fmt.allocPrintSentinel(allocator, "{s}/present.txt", .{root}, 0);
    defer allocator.free(file_path);
    defer _ = c.unlink(file_path);
    const fd = c.open(file_path, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC, @as(c_uint, 0o600));
    if (fd < 0) return error.FileCreateFailed;
    _ = c.close(fd);

    const link_path = try std.fmt.allocPrintSentinel(allocator, "{s}/link", .{root}, 0);
    defer allocator.free(link_path);
    defer _ = c.unlink(link_path);
    if (c.symlink("/etc", link_path) != 0) return error.SymlinkCreateFailed;

    var service = sessions.Service.init(allocator);
    defer service.deinit();
    const id = try service.createSession();
    var lease = try service.begin(id);
    defer lease.release();
    try lease.setRootPath(root);

    var root_cursor = try discovery.Cursor.open(root);
    defer root_cursor.deinit();
    var root_stat: c.struct_stat = undefined;
    if (c.fstat(root_cursor.fd, &root_stat) != 0) return error.StatFailed;
    const root_identity = identityFromStat(root_stat, birthTimeFd(root_cursor.fd));
    try std.testing.expect(lease.setOrCheckRootIdentity(
        root_identity.device,
        root_identity.inode,
        root_identity.birthtime_sec,
        root_identity.birthtime_nsec,
        root_identity.birthtime_valid,
    ));

    var file_stat: c.struct_stat = undefined;
    if (c.fstatat(root_cursor.fd, "present.txt", &file_stat, c.AT_SYMLINK_NOFOLLOW) != 0)
        return error.StatFailed;
    const file_identity = identityFromStat(file_stat, birthTimeAt(root_cursor.fd, "present.txt"));

    var present_task = try Task.init(
        lease,
        file_path,
        file_identity,
        root_identity,
        false,
        root_identity.ctime_sec,
        root_identity.ctime_nsec,
        1,
        null,
    );
    try std.testing.expectEqual(@as(u64, 0), present_task.mutation_revision);
    present_task.mutation_revision = 42;
    var present_result = validate(present_task);
    present_task = undefined;
    defer present_result.deinit();
    try std.testing.expectEqual(@as(u64, 42), present_result.mutation_revision);
    try std.testing.expect(present_result.outcome == .present);

    if (c.unlink(file_path) != 0) return error.FileUnlinkFailed;
    if (c.symlink("/etc", file_path) != 0) return error.SymlinkCreateFailed;
    var replaced_task = try Task.init(
        lease,
        file_path,
        file_identity,
        root_identity,
        false,
        root_identity.ctime_sec,
        root_identity.ctime_nsec,
        1,
        null,
    );
    var replaced_result = validate(replaced_task);
    replaced_task = undefined;
    defer replaced_result.deinit();
    const replacement = switch (replaced_result.outcome) {
        .replaced => |value| value,
        else => return error.ExpectedReplacement,
    };
    try std.testing.expectEqual(ReplacementScope.entry, replacement.scope);
    try std.testing.expect(replacement.observation != null);
    try std.testing.expect((replacement.observation.?.mode & c.S_IFMT) == c.S_IFLNK);

    var link_stat: c.struct_stat = undefined;
    if (c.fstatat(root_cursor.fd, "link", &link_stat, c.AT_SYMLINK_NOFOLLOW) != 0)
        return error.StatFailed;
    const link_identity = identityFromStat(link_stat, birthTimeAt(root_cursor.fd, "link"));
    var link_task = try Task.init(
        lease,
        link_path,
        link_identity,
        root_identity,
        false,
        root_identity.ctime_sec,
        root_identity.ctime_nsec,
        1,
        null,
    );
    var link_result = validate(link_task);
    link_task = undefined;
    defer link_result.deinit();
    const link_observation = switch (link_result.outcome) {
        .present => |observation| observation,
        else => return error.ExpectedPresentSymlink,
    };
    try std.testing.expect((link_observation.mode & c.S_IFMT) == c.S_IFLNK);

    const missing_path = try std.fmt.allocPrintSentinel(allocator, "{s}/missing.txt", .{root}, 0);
    defer allocator.free(missing_path);
    var missing_task = try Task.init(
        lease,
        missing_path,
        file_identity,
        root_identity,
        false,
        root_identity.ctime_sec,
        root_identity.ctime_nsec,
        1,
        null,
    );
    var missing_result = validate(missing_task);
    missing_task = undefined;
    defer missing_result.deinit();
    try std.testing.expect(missing_result.outcome == .absent);
}

test "birth time keeps an in-place file metadata change from becoming replacement" {
    const allocator = std.testing.allocator;
    var buffer: [256]u8 = undefined;
    const template = "/tmp/rediwm_search_validation_birthtime_XXXXXX\x00";
    @memcpy(buffer[0..template.len], template);
    const root_ptr = c.mkdtemp(@ptrCast(&buffer)) orelse return error.MkdtempFailed;
    const root = try allocator.dupeSentinel(u8, std.mem.span(root_ptr), 0);
    defer allocator.free(root);
    defer _ = c.rmdir(root);

    const file_path = try std.fmt.allocPrintSentinel(allocator, "{s}/file", .{root}, 0);
    defer allocator.free(file_path);
    defer _ = c.unlink(file_path);
    const fd = c.open(file_path, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC, @as(c_uint, 0o600));
    if (fd < 0) return error.FileCreateFailed;
    _ = c.write(fd, "initial", 7);
    _ = c.close(fd);

    var service = sessions.Service.init(allocator);
    defer service.deinit();
    const id = try service.createSession();
    var lease = try service.begin(id);
    defer lease.release();
    try lease.setRootPath(root);

    var root_cursor = try discovery.Cursor.open(root);
    defer root_cursor.deinit();
    var root_stat: c.struct_stat = undefined;
    if (c.fstat(root_cursor.fd, &root_stat) != 0) return error.StatFailed;
    var file_stat: c.struct_stat = undefined;
    if (c.fstatat(root_cursor.fd, "file", &file_stat, c.AT_SYMLINK_NOFOLLOW) != 0)
        return error.StatFailed;
    const file_identity = identityFromStat(file_stat, birthTimeAt(root_cursor.fd, "file"));
    const parent_identity = identityFromStat(root_stat, birthTimeFd(root_cursor.fd));
    if (!file_identity.birthtime_valid or !parent_identity.birthtime_valid)
        return error.SkipZigTest;

    // chmod changes ctime without replacing the file or changing its parent
    // directory entry. Birth time remains the stable incarnation token.
    if (c.chmod(file_path, 0o644) != 0) return error.ChmodFailed;
    var task = try Task.init(
        lease,
        file_path,
        file_identity,
        parent_identity,
        false,
        parent_identity.ctime_sec,
        parent_identity.ctime_nsec,
        1,
        null,
    );
    var result = validate(task);
    task = undefined;
    defer result.deinit();

    switch (result.outcome) {
        .present => {},
        else => return error.ExpectedPresentAfterInPlaceChange,
    }
}


test "validation distinguishes permission failures from transient errors" {
    try std.testing.expect(std.meta.activeTag(classifyFailure(c.EACCES)) == .inaccessible);
    try std.testing.expect(std.meta.activeTag(classifyFailure(c.EPERM)) == .inaccessible);
    try std.testing.expect(std.meta.activeTag(classifyFailure(c.EIO)) == .transient_failure);
    try std.testing.expect(std.meta.activeTag(classifyFailure(c.ENOMEM)) == .transient_failure);
}

test "validation reports verified parent-directory absence separately from target absence" {
    const allocator = std.testing.allocator;
    var buffer: [256]u8 = undefined;
    const template = "/tmp/rediwm_search_validation_parent_absent_XXXXXX\x00";
    @memcpy(buffer[0..template.len], template);
    const root_ptr = c.mkdtemp(@ptrCast(&buffer)) orelse return error.MkdtempFailed;
    const root = try allocator.dupeSentinel(u8, std.mem.span(root_ptr), 0);
    defer allocator.free(root);
    defer _ = c.rmdir(root);

    const parent_path = try std.fmt.allocPrintSentinel(allocator, "{s}/parent", .{root}, 0);
    defer allocator.free(parent_path);
    const file_path = try std.fmt.allocPrintSentinel(allocator, "{s}/parent/file", .{root}, 0);
    defer allocator.free(file_path);
    if (c.mkdir(parent_path, 0o700) != 0) return error.DirectoryCreateFailed;
    const fd = c.open(file_path, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC, @as(c_uint, 0o600));
    if (fd < 0) return error.FileCreateFailed;
    _ = c.close(fd);

    var service = sessions.Service.init(allocator);
    defer service.deinit();
    const id = try service.createSession();
    var lease = try service.begin(id);
    defer lease.release();
    try lease.setRootPath(root);

    var parent_cursor = try discovery.Cursor.open(parent_path);
    defer parent_cursor.deinit();
    var parent_stat: c.struct_stat = undefined;
    if (c.fstat(parent_cursor.fd, &parent_stat) != 0) return error.StatFailed;
    var file_stat: c.struct_stat = undefined;
    if (c.fstatat(parent_cursor.fd, "file", &file_stat, c.AT_SYMLINK_NOFOLLOW) != 0)
        return error.StatFailed;
    const expected = identityFromStat(file_stat, birthTimeAt(parent_cursor.fd, "file"));
    const expected_parent = identityFromStat(parent_stat, birthTimeFd(parent_cursor.fd));

    var task = try Task.init(
        lease,
        file_path,
        expected,
        expected_parent,
        false,
        expected_parent.ctime_sec,
        expected_parent.ctime_nsec,
        1,
        null,
    );
    _ = c.unlink(file_path);
    if (c.rmdir(parent_path) != 0) return error.DirectoryRemoveFailed;

    var result = validate(task);
    task = undefined;
    defer result.deinit();
    switch (result.outcome) {
        .absent => |evidence| {
            try std.testing.expect(evidence.parent == null);
        },
        else => return error.ExpectedAbsentParent,
    }
}

test "validation reports changed directory contents without replacing directory identity" {
    const allocator = std.testing.allocator;
    var buffer: [256]u8 = undefined;
    const template = "/tmp/rediwm_search_validation_dir_change_XXXXXX\x00";
    @memcpy(buffer[0..template.len], template);
    const root_ptr = c.mkdtemp(@ptrCast(&buffer)) orelse return error.MkdtempFailed;
    const root = try allocator.dupeSentinel(u8, std.mem.span(root_ptr), 0);
    defer allocator.free(root);
    defer _ = c.rmdir(root);

    const directory_path = try std.fmt.allocPrintSentinel(allocator, "{s}/dir", .{root}, 0);
    defer allocator.free(directory_path);
    if (c.mkdir(directory_path, 0o700) != 0) return error.DirectoryCreateFailed;

    var root_cursor = try discovery.Cursor.open(root);
    defer root_cursor.deinit();
    var root_stat: c.struct_stat = undefined;
    if (c.fstat(root_cursor.fd, &root_stat) != 0) return error.StatFailed;
    var directory_stat: c.struct_stat = undefined;
    if (c.fstatat(root_cursor.fd, "dir", &directory_stat, c.AT_SYMLINK_NOFOLLOW) != 0)
        return error.StatFailed;
    const expected = identityFromStat(directory_stat, birthTimeAt(root_cursor.fd, "dir"));
    const expected_parent = identityFromStat(root_stat, birthTimeFd(root_cursor.fd));
    if (!expected.birthtime_valid or !expected_parent.birthtime_valid)
        return error.SkipZigTest;

    var service = sessions.Service.init(allocator);
    defer service.deinit();
    const id = try service.createSession();
    var lease = try service.begin(id);
    defer lease.release();
    try lease.setRootPath(root);

    const child_path = try std.fmt.allocPrintSentinel(allocator, "{s}/dir/child", .{root}, 0);
    defer allocator.free(child_path);
    const fd = c.open(child_path, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC, @as(c_uint, 0o600));
    if (fd < 0) return error.FileCreateFailed;
    _ = c.close(fd);
    defer _ = c.unlink(child_path);

    var task = try Task.init(
        lease,
        directory_path,
        expected,
        expected_parent,
        true,
        expected_parent.ctime_sec,
        expected_parent.ctime_nsec,
        1,
        1,
    );
    var result = validate(task);
    task = undefined;
    defer result.deinit();
    switch (result.outcome) {
        .present => |observation| {
            try std.testing.expect(observation.target_changed);
            try std.testing.expect(!observation.parent_changed);
            try std.testing.expect(observation.identity.eql(expected));
        },
        else => return error.ExpectedPresentDirectory,
    }
}
