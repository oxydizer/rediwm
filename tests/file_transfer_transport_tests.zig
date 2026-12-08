//! Test-only composition of native packets, Wayland dispatch and mock admission.
const std = @import("std");
const mock = @import("file_transfer_admission_mock.zig");
const clock = @import("transfer_clock");

extern "c" fn rediwm_transport_probe_native_checks() void;
extern "c" fn rediwm_transport_probe_open(pair: *[2]c_int) void;
extern "c" fn rediwm_transport_probe_send(fd: c_int, opcode: c_int, claim: u64) c_int;
extern "c" fn rediwm_transport_probe_receive(fd: c_int, opcode: *u8, claim: *u64) c_int;
extern "c" fn rediwm_transport_probe_send_short(fd: c_int) void;

const epoch = 17;
const deadline = mock.control_timeout_ms;
const hard_cutoff = deadline + mock.closing_drain_ms;
const dispatch_budget = mock.dispatch_budget;
const pressure_limit = 512;
const commit_opcode = 6;
const abort_opcode = 7;
const wait_ms = 500;
const fixture_soft_ms = 20;
const readable = 0x01;
const hangup = 0x04;

const Loop = opaque {};
const Source = opaque {};
extern "c" fn wl_event_loop_create() ?*Loop;
extern "c" fn wl_event_loop_destroy(*Loop) void;
extern "c" fn wl_event_loop_get_fd(*Loop) c_int;
extern "c" fn wl_event_loop_dispatch(*Loop, c_int) c_int;
extern "c" fn wl_event_loop_add_fd(*Loop, c_int, u32, *const fn (c_int, u32, ?*anyopaque) callconv(.c) c_int, ?*anyopaque) ?*Source;
extern "c" fn wl_event_loop_add_timer(*Loop, *const fn (?*anyopaque) callconv(.c) c_int, ?*anyopaque) ?*Source;
extern "c" fn wl_event_source_timer_update(*Source, c_int) c_int;
extern "c" fn wl_event_source_remove(*Source) c_int;
extern "c" fn fork() std.c.pid_t;

const Receive = union(enum) { frame: mock.Frame, blocked, eof, failed };

const NativeSend = struct {
    fd: c_int,

    pub fn close(self: *NativeSend) void {
        if (self.fd < 0) return;
        _ = std.c.close(self.fd);
        self.fd = -1;
    }

    pub fn send(self: *NativeSend, frame: mock.Frame, mode: mock.SendMode) mock.Send {
        std.debug.assert(mode == .normal);
        if (self.fd < 0) return .backpressure;
        const opcode: c_int, const key: mock.Key = switch (frame) {
            .commit => |key| .{ commit_opcode, key },
            .abort => |key| .{ abort_opcode, key },
            else => unreachable,
        };
        std.debug.assert(key.epoch == epoch);
        return switch (rediwm_transport_probe_send(self.fd, opcode, key.sequence)) {
            0 => .accepted,
            1 => .backpressure,
            else => .ambiguous,
        };
    }
};

