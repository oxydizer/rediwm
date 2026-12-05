//! Persistent namespace key and secure state-directory opening, separate from
//! the pure codec. Callers must not hold service mutexes during these operations.
const std = @import("std");
const ns = @import("io_staging_namespace.zig");
const c = @import("c.zig").api;
const libc = struct {
    extern "c" fn getentropy(?*anyopaque, usize) c_int;
    extern "c" fn flock(c_int, c_int) c_int;
};
const lock_ex = 2;
const lock_un = 8;

pub fn entropy(bytes: []u8) !void {
    if (bytes.len > 256) return error.EntropyRequestTooLarge;
    while (libc.getentropy(bytes.ptr, bytes.len) != 0) {
        if (std.posix.errno(@as(c_int, -1)) != .INTR) return error.EntropyUnavailable;
    }
}

pub fn directoryPath(a: std.mem.Allocator, env: std.process.Environ) ![]u8 {
    if (env.getPosix("XDG_STATE_HOME")) |base| {
        if (std.fs.path.isAbsolute(base)) return std.fs.path.join(a, &.{ base, "rediwm", "files-staging" });
    }
    const home = env.getPosix("HOME") orelse return error.NoHome;
    if (!std.fs.path.isAbsolute(home)) return error.InvalidHome;
    return std.fs.path.join(a, &.{ home, ".local/state/rediwm/files-staging" });
}

/// Open an absolute directory by walking from a pinned root descriptor.
/// Every component is opened with O_NOFOLLOW; missing components are created
/// one at a time only after validating their parent. The returned descriptor
/// pins the final directory and is owned by the caller.
fn openAbsoluteDirectory(allocator: std.mem.Allocator, path: []const u8) !c_int {
    if (!std.fs.path.isAbsolute(path)) return error.InvalidStatePath;
    var current = c.open("/", c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC | c.O_NOFOLLOW);
    if (current < 0) return error.StateDirectoryOpenFailed;
    errdefer _ = c.close(current);

    var components = std.mem.tokenizeScalar(u8, path, '/');
    while (components.next()) |component| {
        if (std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, ".."))
            return error.InvalidStatePath;
        const name = try allocator.dupeSentinel(u8, component, 0);
        defer allocator.free(name);

        var created = false;
        var next = c.openat(current, name, c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC | c.O_NOFOLLOW);
        if (next < 0 and std.posix.errno(next) == .NOENT) {
            if (c.mkdirat(current, name, @as(c_uint, 0o700)) == 0) {
                created = true;
            } else if (std.posix.errno(@as(c_int, -1)) != .EXIST) {
                return error.StateDirectoryCreateFailed;
            }
            // Also sync after EEXIST: another initializer may have created
            // the component and exited before making its parent entry durable.
            if (c.fsync(current) != 0) return error.StateDirectorySyncFailed;
            next = c.openat(current, name, c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC | c.O_NOFOLLOW);
        }
        if (next < 0) return error.StateDirectoryOpenFailed;

        var st: c.struct_stat = undefined;
        if (c.fstat(next, &st) != 0) {
            _ = c.close(next);
            return error.StatFailed;
        }
        const uid = c.getuid();
        if (st.st_mode & c.S_IFMT != c.S_IFDIR or
            (st.st_uid != uid and st.st_uid != 0) or st.st_mode & 0o6000 != 0) {
            _ = c.close(next);
            return error.UnsafeStatePathComponent;
        }
        if (created) {
            if (c.fchmod(next, 0o700) != 0 or c.fsync(next) != 0 or c.fstat(next, &st) != 0) {
                _ = c.close(next);
                return error.StateDirectoryCreateFailed;
            }
        }
        const shared_writable = st.st_mode & 0o0022 != 0;
        const trusted_sticky_tmp = st.st_uid == 0 and st.st_mode & 0o1000 != 0;
        if (shared_writable and !trusted_sticky_tmp) {
            _ = c.close(next);
            return error.UnsafeStatePathComponent;
        }

        _ = c.close(current);
        current = next;
    }

    try validateDirectory(current);
    return current;
}

/// Resolve and securely create the persistent key directory. No service
/// mutex may be held by the caller while this performs filesystem I/O.
pub fn openStateDirectory(allocator: std.mem.Allocator, env: std.process.Environ) !c_int {
    const path = try directoryPath(allocator, env);
    defer allocator.free(path);
    return openAbsoluteDirectory(allocator, path);
}

