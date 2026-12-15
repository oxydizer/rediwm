//! Scheduling of the compositor thread, adapted from KWin's `gainRealTime`
//! (src/utils/realtime.cpp, KDE/kwin 3ae371ca) and Mutter's RTKit requests
//! (src/backends/native/meta-thread.c, GNOME/mutter fda760ca). No code is
//! copied; the mechanisms are:
//!
//! * real time is minimum-priority `SCHED_RR` with `SCHED_RESET_ON_FORK`, so
//!   threads and processes created by the elevated thread start normal;
//! * the conventional fallback is a negative nice under `SCHED_OTHER` with
//!   `SCHED_RESET_ON_FORK` set first, so children reset to nice 0;
//! * before any real-time request, `RLIMIT_RTTIME` is lowered (RTKit refuses
//!   a hard limit above its `RTTimeUSecMax`), keeping any stricter limit
//!   already set. The soft limit is at most half the hard: on `SIGXCPU` the
//!   guard drops the thread to normal scheduling before the hard limit's
//!   `SIGKILL`. This only honours the kernel's limit; RTKit's canary
//!   watchdog stays the watchdog. The guard is installed only around real
//!   time and forwards every other `SIGXCPU` (an `RLIMIT_CPU` warning) to
//!   the disposition it replaced;
//! * ambient `CAP_SYS_NICE` is lowered at startup, as KWin does, so no child
//!   inherits it.
//!
//! Linux elevation only. FreeBSD reports the native thread class and
//! process nice value without changing either.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const wake = @import("wake.zig");

const is_linux = builtin.os.tag == .linux;
pub const supports_elevation = is_linux;

pub const Error = error{ PermissionDenied, Unsupported, Failed };

pub const Policy = enum { normal, fifo, round_robin, batch, idle, deadline, unknown };

/// The calling thread's effective scheduling, as the kernel reports it.
pub const State = struct {
    policy: Policy,
    priority: i32,
    nice: i32,
    reset_on_fork: bool,

    pub fn elevated(self: State) bool {
        return switch (self.policy) {
            .fifo, .round_robin, .deadline => true,
            .normal, .batch => self.nice < 0,
            .idle, .unknown => false,
        };
    }
};

// FreeBSD sys/rtprio.h and sys/resource.h. Thread id zero selects the
// caller. Priority is the native value (smaller means higher for RT).
fn freebsdCurrent() ?State {
    const bsd = struct {
        const Rtprio = extern struct { class: c_ushort, priority: c_ushort };
        const RTP_LOOKUP = 0;
        const RTP_PRIO_REALTIME = 2;
        const RTP_PRIO_NORMAL = 3;
        const RTP_PRIO_IDLE = 4;
        const RTP_PRIO_FIFO = 8 | RTP_PRIO_REALTIME;
        const PRIO_PROCESS = 0;
        extern "c" fn rtprio_thread(function: c_int, tid: i32, result: *Rtprio) c_int;
        extern "c" fn getpriority(which: c_int, who: c_int) c_int;
    };
    var result: bsd.Rtprio = undefined;
    if (bsd.rtprio_thread(bsd.RTP_LOOKUP, 0, &result) != 0) return null;
    std.c._errno().* = 0; // -1 is also a valid nice value.
    const nice = bsd.getpriority(bsd.PRIO_PROCESS, 0);
    if (std.c.errno(nice) != .SUCCESS) return null;
    return .{
        .policy = switch (result.class) {
            bsd.RTP_PRIO_REALTIME => .round_robin,
            bsd.RTP_PRIO_FIFO => .fifo,
            bsd.RTP_PRIO_NORMAL => .normal,
            bsd.RTP_PRIO_IDLE => .idle,
            else => .unknown,
        },
        .priority = result.priority,
        .nice = nice,
        .reset_on_fork = false,
    };
}