const Fixture = struct {
    audit: mock.Audit,
    service: mock.Service,
    native: NativeSend,
    receive_fd: c_int,
    binding: mock.Binding,

    fn init(self: *Fixture) !void {
        self.audit = .{};
        self.service = mock.Service.init(epoch, &self.audit);
        self.service.ready_limit = mock.queue_capacity;
        self.binding = .{
            .origin = try self.service.openOrigin(0),
            .surface = 11,
            .device = 12,
            .offer = 13,
        };
        var sockets: [2]c_int = undefined;
        rediwm_transport_probe_open(&sockets);
        self.native = .{ .fd = sockets[0] };
        self.receive_fd = sockets[1];
    }

    fn deinit(self: *Fixture) void {
        self.native.close();
        self.closeReceiver();
    }

    fn closeReceiver(self: *Fixture) void {
        if (self.receive_fd < 0) return;
        _ = std.c.close(self.receive_fd);
        self.receive_fd = -1;
    }

    fn prepare(self: *Fixture, sequence: u64) !mock.Decision {
        const key: mock.Key = .{ .epoch = epoch, .sequence = sequence };
        try self.service.stage(sequence + 100);
        try self.service.prepare(key, self.binding, sequence + 100, sequence + 200);
        return .{ .key = key, .deadline = deadline };
    }

    fn receive(self: *Fixture) Receive {
        var opcode: u8 = undefined;
        var claim: u64 = undefined;
        return switch (rediwm_transport_probe_receive(self.receive_fd, &opcode, &claim)) {
            0 => blk: {
                const key: mock.Key = .{ .epoch = epoch, .sequence = claim };
                break :blk .{ .frame = if (opcode == commit_opcode) .{ .commit = key } else .{ .abort = key } };
            },
            1 => .blocked,
            2 => .eof,
            else => .failed,
        };
    }

    fn drainTick(self: *Fixture) bool {
        for (0..dispatch_budget) |_| {
            switch (self.receive()) {
                .frame => |frame| self.service.process(frame),
                .blocked => return false,
                .eof, .failed => {
                    self.service.closeEpoch();
                    return true;
                },
            }
        }
        return false;
    }

    fn drainToEnd(self: *Fixture) !void {
        for (0..pressure_limit / dispatch_budget + 2) |_| {
            if (self.drainTick()) return;
        }
        return error.MissingEndOfChannel;
    }
};

const Reactor = struct {
    fixture: *Fixture,
    loop: *Loop,
    watch: ?*Source = null,
    watchdog: mock.Watchdog = .{},
    monotonic_timer: ?*Timer = null,
    sample: u64 = 0,
    advance_after_validation: ?u64 = null,
    outcome: enum { open, eof, failed, cutoff } = .open,
    records: usize = 0,
    reads: usize = 0,
    blocked: usize = 0,
    saw_read_and_hangup: bool = false,
    callbacks: usize = 0,
    first_read: usize = 0,

    fn init(self: *Reactor, fixture: *Fixture) !void {
        const loop = wl_event_loop_create() orelse return error.CreateLoop;
        errdefer wl_event_loop_destroy(loop);
        self.* = .{ .fixture = fixture, .loop = loop };
        self.watch = wl_event_loop_add_fd(loop, fixture.receive_fd, readable, onRead, self) orelse return error.AddWatch;
    }

    fn deinit(self: *Reactor) void {
        self.retire(.failed);
        wl_event_loop_destroy(self.loop);
    }

    fn dispatch(self: *Reactor, timeout: c_int) !void {
        try std.testing.expectEqual(@as(c_int, 0), wl_event_loop_dispatch(self.loop, timeout));
    }

    fn retire(self: *Reactor, outcome: @FieldType(Reactor, "outcome")) void {
        const watch = self.watch orelse return;
        self.watch = null;
        self.watchdog.disarm();
        if (self.monotonic_timer) |timer| timer.deinit();
        self.monotonic_timer = null;
        self.outcome = outcome;
        const removed = wl_event_source_remove(watch);
        std.debug.assert(removed == 0);
        self.fixture.closeReceiver();
        self.fixture.service.closeEpoch();
    }

    fn applyDeadline(self: *Reactor, ticket: mock.WatchdogTicket, sample: u64) mock.Watchdog.Phase {
        const phase = self.watchdog.phase(self.fixture.service.epoch, ticket, sample);
        switch (phase) {
            .open => {},
            .draining => self.fixture.service.beginDrain(),
            .expired => self.retire(.cutoff),
        }
        return phase;
    }

    fn onRead(_: c_int, mask: u32, data: ?*anyopaque) callconv(.c) c_int {
        const self: *Reactor = @ptrCast(@alignCast(data.?));
        self.callbacks += 1;
        self.reads += 1;
        if (self.first_read == 0) self.first_read = self.callbacks;
        self.saw_read_and_hangup = self.saw_read_and_hangup or
            (mask & (readable | hangup)) == (readable | hangup);
        for (0..dispatch_budget) |_| {
            if (self.watchdog.current()) |ticket| {
                const sample = if (self.monotonic_timer != null) monotonicMs() else self.sample;
                _ = self.applyDeadline(ticket, sample);
            }
            if (self.watch == null) break;
            switch (self.fixture.receive()) {
                .frame => |frame| {
                    if (self.advance_after_validation) |sample| {
                        self.sample = sample;
                        self.advance_after_validation = null;
                    }
                    self.fixture.service.process(frame);
                    self.records += 1;
                },
                .blocked => {
                    self.blocked += 1;
                    break;
                },
                .eof => self.retire(.eof),
                .failed => self.retire(.failed),
            }
        }
        return 0;
    }
};

