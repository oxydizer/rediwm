//! Automatic scheduling elevation of the compositor thread.
//!
//! Preference order (Mutter's RTKit integration, KWin's policy):
//! 1. RTKit `MakeThreadRealtime` at the system's minimum `SCHED_RR` priority,
//!    after lowering `RLIMIT_RTTIME` to the lesser of 200 ms and RTKit's maximum;
//! 2. direct minimum-priority `SCHED_RR`, when the process may set it itself
//!    (`RLIMIT_RTPRIO` or an existing capability) and the runtime limit and
//!    guard are in place;
//! 3. nice -5 through RTKit `MakeThreadHighPriority`, else set directly;
//! 4. normal scheduling.
//!
//! Every real-time path needs the runtime limit and the `SIGXCPU` guard
//! first (`platform.scheduling`); without them it is skipped. RTKit applies
//! `SCHED_RESET_ON_FORK` itself and keeps its own limits and canary watchdog.
//! Failure is never fatal. A startup compatibility check or explicit opt-out
//! can suppress both real-time paths without suppressing the nice fallback.
//! One startup line reports the effective policy, priority, nice, mechanism and the fallback
//! reasons; a guard demotion is reported once.
//!
//! The requests run on the compositor thread from the event loop, so the
//! thread elevated is the one that runs it. D-Bus calls are asynchronous.
const std = @import("std");
const dbus = @import("dbus");
const wire = dbus.wire;
const wl = @import("wayland").server.wl;
const platform = @import("platform");
const sched = platform.scheduling;

const log = std.log.scoped(.scheduling);

pub const preferred_nice = -5;
/// RTKit's default `RTTimeUSecMax`; also our ceiling for more permissive daemons.
pub const direct_runtime_limit_us: u64 = 200_000;

pub const rtkit_service = "org.freedesktop.RealtimeKit1";
const rtkit_path = "/org/freedesktop/RealtimeKit1";
const properties = "org.freedesktop.DBus.Properties";
const call_timeout_ms = 5000;
const compatibility_timeout_ms = 1000;
const systemd_service = "org.freedesktop.systemd1";
const systemd_path = "/org/freedesktop/systemd1";
const ananicy_unit = "ananicy-cpp.service";

pub const Mechanism = enum { none, rtkit, direct };

pub const Reason = enum {
    unsupported_platform,
    greeter,
    runtime_guard_unavailable,
    ananicy_realtime_conflict,
    ananicy_status_unknown,
    realtime_disabled,
    rtkit_unreachable,
    rtkit_limits_unusable,
    rtkit_priority_above_maximum,
    runtime_limit_failed,
    rtkit_realtime_refused,
    rtkit_realtime_indeterminate,
    rtkit_realtime_not_applied,
    direct_realtime_denied,
    rtkit_high_priority_refused,
    rtkit_high_priority_indeterminate,
    direct_high_priority_denied,

    pub fn text(self: Reason) []const u8 {
        return switch (self) {
            .unsupported_platform => "not supported on this platform",
            .greeter => "greeter",
            .runtime_guard_unavailable => "real-time guard unavailable",
            .ananicy_realtime_conflict => "ananicy-cpp not stopped; effective cgroup realtime workaround not known safe (RR requests suppressed)",
            .ananicy_status_unknown => "cannot establish ananicy-cpp unit inactive (RR requests suppressed)",
            .realtime_disabled => "REDIWM_DISABLE_REALTIME=1 (RR requests suppressed)",
            .rtkit_unreachable => "RTKit unreachable",
            .rtkit_limits_unusable => "RTKit limits unusable",
            .rtkit_priority_above_maximum => "minimum SCHED_RR priority above RTKit maximum",
            .runtime_limit_failed => "RLIMIT_RTTIME not set",
            .rtkit_realtime_refused => "RTKit refused real time",
            .rtkit_realtime_indeterminate => "RTKit real-time request unanswered",
            .rtkit_realtime_not_applied => "RTKit accepted real time but it is not in effect",
            .direct_realtime_denied => "SCHED_RR not permitted",
            .rtkit_high_priority_refused => "RTKit refused high priority",
            .rtkit_high_priority_indeterminate => "RTKit high-priority request unanswered",
            .direct_high_priority_denied => "negative nice not permitted",
        };
    }
};