fn validateDirectory(dir: c_int) !void {
    var st: c.struct_stat = undefined;
    if (c.fstat(dir, &st) != 0) return error.StatFailed;
    if (st.st_mode & c.S_IFMT != c.S_IFDIR or st.st_uid != c.getuid() or
        st.st_mode & 0o7777 != 0o700) return error.UnsafeKeyDirectory;
}

fn load(dir: c_int) !ns.Key {
    const fd = c.openat(dir, "namespace.key", c.O_RDONLY | c.O_CLOEXEC | c.O_NOFOLLOW | c.O_NONBLOCK);
    if (fd < 0) return if (std.posix.errno(fd) == .NOENT) error.KeyMissing else error.KeyOpenFailed;
    defer _ = c.close(fd);
    var st: c.struct_stat = undefined;
    if (c.fstat(fd, &st) != 0) return error.StatFailed;
    if (st.st_mode & c.S_IFMT != c.S_IFREG or st.st_uid != c.getuid() or
        st.st_mode & 0o7777 != 0o600 or st.st_size != 32 or st.st_nlink != 1)
        return error.InvalidKey;
    var key: ns.Key = undefined;
    errdefer @memset(&key, 0);
    var offset: usize = 0;
    while (offset < key.len) {
        const n = c.read(fd, key[offset..].ptr, key.len - offset);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) return error.KeyReadFailed;
        offset += @intCast(n);
    }
    var extra: [1]u8 = undefined;
    while (true) {
        const n = c.read(fd, &extra, 1);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n != 0) return error.InvalidKey;
        break;
    }
    if (c.fsync(fd) != 0 or c.fsync(dir) != 0) return error.KeySyncFailed;
    return key;
}

/// Serialize cooperating initializers on a separately opened directory fd.
/// A missing key is created only with explicit caller permission. Invalid
/// existing keys are never replaced.
const temporary_name = ".namespace-init.tmp";

/// Remove only our exact temporary basename after proving it is a private,
/// current-user regular file. A link count of two is accepted only when the
/// published key is the same inode (the crash window after linkat).
fn recoverTemporary(dir: c_int) !void {
    const fd = c.openat(dir, temporary_name, c.O_RDONLY | c.O_CLOEXEC | c.O_NOFOLLOW | c.O_NONBLOCK);
    if (fd < 0) {
        if (std.posix.errno(fd) == .NOENT) return;
        return error.UnsafeTemporaryKey;
    }
    defer _ = c.close(fd);

    var temp_st: c.struct_stat = undefined;
    if (c.fstat(fd, &temp_st) != 0) return error.StatFailed;
    if (temp_st.st_mode & c.S_IFMT != c.S_IFREG or
        temp_st.st_uid != c.getuid() or temp_st.st_mode & 0o7777 != 0o600 or
        temp_st.st_size < 0 or temp_st.st_size > 32 or
        (temp_st.st_nlink != 1 and temp_st.st_nlink != 2))
        return error.UnsafeTemporaryKey;

    const key_fd = c.openat(dir, "namespace.key", c.O_RDONLY | c.O_CLOEXEC | c.O_NOFOLLOW | c.O_NONBLOCK);
    if (key_fd < 0) {
        if (std.posix.errno(key_fd) != .NOENT) return error.InvalidKey;
        if (temp_st.st_nlink != 1) return error.UnsafeTemporaryKey;
    } else {
        defer _ = c.close(key_fd);
        var key_st: c.struct_stat = undefined;
        if (c.fstat(key_fd, &key_st) != 0) return error.StatFailed;
        if (key_st.st_mode & c.S_IFMT != c.S_IFREG or
            key_st.st_uid != c.getuid() or key_st.st_mode & 0o7777 != 0o600 or
            key_st.st_size != 32 or
            (key_st.st_nlink != 1 and key_st.st_nlink != 2))
            return error.InvalidKey;
        const same_inode = key_st.st_dev == temp_st.st_dev and key_st.st_ino == temp_st.st_ino;
        if (same_inode) {
            if (key_st.st_nlink != 2 or temp_st.st_nlink != 2 or temp_st.st_size != 32)
                return error.UnsafeTemporaryKey;
        } else if (temp_st.st_nlink != 1) {
            return error.UnsafeTemporaryKey;
        }
    }

    // The directory is pinned and validated as private (0700). No unverified
    // name is ever removed; the exact temporary name is reserved by this module.
    if (c.unlinkat(dir, temporary_name, 0) != 0) return error.TemporaryCleanupFailed;
    if (c.fsync(dir) != 0) return error.KeySyncFailed;
}

