//! Production vault path prerequisite. No bus, prompt or credential I/O.
//! A caller must first qualify the session and provider startup. This helper
//! never creates a vault snapshot or imports an existing keyring. It accepts
//! an existing absolute user data root, never a vault path from a client.
const std = @import("std");
const fs = @import("platform").fs;
const store = @import("vault_store.zig");
const Io = std.Io;
const c = std.c;

fn validAbsolute(path: []const u8) bool {
    if (path.len < 2 or path[0] != '/' or std.mem.indexOfScalar(u8, path, 0) != null) return false;
    var pieces = std.mem.splitScalar(u8, path[1..], '/');
    while (pieces.next()) |piece| {
        if (piece.len == 0 or std.mem.eql(u8, piece, ".") or std.mem.eql(u8, piece, "..")) return false;
    }
    return true;
}

fn checkDirectory(dir: Io.Dir, user_only: bool, private: bool) !void {
    const info = fs.statFd(dir.handle) orelse return error.UnsafeVaultPath;
    const uid = c.geteuid();
    // Only root and this user may own traversed directories; nobody else
    // may change the directory entries. The final data root and children
    // must belong to this user. Never repair ownership or permissions.
    if ((info.mode & std.posix.S.IFMT) != std.posix.S.IFDIR or
        (info.uid != uid and (user_only or info.uid != 0)) or
        (info.mode & (if (private) @as(u32, 0o077) else @as(u32, 0o022))) != 0)
        return error.UnsafeVaultPath;
}

fn syncDirectory(dir: Io.Dir) !void {
    while (true) switch (std.posix.errno(c.fsync(dir.handle))) {
        .SUCCESS => return,
        .INTR => continue,
        else => return error.VaultPathDurabilityUncertain,
    };
}

fn openChildUsing(parent: Io.Dir, io: Io, name: []const u8, private: bool, syncParent: anytype) !Io.Dir {
    parent.createDir(io, name, .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    const child = parent.openDir(io, name, .{ .iterate = true, .follow_symlinks = false }) catch return error.UnsafeVaultPath;
    errdefer child.close(io);
    try checkDirectory(child, true, private);
    // Even an existing entry may be the result of an earlier failed fsync.
    // Do not report a durable path until this invocation verifies its parent.
    try syncParent(parent);
    return child;
}

fn openChild(parent: Io.Dir, io: Io, name: []const u8, private: bool) !Io.Dir {
    return openChildUsing(parent, io, name, private, syncDirectory);
}

/// Fixed location below an already trusted user-data descriptor. This
/// function never follows a child symlink or accepts an arbitrary child name.
pub fn openAtDataRoot(root: Io.Dir, io: Io) !Io.Dir {
    const owned = try root.openDir(io, ".", .{ .iterate = true, .follow_symlinks = false });
    defer owned.close(io);
    try checkDirectory(owned, true, false);
    const rediwm = try openChild(owned, io, "rediwm", false);
    defer rediwm.close(io);
    return openChild(rediwm, io, "app-secrets", true);
}

// Walk existing directories without following symlinks. The caller owns
// the returned descriptor and decides whether the final directory must be
// user-owned. Never create arbitrary directories named by the environment.
fn openExistingRoot(path: []const u8, io: Io) !Io.Dir {
    if (!validAbsolute(path)) return error.InvalidVaultDataRoot;
    if (c.geteuid() == 0 or c.getuid() != c.geteuid()) return error.RunAsDesktopUser;
    var dir = try Io.Dir.openDirAbsolute(io, "/", .{ .iterate = true, .follow_symlinks = false });
    errdefer dir.close(io);
    try checkDirectory(dir, false, false);
    var pieces = std.mem.splitScalar(u8, path[1..], '/');
    while (pieces.next()) |piece| {
        const next = dir.openDir(io, piece, .{ .iterate = true, .follow_symlinks = false }) catch return error.UnsafeVaultPath;
        dir.close(io);
        dir = next;
        try checkDirectory(dir, false, false);
    }
    return dir;
}

/// An explicit user data root must already exist.
pub fn open(data_root: []const u8, io: Io) !Io.Dir {
    const root = try openExistingRoot(data_root, io);
    defer root.close(io);
    return openAtDataRoot(root, io);
}

/// A new account may not have the default XDG data directories yet.
/// Create only the fixed .local/share path below its verified home.
fn openAtHome(home: Io.Dir, io: Io) !Io.Dir {
    const owned = try home.openDir(io, ".", .{ .iterate = true, .follow_symlinks = false });
    defer owned.close(io);
    try checkDirectory(owned, true, false);
    const local = try openChild(owned, io, ".local", false);
    defer local.close(io);
    const data = try openChild(local, io, "share", false);
    defer data.close(io);
    return openAtDataRoot(data, io);
}

pub fn openDefault(home: []const u8, io: Io) !Io.Dir {
    const root = try openExistingRoot(home, io);
    defer root.close(io);
    return openAtHome(root, io);
}

test "production data root is an unambiguous absolute path" {
    try std.testing.expect(validAbsolute("/home/example/.local/share"));
    for ([_][]const u8{ "", "/", "relative", "/tmp//vault", "/tmp/../vault", "/tmp/./vault", "/tmp/vault/", "/tmp/\x00vault" }) |path|
        try std.testing.expect(!validAbsolute(path));
}

test "fixed vault directory is private and opening does not create a snapshot" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "data", .fromMode(0o700));
    const data = try tmp.dir.openDir(io, "data", .{ .iterate = true, .follow_symlinks = false });
    defer data.close(io);

    const dir = try openAtDataRoot(data, io);
    defer dir.close(io);
    const info = fs.statFd(dir.handle) orelse return error.VaultStatFailed;
    try std.testing.expectEqual(@as(u32, 0o700), info.mode & 0o777);
    const vault = try store.Store.init(dir, io, std.testing.allocator);
    defer vault.deinit();
    try std.testing.expectEqual(store.Presence.absent, try vault.presence());
    const again = try openAtDataRoot(data, io);
    defer again.close(io);
    const reopened = try store.Store.init(again, io, std.testing.allocator);
    defer reopened.deinit();
    try std.testing.expectEqual(store.Presence.absent, try reopened.presence());
}