/// RTKit's published limits.
pub const Limits = struct {
    rttime_usec_max: i64,
    max_realtime_priority: i32,
    min_nice_level: i32,
};

/// The OS operations the sequencer uses; tests substitute fakes.
pub const Ops = struct {
    context: ?*anyopaque = null,
    min_realtime_priority: *const fn (?*anyopaque) sched.Error!i32 = osMinPriority,
    limit_runtime: *const fn (?*anyopaque, u64) sched.Error!void = osLimitRuntime,
    set_realtime: *const fn (?*anyopaque, i32) sched.Error!void = osSetRealtime,
    set_high_priority: *const fn (?*anyopaque, i32) sched.Error!void = osSetHighPriority,
    effective: *const fn (?*anyopaque) ?sched.State = osEffective,

    fn osMinPriority(_: ?*anyopaque) sched.Error!i32 {
        return sched.minRealtimePriority();
    }
    fn osLimitRuntime(_: ?*anyopaque, us: u64) sched.Error!void {
        return sched.limitRealtimeRuntime(us);
    }
    fn osSetRealtime(_: ?*anyopaque, priority: i32) sched.Error!void {
        return sched.setRealtime(priority);
    }
    fn osSetHighPriority(_: ?*anyopaque, nice: i32) sched.Error!void {
        return sched.setHighPriority(nice);
    }
    fn osEffective(_: ?*anyopaque) ?sched.State {
        return sched.current();
    }
};

/// How an RTKit request ended. A D-Bus error reply is an explicit refusal;
/// a timeout or a lost connection leaves the request possibly still to be
/// applied by the daemon.
pub const Outcome = enum { granted, refused, indeterminate };

fn realtime(state: ?sched.State) bool {
    const known = state orelse return false;
    return known.policy == .round_robin or known.policy == .fifo;
}

/// What the driver must do next.
pub const Action = union(enum) {
    rtkit_realtime: u32,
    rtkit_high_priority: i32,
    done,
};