pub fn loadOrCreate(dir: c_int, allow_create: bool) !ns.Key {
    return loadOrCreateWithEntropy(dir, allow_create, entropy);
}

fn loadOrCreateWithEntropy(
    dir: c_int,
    allow_create: bool,
    fill: *const fn ([]u8) anyerror!void,
) !ns.Key {
    try validateDirectory(dir);
    while (libc.flock(dir, lock_ex) != 0) {
        if (std.posix.errno(@as(c_int, -1)) != .INTR) return error.KeyLockFailed;
    }
    defer _ = libc.flock(dir, lock_un);

    // A valid published key is authoritative. Best-effort cleanup must not
    // turn an unrelated/unverified reserved temporary entry into a reason to
    // reject that key; recoverTemporary never removes an unverified entry.
    const existing = load(dir) catch |err| switch (err) {
        error.KeyMissing => null,
        error.InvalidKey => blk: {
            // The one expected invalid-key state recoverable here is the
            // linkat/unlinkat crash window: key and verified temp share inode.
            try recoverTemporary(dir);
            break :blk try load(dir);
        },
        else => return err,
    };
    if (existing) |key| {
        recoverTemporary(dir) catch {};
        return key;
    }

    // No published key: remove only a verified abandoned temporary before
    // attempting exclusive initialization. An unverified collision is fatal.
    try recoverTemporary(dir);
    return load(dir) catch |err| {
        if (err != error.KeyMissing or !allow_create) return err;
        return create(dir, fill);
    };
}

fn create(dir: c_int, fill: *const fn ([]u8) anyerror!void) !ns.Key {
    var key: ns.Key = undefined;
    try fill(&key);
    defer @memset(&key, 0);

    const fd = c.openat(dir, temporary_name, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC | c.O_NOFOLLOW, @as(c_uint, 0o600));
    if (fd < 0) return error.KeyCreateFailed;
    defer _ = c.close(fd);
    if (c.fchmod(fd, 0o600) != 0) return error.KeyCreateFailed;
    var offset: usize = 0;
    while (offset < key.len) {
        const n = c.write(fd, key[offset..].ptr, key.len - offset);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) return error.KeyWriteFailed;
        offset += @intCast(n);
    }
    if (c.fsync(fd) != 0) return error.KeySyncFailed;

    // Atomic no-replace publication. A crash after linkat leaves a verifiable
    // two-link inode; the next initializer removes only the temporary link.
    if (c.linkat(dir, temporary_name, dir, "namespace.key", 0) != 0)
        return error.KeyPublishFailed;
    if (c.unlinkat(dir, temporary_name, 0) != 0) return error.KeyPublishFailed;
    if (c.fsync(dir) != 0) return error.KeySyncFailed;
    return load(dir);
}

test "independent concurrent initializers converge on one persistent key" {
    const Task = struct {
        dir: c_int,
        key: ?ns.Key = null,
        failed: bool = false,
        fn run(task: *@This()) void {
            task.key = loadOrCreate(task.dir, true) catch {
                task.failed = true;
                return;
            };
        }
    };

    var template = "/tmp/rediwm-staging-key-XXXXXX".*;
    const raw = c.mkdtemp(&template) orelse return error.MkdtempFailed;
    defer _ = c.rmdir(raw);
    const first_dir = c.open(raw, c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC | c.O_NOFOLLOW);
    if (first_dir < 0) return error.OpenFailed;
    defer _ = c.close(first_dir);
    defer _ = c.unlinkat(first_dir, temporary_name, 0);
    const second_dir = c.open(raw, c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC | c.O_NOFOLLOW);
    if (second_dir < 0) return error.OpenFailed;
    defer _ = c.close(second_dir);
    defer _ = c.unlinkat(first_dir, "namespace.key", 0);

    var first: Task = .{ .dir = first_dir };
    var second: Task = .{ .dir = second_dir };
    const first_thread = try std.Thread.spawn(.{}, Task.run, .{&first});
    errdefer first_thread.join();
    const second_thread = try std.Thread.spawn(.{}, Task.run, .{&second});
    first_thread.join();
    second_thread.join();

    try std.testing.expect(!first.failed);
    try std.testing.expect(!second.failed);
    try std.testing.expect(first.key != null and second.key != null);
    try std.testing.expectEqual(first.key.?, second.key.?);
}

