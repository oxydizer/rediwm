//! File operations for Linux and FreeBSD.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

comptime {
    if (builtin.os.tag != .linux and builtin.os.tag != .freebsd)
        @compileError("platform.fs is not ported to this OS yet (docs/plans/freebsd.md, phase 1)");
}

/// Writes the entire slice, retrying short writes and interruptions.
pub fn writeAll(fd: c_int, bytes: []const u8) error{WriteFailed}!void {
    @import("login_io.zig").writeAll(fd, bytes) catch return error.WriteFailed;
}

/// What a path names, for the callers that compare identities or check an owner.
pub const Stat = struct {
    /// Device and inode: equal for the same file, whatever path reaches it.
    dev: u64,
    ino: u64,
    uid: u32,
    gid: u32,
    /// The type and permission bits, as `st_mode`.
    mode: u32,
    /// When its text, mode, owner, names or attributes last changed. Only to
    /// be compared.
    changed: [2]i64,
};

/// The identity, owner and mode of what `path` names (symbolic links
/// followed), or null when it cannot be examined.
pub fn stat(path: [*:0]const u8) ?Stat {
    return statAt(cwd, path, true);
}

const cwd: c_int = std.posix.AT.FDCWD;

/// `stat` of `path` below the open directory `dir`. Without `follow`, a
/// symbolic link is examined itself.
pub fn statAt(dir: c_int, path: [*:0]const u8, follow: bool) ?Stat {
    switch (builtin.os.tag) {
        .linux => return statLinux(dir, path, if (follow) 0 else linux.AT.SYMLINK_NOFOLLOW),
        .freebsd => {
            var info: std.c.Stat = undefined;
            if (std.c.fstatat(dir, path, &info, if (follow) 0 else std.c.AT.SYMLINK_NOFOLLOW) != 0) return null;
            return ofFreebsd(info);
        },
        else => unreachable,
    }
}

/// `stat` of an open file.
pub fn statOpen(fd: c_int) ?Stat {
    switch (builtin.os.tag) {
        .linux => return statLinux(fd, "", linux.AT.EMPTY_PATH),
        .freebsd => {
            var info: std.c.Stat = undefined;
            if (std.c.fstat(fd, &info) != 0) return null;
            return ofFreebsd(info);
        },
        else => unreachable,
    }
}

fn statLinux(dir: c_int, path: [*:0]const u8, flags: u32) ?Stat {
    var info: linux.Statx = undefined;
    const result = linux.statx(dir, path, flags, .{ .UID = true, .GID = true, .MODE = true, .TYPE = true, .INO = true, .CTIME = true }, &info);
    if (linux.errno(result) != .SUCCESS) return null;
    return .{
        .dev = @as(u64, info.dev_major) << 32 | info.dev_minor,
        .ino = info.ino,
        .uid = info.uid,
        .gid = info.gid,
        .mode = info.mode,
        .changed = .{ info.ctime.sec, info.ctime.nsec },
    };
}

fn ofFreebsd(info: std.c.Stat) Stat {
    return .{
        .dev = @intCast(info.dev),
        .ino = @intCast(info.ino),
        .uid = info.uid,
        .gid = info.gid,
        .mode = info.mode,
        .changed = .{ @intCast(info.ctim.sec), @intCast(info.ctim.nsec) },
    };
}

pub const DescriptorStat = struct {
    uid: u32,
    mode: u32,
    size: u64,
    nlink: u64,
};

/// Metadata about an already-open descriptor without another path lookup.
pub fn statFd(fd: c_int) ?DescriptorStat {
    return switch (builtin.os.tag) {
        .linux => blk: {
            var result: linux.Statx = undefined;
            const mask: linux.STATX = .{ .UID = true, .MODE = true, .TYPE = true, .SIZE = true, .NLINK = true };
            if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, mask, &result)) != .SUCCESS) break :blk null;
            if (!result.mask.UID or !result.mask.MODE or !result.mask.TYPE or !result.mask.SIZE or !result.mask.NLINK) break :blk null;
            break :blk .{ .uid = result.uid, .mode = result.mode, .size = result.size, .nlink = result.nlink };
        },
        .freebsd => blk: {
            var result: std.c.Stat = undefined;
            if (std.c.fstat(fd, &result) != 0 or result.size < 0) break :blk null;
            break :blk .{ .uid = result.uid, .mode = result.mode, .size = @intCast(result.size), .nlink = @intCast(result.nlink) };
        },
        else => unreachable,
    };
}