/// The fallback chain, free of D-Bus and of real syscalls.
pub const Sequencer = struct {
    ops: Ops = .{},
    guard: bool = false,
    allow_realtime: bool = true,
    rtkit: ?Limits = null,
    mechanism: Mechanism = .none,
    /// An unanswered real-time request may still be applied: the runtime
    /// guard must stay installed.
    realtime_pending: bool = false,
    reasons: [10]Reason = undefined,
    reason_count: usize = 0,

    pub fn note(self: *Sequencer, reason: Reason) void {
        if (self.reason_count < self.reasons.len) {
            self.reasons[self.reason_count] = reason;
            self.reason_count += 1;
        }
    }

    /// Startup policy must be known before either real-time request.
    pub fn suppressRealtime(self: *Sequencer, reason: Reason) void {
        if (!self.allow_realtime) return;
        self.allow_realtime = false;
        self.note(reason);
    }

    pub fn fallbacks(self: *const Sequencer) []const Reason {
        return self.reasons[0..self.reason_count];
    }

    /// RTKit could not be reached or answered without usable limits.
    pub fn rtkitUnavailable(self: *Sequencer, reason: Reason) Action {
        self.note(reason);
        return self.direct();
    }

    pub fn rtkitLimits(self: *Sequencer, limits: Limits) Action {
        self.rtkit = limits;
        if (!self.allow_realtime) return self.highPriority();
        if (!self.guard) {
            self.note(.runtime_guard_unavailable);
            return self.highPriority();
        }
        if (limits.rttime_usec_max <= 0) {
            self.note(.rtkit_limits_unusable);
            return self.direct();
        }
        const priority = self.ops.min_realtime_priority(self.ops.context) catch {
            self.note(.unsupported_platform);
            return self.highPriority();
        };
        if (priority > limits.max_realtime_priority) {
            self.note(.rtkit_priority_above_maximum);
            return self.direct();
        }
        const maximum: u64 = @intCast(limits.rttime_usec_max);
        self.ops.limit_runtime(self.ops.context, @min(direct_runtime_limit_us, maximum)) catch {
            self.note(.runtime_limit_failed);
            return self.highPriority();
        };
        return .{ .rtkit_realtime = @intCast(priority) };
    }

    /// Reconciles with the effective scheduling before any fallback: what
    /// the kernel reports decides, not what the reply said.
    pub fn rtkitRealtimeDone(self: *Sequencer, outcome: Outcome) Action {
        if (realtime(self.ops.effective(self.ops.context))) {
            self.mechanism = .rtkit;
            return .done;
        }
        switch (outcome) {
            .granted => self.note(.rtkit_realtime_not_applied),
            .refused => self.note(.rtkit_realtime_refused),
            .indeterminate => {
                self.note(.rtkit_realtime_indeterminate);
                self.realtime_pending = true;
            },
        }
        return self.direct();
    }

    pub fn rtkitHighPriorityDone(self: *Sequencer, outcome: Outcome) Action {
        const state = self.ops.effective(self.ops.context);
        if (realtime(state) or (state != null and state.?.nice < 0)) {
            self.mechanism = .rtkit;
            return .done;
        }
        self.note(switch (outcome) {
            .granted, .refused => .rtkit_high_priority_refused,
            .indeterminate => .rtkit_high_priority_indeterminate,
        });
        return self.directHighPriority();
    }

    fn direct(self: *Sequencer) Action {
        if (!self.allow_realtime) return self.highPriority();
        if (!self.guard) {
            if (std.mem.indexOfScalar(Reason, self.fallbacks(), .runtime_guard_unavailable) == null)
                self.note(.runtime_guard_unavailable);
            return self.highPriority();
        }
        const priority = self.ops.min_realtime_priority(self.ops.context) catch {
            self.note(.unsupported_platform);
            return self.highPriority();
        };
        // The limit must hold before the policy changes; never elevate without it.
        self.ops.limit_runtime(self.ops.context, direct_runtime_limit_us) catch {
            self.note(.runtime_limit_failed);
            return self.highPriority();
        };
        self.ops.set_realtime(self.ops.context, priority) catch {
            self.note(.direct_realtime_denied);
            return self.highPriority();
        };
        self.mechanism = .direct;
        return .done;
    }

    fn highPriority(self: *Sequencer) Action {
        if (self.rtkit) |limits| {
            const nice = @max(preferred_nice, limits.min_nice_level);
            if (nice < 0) return .{ .rtkit_high_priority = nice };
        }
        return self.directHighPriority();
    }

    fn directHighPriority(self: *Sequencer) Action {
        self.ops.set_high_priority(self.ops.context, preferred_nice) catch {
            self.note(.direct_high_priority_denied);
            return .done;
        };
        self.mechanism = .direct;
        return .done;
    }
};

/// Process entry, before any thread or child: real time inherited across
/// `exec` (a restart, a late RTKit grant) arrives without the guard's
/// handler, which `exec` dropped.
pub const EntryOps = struct {
    effective: *const fn () ?sched.State = sched.current,
    set_normal: *const fn () sched.Error!void = sched.setNormal,
    limit_runtime: *const fn (u64) sched.Error!void = sched.limitRealtimeRuntime,
    install_guard: *const fn () sched.Error!std.posix.fd_t = sched.installRuntimeGuard,
};

pub const Inherited = enum { normal, demoted, guarded };