test "key entropy failure leaves no key or temporary entry" {
    const Fake = struct {
        fn fail(_: []u8) anyerror!void {
            return error.InjectedEntropyFailure;
        }
    };
    var template = "/tmp/rediwm-staging-key-XXXXXX".*;
    const raw = c.mkdtemp(&template) orelse return error.MkdtempFailed;
    defer _ = c.rmdir(raw);
    const dir = c.open(raw, c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC | c.O_NOFOLLOW);
    if (dir < 0) return error.OpenFailed;
    defer _ = c.close(dir);

    try std.testing.expectError(error.InjectedEntropyFailure, loadOrCreateWithEntropy(dir, true, Fake.fail));
    const key_fd = c.openat(dir, "namespace.key", c.O_RDONLY | c.O_CLOEXEC | c.O_NOFOLLOW);
    try std.testing.expect(key_fd < 0);
    const temp_fd = c.openat(dir, temporary_name, c.O_RDONLY | c.O_CLOEXEC | c.O_NOFOLLOW);
    try std.testing.expect(temp_fd < 0);
}

test "state directory is created through no-follow component walking" {
    var template = "/tmp/rediwm-staging-dir-XXXXXX".*;
    const raw = c.mkdtemp(&template) orelse return error.MkdtempFailed;
    defer _ = c.rmdir(raw);
    const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/rediwm/files-staging", .{std.mem.span(raw)});
    defer std.testing.allocator.free(path);
    const parent = try std.fmt.allocPrint(std.testing.allocator, "{s}/rediwm", .{std.mem.span(raw)});
    defer std.testing.allocator.free(parent);
    const key_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/namespace.key", .{path});
    defer std.testing.allocator.free(key_path);
    const parent_z = try std.testing.allocator.dupeSentinel(u8, parent, 0);
    defer std.testing.allocator.free(parent_z);
    defer _ = c.rmdir(parent_z);
    const path_z = try std.testing.allocator.dupeSentinel(u8, path, 0);
    defer std.testing.allocator.free(path_z);
    defer _ = c.rmdir(path_z);
    defer _ = c.unlink(key_path.ptr);

    const dir = try openAbsoluteDirectory(std.testing.allocator, path);
    defer _ = c.close(dir);
    try validateDirectory(dir);
    const key = try loadOrCreate(dir, true);
    try std.testing.expectEqual(key, try loadOrCreate(dir, false));
}

test "state directory rejects symlink and writable path components" {
    var template = "/tmp/rediwm-staging-dir-XXXXXX".*;
    const raw = c.mkdtemp(&template) orelse return error.MkdtempFailed;
    defer _ = c.rmdir(raw);
    const root = c.open(raw, c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC | c.O_NOFOLLOW);
    if (root < 0) return error.OpenFailed;
    defer _ = c.close(root);
    defer _ = c.unlinkat(root, "linked", 0);

    if (c.symlinkat("/tmp", root, "linked") != 0) return error.SymlinkFailed;
    const symlink_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/linked/state", .{std.mem.span(raw)});
    defer std.testing.allocator.free(symlink_path);
    try std.testing.expectError(error.StateDirectoryOpenFailed, openAbsoluteDirectory(std.testing.allocator, symlink_path));

    if (c.fchmod(root, 0o777) != 0) return error.ChmodFailed;
    const writable_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/state", .{std.mem.span(raw)});
    defer std.testing.allocator.free(writable_path);
    try std.testing.expectError(error.UnsafeStatePathComponent, openAbsoluteDirectory(std.testing.allocator, writable_path));
}

test "state directory path rejects relative and dot traversal" {
    try std.testing.expectError(error.InvalidStatePath, openAbsoluteDirectory(std.testing.allocator, "relative/state"));
    try std.testing.expectError(error.InvalidStatePath, openAbsoluteDirectory(std.testing.allocator, "/tmp/../tmp/state"));
}

