//! Automatic scheduling elevation of the compositor thread.
//!
//! Preference order (Mutter's RTKit integration, KWin's policy):
//! 1. RTKit `MakeThreadRealtime` at the system's minimum `SCHED_RR` priority,
//!    after lowering `RLIMIT_RTTIME` to RTKit's `RTTimeUSecMax`;
//! 2. direct minimum-priority `SCHED_RR`, when the process may set it itself
//!    (`RLIMIT_RTPRIO` or an existing capability) and the runtime limit and
//!    guard are in place;
//! 3. nice -5 through RTKit `MakeThreadHighPriority`, else set directly;
//! 4. normal scheduling.
//!
//! Every real-time path needs the runtime limit and the `SIGXCPU` guard
//! first (`platform.scheduling`); without them it is skipped. RTKit applies
//! `SCHED_RESET_ON_FORK` itself and keeps its own limits and canary watchdog.
//! Failure is never fatal and nothing is configurable. One startup line
//! reports the effective policy, priority, nice, mechanism and the fallback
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
/// RTKit's default `RTTimeUSecMax`; the bound used when RTKit is absent.
pub const direct_runtime_limit_us: u64 = 200_000;

const rtkit_service = "org.freedesktop.RealtimeKit1";
const rtkit_path = "/org/freedesktop/RealtimeKit1";
const properties = "org.freedesktop.DBus.Properties";
const call_timeout_ms = 5000;

pub const Mechanism = enum { none, rtkit, direct };