/// Normalize inherited scheduling before spawning workers. Retaining an
/// elevated policy requires reset-on-fork and, for RR or FIFO, a guard.
pub fn protectInheritedScheduling(ops: EntryOps) error{Unprotected}!Inherited {
    const inherited = ops.effective() orelse return error.Unprotected;
    // Early workers and autostarts precede the asynchronous RTKit request.
    // A runtime guard alone cannot stop a child inheriting the policy.
    if (!inherited.elevated()) return .normal;
    if (ops.set_normal()) |_| return .demoted else |_| {}
    const remaining = ops.effective() orelse return error.Unprotected;
    if (!remaining.elevated()) return .demoted;
    if (!remaining.reset_on_fork) return error.Unprotected;
    if (remaining.policy == .deadline) return error.Unprotected;
    if (!realtime(remaining)) return .normal;
    ops.limit_runtime(direct_runtime_limit_us) catch return error.Unprotected;
    _ = ops.install_guard() catch return error.Unprotected;
    return .guarded;
}

/// Set, for the rest of the process, once a real-time request's outcome is
/// unknown (no reply, or the connection went away first): RTKit may still
/// apply it at any time, so the runtime guard must stay installed and the
/// compositor must never `exec` (which drops the guard's handler). Shared by
/// every `Elevation` of the process, including those after in-place
/// restarts.
pub var realtime_unresolved = false;

/// False once a real-time request may still be applied.
pub fn restartMayExec() bool {
    return !realtime_unresolved;
}

/// Whether the runtime guard may be removed: only with the thread off real
/// time and no real-time request that could still land.
fn guardRemovable() bool {
    if (realtime_unresolved) return false;
    const state = sched.current() orelse return false;
    return !realtime(state);
}