pub const ReadError = std.mem.Allocator.Error || error{
    FileNotFound,
    AccessDenied,
    /// It cannot be opened, or reading failed.
    Unreadable,
    /// A pipe, socket, device or directory.
    NotRegular,
    /// `limit` bytes or more, as `Dir.readFileAlloc` counts.
    StreamTooLong,
};

/// Reads a whole file, but only a regular one: nothing else is waited for, and
/// what is checked is what was opened, whatever the path named before. A slow
/// file system still takes its time. `follow`: also through a symbolic link.
pub fn readRegular(a: std.mem.Allocator, path: []const u8, limit: usize, follow: bool) ReadError![]u8 {
    const name = try a.dupeSentinel(u8, path, 0);
    defer a.free(name);
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.FileNotFound;
    const fd = openRegular(name, .{ .ACCMODE = .RDONLY, .NOFOLLOW = !follow }) catch |err| return switch (err) {
        error.Unopened => error.Unreadable,
        else => |known| known,
    };
    defer _ = std.c.close(fd);
    const opened = statFd(fd) orelse return error.Unreadable;
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(a);
    // One byte more than it says, to see the end without growing.
    try bytes.ensureTotalCapacityPrecise(a, @intCast(@min(opened.size +| 1, limit)));
    while (true) {
        if (bytes.items.len >= limit) return error.StreamTooLong;
        if (bytes.items.len == bytes.capacity) try bytes.ensureTotalCapacity(a, @min(bytes.capacity * 2 + 1, limit));
        const free = bytes.unusedCapacitySlice();
        const count = std.c.read(fd, free.ptr, @min(free.len, limit - bytes.items.len));
        if (count < 0) {
            if (std.posix.errno(count) == .INTR) continue;
            return error.Unreadable;
        }
        if (count == 0) return bytes.toOwnedSlice(a);
        bytes.items.len += @intCast(count);
    }
}

/// An open regular file, never waited for. The path is looked at first, as
/// opening alone can already do something to a device; if one is put there
/// just then, it is opened, and closed again.
fn openRegular(name: [*:0]const u8, wanted: std.posix.O) error{ FileNotFound, AccessDenied, NotRegular, Unopened }!c_int {
    if (statAt(cwd, name, !wanted.NOFOLLOW)) |named| {
        if (named.mode & std.posix.S.IFMT != std.posix.S.IFREG) return error.NotRegular;
    }
    var flags = wanted;
    flags.CLOEXEC = true;
    flags.NONBLOCK = true;
    flags.NOCTTY = true;
    const fd = while (true) {
        const opened = std.c.open(name, flags, @as(c_uint, 0o666));
        if (opened >= 0) break opened;
        switch (std.posix.errno(opened)) {
            .INTR => continue,
            .NOENT, .NOTDIR => return error.FileNotFound,
            .ACCES, .PERM => return error.AccessDenied,
            // A socket, or a pipe without its other end; a directory to write to.
            .NXIO, .ISDIR => return error.NotRegular,
            else => return error.Unopened,
        }
    };
    errdefer _ = std.c.close(fd);
    const opened = statFd(fd) orelse return error.Unopened;
    if (opened.mode & std.posix.S.IFMT != std.posix.S.IFREG) return error.NotRegular;
    return fd;
}

pub const WriteError = error{ OutOfMemory, FileNotFound, AccessDenied, NotRegular, WriteFailed };

/// Gives a file new contents in place, as `Dir.writeFile` does: it is made if
/// it is missing, a symbolic link is followed, and owner and mode stay. What
/// is no regular file is refused, and neither emptied nor written to.
pub fn writeRegular(a: std.mem.Allocator, path: []const u8, data: []const u8) WriteError!void {
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.FileNotFound;
    const name = try a.dupeSentinel(u8, path, 0);
    defer a.free(name);
    const fd = openRegular(name, .{ .ACCMODE = .WRONLY, .CREAT = true }) catch |err| return switch (err) {
        error.Unopened => error.WriteFailed,
        else => |known| known,
    };
    defer _ = std.c.close(fd);
    // Only now: opening with TRUNC would empty before anything is checked.
    if (std.c.ftruncate(fd, 0) != 0) return error.WriteFailed;
    try writeAll(fd, data);
}

