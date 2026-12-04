//! Who is on the other end of a connected unix socket. Linux reads
//! SO_PEERCRED, FreeBSD LOCAL_PEERCRED. `peer.h` is the same contract for C
//! and C++.
//!
//! The answer names whoever made the other end, as of `connect` or
//! `socketpair`; it says nothing about who writes later (see `AGENTS.md`).
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

// std.os.linux issues Linux syscall numbers on any target, so a build for
// another OS must fail here and not ask its kernel something else.
comptime {
    if (builtin.os.tag != .linux and builtin.os.tag != .freebsd)
        @compileError("platform.peer is not ported to this OS yet (docs/plans/freebsd.md)");
}

pub const Credentials = struct {
    uid: std.posix.uid_t,
    pid: std.posix.pid_t,
};

/// The kernel's `struct ucred`.
const Ucred = extern struct {
    pid: std.posix.pid_t,
    uid: std.posix.uid_t,
    gid: std.posix.gid_t,
};

/// FreeBSD's `struct xucred` (`sys/ucred.h`): the first group is the effective
/// gid, and `cr_pid` shares its slot with an unused pointer.
const Xucred = extern struct {
    cr_version: c_uint,
    cr_uid: std.posix.uid_t,
    cr_ngroups: c_short,
    cr_groups: [16]std.posix.gid_t,
    cr_pid: extern union { unused: ?*anyopaque, pid: std.posix.pid_t },

    const version = 0;
    const sol_local = 0;
    const local_peercred = 1;
};

/// The user and process id of whoever made the other end of the connected unix
/// socket `fd`. Null when the kernel gives no answer (not a socket, not
/// connected, or no process id): callers refuse the peer.
pub fn of(fd: std.posix.fd_t) ?Credentials {
    switch (builtin.os.tag) {
        .linux => {
            var cred: Ucred = undefined;
            var len: linux.socklen_t = @sizeOf(Ucred);
            const result = linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.PEERCRED, @ptrCast(&cred), &len);
            if (linux.errno(result) != .SUCCESS or len != @sizeOf(Ucred)) return null;
            return .{ .uid = cred.uid, .pid = cred.pid };
        },
        .freebsd => {
            var cred: Xucred = undefined;
            var len: std.c.socklen_t = @sizeOf(Xucred);
            if (std.c.getsockopt(fd, Xucred.sol_local, Xucred.local_peercred, &cred, &len) != 0) return null;
            if (len != @sizeOf(Xucred) or cred.cr_version != Xucred.version) return null;
            // A kernel that does not fill cr_pid leaves it 0: no answer.
            if (cred.cr_pid.pid <= 0) return null;
            return .{ .uid = cred.cr_uid, .pid = cred.cr_pid.pid };
        },
        else => unreachable,
    }
}

/// Whether whoever made the other end of the connected unix socket `fd` runs
/// in a Flatpak sandbox: its root holds `/.flatpak-info`, which the sandbox
/// itself cannot hide. `error.Unclassifiable` is a peer that is gone or that
/// this process cannot see (a pid namespace, no pid): its credentials outlive
/// it and a child that inherited the socket may still write, so callers
/// refuse it. Anything unreadable short of "no such file" counts as
/// sandboxed: this answers "may it act for the user", and fails closed.
/// The compositor's IPC makes the same decision (`ipc/server.zig`).
pub fn sandboxed(fd: std.posix.fd_t) error{Unclassifiable}!bool {
    const cred = of(fd) orelse return error.Unclassifiable;
    if (cred.pid <= 0) return error.Unclassifiable;
    switch (builtin.os.tag) {
        .linux => {},
        // No Flatpak; jails are not a per-process sandbox an app sets up.
        .freebsd => return false,
        else => unreachable,
    }
    const child = @import("child.zig");
    const process: ?child.Handle = child.Handle.peer(fd) orelse child.Handle.open(cred.pid) catch null;
    defer if (process) |handle| handle.close();
    const gone = struct {
        fn check(handle: ?child.Handle, pid: std.posix.pid_t) bool {
            return if (handle) |h| h.exited() else !child.exists(pid);
        }
    }.check;
    if (gone(process, cred.pid)) return error.Unclassifiable;

    const system = std.posix.system;
    var path_buf: [32]u8 = undefined;
    const proc_path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}", .{cred.pid}, 0) catch return true;
    const proc_fd = system.open(proc_path, .{ .DIRECTORY = true, .CLOEXEC = true }, @as(std.posix.mode_t, 0));
    // Alive without a /proc entry: no procfs here, nothing to read.
    if (std.posix.errno(proc_fd) != .SUCCESS) return if (gone(process, cred.pid)) error.Unclassifiable else false;
    defer _ = system.close(proc_fd);
    const info = system.openat(proc_fd, "root/.flatpak-info", .{ .CLOEXEC = true }, @as(std.posix.mode_t, 0));
    switch (std.posix.errno(info)) {
        .SUCCESS => {
            _ = system.close(info);
            return true;
        },
        // The root we looked into must still be the peer's.
        .NOENT => return if (gone(process, cred.pid)) error.Unclassifiable else false,
        else => return true,
    }
}

test "this process, on the other end of a socketpair, is not sandboxed" {
    const sys = std.posix.system;
    var fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(sys.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC, 0, &fds)));
    defer for (fds) |fd| {
        _ = sys.close(fd);
    };
    try std.testing.expect(!try sandboxed(fds[0]));
    // No peer at all cannot be classified.
    try std.testing.expectError(error.Unclassifiable, sandboxed(-1));
}

test "both ends of a socketpair name this process" {
    const sys = std.posix.system;
    var fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(sys.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC, 0, &fds)));
    defer for (fds) |fd| {
        _ = sys.close(fd);
    };
    for (fds) |fd| {
        const peer = of(fd).?;
        try std.testing.expectEqual(sys.getuid(), peer.uid);
        try std.testing.expectEqual(sys.getpid(), peer.pid);
    }
}

test "a descriptor that is not a connected socket has no peer" {
    const sys = std.posix.system;
    try std.testing.expect(of(-1) == null);
    var fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(sys.pipe(&fds)));
    defer for (fds) |fd| {
        _ = sys.close(fd);
    };
    try std.testing.expect(of(fds[0]) == null);
}
