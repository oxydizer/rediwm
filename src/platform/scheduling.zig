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
//!   a hard limit above its `RTTimeUSecMax`). The soft limit is half the
//!   hard: on `SIGXCPU` the guard drops the thread to normal scheduling
//!   before the hard limit's `SIGKILL`. This only honours the kernel's
//!   limit; RTKit's canary watchdog stays the watchdog;
//! * ambient `CAP_SYS_NICE` is lowered at startup, as KWin does, so no child
//!   inherits it.
//!
//! Linux only. Elsewhere every request reports `Unsupported` and nothing is
//! changed (FreeBSD elevation is a separate increment).
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const wake = @import("wake.zig");

const is_linux = builtin.os.tag == .linux;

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

/// Effective scheduling of the calling thread; null where not measured.
pub fn current() ?State {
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

/// Sets `RLIMIT_RTTIME` hard to at most `hard_us` (never raising it) and the
/// soft limit to half of the result, leaving the guard time to demote.
pub fn limitRealtimeRuntime(hard_us: u64) Error!void {
    if (!is_linux) return error.Unsupported;
    if (hard_us < 2) return error.Failed;
    var limit: linux.rlimit = undefined;
    if (linux.errno(linux.getrlimit(.RTTIME, &limit)) != .SUCCESS) return error.Failed;
    const hard = @min(limit.max, hard_us);
    const wanted: linux.rlimit = .{ .cur = hard / 2, .max = hard };
    return switch (linux.errno(linux.setrlimit(.RTTIME, &wanted))) {
        .SUCCESS => {},
        .PERM => error.PermissionDenied,
        else => error.Failed,
    };
}

/// Guard state shared with the signal handler. Only atomics and raw syscalls
/// are used there, so the handler stays async-signal-safe.
var guarded_tid = std.atomic.Value(i32).init(0);
var guard_wake = std.atomic.Value(i32).init(-1);
var guard_tripped = std.atomic.Value(bool).init(false);

/// Installs the `SIGXCPU` handler that demotes the elevated thread when its
/// real-time runtime reaches the soft limit, and returns a wake descriptor
/// the event loop polls to report it once. Must precede any elevation.
pub fn installRuntimeGuard() Error!std.posix.fd_t {
    if (!is_linux) return error.Unsupported;
    const fd = wake.create() orelse return error.Failed;
    guard_wake.store(fd, .release);
    guarded_tid.store(linux.gettid(), .release);
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = onRuntimeExceeded },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESTART,
    };
    std.posix.sigaction(.XCPU, &action, null);
    return fd;
}

/// True once the guard demoted the thread.
pub fn runtimeGuardTripped() bool {
    return guard_tripped.load(.acquire);
}