test "only a regular file is read, and nothing else is waited for" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const at = struct {
        fn at(b: std.mem.Allocator, dir: []const u8, name: []const u8) ![:0]const u8 {
            return std.fmt.allocPrintSentinel(b, "{s}/{s}", .{ dir, name }, 0);
        }
    }.at;
    // The same answer as the usual reader, also around the limit and for none.
    for ([_]usize{ 0, 1, 15, 16, 17, 5000 }) |size| {
        const data = try a.alloc(u8, size);
        @memset(data, 'x');
        try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = data });
        const usual = std.Io.Dir.cwd().readFileAlloc(io, try at(a, root, "file"), a, .limited(16));
        const ours = readRegular(a, try at(a, root, "file"), 16, true);
        if (usual) |bytes| try t.expectEqualStrings(bytes, try ours) else |err| try t.expectError(err, ours);
        try t.expectEqual(size, (try readRegular(a, try at(a, root, "file"), 5001, true)).len);
    }
    try tmp.dir.symLink(io, "file", "link", .{});
    try t.expectEqual(@as(usize, 5000), (try readRegular(a, try at(a, root, "link"), 1 << 20, true)).len);
    try t.expectError(error.NotRegular, readRegular(a, try at(a, root, "link"), 1 << 20, false));
    try t.expectError(error.FileNotFound, readRegular(a, try at(a, root, "none"), 1 << 20, true));
    try t.expectError(error.NotRegular, readRegular(a, root, 1 << 20, true));
    try t.expectError(error.NotRegular, readRegular(a, "/dev/zero", 1 << 20, true));

    const mkfifo = struct {
        extern "c" fn mkfifo([*:0]const u8, std.c.mode_t) c_int;
    }.mkfifo;
    try t.expectEqual(@as(c_int, 0), mkfifo(try at(a, root, "pipe"), 0o600));
    try tmp.dir.symLink(io, "pipe", "to-pipe", .{});
    try t.expectError(error.NotRegular, readRegular(a, try at(a, root, "pipe"), 1 << 20, true));
    try t.expectError(error.NotRegular, readRegular(a, try at(a, root, "to-pipe"), 1 << 20, true));

    // Writing: shorter contents, through a link, in the same file with its mode.
    try t.expectEqual(@as(c_int, 0), std.c.chmod(try at(a, root, "file"), 0o640));
    const before = stat(try at(a, root, "file")).?;
    try writeRegular(a, try at(a, root, "link"), "short");
    try t.expectEqualStrings("short", try readRegular(a, try at(a, root, "file"), 100, false));
    // Still the same file, written in place.
    var after = stat(try at(a, root, "file")).?;
    after.changed = before.changed;
    try t.expectEqual(before, after);
    try writeRegular(a, try at(a, root, "new"), "made");
    try t.expectEqualStrings("made", try readRegular(a, try at(a, root, "new"), 100, false));
    try t.expectError(error.FileNotFound, writeRegular(a, try at(a, root, "none/new"), ""));
    try t.expectError(error.NotRegular, writeRegular(a, root, "x"));
    try t.expectError(error.NotRegular, writeRegular(a, "/dev/full", "x"));
    // Also with somebody at the other end: nothing arrives.
    const reader = std.c.open(try at(a, root, "pipe"), .{ .ACCMODE = .RDONLY, .NONBLOCK = true }, @as(c_uint, 0));
    defer _ = std.c.close(reader);
    try t.expectError(error.NotRegular, writeRegular(a, try at(a, root, "pipe"), "x"));
    try t.expectError(error.NotRegular, writeRegular(a, try at(a, root, "to-pipe"), "x"));
    var byte: [1]u8 = undefined;
    try t.expectEqual(@as(isize, 0), std.c.read(reader, &byte, 1));
}

