//! Tests for `scheduling.zig`: the fallback chain with fake OS operations,
//! and the RTKit driver against a fake bus on a socketpair.
const std = @import("std");
const dbus = @import("dbus");
const wire = dbus.wire;
const wl = @import("wayland").server.wl;
const sched = @import("platform").scheduling;
const scheduling = @import("scheduling.zig");
const Action = scheduling.Action;
const Elevation = scheduling.Elevation;
const Limits = scheduling.Limits;
const Mechanism = scheduling.Mechanism;
const Ops = scheduling.Ops;
const Reason = scheduling.Reason;
const Sequencer = scheduling.Sequencer;
const direct_runtime_limit_us = scheduling.direct_runtime_limit_us;
const restartMayExec = scheduling.restartMayExec;
const rtkit_service = scheduling.rtkit_service;

const Fake = struct {
    min_priority: sched.Error!i32 = 1,
    limit: sched.Error!void = {},
    realtime: sched.Error!void = error.PermissionDenied,
    high_priority: sched.Error!void = error.PermissionDenied,
    limited_us: ?u64 = null,
    realtime_priority: ?i32 = null,
    nice: ?i32 = null,
    /// What the kernel would report; RTKit grants are applied here by the
    /// test or the fake bus.
    state: sched.State = .{ .policy = .normal, .priority = 0, .nice = 0, .reset_on_fork = false },

    fn ops(self: *Fake) Ops {
        return .{
            .context = self,
            .min_realtime_priority = minPriority,
            .limit_runtime = limitRuntime,
            .set_realtime = setRealtime,
            .set_high_priority = setHighPriority,
            .effective = effective,
        };
    }
    fn effective(context: ?*anyopaque) ?sched.State {
        return from(context).state;
    }
    fn grantRealtime(self: *Fake, priority: i32) void {
        self.state = .{ .policy = .round_robin, .priority = priority, .nice = 0, .reset_on_fork = true };
    }
    fn grantNice(self: *Fake, nice: i32) void {
        self.state = .{ .policy = .normal, .priority = 0, .nice = nice, .reset_on_fork = true };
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
        fake.grantRealtime(priority);
    }
    fn setHighPriority(context: ?*anyopaque, nice: i32) sched.Error!void {
        try from(context).high_priority;
        from(context).nice = nice;
        from(context).grantNice(nice);
    }
};

const rtkit_defaults: Limits = .{ .rttime_usec_max = 200_000, .max_realtime_priority = 20, .min_nice_level = -15 };

test "RTKit grants minimum-priority real time after the runtime limit is set" {
    var fake: Fake = .{ .min_priority = 1 };
    var sequencer: Sequencer = .{ .ops = fake.ops(), .guard = true };
    const action = sequencer.rtkitLimits(rtkit_defaults);
    try std.testing.expectEqual(Action{ .rtkit_realtime = 1 }, action);
    try std.testing.expectEqual(@as(?u64, 200_000), fake.limited_us);
    fake.grantRealtime(1);
    try std.testing.expectEqual(Action.done, sequencer.rtkitRealtimeDone(.granted));
    try std.testing.expectEqual(Mechanism.rtkit, sequencer.mechanism);
    try std.testing.expectEqual(@as(usize, 0), sequencer.fallbacks().len);
}