/// Effective scheduling of the calling thread; null where not measured.
pub fn current() ?State {
    if (builtin.os.tag == .freebsd) return freebsdCurrent();
    if (!is_linux) return null;
    const raw = linux.sched_getscheduler(0);
    if (linux.errno(raw) != .SUCCESS) return null;
    const flags: u32 = @truncate(raw);
    var param: linux.sched_param = .{ .priority = 0 };
    if (linux.errno(linux.syscall2(.sched_getparam, 0, @intFromPtr(&param))) != .SUCCESS) return null;
    // The raw syscall returns 20 - nice.
    const nice_raw = linux.syscall2(.getpriority, 0, @as(usize, @intCast(linux.gettid())));
    if (linux.errno(nice_raw) != .SUCCESS) return null;
    return .{
        .policy = switch (flags & 0x7) {
            0 => .normal,
            1 => .fifo,
            2 => .round_robin,
            3 => .batch,
            5 => .idle,
            6 => .deadline,
            else => .unknown,
        },
        .priority = param.priority,
        .nice = 20 - @as(i32, @intCast(nice_raw)),
        .reset_on_fork = flags & reset_on_fork_bit != 0,
    };
}

const reset_on_fork_bit: u32 = 0x40000000;

pub fn threadId() u64 {
    return if (is_linux) @intCast(linux.gettid()) else 0;
}

/// The lowest `SCHED_RR` priority the system offers; never assumed.
pub fn minRealtimePriority() Error!i32 {
    if (!is_linux) return error.Unsupported;
    const result = linux.sched_get_priority_min(.{ .mode = .RR });
    if (linux.errno(result) != .SUCCESS) return error.Failed;
    return @intCast(result);
}

/// Lowers `CAP_SYS_NICE` from the ambient set so no child inherits it (KWin
/// does this first thing in main). Harmless when it is not set.
pub fn lowerAmbientNiceCapability() void {
    if (!is_linux) return;
    _ = linux.prctl(@backingInt(linux.PR.CAP_AMBIENT), linux.PR.CAP_AMBIENT_LOWER, linux.CAP.SYS_NICE, 0, 0);
}

/// Lowers `RLIMIT_RTTIME` for real time: the hard limit to at most `hard_us`
/// and the soft limit to at most half the resulting hard one. Limits already
/// stricter are kept. Fails unless the effective limits, read back, leave a
/// nonzero soft limit strictly below a hard limit within `hard_us`, which is
/// what the guard needs to act before `SIGKILL`.
pub fn limitRealtimeRuntime(hard_us: u64) Error!void {
    if (!is_linux) return error.Unsupported;
    if (hard_us < 2) return error.Failed;
    var limit: linux.rlimit = undefined;
    if (linux.errno(linux.getrlimit(.RTTIME, &limit)) != .SUCCESS) return error.Failed;
    const hard = @min(limit.max, hard_us);
    const wanted: linux.rlimit = .{ .cur = @min(limit.cur, hard / 2), .max = hard };
    switch (linux.errno(linux.setrlimit(.RTTIME, &wanted))) {
        .SUCCESS => {},
        .PERM => return error.PermissionDenied,
        else => return error.Failed,
    }
    var effective: linux.rlimit = undefined;
    if (linux.errno(linux.getrlimit(.RTTIME, &effective)) != .SUCCESS) return error.Failed;
    if (!usableRuntimeLimit(effective, hard_us)) return error.Failed;
}

fn usableRuntimeLimit(limit: linux.rlimit, hard_us: u64) bool {
    return limit.max <= hard_us and limit.cur > 0 and limit.cur < limit.max;
}

/// Guard state shared with the signal handler. The handler uses only these
/// atomics, raw syscalls and the saved previous action (written before the
/// handler is installed, read only while it is).
var guarded_tid = std.atomic.Value(i32).init(0);
var guard_tripped = std.atomic.Value(bool).init(false);
var guard_failed = std.atomic.Value(bool).init(false);
var guard_installed = false;
var previous_action: linux.Sigaction = undefined;
/// One close-on-exec descriptor for the process: a handler that already read
/// it can never write to a closed or reused descriptor, and a restart that
/// fails to exec reuses it. Created on first install.
var guard_wake = std.atomic.Value(i32).init(-1);