const Timer = struct {
    reactor: *Reactor,
    ticket: mock.WatchdogTicket,
    source: ?*Source,
    deadlines: ?struct { soft: u64, hard: u64 } = null,
    fired_at: usize = 0,

    fn init(self: *Timer, reactor: *Reactor, ticket: mock.WatchdogTicket) !void {
        self.* = .{ .reactor = reactor, .ticket = ticket, .source = null };
        self.source = wl_event_loop_add_timer(reactor.loop, onTimer, self) orelse return error.AddTimer;
    }

    fn deinit(self: *Timer) void {
        const source = self.source orelse return;
        self.source = null;
        const removed = wl_event_source_remove(source);
        std.debug.assert(removed == 0);
    }

    fn initMonotonic(self: *Timer, reactor: *Reactor, soft: u64, hard: u64) !void {
        if (reactor.watch == null or reactor.monotonic_timer != null) return error.InvalidWatchdog;
        const ticket = try reactor.watchdog.arm(reactor.fixture.service.epoch, soft, hard);
        errdefer reactor.watchdog.disarm();
        try self.init(reactor, ticket);
        errdefer self.deinit();
        self.deadlines = .{ .soft = soft, .hard = hard };
        if (!self.scheduleUntil(soft, monotonicMs())) return error.ArmTimer;
        reactor.monotonic_timer = self;
    }

    fn scheduleUntil(self: *Timer, until: u64, sample: u64) bool {
        const delay: c_int = @intCast(std.math.clamp(until -| sample, 1, std.math.maxInt(c_int)));
        return wl_event_source_timer_update(self.source.?, delay) == 0;
    }

    fn schedule(self: *Timer) !void {
        // Real Wayland timer readiness with an injected arbitration clock.
        try std.testing.expectEqual(@as(c_int, 0), wl_event_source_timer_update(self.source.?, 1));
    }

    fn waitReady(self: *Timer) !void {
        // With the socket still empty only the timer can make the loop ready.
        var fds = [_]std.c.pollfd{.{ .fd = wl_event_loop_get_fd(self.reactor.loop), .events = std.c.POLL.IN, .revents = 0 }};
        try std.testing.expectEqual(@as(c_int, 1), std.c.poll(&fds, fds.len, wait_ms));
    }

    fn onTimer(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Timer = @ptrCast(@alignCast(data.?));
        if (self.source == null) return 0;
        self.reactor.callbacks += 1;
        self.fired_at = self.reactor.callbacks;
        const deadlines = self.deadlines orelse {
            _ = self.reactor.applyDeadline(self.ticket, self.reactor.sample);
            return 0;
        };
        const current = self.reactor.watchdog.current() orelse return 0;
        if (!std.meta.eql(current, self.ticket)) return 0;
        const sample = monotonicMs();
        const phase = self.reactor.applyDeadline(self.ticket, sample);
        if (phase == .expired) return 0;
        const next = if (phase == .open) deadlines.soft else deadlines.hard;
        if (!self.scheduleUntil(next, sample)) self.reactor.retire(.failed);
        return 0;
    }
};

fn monotonicMs() u64 {
    const sample = clock.monotonicMs();
    std.debug.assert(sample > 0);
    return @intCast(sample);
}

fn waitThrough(target: u64) !void {
    var no_fds: [0]std.c.pollfd = .{};
    for (0..4) |_| {
        const sample = monotonicMs();
        if (sample >= target) return;
        const delay: c_int = @intCast(@min(target - sample, wait_ms));
        try std.testing.expectEqual(@as(c_int, 0), std.c.poll(&no_fds, 0, delay));
    }
    return error.MissedDeadline;
}