test "RTKit cannot relax the local runtime ceiling" {
    for ([_]i64{ 80_000, 2_000_000 }) |maximum| {
        var fake: Fake = .{};
        var sequencer: Sequencer = .{ .ops = fake.ops(), .guard = true };
        var limits = rtkit_defaults;
        limits.rttime_usec_max = maximum;
        _ = sequencer.rtkitLimits(limits);
        try std.testing.expectEqual(@as(?u64, @intCast(@min(maximum, direct_runtime_limit_us))), fake.limited_us);
    }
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
    try std.testing.expectEqual(Action{ .rtkit_high_priority = -3 }, sequencer.rtkitRealtimeDone(.refused));
    fake.grantNice(-3);
    try std.testing.expectEqual(Action.done, sequencer.rtkitHighPriorityDone(.granted));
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

test "an unanswered RTKit request keeps the guard need and is reconciled before fallback" {
    var fake: Fake = .{ .high_priority = {} };
    var sequencer: Sequencer = .{ .ops = fake.ops(), .guard = true };
    _ = sequencer.rtkitLimits(rtkit_defaults);
    // Timed out, nothing in effect: fall back, but real time may still land.
    try std.testing.expectEqual(Action{ .rtkit_high_priority = -5 }, sequencer.rtkitRealtimeDone(.indeterminate));
    try std.testing.expect(sequencer.realtime_pending);
    try std.testing.expectEqualSlices(Reason, &.{ .rtkit_realtime_indeterminate, .direct_realtime_denied }, sequencer.fallbacks());

    // Timed out but already applied: the kernel's answer wins, no fallback.
    var late: Fake = .{};
    var applied: Sequencer = .{ .ops = late.ops(), .guard = true };
    _ = applied.rtkitLimits(rtkit_defaults);
    late.grantRealtime(1);
    try std.testing.expectEqual(Action.done, applied.rtkitRealtimeDone(.indeterminate));
    try std.testing.expectEqual(Mechanism.rtkit, applied.mechanism);
    try std.testing.expect(!applied.realtime_pending);
    try std.testing.expectEqual(@as(usize, 0), applied.fallbacks().len);
}

test "an RTKit success that is not in effect is not reported as elevation" {
    var fake: Fake = .{};
    var sequencer: Sequencer = .{ .ops = fake.ops(), .guard = true };
    _ = sequencer.rtkitLimits(rtkit_defaults);
    _ = sequencer.rtkitRealtimeDone(.granted);
    try std.testing.expect(sequencer.mechanism != .rtkit);
    try std.testing.expect(!sequencer.realtime_pending);
    try std.testing.expectEqual(Reason.rtkit_realtime_not_applied, sequencer.fallbacks()[0]);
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
    rtkit: enum { present, missing, refusing, silent, refusing_then_silent },
    fake: *Fake,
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
        switch (self.rtkit) {
            .refusing => return self.send(request, rtkit_service, "org.freedesktop.DBus.Error.AccessDenied", "", &body),
            .silent => return, // never answers
            .refusing_then_silent => {
                if (self.high_priority_request != null) return;
                return self.send(request, rtkit_service, "org.freedesktop.DBus.Error.AccessDenied", "", &body);
            },
            else => {},
        }
        if (self.realtime_request != null and self.high_priority_request == null)
            self.fake.grantRealtime(@intCast(self.realtime_request.?.priority))
        else
            self.fake.grantNice(self.high_priority_request.?);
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

const Scenario = @FieldType(FakeBus, "rtkit");

/// Runs the real driver against the fake bus until it finishes, or, with
/// `stop_when_requested`, destroys it as soon as RTKit has a request (a
/// shutdown or restart with the request outstanding).
fn runElevation(rtkit: Scenario, fake: *Fake, stop_when_requested: bool) !struct { Sequencer, FakeBus, bool } {
    const display = try wl.Server.create();
    defer display.destroy();
    const loop = display.getEventLoop();
    var fds: [2]c_int = undefined;
    if (std.posix.system.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC, 0, &fds) != 0)
        return error.SocketFailed;
    defer _ = std.posix.system.close(fds[1]);
    var bus: FakeBus = .{ .fd = fds[1], .rtkit = rtkit, .fake = fake };
    defer bus.buffer.deinit(std.testing.allocator);
    const conn = try dbus.Connection.adoptAuthenticated(std.testing.allocator, loop, fds[0], false);

    const elevation = try std.testing.allocator.create(Elevation);
    elevation.* = .{ .allocator = std.testing.allocator, .tid = 4242, .timeout_ms = 50 };
    elevation.sequencer = .{ .ops = fake.ops(), .guard = true };
    elevation.begin(conn);
    var turns: usize = 0;
    while (!elevation.finished and turns < 2000) : (turns += 1) {
        if (stop_when_requested and bus.realtime_request != null) break;
        try loop.dispatch(1);
        try bus.serve();
    }
    const sequencer = elevation.sequencer;
    const finished = elevation.finished;
    elevation.destroy();
    try loop.dispatch(0);
    return .{ sequencer, bus, finished };
}
test "the driver asks RTKit for minimum-priority real time for the compositor thread" {
    var fake: Fake = .{ .min_priority = 1 };
    const sequencer, const bus, const finished = try runElevation(.present, &fake, false);
    try std.testing.expect(finished);
    try std.testing.expectEqual(Mechanism.rtkit, sequencer.mechanism);
    try std.testing.expectEqual(@as(u64, 4242), bus.realtime_request.?.tid);
    try std.testing.expectEqual(@as(u32, 1), bus.realtime_request.?.priority);
    try std.testing.expectEqual(@as(?u64, 200_000), fake.limited_us);
}

test "the driver falls back when the RTKit service is missing" {
    var fake: Fake = .{ .high_priority = {} };
    const sequencer, const bus, const finished = try runElevation(.missing, &fake, false);
    try std.testing.expect(finished);
    try std.testing.expect(bus.realtime_request == null);
    try std.testing.expectEqual(Mechanism.direct, sequencer.mechanism);
    try std.testing.expectEqual(@as(?i32, -5), fake.nice);
    try std.testing.expectEqualSlices(Reason, &.{ .rtkit_unreachable, .direct_realtime_denied }, sequencer.fallbacks());
}

test "the driver reports a denied RTKit request and ends on normal scheduling" {
    var fake: Fake = .{};
    const sequencer, const bus, const finished = try runElevation(.refusing, &fake, false);
    try std.testing.expect(finished);
    try std.testing.expect(bus.realtime_request != null);
    try std.testing.expectEqual(@as(?i32, -5), bus.high_priority_request);
    try std.testing.expectEqual(Mechanism.none, sequencer.mechanism);
    try std.testing.expectEqualSlices(Reason, &.{
        .rtkit_realtime_refused, .direct_realtime_denied, .rtkit_high_priority_refused, .direct_high_priority_denied,
    }, sequencer.fallbacks());
}

test "a timed-out RTKit request keeps the guard and forbids exec on restart" {
    // A real guard, so `destroy` decides about it; removed again below.
    _ = sched.installRuntimeGuard() catch return error.SkipZigTest;
    defer {
        sched.removeRuntimeGuard();
        scheduling.realtime_unresolved = false;
    }
    var fake: Fake = .{ .high_priority = {} };
    const sequencer, _, const finished = try runElevation(.silent, &fake, false);
    try std.testing.expect(finished);
    try std.testing.expect(sequencer.realtime_pending);
    try std.testing.expectEqual(@as(?i32, -5), fake.nice);
    try std.testing.expect(sched.runtimeGuardInstalled());
    try std.testing.expect(!restartMayExec());
}

test "shutdown with a request outstanding runs no fallback and keeps the guard" {
    _ = sched.installRuntimeGuard() catch return error.SkipZigTest;
    defer {
        sched.removeRuntimeGuard();
        scheduling.realtime_unresolved = false;
    }
    var fake: Fake = .{ .high_priority = {} };
    const sequencer, const bus, const finished = try runElevation(.silent, &fake, true);
    try std.testing.expect(!finished);
    try std.testing.expect(bus.realtime_request != null);
    // The Disconnected completion from closing changed nothing.
    try std.testing.expectEqual(@as(?i32, null), fake.nice);
    try std.testing.expectEqual(Mechanism.none, sequencer.mechanism);
    try std.testing.expect(sched.runtimeGuardInstalled());
    try std.testing.expect(!restartMayExec());
}

test "a finished elevation without real time removes the guard and allows exec" {
    _ = sched.installRuntimeGuard() catch return error.SkipZigTest;
    defer sched.removeRuntimeGuard();
    var fake: Fake = .{ .high_priority = {} };
    _, _, const finished = try runElevation(.missing, &fake, false);
    try std.testing.expect(finished);
    try std.testing.expect(!sched.runtimeGuardInstalled());
    try std.testing.expect(restartMayExec());
}

test "an unresolved request keeps the guard through later elevations of the process" {
    _ = sched.installRuntimeGuard() catch return error.SkipZigTest;
    defer {
        sched.removeRuntimeGuard();
        scheduling.realtime_unresolved = false;
    }
    var silent: Fake = .{ .high_priority = {} };
    _, _, _ = try runElevation(.silent, &silent, true);
    try std.testing.expect(scheduling.realtime_unresolved);
    // An in-place restart: a new elevation that ends without real time and
    // without any request of its own must still keep the guard.
    var later: Fake = .{ .high_priority = {} };
    _, _, const finished = try runElevation(.missing, &later, false);
    try std.testing.expect(finished);
    try std.testing.expect(sched.runtimeGuardInstalled());
    try std.testing.expect(!restartMayExec());
}

test "an unanswered high-priority request does not keep the guard" {
    _ = sched.installRuntimeGuard() catch return error.SkipZigTest;
    defer {
        sched.removeRuntimeGuard();
        scheduling.realtime_unresolved = false;
    }
    // RTKit refuses real time, then never answers the nice request: a late
    // nice grant cannot produce real time.
    var fake: Fake = .{};
    _, const bus, const finished = try runElevation(.refusing_then_silent, &fake, false);
    try std.testing.expect(finished);
    try std.testing.expect(bus.high_priority_request != null);
    try std.testing.expect(!scheduling.realtime_unresolved);
    try std.testing.expect(!sched.runtimeGuardInstalled());
    try std.testing.expect(restartMayExec());
}

const EntryFake = struct {
    var state: ?sched.State = null;
    var demote: sched.Error!void = {};
    var limit: sched.Error!void = {};
    var guard: sched.Error!std.posix.fd_t = 3;
    var guarded = false;

    fn reset(policy: sched.Policy) void {
        state = .{ .policy = policy, .priority = if (policy == .normal) 0 else 1, .nice = 0, .reset_on_fork = false };
        demote = {};
        limit = {};
        guard = 3;
        guarded = false;
    }
    fn effective() ?sched.State {
        return state;
    }
    fn setNormal() sched.Error!void {
        try demote;
        state.?.policy = .normal;
        state.?.nice = 0;
    }
    fn limitRuntime(_: u64) sched.Error!void {
        return limit;
    }
    fn installGuard() sched.Error!std.posix.fd_t {
        const fd = try guard;
        guarded = true;
        return fd;
    }
    const ops: scheduling.EntryOps = .{
        .effective = effective,
        .set_normal = setNormal,
        .limit_runtime = limitRuntime,
        .install_guard = installGuard,
    };
};

test "unreadable inherited scheduling prevents startup" {
    EntryFake.reset(.normal);
    EntryFake.state = null;
    try std.testing.expectError(error.Unprotected, scheduling.protectInheritedScheduling(EntryFake.ops));
    try std.testing.expect(!EntryFake.guarded);
}

test "inherited real time at entry is dropped, else guarded, else startup is refused" {
    EntryFake.reset(.normal);
    try std.testing.expectEqual(scheduling.Inherited.normal, try scheduling.protectInheritedScheduling(EntryFake.ops));

    EntryFake.reset(.round_robin);
    try std.testing.expectEqual(scheduling.Inherited.demoted, try scheduling.protectInheritedScheduling(EntryFake.ops));
    try std.testing.expect(!EntryFake.guarded);

    EntryFake.reset(.normal);
    EntryFake.state.?.nice = -5;
    try std.testing.expectEqual(scheduling.Inherited.demoted, try scheduling.protectInheritedScheduling(EntryFake.ops));

    EntryFake.reset(.fifo);
    EntryFake.demote = error.Failed;
    try std.testing.expectError(error.Unprotected, scheduling.protectInheritedScheduling(EntryFake.ops));
    EntryFake.state.?.reset_on_fork = true;
    try std.testing.expectEqual(scheduling.Inherited.guarded, try scheduling.protectInheritedScheduling(EntryFake.ops));
    try std.testing.expect(EntryFake.guarded);

    EntryFake.reset(.round_robin);
    EntryFake.state.?.reset_on_fork = true;
    EntryFake.demote = error.Failed;
    EntryFake.limit = error.PermissionDenied;
    try std.testing.expectError(error.Unprotected, scheduling.protectInheritedScheduling(EntryFake.ops));
    try std.testing.expect(!EntryFake.guarded);

    EntryFake.reset(.round_robin);
    EntryFake.state.?.reset_on_fork = true;
    EntryFake.demote = error.Failed;
    EntryFake.guard = error.Failed;
    try std.testing.expectError(error.Unprotected, scheduling.protectInheritedScheduling(EntryFake.ops));
}

test "Elevation.start compiles for the compositor" {
    _ = &Elevation.start;
}