test "reject symlink or writable data directory without creating child" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "target", .fromMode(0o700));
    try tmp.dir.symLink(io, "target", "rediwm", .{});
    try std.testing.expectError(error.UnsafeVaultPath, openAtDataRoot(tmp.dir, io));
    const target = try tmp.dir.openDir(io, "target", .{ .follow_symlinks = false });
    defer target.close(io);
    try std.testing.expectError(error.FileNotFound, target.openDir(io, "app-secrets", .{}));

    try tmp.dir.createDir(io, "writable", .fromMode(0o700));
    const writable = try tmp.dir.openDir(io, "writable", .{ .iterate = true, .follow_symlinks = false });
    defer writable.close(io);
    try writable.setPermissions(io, .fromMode(0o777));
    try std.testing.expectError(error.UnsafeVaultPath, openAtDataRoot(writable, io));
    try std.testing.expectError(error.FileNotFound, writable.openDir(io, "rediwm", .{}));
}

test "a pre-existing nonprivate vault directory is never accepted or chmodded" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "rediwm", .fromMode(0o700));
    const rediwm = try tmp.dir.openDir(io, "rediwm", .{ .iterate = true, .follow_symlinks = false });
    defer rediwm.close(io);
    try rediwm.createDir(io, "app-secrets", .fromMode(0o700));
    const bad = try rediwm.openDir(io, "app-secrets", .{ .iterate = true, .follow_symlinks = false });
    defer bad.close(io);
    try bad.setPermissions(io, .fromMode(0o755));
    try std.testing.expectError(error.UnsafeVaultPath, openAtDataRoot(tmp.dir, io));
    const info = fs.statFd(bad.handle) orelse return error.VaultStatFailed;
    try std.testing.expectEqual(@as(u32, 0o755), info.mode & 0o777);
}

fn failedParentSync(_: Io.Dir) !void {
    return error.VaultPathDurabilityUncertain;
}

test "retry cannot accept an existing entry left by failed parent fsync" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const parent = try tmp.dir.openDir(io, ".", .{ .iterate = true, .follow_symlinks = false });
    defer parent.close(io);
    try std.testing.expectError(error.VaultPathDurabilityUncertain, openChildUsing(parent, io, "rediwm", true, failedParentSync));
    const created = try parent.openDir(io, "rediwm", .{ .follow_symlinks = false });
    created.close(io);
    // A second failure must still fail, even though mkdir now sees EEXIST.
    try std.testing.expectError(error.VaultPathDurabilityUncertain, openChildUsing(parent, io, "rediwm", true, failedParentSync));
    const durable = try openChild(parent, io, "rediwm", true);
    durable.close(io);
}


test "fresh home creates only fixed private default vault directories without a snapshot" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectError(error.FileNotFound, tmp.dir.openDir(io, ".local", .{}));
    const dir = try openAtHome(tmp.dir, io);
    defer dir.close(io);
    const info = fs.statFd(dir.handle) orelse return error.VaultStatFailed;
    try std.testing.expectEqual(@as(u32, 0o700), info.mode & 0o777);
    const vault = try store.Store.init(dir, io, std.testing.allocator);
    defer vault.deinit();
    try std.testing.expectEqual(store.Presence.absent, try vault.presence());
    const again = try openAtHome(tmp.dir, io);
    defer again.close(io);
}

test "default data root refuses substituted .local and share directories" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "target", .fromMode(0o700));
    try tmp.dir.symLink(io, "target", ".local", .{});
    try std.testing.expectError(error.UnsafeVaultPath, openAtHome(tmp.dir, io));
    const target = try tmp.dir.openDir(io, "target", .{ .follow_symlinks = false });
    defer target.close(io);
    try std.testing.expectError(error.FileNotFound, target.openDir(io, "share", .{}));
    try tmp.dir.deleteFile(io, ".local");
    try tmp.dir.createDir(io, ".local", .fromMode(0o700));
    const local = try tmp.dir.openDir(io, ".local", .{ .iterate = true, .follow_symlinks = false });
    defer local.close(io);
    try local.symLink(io, "../target", "share", .{});
    try std.testing.expectError(error.UnsafeVaultPath, openAtHome(tmp.dir, io));
    try std.testing.expectError(error.FileNotFound, target.openDir(io, "rediwm", .{}));
}