fn expectSourcesRetired(reactor: *Reactor, timer: *Timer, receive_fd: c_int) !void {
    try std.testing.expect(reactor.watch == null and timer.source == null);
    try std.testing.expectEqual(std.posix.E.BADF, std.posix.errno(std.c.fcntl(receive_fd, std.c.F.GETFD)));
    const callbacks = reactor.callbacks;
    try std.testing.expectEqual(@as(c_int, 0), Timer.onTimer(timer));
    try reactor.dispatch(0);
    try std.testing.expectEqual(callbacks, reactor.callbacks);
}

test "native packets, bootstrap, pressure, malformed input, ancillary discard and peer exit" {
    rediwm_transport_probe_native_checks();
}

test "real complete commit send precedes mock publication and receipt without replay" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var decision = try fixture.prepare(1);
    try std.testing.expect(decision.commit(&fixture.native, deadline - 1, .normal));
    try std.testing.expectEqual(.committed, decision.state);
    try std.testing.expectEqual(mock.Receipt.pending, fixture.service.receipt(decision.key, fixture.binding));
    try std.testing.expectEqual(@as(usize, 0), fixture.audit.publications);

    try std.testing.expect(!fixture.drainTick());
    try std.testing.expectEqual(mock.Receipt{ .admitted = 1 }, fixture.service.receipt(decision.key, fixture.binding));
    try std.testing.expectEqual(@as(usize, 1), fixture.audit.publications);
    try std.testing.expectEqual(@as(u64, 101), fixture.audit.last.?.source);
    try std.testing.expectEqual(@as(u64, 201), fixture.audit.last.?.destination);

    try std.testing.expectEqual(mock.Send.accepted, fixture.native.send(.{ .commit = decision.key }, .normal));
    fixture.native.close();
    try fixture.drainToEnd();
    try std.testing.expectEqual(@as(usize, 1), fixture.audit.publications);
    try std.testing.expect(fixture.service.retireJob(decision.key));
}

test "native malformed packet discards a suffix that would otherwise publish" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var prefix = try fixture.prepare(1);
    var suffix = try fixture.prepare(2);
    try std.testing.expect(prefix.commit(&fixture.native, deadline - 1, .normal));
    rediwm_transport_probe_send_short(fixture.native.fd);
    try std.testing.expect(suffix.commit(&fixture.native, deadline - 1, .normal));
    fixture.native.close();

    try fixture.drainToEnd();
    try std.testing.expectEqual(@as(usize, 1), fixture.audit.publications);
    try std.testing.expectEqual(prefix.key, fixture.audit.last.?.key);
    try std.testing.expectEqual(@as(usize, 1), fixture.audit.unpublished_releases);
    try std.testing.expect(!fixture.service.retireJob(suffix.key));
}

test "native full channel aborts a ready claim without writing a partial commit" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var decision = try fixture.prepare(1);

    var filled = false;
    for (2..pressure_limit + 2) |sequence| {
        const key: mock.Key = .{ .epoch = epoch, .sequence = sequence };
        switch (fixture.native.send(.{ .abort = key }, .normal)) {
            .accepted => {},
            .backpressure => {
                filled = true;
                break;
            },
            .ambiguous => return error.UnexpectedSendFailure,
        }
    }
    try std.testing.expect(filled);
    try std.testing.expect(!decision.commit(&fixture.native, deadline - 1, .normal));
    try std.testing.expectEqual(.rejected, decision.state);
    try std.testing.expectEqual(@as(c_int, -1), fixture.native.fd);
    try fixture.drainToEnd();
    try std.testing.expectEqual(@as(usize, 0), fixture.audit.publications);
    try std.testing.expectEqual(@as(usize, 1), fixture.audit.unpublished_releases);
    try std.testing.expectEqual(mock.Receipt.unknown, fixture.service.receipt(decision.key, fixture.binding));
}

