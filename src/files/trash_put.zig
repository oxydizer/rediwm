//! Moving items into the Trash (Freedesktop Trash specification 1.0), for every
//! program here that does it: Files, Images, the desktop, the dock and the key
//! helper. `trash.zig` restores and deletes what is in it.
//!
//! An item on the home Trash's filesystem goes there. On another filesystem it
//! goes to that volume's own Trash: `$topdir/.Trash/$uid` when an administrator
//! made a safe `.Trash`, else `$topdir/.Trash-$uid`. Nothing is ever copied: an
//! item that cannot be renamed into a Trash stays where it is. System mounts
//! have no Trash, because nobody would ever empty it.
//!
//! The `.trashinfo` is created first and reserves the name, as the specification
//! asks. It is removed again if the move fails. A crash between the two leaves
//! metadata without an item, never an item that cannot be restored.
//!
//! Std and `platform` only: programs with different C headers import this.
const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform");
const io_thread_guard = @import("io_thread_guard.zig");
const sys = std.posix.system;
const Allocator = std.mem.Allocator;

pub const Error = error{
    OutOfMemory,
    NotFound,
    AccessDenied,
    /// The item is on a filesystem without a usable Trash.
    NoTrash,
    /// The item is in the Trash already.
    InTrash,
    TrashFailed,
};

const suffix = ".trashinfo";
const name_max = 255;
const private_mode: std.posix.mode_t = 0o700;

/// `$XDG_DATA_HOME/Trash/files`.
pub fn filesPath(a: Allocator, environ: std.process.Environ, home: []const u8) ![]u8 {
    if (environ.getPosix("XDG_DATA_HOME")) |data_home| {
        if (std.fs.path.isAbsolute(data_home)) return std.fs.path.join(a, &.{ data_home, "Trash", "files" });
    }
    return std.fs.path.join(a, &.{ home, ".local", "share", "Trash", "files" });
}

/// `filesPath` for this process, or null without a home folder.
pub fn processFilesPath(a: Allocator) !?[]u8 {
    const environ: std.process.Environ = .{ .block = .{ .slice = std.mem.span(std.c.environ) } };
    const home = environ.getPosix("HOME") orelse return null;
    if (!std.fs.path.isAbsolute(home)) return null;
    return try filesPath(a, environ, home);
}

/// Moves what `path` names to the Trash; a symbolic link goes itself, not what
/// it points to. `home_files` is `filesPath`.
pub fn put(gpa: Allocator, home_files: []const u8, path: []const u8) Error!void {
    io_thread_guard.blocking("trash_put.put");
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const original = try absolute(arena, path);
    const parent = std.fs.path.dirname(original) orelse return error.TrashFailed;
    const name = try arena.dupeSentinel(u8, std.fs.path.basename(original), 0);
    const folder = try openDir(sys.AT.FDCWD, try arena.dupeSentinel(u8, parent, 0), .path);
    defer _ = sys.close(folder);
    if (platform.fs.statAt(folder, name, false) == null) return error.NotFound;
    // Not the item's own: in an overlay a file's device differs from its
    // folder's. The root of a mount, where it also differs, cannot be renamed.
    const dev = (platform.fs.statAt(folder, ".", true) orelse return error.TrashFailed).dev;

    const root = std.fs.path.dirname(home_files) orelse return error.NoTrash;
    const real_parent = try realPath(arena, parent);
    if (realPath(arena, root)) |real_root| {
        if (contains(real_root, real_parent)) return error.InTrash;
    } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;

    if (try deviceOfNearest(arena, root) == dev) {
        const trash = try Trash.openHome(arena, root);
        defer trash.close();
        return trash.take(arena, folder, name, original);
    }
    const top = try topDirectory(arena, real_parent, dev);
    if (!try mayHoldTrash(arena, top)) return error.NoTrash;
    const trash = try Trash.openVolume(arena, top);
    defer trash.close();
    // Relative, so that the volume can be mounted elsewhere.
    const relative = try std.fs.path.join(arena, &.{ std.mem.trimStart(u8, real_parent[top.len..], "/"), name });
    return trash.take(arena, folder, name, relative);
}