test "interrupted publication recovers the linked key without replacement" {
    var template = "/tmp/rediwm-staging-key-XXXXXX".*;
    const raw = c.mkdtemp(&template) orelse return error.MkdtempFailed;
    defer _ = c.rmdir(raw);
    const dir = c.open(raw, c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC | c.O_NOFOLLOW);
    if (dir < 0) return error.OpenFailed;
    defer _ = c.close(dir);
    defer _ = c.unlinkat(dir, "namespace.key", 0);
    defer _ = c.unlinkat(dir, temporary_name, 0);

    const expected: ns.Key = @splat(0x6d);
    const fd = c.openat(dir, temporary_name, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC | c.O_NOFOLLOW, @as(c_uint, 0o600));
    if (fd < 0) return error.OpenFailed;
    var offset: usize = 0;
    while (offset < expected.len) {
        const n = c.write(fd, expected[offset..].ptr, expected.len - offset);
        if (n <= 0) return error.WriteFailed;
        offset += @intCast(n);
    }
    if (c.fsync(fd) != 0) return error.SyncFailed;
    _ = c.close(fd);
    if (c.linkat(dir, temporary_name, dir, "namespace.key", 0) != 0) return error.LinkFailed;

    try std.testing.expectEqual(expected, try loadOrCreate(dir, false));
    const leftover = c.openat(dir, temporary_name, c.O_RDONLY | c.O_CLOEXEC | c.O_NOFOLLOW);
    try std.testing.expect(leftover < 0);
    try std.testing.expectEqual(expected, try loadOrCreate(dir, true));
}

test "abandoned temporary key is removed but an unverified collision is preserved" {
    var template = "/tmp/rediwm-staging-key-XXXXXX".*;
    const raw = c.mkdtemp(&template) orelse return error.MkdtempFailed;
    defer _ = c.rmdir(raw);
    const dir = c.open(raw, c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC | c.O_NOFOLLOW);
    if (dir < 0) return error.OpenFailed;
    defer _ = c.close(dir);
    defer _ = c.unlinkat(dir, "namespace.key", 0);
    defer _ = c.unlinkat(dir, temporary_name, 0);

    const fd = c.openat(dir, temporary_name, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC | c.O_NOFOLLOW, @as(c_uint, 0o600));
    if (fd < 0) return error.OpenFailed;
    _ = c.close(fd);
    const created = try loadOrCreate(dir, true);
    try std.testing.expectEqual(created, try loadOrCreate(dir, false));

    if (c.symlinkat("/dev/null", dir, temporary_name) != 0) return error.SymlinkFailed;
    // A valid published key remains authoritative; the suspicious temp entry
    // is neither adopted nor deleted.
    try std.testing.expectEqual(created, try loadOrCreate(dir, false));
    if (c.unlinkat(dir, "namespace.key", 0) != 0) return error.UnlinkFailed;
    try std.testing.expectError(error.UnsafeTemporaryKey, loadOrCreate(dir, true));
    try std.testing.expectError(error.UnsafeTemporaryKey, loadOrCreate(dir, true));
}

test "persistent key creation and reload preserve identity" {
    var template = "/tmp/rediwm-staging-key-XXXXXX".*;
    const raw = c.mkdtemp(&template) orelse return error.MkdtempFailed;
    defer _ = c.rmdir(raw);
    const dir = c.open(raw, c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC | c.O_NOFOLLOW);
    if (dir < 0) return error.OpenFailed;
    defer _ = c.close(dir);
    defer _ = c.unlinkat(dir, "namespace.key", 0);
    try std.testing.expectError(error.KeyMissing, loadOrCreate(dir, false));
    const first = try loadOrCreate(dir, true);
    try std.testing.expectEqual(first, try loadOrCreate(dir, false));
    try std.testing.expectEqual(first, try loadOrCreate(dir, true));
    const epoch = try ns.generateEpoch(entropy);
    const name = try ns.encode(&first, .{ .epoch = epoch, .id = 1 });
    try std.testing.expect(ns.classify(&name, &first, epoch) == .current);
    const fd = c.openat(dir, "namespace.key", c.O_RDONLY | c.O_NOFOLLOW | c.O_CLOEXEC);
    if (fd < 0) return error.OpenFailed;
    defer _ = c.close(fd);
    if (c.fchmod(fd, 0o644) != 0) return error.ChmodFailed;
    try std.testing.expectError(error.InvalidKey, loadOrCreate(dir, true));
    if (c.fchmod(fd, 0o600) != 0) return error.ChmodFailed;
    try std.testing.expectEqual(first, try loadOrCreate(dir, false));
}