test "Wayland soft watchdog drains a queued commit and hangup in either callback order" {
    for ([_]bool{ false, true }) |timer_first| {
        var fixture: Fixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        var committed = try fixture.prepare(1);
        _ = try fixture.prepare(2);
        var reactor: Reactor = undefined;
        try reactor.init(&fixture);
        defer reactor.deinit();
        const ticket = try reactor.watchdog.arm(epoch, deadline, hard_cutoff);
        var timer: Timer = undefined;
        try timer.init(&reactor, ticket);
        defer timer.deinit();

        reactor.sample = deadline;
        if (timer_first) {
            try timer.schedule();
            try timer.waitReady();
        }
        try std.testing.expect(committed.commit(&fixture.native, deadline - 1, .normal));
        fixture.native.close();
        try reactor.dispatch(wait_ms);
        if (!timer_first) {
            try timer.schedule();
            try reactor.dispatch(wait_ms);
        }
        try std.testing.expect(timer.fired_at != 0 and reactor.first_read != 0);
        try std.testing.expectEqual(timer_first, timer.fired_at < reactor.first_read);
        try std.testing.expect(reactor.saw_read_and_hangup);
        try std.testing.expectEqual(.eof, reactor.outcome);
        try std.testing.expectEqual(@as(usize, 1), fixture.audit.publications);
        try std.testing.expectEqual(@as(usize, 1), fixture.audit.unpublished_releases);
        try std.testing.expect(fixture.service.retireJob(committed.key));
    }
}

test "Wayland stale timer cannot cut off a replacement watchdog generation" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var reactor: Reactor = undefined;
    try reactor.init(&fixture);
    defer reactor.deinit();
    const old = try reactor.watchdog.arm(epoch, deadline, hard_cutoff);
    var stale_timer: Timer = undefined;
    try stale_timer.init(&reactor, old);
    defer stale_timer.deinit();
    try stale_timer.schedule();

    const renewed_soft = hard_cutoff + mock.control_timeout_ms;
    const renewed_hard = renewed_soft + mock.closing_drain_ms;
    const replacement = try reactor.watchdog.arm(epoch, renewed_soft, renewed_hard);
    reactor.sample = hard_cutoff;
    try reactor.dispatch(wait_ms);
    try std.testing.expect(stale_timer.fired_at != 0);
    try std.testing.expectEqual(.open, reactor.outcome);

    var hard_timer: Timer = undefined;
    try hard_timer.init(&reactor, replacement);
    defer hard_timer.deinit();
    try hard_timer.schedule();
    try hard_timer.waitReady();
    var queued = try fixture.prepare(1);
    queued.deadline = renewed_soft;
    try std.testing.expect(queued.commit(&fixture.native, renewed_soft - 1, .normal));
    try std.testing.expectEqual(replacement, reactor.watchdog.current().?);
    reactor.sample = renewed_hard;
    try reactor.dispatch(wait_ms);
    try std.testing.expectEqual(.cutoff, reactor.outcome);
    try std.testing.expect(hard_timer.fired_at != 0);
    try std.testing.expectEqual(@as(usize, 0), reactor.records);
    try std.testing.expectEqual(@as(usize, 0), fixture.audit.publications);
    try std.testing.expectEqual(@as(usize, 1), fixture.audit.unpublished_releases);
    try std.testing.expectEqual(mock.Receipt.unknown, fixture.service.receipt(queued.key, fixture.binding));
    try std.testing.expect(!queued.commit(&fixture.native, renewed_soft - 1, .normal));
}