pub const Reason = enum {
    unsupported_platform,
    greeter,
    runtime_guard_unavailable,
    rtkit_unreachable,
    rtkit_limits_unusable,
    rtkit_priority_above_maximum,
    runtime_limit_failed,
    rtkit_realtime_refused,
    direct_realtime_denied,
    rtkit_high_priority_refused,
    direct_high_priority_denied,

    pub fn text(self: Reason) []const u8 {
        return switch (self) {
            .unsupported_platform => "not supported on this platform",
            .greeter => "greeter",
            .runtime_guard_unavailable => "real-time guard unavailable",
            .rtkit_unreachable => "RTKit unreachable",
            .rtkit_limits_unusable => "RTKit limits unusable",
            .rtkit_priority_above_maximum => "minimum SCHED_RR priority above RTKit maximum",
            .runtime_limit_failed => "RLIMIT_RTTIME not set",
            .rtkit_realtime_refused => "RTKit refused real time",
            .direct_realtime_denied => "SCHED_RR not permitted",
            .rtkit_high_priority_refused => "RTKit refused high priority",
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
};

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
    rtkit: ?Limits = null,
    mechanism: Mechanism = .none,
    reasons: [8]Reason = undefined,
    reason_count: usize = 0,

    pub fn note(self: *Sequencer, reason: Reason) void {
        if (self.reason_count < self.reasons.len) {
            self.reasons[self.reason_count] = reason;
            self.reason_count += 1;
        }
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
        self.ops.limit_runtime(self.ops.context, @intCast(limits.rttime_usec_max)) catch {
            self.note(.runtime_limit_failed);
            return self.highPriority();
        };
        return .{ .rtkit_realtime = @intCast(priority) };
    }

    pub fn rtkitRealtimeDone(self: *Sequencer, granted: bool) Action {
        if (granted) {
            self.mechanism = .rtkit;
            return .done;
        }
        self.note(.rtkit_realtime_refused);
        return self.direct();
    }

    pub fn rtkitHighPriorityDone(self: *Sequencer, granted: bool) Action {
        if (granted) {
            self.mechanism = .rtkit;
            return .done;
        }
        self.note(.rtkit_high_priority_refused);
        return self.directHighPriority();
    }

    fn direct(self: *Sequencer) Action {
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

    pub fn start(allocator: std.mem.Allocator, loop: *wl.EventLoop, environ: std.process.Environ, greeter: bool) !*Elevation {
        // KWin lowers this first: a distribution may set it ambient.
        sched.lowerAmbientNiceCapability();
        const self = try allocator.create(Elevation);
        self.* = .{ .allocator = allocator, .tid = sched.threadId() };
        if (greeter) {
            self.sequencer.note(.greeter);
            self.finish();
            return self;
        }
        if (sched.current() == null) {
            self.sequencer.note(.unsupported_platform);
            self.finish();
            return self;
        }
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
    fn begin(self: *Elevation, conn: *dbus.Connection) void {
        self.conn = conn;
        _ = conn.hello(self, onHello) catch self.run(self.sequencer.rtkitUnavailable(.rtkit_unreachable));
    }

    pub fn destroy(self: *Elevation) void {
        if (self.conn) |conn| conn.destroy();
        if (self.guard_source) |source| source.remove();
        // The descriptor stays open: the handler may still write to it.
        self.allocator.destroy(self);
    }

    fn run(self: *Elevation, action: Action) void {
        switch (action) {
            .done => self.finish(),
            .rtkit_realtime => |priority| self.callRtkit("MakeThreadRealtime", "tu", .{ .unsigned = priority }) catch
                self.run(self.sequencer.rtkitRealtimeDone(false)),
            .rtkit_high_priority => |nice| self.callRtkit("MakeThreadHighPriority", "ti", .{ .signed = nice }) catch
                self.run(self.sequencer.rtkitHighPriorityDone(false)),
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
        _ = try conn.call(rtkit_service, rtkit_path, rtkit_service, member, signature, &body, self, callback, call_timeout_ms);
    }

    fn finish(self: *Elevation) void {
        if (self.finished) return;
        self.finished = true;
        if (self.conn) |conn| conn.close();
        report(self.sequencer.mechanism, self.sequencer.fallbacks());
    }

    fn onHello(owner: ?*anyopaque, conn: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const self: *Elevation = @ptrCast(@alignCast(owner.?));
        const reply = result catch return self.run(self.sequencer.rtkitUnavailable(.rtkit_unreachable));
        if (reply.kind != .method_return) return self.run(self.sequencer.rtkitUnavailable(.rtkit_unreachable));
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
        if (self.finished or self.reads == 0) return;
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
        if (self.finished) return;
        self.run(self.sequencer.rtkitRealtimeDone(granted(result)));
    }

    fn onHighPriority(owner: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const self: *Elevation = @ptrCast(@alignCast(owner.?));
        if (self.finished) return;
        self.run(self.sequencer.rtkitHighPriorityDone(granted(result)));
    }

    fn granted(result: dbus.Connection.Failure!wire.Message) bool {
        const reply = result catch return false;
        if (reply.kind == .method_return) return true;
        if (reply.headers.error_name) |name| log.debug("RTKit: {s}", .{name});
        return false;
    }

    fn onGuard(fd: c_int, _: wl.EventMask, self: *Elevation) c_int {
        var count: u64 = 0;
        _ = std.posix.system.read(fd, std.mem.asBytes(&count), 8);
        if (self.guard_source) |source| source.remove();
        self.guard_source = null;
        log.warn("compositor thread exceeded its real-time runtime limit; now on normal scheduling", .{});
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
        log.info("compositor scheduling: normal (not measured on this platform){s}{s}", .{ if (why.len != 0) "; " else "", why });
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

const Fake = struct {
    min_priority: sched.Error!i32 = 1,
    limit: sched.Error!void = {},
    realtime: sched.Error!void = error.PermissionDenied,
    high_priority: sched.Error!void = error.PermissionDenied,
    limited_us: ?u64 = null,
    realtime_priority: ?i32 = null,
    nice: ?i32 = null,

    fn ops(self: *Fake) Ops {
        return .{
            .context = self,
            .min_realtime_priority = minPriority,
            .limit_runtime = limitRuntime,
            .set_realtime = setRealtime,
            .set_high_priority = setHighPriority,
        };
    }
    fn from(context: ?*anyopaque) *Fake {
        return @ptrCast(@alignCast(context.?));
    }
    fn minPriority(context: ?*anyopaque) sched.Error!i32 {
        return from(context).min_priority;
    }
    fn limitRuntime(context: ?*anyopaque, us: u64) sched.Error!void {
        try from(context).limit;
        from(context).limited_us = us;
    }
    fn setRealtime(context: ?*anyopaque, priority: i32) sched.Error!void {
        const fake = from(context);
        // Never elevated without the limit in place.
        if (fake.limited_us == null) return error.Failed;
        try fake.realtime;
        fake.realtime_priority = priority;
    }
    fn setHighPriority(context: ?*anyopaque, nice: i32) sched.Error!void {
        try from(context).high_priority;
        from(context).nice = nice;
    }
};

const rtkit_defaults: Limits = .{ .rttime_usec_max = 200_000, .max_realtime_priority = 20, .min_nice_level = -15 };

test "RTKit grants minimum-priority real time after the runtime limit is set" {
    var fake: Fake = .{ .min_priority = 1 };
    var sequencer: Sequencer = .{ .ops = fake.ops(), .guard = true };
    const action = sequencer.rtkitLimits(rtkit_defaults);
    try std.testing.expectEqual(Action{ .rtkit_realtime = 1 }, action);
    try std.testing.expectEqual(@as(?u64, 200_000), fake.limited_us);
    try std.testing.expectEqual(Action.done, sequencer.rtkitRealtimeDone(true));
    try std.testing.expectEqual(Mechanism.rtkit, sequencer.mechanism);
    try std.testing.expectEqual(@as(usize, 0), sequencer.fallbacks().len);
}

test "missing RTKit falls back to direct real time when permitted" {
    var fake: Fake = .{ .realtime = {} };
    var sequencer: Sequencer = .{ .ops = fake.ops(), .guard = true };
    try std.testing.expectEqual(Action.done, sequencer.rtkitUnavailable(.rtkit_unreachable));
    try std.testing.expectEqual(Mechanism.direct, sequencer.mechanism);
    try std.testing.expectEqual(@as(?i32, 1), fake.realtime_priority);
    try std.testing.expectEqual(@as(?u64, direct_runtime_limit_us), fake.limited_us);
    try std.testing.expectEqualSlices(Reason, &.{.rtkit_unreachable}, sequencer.fallbacks());
}

test "denied real time falls back to nice -5, then to normal" {
    var fake: Fake = .{ .high_priority = {} };
    var sequencer: Sequencer = .{ .ops = fake.ops(), .guard = true };
    try std.testing.expectEqual(Action.done, sequencer.rtkitUnavailable(.rtkit_unreachable));
    try std.testing.expectEqual(@as(?i32, -5), fake.nice);
    try std.testing.expectEqual(Mechanism.direct, sequencer.mechanism);

    var denied: Fake = .{};
    var normal: Sequencer = .{ .ops = denied.ops(), .guard = true };
    try std.testing.expectEqual(Action.done, normal.rtkitUnavailable(.rtkit_unreachable));
    try std.testing.expectEqual(Mechanism.none, normal.mechanism);
    try std.testing.expectEqualSlices(Reason, &.{ .rtkit_unreachable, .direct_realtime_denied, .direct_high_priority_denied }, normal.fallbacks());
}

test "RTKit refusal tries direct real time, then RTKit high priority with its nice bound" {
    var fake: Fake = .{};
    var sequencer: Sequencer = .{ .ops = fake.ops(), .guard = true };
    _ = sequencer.rtkitLimits(.{ .rttime_usec_max = 200_000, .max_realtime_priority = 20, .min_nice_level = -3 });
    try std.testing.expectEqual(Action{ .rtkit_high_priority = -3 }, sequencer.rtkitRealtimeDone(false));
    try std.testing.expectEqual(Action.done, sequencer.rtkitHighPriorityDone(true));
    try std.testing.expectEqual(Mechanism.rtkit, sequencer.mechanism);
    try std.testing.expectEqualSlices(Reason, &.{ .rtkit_realtime_refused, .direct_realtime_denied }, sequencer.fallbacks());
}

test "no real-time path without the runtime guard or limit" {
    var unguarded_fake: Fake = .{ .realtime = {} };
    var unguarded: Sequencer = .{ .ops = unguarded_fake.ops(), .guard = false };
    try std.testing.expectEqual(Action{ .rtkit_high_priority = -5 }, unguarded.rtkitLimits(rtkit_defaults));
    try std.testing.expectEqual(@as(?i32, null), unguarded_fake.realtime_priority);
    try std.testing.expectEqual(@as(?u64, null), unguarded_fake.limited_us);

    var unlimited_fake: Fake = .{ .limit = error.PermissionDenied, .realtime = {}, .high_priority = {} };
    var unlimited: Sequencer = .{ .ops = unlimited_fake.ops(), .guard = true };
    try std.testing.expectEqual(Action.done, unlimited.rtkitUnavailable(.rtkit_unreachable));
    try std.testing.expectEqual(@as(?i32, null), unlimited_fake.realtime_priority);
    try std.testing.expectEqual(@as(?i32, -5), unlimited_fake.nice);
    try std.testing.expectEqualSlices(Reason, &.{ .rtkit_unreachable, .runtime_limit_failed }, unlimited.fallbacks());
}

test "a minimum priority above RTKit's maximum is not requested from RTKit" {
    var fake: Fake = .{ .min_priority = 5 };
    var sequencer: Sequencer = .{ .ops = fake.ops(), .guard = true };
    const action = sequencer.rtkitLimits(.{ .rttime_usec_max = 200_000, .max_realtime_priority = 4, .min_nice_level = -15 });
    try std.testing.expectEqual(Action{ .rtkit_high_priority = -5 }, action);
    try std.testing.expectEqualSlices(Reason, &.{ .rtkit_priority_above_maximum, .direct_realtime_denied }, sequencer.fallbacks());
}

/// A bus on the other end of a socketpair: answers Hello, and RTKit's
/// property reads and requests as the scenario says.
const FakeBus = struct {
    fd: std.posix.fd_t,
    rtkit: enum { present, missing, refusing },
    buffer: std.ArrayList(u8) = .empty,
    serial: u32 = 1,
    realtime_request: ?struct { tid: u64, priority: u32 } = null,
    high_priority_request: ?i32 = null,

    fn serve(self: *FakeBus) !void {
        var chunk: [4096]u8 = undefined;
        while (true) {
            const n = std.posix.system.read(self.fd, &chunk, chunk.len);
            if (std.posix.errno(n) != .SUCCESS or n == 0) break;
            try self.buffer.appendSlice(std.testing.allocator, chunk[0..@intCast(n)]);
        }
        while (try wire.frameLength(self.buffer.items)) |length| {
            if (self.buffer.items.len < length) break;
            try self.answer(try wire.decode(self.buffer.items[0..length]));
            try self.buffer.replaceRange(std.testing.allocator, 0, length, &.{});
        }
    }

    fn answer(self: *FakeBus, request: wire.Message) !void {
        const member = request.headers.member orelse return;
        var body: wire.Writer = .{ .allocator = std.testing.allocator };
        defer body.deinit();
        if (std.mem.eql(u8, member, "Hello")) {
            try body.string(":1.7");
            return self.send(request, "org.freedesktop.DBus", null, "s", &body);
        }
        if (self.rtkit == .missing)
            return self.send(request, "org.freedesktop.DBus", "org.freedesktop.DBus.Error.ServiceUnknown", "", &body);
        var args = request.body;
        if (std.mem.eql(u8, member, "Get")) {
            _ = try args.string();
            const name = try args.string();
            if (name[0] == 'R') {
                try body.variant("x");
                try body.int(i64, 200_000);
            } else {
                try body.variant("i");
                try body.int(i32, if (name[1] == 'a') 20 else -15);
            }
            return self.send(request, rtkit_service, null, "v", &body);
        }
        const tid = try args.uint64();
        if (std.mem.eql(u8, member, "MakeThreadRealtime")) {
            self.realtime_request = .{ .tid = tid, .priority = try args.uint32() };
        } else {
            self.high_priority_request = try args.int(i32);
        }
        if (self.rtkit == .refusing)
            return self.send(request, rtkit_service, "org.freedesktop.DBus.Error.AccessDenied", "", &body);
        return self.send(request, rtkit_service, null, "", &body);
    }

    fn send(self: *FakeBus, request: wire.Message, sender: []const u8, error_name: ?[]const u8, signature: []const u8, body: *const wire.Writer) !void {
        self.serial += 1;
        var reply = try wire.encode(std.testing.allocator, if (error_name == null) .method_return else .error_reply, 0, self.serial, .{
            .reply_serial = request.serial,
            .sender = sender,
            .destination = ":1.7",
            .error_name = error_name,
            .signature = signature,
        }, body);
        defer reply.deinit();
        _ = std.posix.system.write(self.fd, reply.bytes.items.ptr, reply.bytes.items.len);
    }
};

fn runElevation(rtkit: @FieldType(FakeBus, "rtkit"), fake: *Fake) !struct { Sequencer, FakeBus } {
    const display = try wl.Server.create();
    defer display.destroy();
    const loop = display.getEventLoop();
    var fds: [2]c_int = undefined;
    if (std.posix.system.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC, 0, &fds) != 0)
        return error.SocketFailed;
    defer _ = std.posix.system.close(fds[1]);
    var bus: FakeBus = .{ .fd = fds[1], .rtkit = rtkit };
    defer bus.buffer.deinit(std.testing.allocator);
    const conn = try dbus.Connection.adoptAuthenticated(std.testing.allocator, loop, fds[0], false);

    const elevation = try std.testing.allocator.create(Elevation);
    elevation.* = .{ .allocator = std.testing.allocator, .tid = 4242 };
    elevation.sequencer = .{ .ops = fake.ops(), .guard = true };
    elevation.begin(conn);
    var turns: usize = 0;
    while (!elevation.finished and turns < 1000) : (turns += 1) {
        try loop.dispatch(0);
        try bus.serve();
    }
    const sequencer = elevation.sequencer;
    const finished = elevation.finished;
    // Shutdown: closing completes nothing twice and frees everything.
    elevation.destroy();
    try loop.dispatch(0);
    try std.testing.expect(finished);
    return .{ sequencer, bus };
}

test "the driver asks RTKit for minimum-priority real time for the compositor thread" {
    var fake: Fake = .{ .min_priority = 1 };
    const sequencer, const bus = try runElevation(.present, &fake);
    try std.testing.expectEqual(Mechanism.rtkit, sequencer.mechanism);
    try std.testing.expectEqual(@as(u64, 4242), bus.realtime_request.?.tid);
    try std.testing.expectEqual(@as(u32, 1), bus.realtime_request.?.priority);
    try std.testing.expectEqual(@as(?u64, 200_000), fake.limited_us);
}

test "the driver falls back when the RTKit service is missing" {
    var fake: Fake = .{ .high_priority = {} };
    const sequencer, const bus = try runElevation(.missing, &fake);
    try std.testing.expect(bus.realtime_request == null);
    try std.testing.expectEqual(Mechanism.direct, sequencer.mechanism);
    try std.testing.expectEqual(@as(?i32, -5), fake.nice);
    try std.testing.expectEqualSlices(Reason, &.{ .rtkit_unreachable, .direct_realtime_denied }, sequencer.fallbacks());
}

test "the driver reports a denied RTKit request and ends on normal scheduling" {
    var fake: Fake = .{};
    const sequencer, const bus = try runElevation(.refusing, &fake);
    try std.testing.expect(bus.realtime_request != null);
    try std.testing.expectEqual(@as(?i32, -5), bus.high_priority_request);
    try std.testing.expectEqual(Mechanism.none, sequencer.mechanism);
    try std.testing.expectEqualSlices(Reason, &.{
        .rtkit_realtime_refused, .direct_realtime_denied, .rtkit_high_priority_refused, .direct_high_priority_denied,
    }, sequencer.fallbacks());
}

test "Elevation.start compiles for the compositor" {
    _ = &Elevation.start;
}