pub const AttributeError = error{
    OutOfMemory,
    /// The source's attributes changed while they were being read.
    FileChanged,
    MetadataFailed,
};

/// The largest attribute list or value copied.
const max_attribute = 1024 * 1024;

/// Copies the extended attributes (user ones, on FreeBSD) of one open file to
/// another. A file system without them copies nothing and succeeds. The
/// callers' libc is linked: these are libc functions, not raw syscalls.
pub fn copyAttributes(allocator: std.mem.Allocator, source: c_int, destination: c_int) AttributeError!void {
    switch (builtin.os.tag) {
        .linux => try copyAttributesLinux(allocator, source, destination),
        .freebsd => try copyAttributesFreebsd(allocator, source, destination),
        else => unreachable,
    }
}

/// Whether anyone but `user` and the system may write to an open file or
/// folder. A group counts as others, whatever its number: who is in it is not
/// for a file system to say. True also when that cannot be found out.
pub fn othersMayWrite(fd: c_int, info: Stat, user: u32) bool {
    const S = std.posix.S;
    if (info.mode & S.IWOTH != 0) return true;
    switch (builtin.os.tag) {
        .linux => {
            // With an access list these bits are its mask: the most that
            // anyone named in it can have.
            if (info.mode & S.IWGRP == 0) return false;
            const libc = struct {
                extern "c" fn fgetxattr(c_int, [*:0]const u8, ?[*]u8, usize) isize;
            };
            // A version, then entries of tag, bits and number, all
            // little-endian (linux/posix_acl_xattr.h).
            var list: [4 + 8 * 128]u8 = undefined;
            const size = libc.fgetxattr(fd, "system.posix_acl_access", &list, list.len);
            if (size < 4 or @mod(size - 4, 8) != 0 or std.mem.readInt(u32, list[0..4], .little) != 2) return true;
            var at: usize = 4;
            while (at < size) : (at += 8) {
                const tag = std.mem.readInt(u16, list[at..][0..2], .little);
                const writes = std.mem.readInt(u16, list[at + 2 ..][0..2], .little) & 2 != 0;
                const id = std.mem.readInt(u32, list[at + 4 ..][0..4], .little);
                switch (tag) {
                    // The owner, the mask, and everyone, who was asked above.
                    0x01, 0x10, 0x20 => {},
                    0x02 => if (writes and id != user and id != 0) return true,
                    else => if (writes) return true,
                }
            }
            return false;
        },
        .freebsd => {
            if (info.mode & S.IWGRP != 0) return true;
            const libc = struct {
                extern "c" fn fpathconf(c_int, c_int) c_long;
                extern "c" fn acl_get_fd_np(c_int, c_int) ?*anyopaque;
                extern "c" fn acl_is_trivial_np(*anyopaque, *c_int) c_int;
                extern "c" fn acl_free(*anyopaque) c_int;
            };
            // The mode does not tell what an NFSv4 list gives by name; one that
            // says more than the mode is not looked into. `copyAccessList` has
            // the numbers.
            if (libc.fpathconf(fd, 64) <= 0) return false;
            const list = libc.acl_get_fd_np(fd, 4) orelse return true;
            defer _ = libc.acl_free(list);
            var trivial: c_int = 0;
            return libc.acl_is_trivial_np(list, &trivial) != 0 or trivial == 0;
        },
        else => unreachable,
    }
}