test "Wayland publishes a validated record even when the clock reaches hard cutoff" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var first = try fixture.prepare(1);
    var unread = try fixture.prepare(2);
    try fixture.service.stage(103);
    var reactor: Reactor = undefined;
    try reactor.init(&fixture);
    defer reactor.deinit();
    _ = try reactor.watchdog.arm(epoch, deadline, hard_cutoff);
    reactor.sample = hard_cutoff - 1;
    reactor.advance_after_validation = hard_cutoff;
    try std.testing.expect(first.commit(&fixture.native, deadline - 1, .normal));
    try std.testing.expect(unread.commit(&fixture.native, deadline - 1, .normal));
    try reactor.dispatch(wait_ms);

    try std.testing.expectEqual(.cutoff, reactor.outcome);
    try std.testing.expectEqual(@as(usize, 1), reactor.records);
    try std.testing.expectEqual(@as(usize, 1), fixture.audit.publications);
    try std.testing.expectEqual(@as(usize, 2), fixture.audit.unpublished_releases);
    try std.testing.expectEqual(@as(usize, 0), fixture.audit.job_releases);
    try std.testing.expectEqual(mock.Receipt.unknown, fixture.service.receipt(unread.key, fixture.binding));
    try std.testing.expect(!unread.commit(&fixture.native, deadline - 1, .normal));
    try std.testing.expect(!fixture.service.retireJob(unread.key));
    try std.testing.expect(fixture.service.retireJob(first.key));
    try std.testing.expectEqual(@as(u64, 101), fixture.audit.last.?.source);
    try std.testing.expectEqual(@as(u64, 201), fixture.audit.last.?.destination);
}

test "Wayland bounded drain stays armed at EAGAIN and discards malformed suffix" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const buffer: c_int = 65536;
    try std.testing.expectEqual(@as(c_int, 0), std.c.setsockopt(fixture.native.fd, std.c.SOL.SOCKET, std.c.SO.SNDBUF, &buffer, @sizeOf(c_int)));
    var first = try fixture.prepare(1);
    var unread = try fixture.prepare(2);
    var reactor: Reactor = undefined;
    try reactor.init(&fixture);
    defer reactor.deinit();
    _ = try reactor.watchdog.arm(epoch, deadline, hard_cutoff);
    try std.testing.expect(first.commit(&fixture.native, deadline - 1, .normal));
    for (3..3 + dispatch_budget) |sequence| {
        try std.testing.expectEqual(mock.Send.accepted, fixture.native.send(.{ .abort = .{ .epoch = epoch, .sequence = sequence } }, .normal));
    }
    reactor.sample = deadline;
    try reactor.dispatch(wait_ms);
    try std.testing.expectEqual(@as(usize, 1), reactor.reads);
    try std.testing.expectEqual(@as(usize, dispatch_budget), reactor.records);
    try reactor.dispatch(wait_ms);
    try std.testing.expectEqual(@as(usize, dispatch_budget + 1), reactor.records);
    try std.testing.expectEqual(@as(usize, 1), reactor.blocked);
    try reactor.dispatch(0);
    try std.testing.expectEqual(@as(usize, 2), reactor.reads);

    rediwm_transport_probe_send_short(fixture.native.fd);
    try std.testing.expect(unread.commit(&fixture.native, deadline - 1, .normal));
    fixture.native.close();
    try reactor.dispatch(wait_ms);
    try std.testing.expectEqual(.failed, reactor.outcome);
    try std.testing.expectEqual(@as(usize, dispatch_budget + 1), reactor.records);
    try std.testing.expectEqual(@as(usize, 1), fixture.audit.publications);
    try std.testing.expectEqual(@as(usize, 1), fixture.audit.unpublished_releases);
    try std.testing.expect(fixture.service.retireJob(first.key));
    try std.testing.expect(!fixture.service.retireJob(unread.key));
}