/// Installs the `SIGXCPU` handler that demotes the calling thread when its
/// real-time runtime reaches the soft limit, saving the disposition it
/// replaces. Returns the wake descriptor the event loop polls to report the
/// outcome once. Must precede any real-time elevation; pair with
/// `removeRuntimeGuard` once real time is not in effect. Installing while
/// installed (a guard kept across an in-place restart) only moves it to the
/// calling thread; the disposition saved first is kept.
pub fn installRuntimeGuard() Error!std.posix.fd_t {
    if (!is_linux) return error.Unsupported;
    if (guard_installed) {
        guarded_tid.store(linux.gettid(), .release);
        return guard_wake.load(.acquire);
    }
    var fd = guard_wake.load(.acquire);
    if (fd < 0) {
        fd = wake.create() orelse return error.Failed;
        guard_wake.store(fd, .release);
    }
    drainWake(fd);
    guard_tripped.store(false, .release);
    guard_failed.store(false, .release);
    guarded_tid.store(linux.gettid(), .release);
    var action: linux.Sigaction = .{
        .handler = .{ .sigaction = onRuntimeExceeded },
        .mask = linux.sigemptyset(),
        .flags = linux.SA.SIGINFO | linux.SA.RESTART,
    };
    if (linux.errno(linux.sigaction(.XCPU, &action, &previous_action)) != .SUCCESS) {
        guarded_tid.store(0, .release);
        return error.Failed;
    }
    guard_installed = true;
    return fd;
}

/// Restores the replaced `SIGXCPU` disposition and clears the guard state.
/// The caller must have left real time first. The descriptor stays open for
/// a later install; it is close-on-exec.
pub fn removeRuntimeGuard() void {
    if (!is_linux or !guard_installed) return;
    _ = linux.sigaction(.XCPU, &previous_action, null);
    guard_installed = false;
    guarded_tid.store(0, .release);
    guard_tripped.store(false, .release);
    guard_failed.store(false, .release);
    const fd = guard_wake.load(.acquire);
    if (fd >= 0) drainWake(fd);
}

pub fn runtimeGuardInstalled() bool {
    return guard_installed;
}

/// True once the guard demoted the thread and verified the syscalls succeeded.
pub fn runtimeGuardTripped() bool {
    return guard_tripped.load(.acquire);
}

/// True if the guard fired but could not demote; the hard limit then ends
/// the process.
pub fn runtimeGuardFailed() bool {
    return guard_failed.load(.acquire);
}

fn drainWake(fd: std.posix.fd_t) void {
    var count: u64 = 0;
    _ = linux.read(fd, std.mem.asBytes(&count), 8);
}

fn onRuntimeExceeded(sig: linux.SIG, info: *const linux.siginfo_t, context: ?*anyopaque) callconv(.c) void {
    const saved = std.c._errno().*;
    defer std.c._errno().* = saved;
    const tid = guarded_tid.load(.acquire);
    // RLIMIT_RTTIME only fires for a real-time thread; anything else (an
    // RLIMIT_CPU warning, a sent signal) keeps its previous meaning.
    if (tid == 0 or !realtimeOrUnknown(tid) or cpuLimitReached()) return forward(sig, info, context);
    const param: linux.sched_param = .{ .priority = 0 };
    // Reset-on-fork stays set: clearing it needs CAP_SYS_NICE.
    const demoted = linux.errno(linux.sched_setscheduler(tid, .{ .mode = .NORMAL, .RESET_ON_FORK = true }, &param)) == .SUCCESS and
        linux.errno(linux.syscall3(.setpriority, 0, @as(usize, @intCast(tid)), 0)) == .SUCCESS;
    if (demoted) guard_tripped.store(true, .release) else guard_failed.store(true, .release);
    const fd = guard_wake.load(.acquire);
    if (fd >= 0) {
        const one: u64 = 1;
        _ = linux.write(fd, std.mem.asBytes(&one), 8);
    }
}

/// A thread whose policy cannot be read is treated as real time, so a
/// failed demotion is reported rather than forwarded.
fn realtimeOrUnknown(tid: i32) bool {
    const raw = linux.sched_getscheduler(tid);
    if (linux.errno(raw) != .SUCCESS) return true;
    return switch (@as(u32, @truncate(raw)) & 0x7) {
        1, 2, 6 => true,
        else => false,
    };
}

/// `RLIMIT_CPU` raises `SIGXCPU` too; that one keeps its old meaning. The
/// kernel samples CPU time differently from this clock, so a scheduler
/// tick's worth of slack is allowed.
fn cpuLimitReached() bool {
    var limit: linux.rlimit = undefined;
    if (linux.errno(linux.getrlimit(.CPU, &limit)) != .SUCCESS) return false;
    if (limit.cur == linux.RLIM.INFINITY) return false;
    var used: linux.timespec = undefined;
    if (linux.errno(linux.clock_gettime(.PROCESS_CPUTIME_ID, &used)) != .SUCCESS) return false;
    const used_ns = @as(u64, @intCast(used.sec)) * std.time.ns_per_s + @as(u64, @intCast(used.nsec));
    return used_ns + 100 * std.time.ns_per_ms >= limit.cur *| std.time.ns_per_s;
}