/// Gives `destination` the access list of `source`, or takes away the one it
/// got from its folder. True when that has set the mode as well. An error
/// means that it is not known who may open `destination`.
pub fn copyAccessList(allocator: std.mem.Allocator, source: c_int, destination: c_int) AttributeError!bool {
    switch (builtin.os.tag) {
        .linux => {
            const libc = struct {
                extern "c" fn fgetxattr(c_int, [*:0]const u8, ?[*]u8, usize) isize;
                extern "c" fn fsetxattr(c_int, [*:0]const u8, [*]const u8, usize, c_int) c_int;
                extern "c" fn fremovexattr(c_int, [*:0]const u8) c_int;
            };
            const name = "system.posix_acl_access";
            const size = libc.fgetxattr(source, name, null, 0);
            if (size < 0) return switch (std.posix.errno(@as(c_int, -1))) {
                .OPNOTSUPP => false,
                .NODATA => switch (std.posix.errno(libc.fremovexattr(destination, name))) {
                    .SUCCESS, .NODATA, .OPNOTSUPP => false,
                    else => error.MetadataFailed,
                },
                else => error.MetadataFailed,
            };
            if (size > max_attribute) return error.MetadataFailed;
            const value = try allocator.alloc(u8, @intCast(size));
            defer allocator.free(value);
            if (libc.fgetxattr(source, name, value.ptr, value.len) != size) return error.FileChanged;
            if (libc.fsetxattr(destination, name, value.ptr, value.len, 0) != 0) return error.MetadataFailed;
            return true;
        },
        .freebsd => {
            const libc = struct {
                extern "c" fn fpathconf(c_int, c_int) c_long;
                extern "c" fn acl_get_fd_np(c_int, c_int) ?*anyopaque;
                extern "c" fn acl_set_fd_np(c_int, *anyopaque, c_int) c_int;
                extern "c" fn acl_free(*anyopaque) c_int;
            };
            // _PC_ACL_NFS4 with ACL_TYPE_NFS4, _PC_ACL_EXTENDED with
            // ACL_TYPE_ACCESS (sys/unistd.h, sys/acl.h).
            for ([_][2]c_int{ .{ 64, 4 }, .{ 59, 2 } }) |kind| {
                if (libc.fpathconf(source, kind[0]) <= 0) continue;
                const list = libc.acl_get_fd_np(source, kind[1]) orelse return error.MetadataFailed;
                defer _ = libc.acl_free(list);
                if (libc.acl_set_fd_np(destination, list, kind[1]) != 0) return error.MetadataFailed;
                return true;
            }
            return false;
        },
        else => unreachable,
    }
}

fn copyAttributesLinux(a: std.mem.Allocator, source: c_int, destination: c_int) AttributeError!void {
    const libc = struct {
        extern "c" fn flistxattr(c_int, ?[*]u8, usize) isize;
        extern "c" fn fgetxattr(c_int, [*:0]const u8, ?[*]u8, usize) isize;
        extern "c" fn fsetxattr(c_int, [*:0]const u8, [*]const u8, usize, c_int) c_int;
    };
    const len = libc.flistxattr(source, null, 0);
    if (len < 0) {
        if (std.posix.errno(@as(c_int, -1)) == .OPNOTSUPP) return;
        return error.MetadataFailed;
    }
    if (len == 0) return;
    if (len > max_attribute) return error.MetadataFailed;
    const names = try a.alloc(u8, @intCast(len));
    defer a.free(names);
    if (libc.flistxattr(source, names.ptr, names.len) != len) return error.FileChanged;
    var offset: usize = 0;
    while (offset < names.len) {
        const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(names.ptr + offset)), 0);
        const size = libc.fgetxattr(source, name, null, 0);
        if (size < 0 or size > max_attribute) return error.MetadataFailed;
        const value = try a.alloc(u8, @intCast(size));
        defer a.free(value);
        if (libc.fgetxattr(source, name, value.ptr, value.len) != size or libc.fsetxattr(destination, name, value.ptr, value.len, 0) != 0) return error.MetadataFailed;
        offset += name.len + 1;
    }
}