/// Owns the RTKit connection and the guard's event source. Create on the
/// compositor thread just before the event loop runs; destroy before the
/// loop is destroyed.
pub const Elevation = struct {
    allocator: std.mem.Allocator,
    sequencer: Sequencer = .{},
    conn: ?*dbus.Connection = null,
    guard_fd: ?std.posix.fd_t = null,
    guard_source: ?*wl.EventSource = null,
    tid: u64,
    /// Outstanding property reads before the limits are known.
    reads: u8 = 0,
    limits: Limits = .{ .rttime_usec_max = 0, .max_realtime_priority = 0, .min_nice_level = 0 },
    finished: bool = false,
    timeout_ms: u32 = call_timeout_ms,
    /// An RTKit Make* request was sent and has not been answered.
    awaiting: ?enum { realtime, high_priority } = null,
    /// Set by `destroy`: replies completed by closing are ignored.
    closing: bool = false,

    pub fn start(allocator: std.mem.Allocator, loop: *wl.EventLoop, environ: std.process.Environ, greeter: bool) !*Elevation {
        const self = try allocator.create(Elevation);
        self.* = .{ .allocator = allocator, .tid = sched.threadId() };
        if (greeter) {
            self.sequencer.note(.greeter);
            self.finish();
            return self;
        }
        if (!sched.supports_elevation or sched.current() == null) {
            self.sequencer.note(.unsupported_platform);
            self.finish();
            return self;
        }
        if (environ.getPosix("REDIWM_DISABLE_REALTIME")) |value| {
            if (std.mem.eql(u8, value, "1")) self.sequencer.suppressRealtime(.realtime_disabled);
        }
        // Before any request. A guard kept by an in-place restart is reused.
        if (sched.installRuntimeGuard()) |fd| {
            self.guard_fd = fd;
            self.sequencer.guard = true;
            self.guard_source = loop.addFd(*Elevation, fd, .{ .readable = true }, onGuard, self) catch null;
        } else |_| {}
        const conn = dbus.Connection.openSystem(allocator, loop, environ) catch {
            self.run(self.sequencer.rtkitUnavailable(.rtkit_unreachable));
            return self;
        };
        self.begin(conn);
        return self;
    }

    /// Takes the bus connection and asks RTKit for its limits.
    pub fn begin(self: *Elevation, conn: *dbus.Connection) void {
        self.conn = conn;
        _ = conn.hello(self, onHello) catch self.run(self.sequencer.rtkitUnavailable(.rtkit_unreachable));
    }

    /// Shutdown and restart. Leaves real time first, while the guard still
    /// protects the thread. A real-time request still unanswered becomes
    /// unresolved: the guard stays installed and `restartMayExec` turns false.
    pub fn destroy(self: *Elevation) void {
        self.closing = true;
        if (self.awaiting == .realtime) realtime_unresolved = true;
        if (self.conn) |conn| conn.destroy();
        self.conn = null;
        if (sched.supports_elevation and realtime(sched.current())) {
            sched.setNormal() catch
                log.err("cannot leave real-time scheduling; keeping the runtime guard", .{});
        }
        if (guardRemovable()) self.removeGuard() else self.dropGuardSource();
        self.allocator.destroy(self);
    }

    fn removeGuard(self: *Elevation) void {
        self.dropGuardSource();
        sched.removeRuntimeGuard();
        self.guard_fd = null;
    }

    fn dropGuardSource(self: *Elevation) void {
        if (self.guard_source) |source| source.remove();
        self.guard_source = null;
    }

    fn run(self: *Elevation, action: Action) void {
        switch (action) {
            .done => self.finish(),
            // A request that could not be sent can never be applied.
            .rtkit_realtime => |priority| self.callRtkit("MakeThreadRealtime", "tu", .{ .unsigned = priority }) catch
                self.run(self.sequencer.rtkitRealtimeDone(.refused)),
            .rtkit_high_priority => |nice| self.callRtkit("MakeThreadHighPriority", "ti", .{ .signed = nice }) catch
                self.run(self.sequencer.rtkitHighPriorityDone(.refused)),
        }
    }

    const Value = union(enum) { unsigned: u32, signed: i32 };

    fn callRtkit(self: *Elevation, member: []const u8, signature: []const u8, value: Value) !void {
        const conn = self.conn orelse return error.Disconnected;
        var body: wire.Writer = .{ .allocator = self.allocator };
        defer body.deinit();
        try body.uint64(self.tid);
        switch (value) {
            .unsigned => |number| try body.uint32(number),
            .signed => |number| try body.int(i32, number),
        }
        const callback: dbus.Connection.Callback = if (value == .unsigned) onRealtime else onHighPriority;
        _ = try conn.call(rtkit_service, rtkit_path, rtkit_service, member, signature, &body, self, callback, self.timeout_ms);
        self.awaiting = if (value == .unsigned) .realtime else .high_priority;
    }

    fn finish(self: *Elevation) void {
        if (self.finished) return;
        self.finished = true;
        if (self.conn) |conn| conn.close();
        if (self.sequencer.realtime_pending) realtime_unresolved = true;
        // The guard exists only around real time, or while a real-time
        // request may still be applied.
        if (guardRemovable()) self.removeGuard();
        report(self.sequencer.mechanism, self.sequencer.fallbacks());
    }

    fn onHello(owner: ?*anyopaque, conn: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const self: *Elevation = @ptrCast(@alignCast(owner.?));
        if (self.closing or self.finished) return;
        const reply = result catch return self.run(self.sequencer.rtkitUnavailable(.rtkit_unreachable));
        if (reply.kind != .method_return) return self.run(self.sequencer.rtkitUnavailable(.rtkit_unreachable));
        if (!self.sequencer.allow_realtime) return self.readRtkitLimits(conn);
        // GetUnit does not load or start an absent unit. Never ask the
        // third-party daemon to act, and never use a disk config as evidence
        // of the daemon's *running* configuration (it can have been edited
        // or selected through ANANICY_CPP_CONF).
        var body: wire.Writer = .{ .allocator = self.allocator };
        defer body.deinit();
        body.string(ananicy_unit) catch return self.compatibilityUnknown(conn);
        _ = conn.callWithFlags(systemd_service, systemd_path, systemd_service ++ ".Manager", "GetUnit", "s", &body, self, onAnanicyUnit, compatibility_timeout_ms, wire.flag_no_auto_start) catch
            return self.compatibilityUnknown(conn);
    }

    fn compatibilityUnknown(self: *Elevation, conn: *dbus.Connection) void {
        self.sequencer.suppressRealtime(.ananicy_status_unknown);
        self.readRtkitLimits(conn);
    }

    fn onAnanicyUnit(owner: ?*anyopaque, conn: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const self: *Elevation = @ptrCast(@alignCast(owner.?));
        if (self.closing or self.finished) return;
        const reply = result catch return self.compatibilityUnknown(conn);
        if (reply.kind == .error_reply) {
            if (reply.headers.error_name) |name| {
                if (std.mem.eql(u8, name, systemd_service ++ ".NoSuchUnit") or
                    std.mem.eql(u8, name, "org.freedesktop.DBus.Error.ServiceUnknown") or
                    std.mem.eql(u8, name, "org.freedesktop.DBus.Error.NameHasNoOwner"))
                    return self.readRtkitLimits(conn);
            }
            return self.compatibilityUnknown(conn);
        }
        if (reply.kind != .method_return or !std.mem.eql(u8, reply.headers.signature, "o"))
            return self.compatibilityUnknown(conn);
        var reader = reply.body;
        const path = reader.objectPath() catch return self.compatibilityUnknown(conn);
        var body: wire.Writer = .{ .allocator = self.allocator };
        defer body.deinit();
        body.string(systemd_service ++ ".Unit") catch return self.compatibilityUnknown(conn);
        body.string("ActiveState") catch return self.compatibilityUnknown(conn);
        _ = conn.callWithFlags(systemd_service, path, properties, "Get", "ss", &body, self, onAnanicyState, compatibility_timeout_ms, wire.flag_no_auto_start) catch
            return self.compatibilityUnknown(conn);
    }

    fn onAnanicyState(owner: ?*anyopaque, conn: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const self: *Elevation = @ptrCast(@alignCast(owner.?));
        if (self.closing or self.finished) return;
        const reply = result catch return self.compatibilityUnknown(conn);
        if (reply.kind != .method_return or !std.mem.eql(u8, reply.headers.signature, "v"))
            return self.compatibilityUnknown(conn);
        var body = reply.body;
        const sig = body.variant() catch return self.compatibilityUnknown(conn);
        if (!std.mem.eql(u8, sig, "s")) return self.compatibilityUnknown(conn);
        const state = body.string() catch return self.compatibilityUnknown(conn);
        // Everything except a proven stopped/failed unit is potentially
        // running: this includes activation and shutdown transitions.
        if (!std.mem.eql(u8, state, "inactive") and !std.mem.eql(u8, state, "failed"))
            self.sequencer.suppressRealtime(.ananicy_realtime_conflict);
        self.readRtkitLimits(conn);
    }

    fn readRtkitLimits(self: *Elevation, conn: *dbus.Connection) void {
        // Properties.Get one at a time is what every RTKit version answers
        // (Mutter's fallback for daemons without GetAll).
        for ([_][]const u8{ "RTTimeUSecMax", "MaxRealtimePriority", "MinNiceLevel" }) |name| {
            var body: wire.Writer = .{ .allocator = self.allocator };
            defer body.deinit();
            body.string(rtkit_service) catch return self.run(self.sequencer.rtkitUnavailable(.rtkit_unreachable));
            body.string(name) catch return self.run(self.sequencer.rtkitUnavailable(.rtkit_unreachable));
            const callback: dbus.Connection.Callback = switch (name[1]) {
                'T' => onRuntimeLimit,
                'a' => onMaxPriority,
                else => onMinNice,
            };
            _ = conn.call(rtkit_service, rtkit_path, properties, "Get", "ss", &body, self, callback, call_timeout_ms) catch
                return self.run(self.sequencer.rtkitUnavailable(.rtkit_unreachable));
            self.reads += 1;
        }
    }

    fn onRuntimeLimit(owner: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        property(owner, result, "x", .runtime);
    }
    fn onMaxPriority(owner: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        property(owner, result, "i", .max_priority);
    }
    fn onMinNice(owner: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        property(owner, result, "i", .min_nice);
    }

    fn property(owner: ?*anyopaque, result: dbus.Connection.Failure!wire.Message, comptime sig: []const u8, comptime which: enum { runtime, max_priority, min_nice }) void {
        const self: *Elevation = @ptrCast(@alignCast(owner.?));
        if (self.closing or self.finished or self.reads == 0) return;
        self.reads -= 1;
        const value = readVariant(result, sig) orelse {
            // First failure decides; later replies find reads == 0.
            self.reads = 0;
            return self.run(self.sequencer.rtkitUnavailable(.rtkit_unreachable));
        };
        switch (which) {
            .runtime => self.limits.rttime_usec_max = value,
            .max_priority => self.limits.max_realtime_priority = @intCast(value),
            .min_nice => self.limits.min_nice_level = @intCast(value),
        }
        if (self.reads == 0) self.run(self.sequencer.rtkitLimits(self.limits));
    }

    fn readVariant(result: dbus.Connection.Failure!wire.Message, comptime sig: []const u8) ?i64 {
        const reply = result catch return null;
        if (reply.kind != .method_return or !std.mem.eql(u8, reply.headers.signature, "v")) return null;
        var body = reply.body;
        const inner = body.variant() catch return null;
        if (!std.mem.eql(u8, inner, sig)) return null;
        return if (comptime std.mem.eql(u8, sig, "x"))
            body.int(i64) catch null
        else
            body.int(i32) catch null;
    }

    fn onRealtime(owner: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const self: *Elevation = @ptrCast(@alignCast(owner.?));
        if (self.closing or self.finished) return;
        self.awaiting = null;
        const outcome = outcomeOf(result);
        if (outcome == .indeterminate) realtime_unresolved = true;
        self.run(self.sequencer.rtkitRealtimeDone(outcome));
    }

    fn onHighPriority(owner: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const self: *Elevation = @ptrCast(@alignCast(owner.?));
        if (self.closing or self.finished) return;
        self.awaiting = null;
        self.run(self.sequencer.rtkitHighPriorityDone(outcomeOf(result)));
    }

    fn outcomeOf(result: dbus.Connection.Failure!wire.Message) Outcome {
        const reply = result catch return .indeterminate;
        return switch (reply.kind) {
            .method_return => .granted,
            .error_reply => blk: {
                if (reply.headers.error_name) |name| log.debug("RTKit: {s}", .{name});
                break :blk .refused;
            },
            else => .indeterminate,
        };
    }

    fn onGuard(fd: c_int, _: wl.EventMask, self: *Elevation) c_int {
        var count: u64 = 0;
        _ = std.posix.system.read(fd, std.mem.asBytes(&count), 8);
        if (sched.runtimeGuardTripped()) {
            log.warn("compositor thread exceeded its real-time runtime limit; now on normal scheduling", .{});
            // Normal now; keep the guard only for a request that may land.
            if (self.awaiting != .realtime and guardRemovable()) self.removeGuard();
        } else if (sched.runtimeGuardFailed()) {
            log.err("compositor thread exceeded its real-time runtime limit and could not be demoted", .{});
            self.dropGuardSource();
        }
        return 0;
    }
};

/// Logs the effective scheduling of the calling thread, read back from the
/// kernel rather than inferred from the request.
fn report(mechanism: Mechanism, reasons: []const Reason) void {
    var buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    for (reasons, 0..) |reason, i| {
        writer.print("{s}{s}", .{ if (i == 0) "" else "; ", reason.text() }) catch break;
    }
    const why = writer.buffered();
    const state = sched.current() orelse {
        log.info("compositor scheduling: unknown (could not read policy){s}{s}", .{ if (why.len != 0) "; " else "", why });
        return;
    };
    log.info("compositor scheduling: {t} priority {d} nice {d}{s} via {t}{s}{s}", .{
        state.policy,
        state.priority,
        state.nice,
        if (state.reset_on_fork) " reset-on-fork" else "",
        mechanism,
        if (why.len != 0) "; fallbacks: " else "",
        why,
    });
}

test {
    _ = @import("scheduling_tests.zig");
}