/// Passes the signal to the disposition the guard replaced. A default action
/// is restored and the signal raised again, so it takes effect (terminating
/// the process) once this handler returns, exactly as before.
fn forward(sig: linux.SIG, info: *const linux.siginfo_t, context: ?*anyopaque) void {
    const previous = previous_action;
    if (previous.flags & linux.SA.SIGINFO != 0) {
        if (previous.handler.sigaction) |function| function(sig, info, context);
        return;
    }
    const handler = previous.handler.handler;
    if (handler == linux.SIG.IGN) return;
    if (handler == linux.SIG.DFL) {
        _ = linux.sigaction(sig, &previous, null);
        _ = linux.tgkill(linux.getpid(), linux.gettid(), sig);
        return;
    }
    if (handler) |function| function(sig);
}

/// Minimum-or-given priority `SCHED_RR | SCHED_RESET_ON_FORK` on the calling
/// thread. Requires the runtime limit and guard to be in place.
pub fn setRealtime(priority: i32) Error!void {
    if (!is_linux) return error.Unsupported;
    const param: linux.sched_param = .{ .priority = priority };
    return switch (linux.errno(linux.sched_setscheduler(0, .{ .mode = .RR, .RESET_ON_FORK = true }, &param))) {
        .SUCCESS => {},
        .PERM => error.PermissionDenied,
        else => error.Failed,
    };
}

/// `SCHED_OTHER | SCHED_RESET_ON_FORK`, then `nice` on the calling thread.
/// Reset-on-fork is set first so the nice value can never reach a child; if
/// it cannot be set, the nice value is not changed.
pub fn setHighPriority(nice: i32) Error!void {
    if (!is_linux) return error.Unsupported;
    const param: linux.sched_param = .{ .priority = 0 };
    if (linux.errno(linux.sched_setscheduler(0, .{ .mode = .NORMAL, .RESET_ON_FORK = true }, &param)) != .SUCCESS)
        return error.Failed;
    const result = linux.syscall3(.setpriority, 0, @as(usize, @intCast(linux.gettid())), @as(usize, @bitCast(@as(isize, nice))));
    return switch (linux.errno(result)) {
        .SUCCESS => {},
        .PERM, .ACCES => error.PermissionDenied,
        else => error.Failed,
    };
}

/// Back to `SCHED_OTHER` at nice 0 or above on the calling thread, keeping
/// `SCHED_RESET_ON_FORK` (clearing it needs `CAP_SYS_NICE`; lowering does
/// not). Fails unless the effective state, read back, is normal. Used before
/// the compositor re-executes itself, because `exec` keeps the policy but
/// drops the guard's handler, and at process entry for an inherited policy.
pub fn setNormal() Error!void {
    if (!is_linux) return;
    const param: linux.sched_param = .{ .priority = 0 };
    if (linux.errno(linux.sched_setscheduler(0, .{ .mode = .NORMAL, .RESET_ON_FORK = true }, &param)) != .SUCCESS)
        return error.Failed;
    const before = current() orelse return error.Failed;
    if (before.nice < 0 and linux.errno(linux.syscall3(.setpriority, 0, @as(usize, @intCast(linux.gettid())), 0)) != .SUCCESS)
        return error.Failed;
    const after = current() orelse return error.Failed;
    if (after.policy != .normal or after.nice < 0) return error.Failed;
}

test "current reports the calling thread's scheduling" {
    const state = current().?;
    try std.testing.expect(state.policy != .unknown);
    if (supports_elevation) try std.testing.expect(try minRealtimePriority() >= 1);
}

const skip_status: u8 = 77;

/// Runs `body` in a forked child, since limits, signal dispositions and
/// scheduling changed there cannot leak into the test runner; returns its
/// exit status (0 pass, `skip_status` skip, anything else fail).
fn inChild(comptime body: fn () u8) !u8 {
    const pid = linux.fork();
    if (pid == 0) linux.exit_group(body());
    return waitExit(@intCast(pid));
}