/// FreeBSD lists a file's user attributes as a run of length-prefixed names
/// with no terminator and no namespace prefix.
fn copyAttributesFreebsd(a: std.mem.Allocator, source: c_int, destination: c_int) AttributeError!void {
    const libc = struct {
        extern "c" fn extattr_list_fd(c_int, c_int, ?[*]u8, usize) isize;
        extern "c" fn extattr_get_fd(c_int, c_int, [*:0]const u8, ?[*]u8, usize) isize;
        extern "c" fn extattr_set_fd(c_int, c_int, [*:0]const u8, [*]const u8, usize) isize;
    };
    // EXTATTR_NAMESPACE_USER (sys/extattr.h); the system namespace needs root.
    const user = 1;
    const len = libc.extattr_list_fd(source, user, null, 0);
    if (len < 0) {
        if (std.posix.errno(@as(c_int, -1)) == .OPNOTSUPP) return;
        return error.MetadataFailed;
    }
    if (len == 0) return;
    if (len > max_attribute) return error.MetadataFailed;
    const names = try a.alloc(u8, @intCast(len));
    defer a.free(names);
    if (libc.extattr_list_fd(source, user, names.ptr, names.len) != len) return error.FileChanged;
    var offset: usize = 0;
    while (offset < names.len) {
        const name_len = names[offset];
        offset += 1;
        if (name_len == 0 or name_len > names.len - offset) return error.MetadataFailed;
        var name: [256:0]u8 = undefined;
        @memcpy(name[0..name_len], names[offset..][0..name_len]);
        name[name_len] = 0;
        offset += name_len;
        const size = libc.extattr_get_fd(source, user, &name, null, 0);
        if (size < 0 or size > max_attribute) return error.MetadataFailed;
        const value = try a.alloc(u8, @intCast(size));
        defer a.free(value);
        if (libc.extattr_get_fd(source, user, &name, value.ptr, value.len) != size) return error.MetadataFailed;
        if (libc.extattr_set_fd(destination, user, &name, value.ptr, value.len) < 0) return error.MetadataFailed;
    }
}

pub const RenameError = error{
    /// `to` exists.
    PathAlreadyExists,
    AccessDenied,
    /// `from` and `to` are on different file systems.
    CrossDevice,
    Failed,
};

fn classify(err: std.posix.E) RenameError {
    return switch (err) {
        .EXIST => error.PathAlreadyExists,
        .ACCES => error.AccessDenied,
        .XDEV => error.CrossDevice,
        else => error.Failed,
    };
}

const RenameAt = *const fn (c_int, [*:0]const u8, c_int, [*:0]const u8, c_uint) callconv(.c) c_int;

fn freeBsdRenameAt() ?RenameAt {
    // Older FreeBSD libc versions have no renameat2 symbol.
    const c = std.c;
    const handle = c.dlopen(null, .{ .LAZY = true }) orelse return null;
    defer _ = c.dlclose(handle);
    return @ptrCast(c.dlsym(handle, "renameat2") orelse return null);
}

/// Whether the OS exposes an atomic no-replace rename. Filesystems can
/// still reject the operation.
pub fn hasAtomicRenameNoReplace() bool {
    return switch (builtin.os.tag) {
        .linux => true,
        .freebsd => freeBsdRenameAt() != null,
        else => unreachable,
    };
}

/// A no-replace rename with no check-then-rename or link/unlink fallback.
pub fn renameNoReplaceAtomic(from: [*:0]const u8, to: [*:0]const u8) RenameError!void {
    switch (builtin.os.tag) {
        .linux => return renameNoReplace(from, to),
        .freebsd => {
            const rename_at = freeBsdRenameAt() orelse return error.Failed;
            const rename_noreplace = 0x0001;
            if (rename_at(std.c.AT.FDCWD, from, std.c.AT.FDCWD, to, rename_noreplace) != 0)
                return classify(std.posix.errno(@as(c_int, -1)));
        },
        else => unreachable,
    }
}

/// Renames `from` to `to` unless `to` exists, in which case nothing changes
/// and the error is `PathAlreadyExists`. Atomic on Linux. FreeBSD links the
/// new name and then removes the old one, so a failure part way leaves the
/// old name; a directory cannot be hard-linked and falls back to a check and
/// `rename`, which a racing creator of `to` can beat.
pub fn renameNoReplace(from: [*:0]const u8, to: [*:0]const u8) RenameError!void {
    return renameNoReplaceAt(cwd, from, cwd, to);
}