test "monotonic soft deadline drains queued commit and hangup after peer exit" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const committed = try fixture.prepare(1);
    _ = try fixture.prepare(2);
    const receive_fd = fixture.receive_fd;
    const child = fork();
    try std.testing.expect(child >= 0);
    if (child == 0) {
        _ = std.c.close(receive_fd);
        const sent = rediwm_transport_probe_send(fixture.native.fd, commit_opcode, committed.key.sequence);
        std.c._exit(if (sent == 0) 0 else 1);
    }
    fixture.native.close();
    var status: c_int = undefined;
    try std.testing.expectEqual(child, std.c.waitpid(child, &status, 0));
    try std.testing.expectEqual(@as(c_int, 0), status);

    var reactor: Reactor = undefined;
    try reactor.init(&fixture);
    defer reactor.deinit();
    var timer: Timer = undefined;
    const soft = monotonicMs() + fixture_soft_ms;
    try timer.initMonotonic(&reactor, soft, soft + mock.closing_drain_ms);
    try waitThrough(soft + 2);
    try reactor.dispatch(wait_ms);
    try std.testing.expect(timer.fired_at != 0 and timer.fired_at < reactor.first_read);
    try std.testing.expect(reactor.saw_read_and_hangup);
    try std.testing.expectEqual(.eof, reactor.outcome);
    try std.testing.expectEqual(@as(usize, 1), fixture.audit.publications);
    try std.testing.expectEqual(@as(usize, 1), fixture.audit.unpublished_releases);
    try std.testing.expect(fixture.service.retireJob(committed.key));
    try expectSourcesRetired(&reactor, &timer, receive_fd);
}

test "monotonic late dispatch reaches the original hard cutoff before reading" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var published = try fixture.prepare(1);
    var unread = try fixture.prepare(2);
    try fixture.service.stage(103);
    const receive_fd = fixture.receive_fd;
    var reactor: Reactor = undefined;
    try reactor.init(&fixture);
    defer reactor.deinit();
    try std.testing.expect(published.commit(&fixture.native, deadline - 1, .normal));
    try reactor.dispatch(wait_ms);
    try std.testing.expectEqual(@as(usize, 1), fixture.audit.publications);

    var timer: Timer = undefined;
    const soft = monotonicMs() + fixture_soft_ms;
    const hard = soft + mock.closing_drain_ms;
    try timer.initMonotonic(&reactor, soft, hard);
    try std.testing.expect(unread.commit(&fixture.native, deadline - 1, .normal));
    fixture.native.close();
    try waitThrough(hard);
    try reactor.dispatch(wait_ms);
    try std.testing.expect(timer.fired_at != 0);
    try std.testing.expectEqual(.cutoff, reactor.outcome);
    try std.testing.expectEqual(@as(usize, 1), reactor.records);
    try std.testing.expectEqual(@as(usize, 1), fixture.audit.publications);
    try std.testing.expectEqual(@as(usize, 2), fixture.audit.unpublished_releases);
    try std.testing.expectEqual(mock.Receipt.unknown, fixture.service.receipt(unread.key, fixture.binding));
    try std.testing.expect(!unread.commit(&fixture.native, deadline - 1, .normal));
    try std.testing.expect(fixture.service.retireJob(published.key));
    try std.testing.expect(!fixture.service.retireJob(unread.key));
    try expectSourcesRetired(&reactor, &timer, receive_fd);
}

test "monotonic delayed soft callback rearms only to the remaining grace" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    _ = try fixture.prepare(1);
    const receive_fd = fixture.receive_fd;
    var reactor: Reactor = undefined;
    try reactor.init(&fixture);
    defer reactor.deinit();
    var timer: Timer = undefined;
    const soft = monotonicMs() + fixture_soft_ms;
    const hard = soft + mock.closing_drain_ms;
    try timer.initMonotonic(&reactor, soft, hard);
    try waitThrough(soft + mock.closing_drain_ms / 2);
    try reactor.dispatch(0);
    try std.testing.expect(timer.fired_at != 0);
    try std.testing.expectEqual(.open, reactor.outcome);
    try std.testing.expectError(error.DeadEpoch, fixture.service.stage(102));
    const remaining: c_int = @intCast(hard -| monotonicMs());
    try reactor.dispatch(remaining + 100);
    try std.testing.expectEqual(.cutoff, reactor.outcome);
    try std.testing.expect(monotonicMs() >= hard);
    try std.testing.expectEqual(@as(usize, 1), fixture.audit.unpublished_releases);
    try expectSourcesRetired(&reactor, &timer, receive_fd);
    var byte: u8 = undefined;
    try std.testing.expectEqual(@as(isize, 0), std.c.recv(fixture.native.fd, @ptrCast(&byte), 1, std.c.MSG.DONTWAIT));
}
