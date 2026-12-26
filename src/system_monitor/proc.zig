//! The process list the System Monitor and the IPC `processes` command read.
//! This file is the interface: the record types and arithmetic come from
//! `proc_common.zig`, the reading from one backend chosen at compile time
//! (`proc_linux.zig` reads `/proc`, `proc_freebsd.zig` the `kern.proc` sysctls). A
//! backend provides:
//!
//! * `Process`: `open(pid)`, `close`, `stat(buf)`, `uids(buf)`, `exePath(buf)`.
//!   One open `Process` describes one task, so its three reads agree.
//! * `List`: `open()`, `next()` (a pid), `close()`.
//! * `cpuTotals(buf)`, `cpuCores(buf, out)`, `memoryTotals(buf)`, `systemStats(buf)`, `ticksPerSecond()`.
//!
//! No compositor, Wayland or UI dependencies.
const builtin = @import("builtin");
const common = @import("proc_common.zig");
const backend = switch (builtin.os.tag) {
    .linux => @import("proc_linux.zig"),
    .freebsd => @import("proc_freebsd.zig"),
    else => @compileError("the process list is not ported to this OS (docs/plans/freebsd.md)"),
};

pub const c = common.c;
pub const Error = common.Error;
pub const Identity = common.Identity;
pub const Stat = common.Stat;
pub const Uids = common.Uids;
pub const Cpu = common.Cpu;
pub const Core = common.Core;
pub const max_cores = common.max_cores;
pub const Memory = common.Memory;
pub const System = common.System;
pub const Network = common.Network;
pub const NetworkRate = common.NetworkRate;
pub const networkRate = common.networkRate;
pub const owned = common.owned;
pub const protectedName = common.protectedName;
pub const cpuPercent = common.cpuPercent;
pub const processPercent = common.processPercent;
pub const readAt = common.readAt;
pub const pageSize = common.pageSize;
pub const nowNs = common.nowNs;

pub const Process = backend.Process;
pub const List = backend.List;
/// Accept only an unambiguous, completed process-group snapshot. A gone
/// nonleader is harmless, but an unreadable group or partial enumeration
/// is not proof. The caller supplies a bounded inspector while the leader
/// identity is reserved; this is not an atomic containment proof.
pub fn onlyGroupLeader(list: anytype, leader: i32, inspector: anytype) bool {
    var seen_leader = false;
    while (true) {
        if (!inspector.withinDeadline()) return false;
        const pid = (list.nextChecked() catch return false) orelse return seen_leader and inspector.withinDeadline();
        const group = (inspector.group(pid) catch return false) orelse {
            if (pid == leader) return false;
            continue;
        };
        if (pid == leader) {
            if (group != leader) return false;
            seen_leader = true;
        } else if (group == leader) return false;
    }
}

pub const cpuTotals = backend.cpuTotals;
pub const cpuCores = backend.cpuCores;
pub const memoryTotals = backend.memoryTotals;
pub const systemStats = backend.systemStats;
pub const ticksPerSecond = backend.ticksPerSecond;
/// Listening sockets for the firewall helper: Linux only. FreeBSD callers run
/// `sockstat` instead (`firewall/sockets.zig` parses both).
pub const sockets = if (builtin.os.tag == .linux) @import("proc_linux_sockets.zig") else struct {};

/// One process's stat, or null if it is gone or unreadable. `name` points into `buf`.
pub fn readStat(pid: i32, buf: []u8) ?Stat {
    const process = Process.open(pid) catch return null;
    defer process.close();
    return process.stat(buf) catch null;
}

/// Path of a process in a terminal's foreground group, preferring the group leader.
/// RediTerm's PTY helper currently starts sessions on Linux.
pub fn cwdInGroup(group: i32, session: i32, buf: []u8) ?[]const u8 {
    if (builtin.os.tag == .linux) return backend.cwdInGroup(group, session, buf);
    return null;
}

/// Session processes and this one must never be signaled from the monitor.
/// An unreadable executable is an error, not "not protected".
pub fn isProtected(process: Process, pid: i32) Error!bool {
    if (pid <= 1 or pid == c.getpid()) return true;
    var buf: [4096]u8 = undefined;
    return protectedName(try process.exePath(&buf));
}

pub const Tree = common.Tree;
pub const descendants = backend.descendants;

/// FreeBSD's kqueue handles carry no start stamp; validate the snapshot after
/// opening one. Linux's tree uses zero and its pidfd remains the identity guard.
pub fn treeIdentityMatches(pid: i32, stamp: u64) bool {
    if (builtin.os.tag == .linux) return true;
    const process = Process.open(pid) catch return false;
    defer process.close();
    var buf: [256]u8 = undefined;
    return (process.stat(&buf) catch return false).start == stamp;
}