fn onRuntimeExceeded(_: std.posix.SIG) callconv(.c) void {
    const saved = std.c._errno().*;
    defer std.c._errno().* = saved;
    const tid = guarded_tid.load(.acquire);
    if (tid == 0) return;
    const param: linux.sched_param = .{ .priority = 0 };
    _ = linux.sched_setscheduler(tid, .{ .mode = .NORMAL, .RESET_ON_FORK = true }, &param);
    _ = linux.syscall3(.setpriority, 0, @as(usize, @intCast(tid)), 0);
    guard_tripped.store(true, .release);
    const fd = guard_wake.load(.acquire);
    if (fd >= 0) {
        const one: u64 = 1;
        _ = linux.write(fd, std.mem.asBytes(&one), 8);
    }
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

/// Back to `SCHED_OTHER` at nice 0 on the calling thread. Lowering never needs
/// privileges. Used before the compositor re-executes itself, because `exec`
/// keeps the policy but drops the guard's signal handler.
pub fn setNormal() void {
    if (!is_linux) return;
    const param: linux.sched_param = .{ .priority = 0 };
    _ = linux.sched_setscheduler(0, .{ .mode = .NORMAL }, &param);
    const state = current() orelse return;
    if (state.nice < 0) _ = linux.syscall3(.setpriority, 0, @as(usize, @intCast(linux.gettid())), 0);
}

test "current reports the calling thread's normal scheduling" {
    if (!is_linux) return error.SkipZigTest;
    const state = current().?;
    try std.testing.expect(state.policy != .unknown);
    try std.testing.expect(try minRealtimePriority() >= 1);
}

test "elevation creates only normal threads and children" {
    if (!is_linux) return error.SkipZigTest;
    // A private thread does the elevating so the test runner stays normal.
    const Probe = struct {
        mechanism: enum { none, realtime, high_priority } = .none,
        thread_state: ?State = null,
        child_status: u32 = 0xffff,
        elevated: ?State = null,

        fn run(self: *@This()) void {
            limitRealtimeRuntime(200_000) catch {};
            if (setRealtime(minRealtimePriority() catch return)) |_| {
                self.mechanism = .realtime;
            } else |_| {
                if (setHighPriority(-5)) |_| {
                    self.mechanism = .high_priority;
                } else |_| return;
            }
            self.elevated = current();
            const thread = std.Thread.spawn(.{}, inspect, .{self}) catch return;
            thread.join();
            const pid = linux.fork();
            if (pid == 0) {
                // Child: exit 0 only when it starts normal at nice >= 0.
                const child = current() orelse linux.exit(2);
                linux.exit(if (child.policy == .normal and child.nice >= 0 and !child.reset_on_fork) 0 else 1);
            }
            var status: i32 = 0;
            _ = linux.waitpid(@intCast(pid), &status, 0);
            self.child_status = @bitCast(status);
            setNormal();
        }

        fn inspect(self: *@This()) void {
            self.thread_state = current();
        }
    };
    var probe: Probe = .{};
    const thread = try std.Thread.spawn(.{}, Probe.run, .{&probe});
    thread.join();
    if (probe.mechanism == .none) return error.SkipZigTest; // no privilege here
    try std.testing.expect(probe.elevated.?.elevated());
    try std.testing.expect(probe.elevated.?.reset_on_fork);
    const worker = probe.thread_state.?;
    try std.testing.expectEqual(Policy.normal, worker.policy);
    try std.testing.expect(worker.nice >= 0);
    try std.testing.expect(!worker.reset_on_fork);
    try std.testing.expect(linux.W.IFEXITED(probe.child_status));
    try std.testing.expectEqual(@as(u32, 0), linux.W.EXITSTATUS(probe.child_status));
}

/// Runs `body` in a forked child, since limits lowered there cannot be raised
/// again; returns its exit status (0 pass, 1 fail, 77 skip).
fn inChild(comptime body: fn () u8) !u8 {
    const pid = linux.fork();
    if (pid == 0) linux.exit_group(body());
    var status: i32 = 0;
    _ = linux.waitpid(@intCast(pid), &status, 0);
    const raw: u32 = @bitCast(status);
    if (!linux.W.IFEXITED(raw)) return error.ChildKilled;
    return linux.W.EXITSTATUS(raw);
}

test "the runtime limit never raises the hard limit and keeps the soft below it" {
    if (!is_linux) return error.SkipZigTest;
    const status = try inChild(struct {
        fn run() u8 {
            limitRealtimeRuntime(200_000) catch return 77;
            var after: linux.rlimit = undefined;
            _ = linux.getrlimit(.RTTIME, &after);
            if (after.max > 200_000 or after.cur != after.max / 2) return 1;
            // A larger request later never raises it.
            limitRealtimeRuntime(1_000_000) catch return 1;
            var again: linux.rlimit = undefined;
            _ = linux.getrlimit(.RTTIME, &again);
            return if (again.max == after.max) 0 else 1;
        }
    }.run);
    if (status == 77) return error.SkipZigTest;
    try std.testing.expectEqual(@as(u8, 0), status);
}

test "exhausting the soft runtime limit demotes the thread instead of killing the process" {
    if (!is_linux) return error.SkipZigTest;
    const status = try inChild(struct {
        fn run() u8 {
            // 20 ms soft, 40 ms hard: a busy loop crosses the soft limit.
            limitRealtimeRuntime(40_000) catch return 77;
            _ = installRuntimeGuard() catch return 1;
            setRealtime(minRealtimePriority() catch return 1) catch return 77;
            const started = @import("clock.zig").monotonicNs();
            while (!runtimeGuardTripped()) {
                // Never blocks, so real-time runtime accumulates.
                if (@import("clock.zig").monotonicNs() - started > 2 * std.time.ns_per_s) return 1;
            }
            const state = current() orelse return 1;
            return if (state.policy == .normal and state.nice == 0) 0 else 1;
        }
    }.run);
    if (status == 77) return error.SkipZigTest;
    try std.testing.expectEqual(@as(u8, 0), status);
}