/// An open Trash's two directories.
const Trash = struct {
    files: c_int,
    info: c_int,

    fn close(self: Trash) void {
        _ = sys.close(self.files);
        _ = sys.close(self.info);
    }

    /// The user's own folder: it may be, or lie behind, a symbolic link.
    fn openHome(arena: Allocator, root: []const u8) Error!Trash {
        try makePath(arena, root);
        const dir = try openDir(sys.AT.FDCWD, try arena.dupeSentinel(u8, root, 0), .path);
        defer _ = sys.close(dir);
        return openIn(dir, .path);
    }

    /// A volume may come from anywhere: links are refused, and so is a Trash
    /// that belongs to someone else.
    fn openVolume(arena: Allocator, top: []const u8) Error!Trash {
        const volume = try openDir(sys.AT.FDCWD, try arena.dupeSentinel(u8, top, 0), .path);
        defer _ = sys.close(volume);
        const uid = sys.getuid();
        var buf: [32]u8 = undefined;
        if (openDir(volume, ".Trash", .own)) |shared| {
            defer _ = sys.close(shared);
            // Without the sticky bit others could replace what is inside.
            const stat = platform.fs.statFd(shared);
            if (stat != null and stat.?.mode & std.posix.S.ISVTX != 0) {
                const name = std.fmt.bufPrintSentinel(&buf, "{d}", .{uid}, 0) catch unreachable;
                if (openOwned(shared, name)) |dir| {
                    defer _ = sys.close(dir);
                    return openIn(dir, .own);
                } else |_| {}
            }
        } else |_| {}
        const name = std.fmt.bufPrintSentinel(&buf, ".Trash-{d}", .{uid}, 0) catch unreachable;
        const dir = try openOwned(volume, name);
        defer _ = sys.close(dir);
        return openIn(dir, .own);
    }

    fn openIn(dir: c_int, how: Open) Error!Trash {
        const files = if (how == .own) try openOwned(dir, "files") else try openOrMake(dir, "files", how);
        errdefer _ = sys.close(files);
        const info = if (how == .own) try openOwned(dir, "info") else try openOrMake(dir, "info", how);
        return .{ .files = files, .info = info };
    }

    /// Moves `name` out of `folder`. `original` is what `Path=` says.
    fn take(self: Trash, arena: Allocator, folder: c_int, name: [:0]const u8, original: []const u8) Error!void {
        const text = try std.fmt.allocPrint(arena, "[Trash Info]\nPath={s}\nDeletionDate={s}\n", .{
            try escapePath(arena, original), &(now() orelse return error.TrashFailed),
        });
        var attempt: usize = 1;
        while (attempt < 100_000) : (attempt += 1) {
            var trashed_buf: [name_max + 1]u8 = undefined;
            const trashed = trashedName(&trashed_buf, name, attempt);
            var info_buf: [name_max + 1]u8 = undefined;
            const metadata = std.fmt.bufPrintSentinel(&info_buf, "{s}" ++ suffix, .{trashed}, 0) catch return error.TrashFailed;
            const file = sys.openat(self.info, metadata, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, @as(std.posix.mode_t, 0o600));
            if (file < 0) {
                if (std.posix.errno(file) == .EXIST) continue;
                return lastError();
            }
            var moved = false;
            defer if (!moved) {
                _ = sys.unlinkat(self.info, metadata, 0);
            };
            const written = platform.fs.writeAll(file, text);
            if (sys.close(file) != 0) return error.TrashFailed;
            written catch return error.TrashFailed;
            self.move(folder, name, trashed) catch |err| switch (err) {
                // An item without metadata has the name.
                error.PathAlreadyExists => continue,
                error.AccessDenied => return error.AccessDenied,
                // Another mount of the same filesystem, or a Btrfs subvolume.
                error.CrossDevice => return error.NoTrash,
                error.Failed => return error.TrashFailed,
            };
            moved = true;
            return;
        }
        return error.TrashFailed;
    }

    fn move(self: Trash, folder: c_int, name: [:0]const u8, trashed: [:0]const u8) platform.fs.RenameError!void {
        platform.fs.renameNoReplaceAt(folder, name, self.files, trashed) catch |err| {
            if (err != error.Failed) return err;
            // Some filesystems (NTFS and network ones) cannot refuse to
            // replace. The metadata has reserved the name; look and rename.
            if (platform.fs.statAt(self.files, trashed, false) != null) return error.PathAlreadyExists;
            if (sys.renameat(folder, name, self.files, trashed) != 0) return error.Failed;
        };
    }
};

const Open = enum { path, own };

/// `.own` follows no link in the last component.
fn openDir(dir: c_int, name: [*:0]const u8, how: Open) Error!c_int {
    const fd = sys.openat(dir, name, .{ .PATH = true, .DIRECTORY = true, .NOFOLLOW = how == .own, .CLOEXEC = true }, @as(std.posix.mode_t, 0));
    return if (fd < 0) lastError() else fd;
}