test "truncated, oversized and hard-linked keys are rejected without replacement" {
    var template = "/tmp/rediwm-staging-key-XXXXXX".*;
    const raw = c.mkdtemp(&template) orelse return error.MkdtempFailed;
    defer _ = c.rmdir(raw);
    const dir = c.open(raw, c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC | c.O_NOFOLLOW);
    if (dir < 0) return error.OpenFailed;
    defer _ = c.close(dir);
    defer _ = c.unlinkat(dir, "namespace.key", 0);
    defer _ = c.unlinkat(dir, "namespace.key.link", 0);

    const short_fd = c.openat(dir, "namespace.key", c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC | c.O_NOFOLLOW, @as(c_uint, 0o600));
    if (short_fd < 0) return error.OpenFailed;
    const short_bytes: [31]u8 = @splat(0x31);
    if (c.write(short_fd, &short_bytes, short_bytes.len) != @as(isize, short_bytes.len)) return error.WriteFailed;
    _ = c.close(short_fd);
    try std.testing.expectError(error.InvalidKey, loadOrCreate(dir, true));
    if (c.unlinkat(dir, "namespace.key", 0) != 0) return error.UnlinkFailed;

    const long_fd = c.openat(dir, "namespace.key", c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC | c.O_NOFOLLOW, @as(c_uint, 0o600));
    if (long_fd < 0) return error.OpenFailed;
    const long_bytes: [33]u8 = @splat(0x33);
    if (c.write(long_fd, &long_bytes, long_bytes.len) != @as(isize, long_bytes.len)) return error.WriteFailed;
    _ = c.close(long_fd);
    try std.testing.expectError(error.InvalidKey, loadOrCreate(dir, true));
    if (c.unlinkat(dir, "namespace.key", 0) != 0) return error.UnlinkFailed;

    const valid = try loadOrCreate(dir, true);
    if (c.linkat(dir, "namespace.key", dir, "namespace.key.link", 0) != 0) return error.LinkFailed;
    try std.testing.expectError(error.InvalidKey, loadOrCreate(dir, true));
    try std.testing.expectEqual(@as(usize, 32), valid.len);
}

test "invalid key is never replaced and symlink is rejected" {
    var template = "/tmp/rediwm-staging-key-XXXXXX".*;
    const raw = c.mkdtemp(&template) orelse return error.MkdtempFailed;
    defer _ = c.rmdir(raw);
    const dir = c.open(raw, c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC | c.O_NOFOLLOW);
    if (dir < 0) return error.OpenFailed;
    defer _ = c.close(dir);
    defer _ = c.unlinkat(dir, "namespace.key", 0);
    const fd = c.openat(dir, "namespace.key", c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC, @as(c_uint, 0o600));
    if (fd < 0) return error.OpenFailed;
    _ = c.close(fd);
    try std.testing.expectError(error.InvalidKey, loadOrCreate(dir, true));
    if (c.unlinkat(dir, "namespace.key", 0) != 0) return error.UnlinkFailed;
    if (c.symlinkat("/dev/null", dir, "namespace.key") != 0) return error.SymlinkFailed;
    try std.testing.expectError(error.KeyOpenFailed, loadOrCreate(dir, true));
}

test "unsafe state directory rejects initialization" {
    var template = "/tmp/rediwm-staging-key-XXXXXX".*;
    const raw = c.mkdtemp(&template) orelse return error.MkdtempFailed;
    defer _ = c.rmdir(raw);
    const dir = c.open(raw, c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC | c.O_NOFOLLOW);
    if (dir < 0) return error.OpenFailed;
    defer _ = c.close(dir);
    if (c.fchmod(dir, 0o755) != 0) return error.ChmodFailed;
    try std.testing.expectError(error.UnsafeKeyDirectory, loadOrCreate(dir, true));
}