fn waitExit(pid: linux.pid_t) !u8 {
    var status: i32 = 0;
    _ = linux.waitpid(pid, &status, 0);
    const raw: u32 = @bitCast(status);
    if (!linux.W.IFEXITED(raw)) return error.ChildKilled;
    return linux.W.EXITSTATUS(raw);
}

fn expectChild(comptime body: fn () u8) !void {
    const status = try inChild(body);
    if (status == skip_status) return error.SkipZigTest;
    try std.testing.expectEqual(@as(u8, 0), status);
}

/// After elevation: a new thread and a forked child must start normal at
/// nice 0 or above, with reset-on-fork cleared (the kernel's reset).
fn createdNormal() u8 {
    const Inspect = struct {
        fn run(state: *?State) void {
            state.* = current();
        }
    };
    var thread_state: ?State = null;
    const thread = std.Thread.spawn(.{}, Inspect.run, .{&thread_state}) catch return 1;
    thread.join();
    const worker = thread_state orelse return 1;
    if (worker.policy != .normal or worker.nice < 0 or worker.reset_on_fork) return 2;
    const pid = linux.fork();
    if (pid == 0) {
        const child = current() orelse linux.exit_group(1);
        linux.exit_group(if (child.policy == .normal and child.nice >= 0 and !child.reset_on_fork) 0 else 1);
    }
    return if ((waitExit(@intCast(pid)) catch 1) == 0) 0 else 3;
}

test "threads and children of a SCHED_RR thread start on normal scheduling" {
    if (!is_linux) return error.SkipZigTest;
    try expectChild(struct {
        fn run() u8 {
            limitRealtimeRuntime(200_000) catch return skip_status;
            setRealtime(minRealtimePriority() catch return 1) catch return skip_status;
            const elevated = current() orelse return 1;
            if (elevated.policy != .round_robin or !elevated.reset_on_fork) return 4;
            return createdNormal();
        }
    }.run);
}

test "threads and children of a negative-nice thread start at nice 0" {
    if (!is_linux) return error.SkipZigTest;
    try expectChild(struct {
        fn run() u8 {
            setHighPriority(-5) catch return skip_status;
            const elevated = current() orelse return 1;
            if (elevated.policy != .normal or elevated.nice != -5 or !elevated.reset_on_fork) return 4;
            return createdNormal();
        }
    }.run);
}

test "the runtime limit keeps stricter limits and refuses unusable ones" {
    if (!is_linux) return error.SkipZigTest;
    try expectChild(struct {
        fn run() u8 {
            // Lowering needs no privilege.
            const strict: linux.rlimit = .{ .cur = 10_000, .max = 150_000 };
            if (linux.errno(linux.setrlimit(.RTTIME, &strict)) != .SUCCESS) return skip_status;
            limitRealtimeRuntime(200_000) catch return 1;
            var kept: linux.rlimit = undefined;
            _ = linux.getrlimit(.RTTIME, &kept);
            if (kept.cur != 10_000 or kept.max != 150_000) return 2;
            limitRealtimeRuntime(100_000) catch return 3;
            _ = linux.getrlimit(.RTTIME, &kept);
            if (kept.cur != 10_000 or kept.max != 100_000) return 4;
            // A zero soft limit leaves the guard no time: refused.
            const zero: linux.rlimit = .{ .cur = 0, .max = 100_000 };
            if (linux.errno(linux.setrlimit(.RTTIME, &zero)) != .SUCCESS) return 5;
            if (limitRealtimeRuntime(100_000)) |_| return 6 else |_| {}
            return 0;
        }
    }.run);
}

test "restart demotion keeps reset-on-fork and succeeds without privileges" {
    if (!is_linux) return error.SkipZigTest;
    try expectChild(struct {
        fn run() u8 {
            // Setting reset-on-fork and a positive nice needs no privilege;
            // clearing the flag would, so demotion must keep it.
            const param: linux.sched_param = .{ .priority = 0 };
            if (linux.errno(linux.sched_setscheduler(0, .{ .mode = .NORMAL, .RESET_ON_FORK = true }, &param)) != .SUCCESS) return 1;
            _ = linux.syscall3(.setpriority, 0, @as(usize, @intCast(linux.gettid())), 3);
            setNormal() catch return 2;
            const state = current() orelse return 3;
            return if (state.policy == .normal and state.reset_on_fork and state.nice >= 0) 0 else 4;
        }
    }.run);
}