/// `renameNoReplace` between names below two open directories.
pub fn renameNoReplaceAt(from_dir: c_int, from: [*:0]const u8, to_dir: c_int, to: [*:0]const u8) RenameError!void {
    switch (builtin.os.tag) {
        .linux => {
            // Through libc when it is linked, so a test's LD_PRELOAD fault hook sees the call
            // (tests/screenshot_save_hook.c); raw in this module's own libc-free tests.
            if (builtin.link_libc) {
                const libc = struct {
                    extern "c" fn renameat2(c_int, [*:0]const u8, c_int, [*:0]const u8, c_uint) c_int;
                };
                const rename_noreplace = 1;
                if (libc.renameat2(from_dir, from, to_dir, to, rename_noreplace) != 0)
                    return classify(std.posix.errno(@as(c_int, -1)));
                return;
            }
            const result = linux.renameat2(from_dir, from, to_dir, to, .{ .NOREPLACE = true });
            if (linux.errno(result) != .SUCCESS) return classify(linux.errno(result));
        },
        .freebsd => {
            const c = std.c;
            if (c.linkat(from_dir, from, to_dir, to, 0) == 0) {
                if (c.unlinkat(from_dir, from, 0) == 0) return;
                const failure = std.posix.errno(@as(c_int, -1));
                _ = c.unlinkat(to_dir, to, 0);
                return classify(failure);
            }
            const failure = std.posix.errno(@as(c_int, -1));
            if (failure != .PERM) return classify(failure);
            // EPERM: a directory. Look first, then rename.
            var existing: c.Stat = undefined;
            if (c.fstatat(to_dir, to, &existing, c.AT.SYMLINK_NOFOLLOW) == 0) return error.PathAlreadyExists;
            if (c.renameat(from_dir, from, to_dir, to) != 0) return classify(std.posix.errno(@as(c_int, -1)));
        },
        else => unreachable,
    }
}

test "stat names a directory's owner and mode, and the same file twice" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const first = stat(root).?;
    try t.expectEqual(std.posix.system.getuid(), first.uid);
    try t.expect(first.mode & std.posix.S.IFMT == std.posix.S.IFDIR);
    try t.expect(first.ino != 0);
    const dotted = try std.fmt.allocPrintSentinel(t.allocator, "{s}/.", .{root}, 0);
    defer t.allocator.free(dotted);
    try t.expectEqual(first, stat(dotted).?);
    try t.expect(stat("/rediwm-no-such-path") == null);
}

test "rename without replacing moves a file, and refuses an existing target" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a", .data = "a" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "b", .data = "b" });
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const a = try std.fmt.allocPrintSentinel(t.allocator, "{s}/a", .{root}, 0);
    defer t.allocator.free(a);
    const b = try std.fmt.allocPrintSentinel(t.allocator, "{s}/b", .{root}, 0);
    defer t.allocator.free(b);
    const c_path = try std.fmt.allocPrintSentinel(t.allocator, "{s}/c", .{root}, 0);
    defer t.allocator.free(c_path);

    try t.expectError(error.PathAlreadyExists, renameNoReplace(a, b));
    var kept: [1]u8 = undefined;
    try t.expectEqualStrings("a", try tmp.dir.readFile(t.io, "a", &kept));
    try t.expectEqualStrings("b", try tmp.dir.readFile(t.io, "b", &kept));

    try renameNoReplace(a, c_path);
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "a", .{}));
    try t.expectEqualStrings("a", try tmp.dir.readFile(t.io, "c", &kept));

    try tmp.dir.createDir(t.io, "d", .default_dir);
    const d = try std.fmt.allocPrintSentinel(t.allocator, "{s}/d", .{root}, 0);
    defer t.allocator.free(d);
    const e = try std.fmt.allocPrintSentinel(t.allocator, "{s}/e", .{root}, 0);
    defer t.allocator.free(e);
    try renameNoReplace(d, e);
    try tmp.dir.access(t.io, "e", .{});
    try tmp.dir.createDir(t.io, "d", .default_dir);
    try t.expectError(error.PathAlreadyExists, renameNoReplace(d, e));
}

/// Writes everything cached for the filesystem that holds `fd` to its disk,
/// and waits for it. Linux syncs that filesystem alone; FreeBSD has no such
/// call and syncs every filesystem. False when the disk reported an error.
pub fn syncFilesystem(fd: c_int) bool {
    switch (builtin.os.tag) {
        .linux => return linux.errno(linux.syncfs(fd)) == .SUCCESS,
        .freebsd => {
            std.c.sync();
            return true;
        },
        else => unreachable,
    }
}