fn openOrMake(dir: c_int, name: [*:0]const u8, how: Open) Error!c_int {
    _ = sys.mkdirat(dir, name, private_mode);
    return openDir(dir, name, how);
}

fn openOwned(dir: c_int, name: [*:0]const u8) Error!c_int {
    const made = sys.mkdirat(dir, name, private_mode) == 0;
    const fd = try openDir(dir, name, .own);
    const stat = platform.fs.statFd(fd);
    if (stat != null and stat.?.uid == sys.getuid()) return fd;
    _ = sys.close(fd);
    // A filesystem without owners.
    if (made) _ = sys.unlinkat(dir, name, std.posix.AT.REMOVEDIR);
    return error.NoTrash;
}

fn lastError() Error {
    return switch (std.posix.errno(@as(c_int, -1))) {
        .NOENT, .NOTDIR => error.NotFound,
        .ACCES, .PERM, .ROFS => error.AccessDenied,
        else => error.TrashFailed,
    };
}

fn absolute(arena: Allocator, path: []const u8) Error![]const u8 {
    if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.TrashFailed;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const base: []const u8 = if (std.fs.path.isAbsolute(path)) "/" else base: {
        if (std.c.getcwd(&buf, buf.len) == null) return error.TrashFailed;
        break :base std.mem.sliceTo(&buf, 0);
    };
    return std.fs.path.resolvePosix(arena, &.{ base, path }) catch error.OutOfMemory;
}

fn realPath(arena: Allocator, path: []const u8) Error![]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const real = std.c.realpath(try arena.dupeSentinel(u8, path, 0), &buf) orelse return lastError();
    return arena.dupe(u8, std.mem.span(real));
}

fn contains(dir: []const u8, path: []const u8) bool {
    return std.mem.startsWith(u8, path, dir) and (path.len == dir.len or path[dir.len] == '/');
}

/// The filesystem `path` is on, or will be once it is created.
fn deviceOfNearest(arena: Allocator, path: []const u8) Error!u64 {
    var at: ?[]const u8 = path;
    while (at) |existing| : (at = std.fs.path.dirname(existing)) {
        if (platform.fs.stat(try arena.dupeSentinel(u8, existing, 0))) |stat| return stat.dev;
    }
    return error.NoTrash;
}

/// The highest folder above `real_path` on the same filesystem.
fn topDirectory(arena: Allocator, real_path: []const u8, dev: u64) Error![]const u8 {
    var top = real_path;
    while (std.fs.path.dirname(top)) |above| : (top = above) {
        const stat = platform.fs.stat(try arena.dupeSentinel(u8, above, 0)) orelse break;
        if (stat.dev != dev) break;
    }
    return top;
}

fn mayHoldTrash(arena: Allocator, top: []const u8) Error!bool {
    if (systemPath(top)) return false;
    if (builtin.os.tag != .linux) return true;
    var table = platform.mounts.Table.load(arena) orelse return false;
    defer table.deinit();
    var scratch: [4096]u8 = undefined;
    const mount = table.find(top, &scratch) orelse return false;
    // A Btrfs subvolume inside a mount looks like a filesystem of its own.
    return std.mem.eql(u8, mount.point, top) and !systemType(mount.fstype);
}

/// Mount points that belong to the system, as GIO has them.
fn systemPath(path: []const u8) bool {
    const mounts = [_][]const u8{
        "/",          "/bin", "/boot",      "/dev",       "/etc",     "/home",     "/lib",     "/lib64",   "/media", "/mnt",
        "/net",       "/opt", "/proc",      "/root",      "/run",     "/sbin",     "/srv",     "/sys",     "/tmp",   "/usr",
        "/usr/local", "/var", "/var/crash", "/var/local", "/var/log", "/var/mail", "/var/run", "/var/tmp",
    };
    for (mounts) |mount| if (std.mem.eql(u8, path, mount)) return true;
    for ([_][]const u8{ "/dev/", "/proc/", "/sys/" }) |tree| if (std.mem.startsWith(u8, path, tree)) return true;
    return false;
}

/// Filesystems in memory or made up by the kernel, and image layers.
fn systemType(fstype: []const u8) bool {
    const types = [_][]const u8{
        "autofs",   "cgroup", "cgroup2", "configfs", "debugfs", "devpts", "devtmpfs", "efivarfs",   "fusectl",    "hugetlbfs",
        "mqueue",   "nfsd",   "overlay", "proc",     "pstore",  "ramfs",  "rootfs",   "rpc_pipefs", "securityfs", "selinuxfs",
        "squashfs", "sysfs",  "tmpfs",   "tracefs",
    };
    for (types) |known| if (std.mem.eql(u8, fstype, known)) return true;
    return false;
}