test "restart demotion leaves SCHED_RR after privileges are dropped" {
    if (!is_linux) return error.SkipZigTest;
    try expectChild(struct {
        fn run() u8 {
            limitRealtimeRuntime(200_000) catch return skip_status;
            setRealtime(minRealtimePriority() catch return 1) catch return skip_status;
            // An unprivileged compositor demotes itself: drop to nobody.
            if (linux.errno(linux.setresgid(65534, 65534, 65534)) != .SUCCESS) return skip_status;
            if (linux.errno(linux.setresuid(65534, 65534, 65534)) != .SUCCESS) return skip_status;
            setNormal() catch return 2;
            const state = current() orelse return 3;
            return if (state.policy == .normal and state.reset_on_fork and state.nice == 0) 0 else 4;
        }
    }.run);
}

test "the runtime guard restores the replaced disposition and reinstalls cleanly" {
    if (!is_linux) return error.SkipZigTest;
    try expectChild(struct {
        fn run() u8 {
            const ignore: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 };
            _ = linux.sigaction(.XCPU, &ignore, null);
            const fd = installRuntimeGuard() catch return 1;
            // Installing again keeps the disposition saved first.
            if ((installRuntimeGuard() catch return 2) != fd) return 2;
            var active: linux.Sigaction = undefined;
            _ = linux.sigaction(.XCPU, null, &active);
            if (active.handler.sigaction != onRuntimeExceeded) return 3;
            removeRuntimeGuard();
            if (runtimeGuardInstalled() or guarded_tid.load(.acquire) != 0) return 4;
            var restored: linux.Sigaction = undefined;
            _ = linux.sigaction(.XCPU, null, &restored);
            if (restored.handler.handler != linux.SIG.IGN) return 5;
            // A failed restart installs again on the same descriptor.
            const again = installRuntimeGuard() catch return 6;
            if (again != fd) return 7;
            removeRuntimeGuard();
            return 0;
        }
    }.run);
}

test "a CPU-time limit still ends the process while the guard is installed" {
    if (!is_linux) return error.SkipZigTest;
    const pid = linux.fork();
    if (pid == 0) {
        _ = installRuntimeGuard() catch linux.exit_group(1);
        const cpu: linux.rlimit = .{ .cur = 1, .max = 5 };
        _ = linux.setrlimit(.CPU, &cpu);
        var spin: u64 = 0;
        while (true) spin +%= 1; // ended by SIGXCPU's default action
    }
    var status: i32 = 0;
    _ = linux.waitpid(@intCast(pid), &status, 0);
    const raw: u32 = @bitCast(status);
    try std.testing.expect(linux.W.IFSIGNALED(raw));
    try std.testing.expectEqual(linux.SIG.XCPU, linux.W.TERMSIG(raw));
}

test "a demotion whose syscalls fail is reported as failed, not tripped" {
    if (!is_linux) return error.SkipZigTest;
    try expectChild(struct {
        fn run() u8 {
            _ = installRuntimeGuard() catch return 1;
            // No such thread: sched_setscheduler fails with ESRCH.
            guarded_tid.store(std.math.maxInt(i32) - 1, .release);
            _ = linux.tgkill(linux.getpid(), linux.gettid(), .XCPU);
            if (runtimeGuardTripped()) return 2;
            return if (runtimeGuardFailed()) 0 else 3;
        }
    }.run);
}

test "exhausting the soft runtime limit demotes the thread instead of killing the process" {
    if (!is_linux) return error.SkipZigTest;
    try expectChild(struct {
        fn run() u8 {
            // 20 ms soft, 40 ms hard: a busy loop crosses the soft limit.
            limitRealtimeRuntime(40_000) catch return skip_status;
            _ = installRuntimeGuard() catch return 1;
            setRealtime(minRealtimePriority() catch return 1) catch return skip_status;
            const started = @import("clock.zig").monotonicNs();
            while (!runtimeGuardTripped()) {
                if (runtimeGuardFailed()) return 2;
                // Never blocks, so real-time runtime accumulates.
                if (@import("clock.zig").monotonicNs() - started > 2 * std.time.ns_per_s) return 3;
            }
            const state = current() orelse return 4;
            return if (state.policy == .normal and state.nice == 0 and state.reset_on_fork) 0 else 5;
        }
    }.run);
}