fn makePath(arena: Allocator, path: []const u8) Error!void {
    const path_z = try arena.dupeSentinel(u8, path, 0);
    if (platform.fs.stat(path_z) != null) return;
    if (std.fs.path.dirname(path)) |parent| try makePath(arena, parent);
    if (sys.mkdir(path_z, private_mode) != 0 and std.posix.errno(@as(c_int, -1)) != .EXIST) return lastError();
}

/// "photo.jpg", then "photo.2.jpg", cut at a whole character so that the
/// metadata's longer name fits too. Restoring uses `Path=`, not this name.
fn trashedName(buf: *[name_max + 1]u8, name: []const u8, attempt: usize) [:0]const u8 {
    var number_buf: [24]u8 = undefined;
    const number = if (attempt == 1) "" else std.fmt.bufPrint(&number_buf, ".{d}", .{attempt}) catch unreachable;
    const dot = std.mem.indexOfScalarPos(u8, name, 1, '.') orelse name.len;
    // Not an extension if it leaves no room for a name.
    const split = if (name.len - dot > 100) name.len else dot;
    const room = name_max - suffix.len - number.len - (name.len - split);
    var stem = split;
    if (stem > room) {
        stem = room;
        while (stem > 0 and name[stem] & 0xc0 == 0x80) stem -= 1;
    }
    return std.fmt.bufPrintSentinel(buf, "{s}{s}{s}", .{ name[0..stem], number, name[split..] }, 0) catch unreachable;
}

/// As in a URI, which has no characters outside ASCII.
fn escapePath(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    for (path) |byte| switch (byte) {
        'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~', '/' => try result.append(arena, byte),
        else => try result.print(arena, "%{X:0>2}", .{byte}),
    };
    return result.items;
}

/// `DeletionDate=`: local time, without a zone.
fn now() ?[19]u8 {
    const libc = struct {
        // `struct tm` differs between systems and is only passed through.
        const Tm = [128]u8;
        extern "c" fn time(?*std.c.time_t) std.c.time_t;
        extern "c" fn localtime_r(*const std.c.time_t, *align(8) Tm) ?*Tm;
        extern "c" fn strftime([*]u8, usize, [*:0]const u8, *align(8) const Tm) usize;
    };
    const seconds = libc.time(null);
    var tm: libc.Tm align(8) = undefined;
    if (libc.localtime_r(&seconds, &tm) == null) return null;
    var text: [20]u8 = undefined;
    if (libc.strftime(&text, text.len, "%Y-%m-%dT%H:%M:%S", &tm) != 19) return null;
    return text[0..19].*;
}

const testing = std.testing;

fn repeat(comptime text: []const u8, comptime count: usize) []const u8 {
    return if (count == 0) "" else text ++ comptime repeat(text, count - 1);
}

test "Trash paths are escaped" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("/a%20b%25%C3%A9%3B/x-._~", try escapePath(arena.allocator(), "/a b%\u{e9};/x-._~"));
}

test "a taken name gets a number before the extension and always fits" {
    var buf: [name_max + 1]u8 = undefined;
    try testing.expectEqualStrings("a.tar.gz", trashedName(&buf, "a.tar.gz", 1));
    try testing.expectEqualStrings("a.2.tar.gz", trashedName(&buf, "a.tar.gz", 2));
    try testing.expectEqualStrings(".profile.3", trashedName(&buf, ".profile", 3));
    const long = comptime repeat("\u{e9}", 125) ++ ".jpeg";
    const cut = trashedName(&buf, long, 12);
    try testing.expect(cut.len + suffix.len <= name_max and std.unicode.utf8ValidateSlice(cut));
    try testing.expect(std.mem.endsWith(u8, cut, "\u{e9}.12.jpeg"));
    try testing.expect(trashedName(&buf, comptime "x." ++ repeat("y", 253), 99_999).len + suffix.len <= name_max);
}

test "system mounts have no Trash, drives and network folders do" {
    for ([_][]const u8{ "/", "/tmp", "/home", "/dev/shm" }) |path| try testing.expect(systemPath(path));
    for ([_][]const u8{ "/mnt/data", "/run/media/u/USB", "/home/u", "/devel" }) |path| try testing.expect(!systemPath(path));
    try testing.expect(systemType("tmpfs") and !systemType("ext4") and !systemType("nfs4") and !systemType("fuse.sshfs"));
}
