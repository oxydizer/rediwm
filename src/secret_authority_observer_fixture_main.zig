//! Noninstalled private login-manager observer qualification. Two distinct
//! D-Bus peers share a disposable loop and a synthetic login manager name.
//! No actual logind, user session, credentials, input or provider is reached.
const std = @import("std");
const wl = @import("wayland").server.wl;
const dbus = @import("dbus");
const platform = @import("platform");
const publication = @import("session/publication.zig");
const grant = @import("session/authority_grant.zig");
const transport = @import("session/authority_observer.zig");
const c = std.c;
const C = dbus.Connection;
const wire = dbus.wire;
const allocator = std.heap.page_allocator;
const selected_id = "synthetic-observer-login";
const selected_path = "/org/freedesktop/login1/session/synthetic_observer";
const other_path = "/org/freedesktop/login1/session/other";
const manager_path = "/org/freedesktop/login1";
const manager = "org.freedesktop.login1.Manager";
const session_iface = "org.freedesktop.login1.Session";
const properties = "org.freedesktop.DBus.Properties";
const daemon = "org.freedesktop.DBus";
const daemon_path = "/org/freedesktop/DBus";

const Mode = enum { offline, relay_delay_replace, relay_delay_async, relay_delay_session, relay_delay_lock, relay_delay_sleep, relay_delay_owner, relay_delay_disconnect, relay_delay_timeout, relay_delay_wrong, relay_delay_reader, relay_delay_stale, relay_session, relay_lock, relay_sleep, relay_owner, relay_disconnect, relay_lease, relay_stale, relay_route_generation, relay_route_child, relay_route_topology, relay_route_seat, relay_route_lock, relay_route_observer, events, wrong_sender, wrong_serial, wrong_path, wrong_identity, wrong_seat, foreign_seat, seat_sender, seat_missing, seat_lock, inactive, stale_reply, denied_subscription, disconnect, sleep_owner_loss, sleep_malformed, sleep_disconnect, query_disconnect };

const LeaseBus = @import("secret_supervisor_fixture_main.zig").FixtureBus;

const Reply = struct {
    done: bool = false,
    ok: bool = false,
    serial: u32 = 0,
    expect_name: bool = false,

    fn callback(owner: ?*anyopaque, _: *C, result: C.Failure!wire.Message) void {
        const self: *Reply = @ptrCast(@alignCast(owner orelse return));
        self.done = true;
        const msg = result catch return;
        if (msg.kind != .method_return or msg.headers.reply_serial == null or msg.headers.reply_serial.? != self.serial or
            !std.mem.eql(u8, msg.headers.sender orelse "", daemon)) return;
        if (self.expect_name) {
            if (!std.mem.eql(u8, msg.headers.signature, "u")) return;
            var body = msg.body;
            const status = body.uint32() catch return;
            body.done() catch return;
            self.ok = status == 1;
        } else self.ok = true;
    }
};

fn finishReply(loop: *wl.EventLoop, reply: *Reply) !void {
    const deadline = platform.clock.monotonicMs() + 10_000;
    while (!reply.done) {
        if (platform.clock.monotonicMs() >= deadline) return error.FixtureReplyTimeout;
        try loop.dispatch(50);
    }
    if (!reply.ok) return error.FixtureReplyFailed;
}

fn hello(loop: *wl.EventLoop, conn: *C) !void {
    var result: Reply = .{};
    errdefer conn.close();
    result.serial = try conn.hello(&result, Reply.callback);
    try finishReply(loop, &result);
    if (conn.unique_name == null) return error.FixtureReplyFailed;
}

fn claim(loop: *wl.EventLoop, conn: *C) !void {
    var result: Reply = .{ .expect_name = true };
    errdefer conn.close();
    result.serial = try conn.requestName(transport.fixture_service, 4, &result, Reply.callback);
    try finishReply(loop, &result);
}

fn release(loop: *wl.EventLoop, conn: *C) !void {
    var body: wire.Writer = .{ .allocator = allocator };
    defer body.deinit();
    try body.string(transport.fixture_service);
    var result: Reply = .{ .expect_name = true };
    errdefer conn.close();
    result.serial = try conn.call(daemon, daemon_path, daemon, "ReleaseName", "s", &body, &result, Reply.callback, 3000);
    try finishReply(loop, &result); // 1 = RELEASED
}

const Mock = struct {
    mode: Mode,
    alternate: *C,
    path_calls: usize = 0,
    property_calls: usize = 0,
    active: bool = true,
    pipe_peer: ?c_int = null,

    fn install(self: *Mock, conn: *C) !void {
        try conn.register(.{ .path = manager_path, .interface = manager, .member = "Inhibit", .owner = self, .callback = method });
        try conn.register(.{ .path = manager_path, .interface = manager, .member = "GetSession", .owner = self, .callback = method });
        try conn.register(.{ .path = selected_path, .interface = properties, .member = "Get", .owner = self, .callback = method });
    }

    fn method(owner: ?*anyopaque, conn: *C, request: wire.Message) !void {
        const self: *Mock = @ptrCast(@alignCast(owner orelse return error.InvalidFixture));
        if (request.flags & wire.flag_no_auto_start == 0) return error.UnexpectedActivation;
        var reader = request.body;
        var body: wire.Writer = .{ .allocator = allocator };
        defer body.deinit();
        if (std.mem.eql(u8, request.headers.member orelse "", "Inhibit")) {
            if (self.pipe_peer != null or !std.mem.eql(u8, request.headers.destination orelse "", conn.unique_name.?) or
                !std.mem.eql(u8, request.headers.signature, "ssss") or !std.mem.eql(u8, try reader.string(), "sleep"))
                return error.BadDelayRequest;
            _ = try reader.string();
            _ = try reader.string();
            if (!std.mem.eql(u8, try reader.string(), "delay")) return error.BadDelayRequest;
            try reader.done();
            var pipe: [2]c_int = undefined;
            if (c.pipe(&pipe) != 0) return error.NoPipe;
            // The pinned owner can still return the wrong end.
            const outgoing: usize = if (self.mode == .relay_delay_reader) 0 else 1;
            self.pipe_peer = pipe[1 - outgoing];
            defer _ = c.close(pipe[outgoing]);
            if (self.mode == .relay_delay_stale) try lockSignal(conn, selected_path);
            const sender = if (self.mode == .relay_delay_wrong) self.alternate else conn;
            try sender.replyWithFd(request, pipe[outgoing]);
            // Lock and the stale descriptor are separate sendmsg frames.
            if (self.mode == .relay_delay_stale) {
                try sender.flush();
                try sender.flush();
            }
            return;
        }
        if (std.mem.eql(u8, request.headers.member orelse "", "GetSession")) {
            if (!std.mem.eql(u8, request.headers.signature, "s") or !std.mem.eql(u8, try reader.string(), selected_id))
                return error.BadSessionRequest;
            try reader.done();
            self.path_calls += 1;
            try body.objectPath(if (self.mode == .wrong_path) "/org/freedesktop/login1/not_a_session" else selected_path);
            switch (self.mode) {
                // Keep the actual correlated query outstanding until the
                // private daemon is stopped by the test host.
                .query_disconnect => {},
                .wrong_sender => try self.alternate.reply(request, "o", &body),
                .wrong_serial => try conn.send(.method_return, 0, conn.allocateSerial(), .{
                    .destination = request.headers.sender orelse return error.BadSessionRequest,
                    .reply_serial = request.serial + 1000,
                    .signature = "o",
                }, &body),
                else => try conn.reply(request, "o", &body),
            }
            return;
        }
        if (!std.mem.eql(u8, request.headers.member orelse "", "Get") or
            !std.mem.eql(u8, request.headers.signature, "ss") or !std.mem.eql(u8, try reader.string(), session_iface))
            return error.BadPropertyRequest;
        const field = try reader.string();
        try reader.done();
        self.property_calls += 1;
        if (std.mem.eql(u8, field, "Id")) {
            try body.variant("s");
            try body.string(if (self.mode == .wrong_identity) "other" else selected_id);
        } else if (std.mem.eql(u8, field, "User")) {
            try body.variant("(uo)");
            try body.alignTo(8);
            const uid = c.getuid();
            try body.uint32(uid);
            var buf: [64]u8 = undefined;
            try body.objectPath(try std.fmt.bufPrint(&buf, "/org/freedesktop/login1/user/_{d}", .{uid}));
        } else if (std.mem.eql(u8, field, "Seat")) {
            try body.variant("(so)");
            try body.alignTo(8);
            try body.string(switch (self.mode) {
                .seat_missing => "",
                .foreign_seat => "seat1",
                else => "seat0",
            });
            try body.objectPath(switch (self.mode) {
                .seat_missing => "/",
                .wrong_seat, .foreign_seat => "/org/freedesktop/login1/seat/seat1",
                else => "/org/freedesktop/login1/seat/seat0",
            });
            if (self.mode == .seat_sender) return self.alternate.reply(request, "v", &body);
            if (self.mode == .seat_lock) try lockSignal(conn, selected_path);
        } else if (std.mem.eql(u8, field, "Active")) {
            try body.variant("b");
            try body.boolean(self.mode != .inactive and self.active);
            if (self.mode == .stale_reply or self.mode == .relay_session or self.mode == .relay_delay_session or self.mode == .relay_delay_async or self.mode == .relay_delay_replace) try lockSignal(conn, selected_path);
        } else if (std.mem.eql(u8, field, "Remote") or std.mem.eql(u8, field, "LockedHint")) {
            try body.variant("b");
            try body.boolean(false);
        } else return error.BadPropertyRequest;
        try conn.reply(request, "v", &body);
    }
};

fn lockSignal(conn: *C, path: []const u8) !void {
    const body: wire.Writer = .{ .allocator = allocator };
    try conn.signal(path, session_iface, "Lock", "", &body);
}

fn phaseSignal(conn: *C, member: []const u8, beginning: bool) !void {
    var body: wire.Writer = .{ .allocator = allocator };
    defer body.deinit();
    try body.boolean(beginning);
    try conn.signal(manager_path, manager, member, "b", &body);
}

fn activeLost(conn: *C) !void {
    var body: wire.Writer = .{ .allocator = allocator };
    defer body.deinit();
    try body.string(session_iface);
    const changed = try body.beginArray(8);
    try body.alignTo(8);
    try body.string("Active");
    try body.variant("b");
    try body.boolean(false);
    try body.endArray(changed);
    const invalidated = try body.beginArray(4);
    try body.endArray(invalidated);
    try conn.signal(selected_path, properties, "PropertiesChanged", "sa{sv}as", &body);
}

fn removed(conn: *C) !void {
    var body: wire.Writer = .{ .allocator = allocator };
    defer body.deinit();
    try body.string(selected_id);
    try body.objectPath(selected_path);
    try conn.signal(manager_path, manager, "SessionRemoved", "so", &body);
}

fn waitStatus(loop: *wl.EventLoop, observer: *transport.Observer, expected: transport.Status) !void {
    const deadline = platform.clock.monotonicMs() + 10_000;
    while (observer.status != expected) {
        if (observer.status == .retired or platform.clock.monotonicMs() >= deadline) return error.UnexpectedObserverStatus;
        try loop.dispatch(25);
    }
}

fn issue(observer: *transport.Observer, address: []const u8, lease: grant.Lease, serial: u64) !grant.Challenge {
    const challenge: grant.Challenge = .{ .lease_generation = lease.generation, .publication_generation = 1, .serial = serial, .nonce = @splat(@intCast(serial)) };
    try observer.start(address, transport.fixture_service, lease, challenge);
    return challenge;
}

fn expectObserved(loop: *wl.EventLoop, observer: *transport.Observer, address: []const u8, lease: grant.Lease, serial: u64) !grant.Challenge {
    const challenge = try issue(observer, address, lease, serial);
    try waitStatus(loop, observer, .observed);
    const obs = if (observer.observation) |*value| value else return error.NoObservation;
    if (!obs.stateComplete() or obs.input_confirmed or obs.ready(challenge, lease, observer.generation)) return error.UnexpectedPositiveAuthority;
    return challenge;
}

const Modal = @import("secret_service/prompt_privacy.zig").Modal(.classic);

fn loseSession(context: *anyopaque) void {
    const modal: *Modal = @ptrCast(@alignCast(context));
    modal.event(.bus_lost);
}

// Synthetic seat, sealing and output receipts. Only the bus observation,
// locked buffers and synchronous revocation are real in this fixture.
const seat_fixture = @import("secret_service/seat_fixture.zig");

fn openSynthetic(observer: *transport.Observer, modal: *Modal) !Modal.Permit {
    const permit = try prepareSynthetic(observer, modal);
    try seat_fixture.exercise(observer, modal, permit, null);
    const view = modal.view(permit, 3) orelse return error.NoMask;
    if (!std.mem.eql(u8, view.password, "•") or !std.mem.eql(u8, view.confirmation.?, "•") or
        observer.observation.?.input_confirmed) return error.BadMaskOrAuthority;
    return permit;
}

fn prepareSynthetic(observer: *transport.Observer, modal: *Modal) !Modal.Permit {
    const permit = try seat_fixture.begin(observer, modal, .{ .context = modal, .revoke = loseSession });
    if (!modal.sealed(permit, 1) or modal.key(permit, .virtual_keyboard, .password, "x", 2)) return error.BadSeat;
    return permit;
}

fn checkLoss(observer: *transport.Observer, modal: *Modal, permit: Modal.Permit) !void {
    // Check memory before any subsequent input, view, timer or teardown.
    if (modal.phase != .retiring or modal.guard.interactive or observer.loss != null or
        modal.password.len != 0 or modal.confirmation.len != 0 or
        !std.mem.allEqual(u8, modal.password.bytes, 0) or
        !std.mem.allEqual(u8, modal.confirmation.bytes, 0)) return error.PromptStillLive;
    if (modal.key(permit, .physical_seat, .password, "x", 4) or modal.acquire() != null) return error.StaleInput;
    modal.replacement(permit, 0, 11);
    modal.presented(permit, 0, 11, true);
    modal.replacement(permit, 1, 12);
    modal.presented(permit, 1, 12, false);
    modal.resourcesGone(permit);
    modal.presented(permit, 1, 12, true);
    if (modal.phase != .retiring) return error.DiscardReleasedPrompt;
    modal.replacement(permit, 1, 13);
    modal.presented(permit, 1, 13, true);
    if (modal.phase != .idle or modal.acquire() != null) return error.BadRetirement;
}

fn expectLifecycleRefused(observer: *transport.Observer, address: []const u8, lease: grant.Lease, serial: u64) !void {
    const last = observer.last_serial;
    const conn = observer.conn;
    if (issue(observer, address, lease, serial)) |_| return error.LifecycleNotFenced else |err| {
        if (err != error.LifecyclePending) return err;
    }
    if (observer.last_serial != last or observer.conn != conn or observer.status != .retired) return error.RefusalChangedTransport;
    if (observer.observation) |*obs| if (obs.stateComplete() or obs.input_confirmed) return error.UnexpectedPositiveAuthority;
}

fn expectDisconnected(loop: *wl.EventLoop, observer: *transport.Observer) !void {
    const deadline = platform.clock.monotonicMs() + 5000;
    // An owner-loss signal alone is insufficient to test EOF. Wait for
    // Connection.close(), which completes pending calls then invokes the
    // observer's actual on_disconnect in the same dispatch turn.
    while (observer.conn == null or !observer.conn.?.closed) {
        if (platform.clock.monotonicMs() >= deadline) return error.MissingDisconnect;
        try loop.dispatch(25);
    }
    if (observer.reason != .disconnect or observer.lifecycle_fence != .terminal or
        observer.status != .retired or observer.pending != null or observer.resume_seen)
        return error.WrongRetirementCause;
}

fn pump(relay: *@import("session/secret_service_supervision.zig").Relay, published: *publication.Publication(LeaseBus), observer: *transport.Observer, expected: transport.Status) !void {
    const deadline = platform.clock.monotonicMs() + 5000;
    while (observer.status != expected) {
        var fds = [_]std.posix.pollfd{.{ .fd = relay.observationFd(), .events = std.posix.POLL.IN, .revents = 0 }};
        const remaining = deadline - platform.clock.monotonicMs();
        if (fds[0].fd < 0 or remaining <= 0 or c.poll(&fds, 1, @intCast(remaining)) <= 0) return error.ObserverNotDispatched;
        try relay.dispatchObservation(published, fds[0].revents);
    }
}

// Each supervisor startup probe opens and closes a private bus connection.
// The observer subscribes to NameOwnerChanged and must classify that traffic
// before the one-use receipt is consumed. Never drain the child socket here.
fn settleReceipt(relay: *@import("session/secret_service_supervision.zig").Relay, published: *publication.Publication(LeaseBus), observer: *transport.Observer, expected: grant.Ticket) !void {
    // Bound dispatch work even under continuous traffic. No waits or retries
    // of a failed receipt. The final live() check still requires quiet.
    for (0..8) |_| {
        if (observer.status != .observed or observer.generation != expected.manager_generation or
            relay.watch_generation != expected.manager_generation or
            !(observer.challenge orelse return error.LostReceiptChallenge).eql(expected.challenge))
            return error.ReceiptObservationChanged;
        var fds = [_]std.posix.pollfd{.{ .fd = relay.observationFd(), .events = std.posix.POLL.IN, .revents = 0 }};
        if (fds[0].fd < 0) return error.ReceiptObserverClosed;
        const ready = c.poll(&fds, 1, 0);
        if (ready < 0) return error.ReceiptObserverPoll;
        if (ready == 0) return;
        try relay.dispatchObservation(published, fds[0].revents);
    }
    return error.ReceiptObserverBusy;
}

const Delay = @import("session/secret_delay.zig").Delay;

fn expectPipe(reader: c_int, closed: bool) !void {
    var fds = [_]std.posix.pollfd{.{ .fd = reader, .events = std.posix.POLL.IN, .revents = 0 }};
    const n = c.poll(&fds, 1, if (closed) 1000 else 0);
    if (n < 0 or (closed and fds[0].revents & std.posix.POLL.HUP == 0) or
        (!closed and n != 0)) return error.DelayLifetimeMismatch;
}

// Observe the mock manager's endpoint concurrently. Timing only stop()
// would miss an early close followed by a wait on the supervisor side.
const PipeWatch = struct {
    reader: c_int,
    closed_at: ?i64 = null,

    fn run(self: *PipeWatch) void {
        var fds = [_]std.posix.pollfd{.{ .fd = self.reader, .events = std.posix.POLL.IN, .revents = 0 }};
        if (c.poll(&fds, 1, 6000) == 1 and fds[0].revents & std.posix.POLL.HUP != 0)
            self.closed_at = platform.clock.monotonicMs();
    }
};

fn offlineDelay(root: []const u8) !void {
    var pipe: [2]c_int = undefined;
    if (c.pipe(&pipe) != 0) return error.NoPipe;
    defer _ = c.close(pipe[0]);
    var delay: Delay = .{};
    const msg: wire.Message = .{
        .kind = .method_return,
        .serial = 4,
        .headers = .{ .signature = "h", .sender = ":1.5", .reply_serial = 3, .unix_fds = 1 },
        .body = .{ .bytes = &.{ 0, 0, 0, 0 }, .fds = pipe[1..2] },
    };
    for (0..4) |i| {
        var bad = msg;
        if (i == 3) bad.headers.unix_fds = 0;
        if (delay.accept(bad, if (i == 0) ":1.6" else ":1.5", if (i == 1) 2 else 3, if (i == 2) 1 else 2, 2)) |_| return error.UntrustedDelay else |_| {}
    }
    var broken: [2]c_int = undefined;
    if (c.pipe(&broken) != 0) return error.NoPipe;
    _ = c.close(broken[0]);
    defer _ = c.close(broken[1]);
    const path = try std.fmt.allocPrintSentinel(allocator, "{s}/regular", .{root}, 0);
    defer allocator.free(path);
    const file = try @import("session/login_sys.zig").openZ(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, 0o600);
    defer _ = c.close(file);
    for ([_]c_int{ pipe[0], file, broken[1] }) |fd| {
        var malformed = msg;
        malformed.body.fds = &.{fd};
        if (delay.accept(malformed, ":1.5", 3, 2, 2)) |_| return error.AcceptedMalformedEndpoint else |err| {
            if (err != error.InvalidInhibitor or delay.fd != null or delay.outcome != .pending) return error.InvalidRejection;
        }
    }
    try delay.accept(msg, ":1.5", 3, 2, 2);
    if (delay.accept(msg, ":1.5", 3, 2, 2)) |_| return error.ReplacedDelay else |_| {}
    _ = c.close(pipe[1]);
    try expectPipe(pipe[0], false);
    if (c.fcntl(delay.fd.?, std.posix.F.GETFD) != std.posix.FD_CLOEXEC) return error.InheritableDelay;
    if (delay.advance(false, platform.clock.monotonicMs() + 4000)) return error.EarlyNegativeRelease;
    try expectPipe(pipe[0], false);
    // A receipt at the deadline cannot convert a timeout to success.
    delay.finish(true, platform.clock.monotonicMs());
    if (delay.outcome != .timed_out or delay.fd != null) return error.FalseDelayReceipt;
    try expectPipe(pipe[0], true);
}

// No provider means the real worker cannot obtain terminal evidence. Its
// wake must return control immediately while the original FD stays held.
fn offlineRetirement(loop: *wl.EventLoop, published: *publication.Publication(LeaseBus), address: []const u8) !void {
    const lease = published.verifiedLease() orelse return error.FixtureLeaseFailed;
    const supervision = @import("session/secret_service_supervision.zig");
    var pipe: [2]c_int = undefined;
    if (c.pipe(&pipe) != 0) return error.NoPipe;
    defer _ = c.close(pipe[0]);
    var delay: Delay = .{ .fd = pipe[1], .generation = 5 };
    var watch = transport.Observer.init(allocator, loop);
    defer watch.deinit();
    watch.delay = &delay;
    watch.status = .checking;
    watch.generation = 5;
    watch.challenge = .{ .serial = 3, .publication_generation = 3, .lease_generation = lease.generation, .nonce = @splat(3) };
    var inactive: supervision.Owned = .{ .pid = 0, .handle = null, .sender = .{ .fd = null } };
    var job: supervision.Retirement = .{};
    var relay: supervision.Relay = .{
        .owned = &inactive,
        .watch = .{ .observer = &watch, .address = address },
        .watch_generation = 5,
        .publication_generation = 3,
        .published_lease = lease,
        .published = true,
        .retirement = &job,
    };
    defer relay.shutdown(.session_ended, @as(?*publication.Publication(LeaseBus), published)) catch {};
    try relay.suspended();
    const cutoff = job.deadline orelse return error.MissingBudget;
    if (job.fd() < 0 or !relay.retired or relay.published or watch.status != .retired) return error.UnfencedWorker;
    var fds = [_]std.posix.pollfd{.{ .fd = job.fd(), .events = std.posix.POLL.IN, .revents = 0 }};
    if (c.poll(&fds, 1, 2000) != 1) return error.NoWorkerWake;
    job.dispatch(3, published.verifiedLease(), true, false);
    if (try relay.retirementBarrier(lease) or job.deadline != cutoff or job.fd() >= 0) return error.BudgetReset;
    try expectPipe(pipe[0], false);

    if (relay.beforePublication()) |_| return error.ReplacementAllowed else |err| {
        if (err != error.RetirementPending or job.deadline != cutoff) return error.BudgetReset;
    }
    // Inject stale evidence into an isolated slot, never into the worker.
    var stale: supervision.Retirement = .{
        .delay = &delay,
        .generation = 4,
        .publication = 3,
        .lease = lease,
        .deadline = cutoff,
        .voluntary = true,
        .done = .init(true),
    };
    stale.dispatch(3, lease, false, false);
    if (!stale.invalidated) return error.StaleGeneration;
    stale.invalidated = false;
    stale.generation = 5;
    stale.dispatch(3, lease, false, true);
    try expectPipe(pipe[0], false);
    var lost = stale;
    var replaced = stale;
    stale.dispatch(4, lease, false, false);
    stale.dispatch(3, lease, false, false);
    try published.close();
    lost.dispatch(3, published.verifiedLease(), false, false);
    lost.dispatch(3, lease, false, false);
    try published.acquire();
    replaced.dispatch(3, published.verifiedLease(), false, false);
    if (!job.invalidated or !lost.invalidated or !replaced.invalidated or !stale.invalidated)
        return error.StalePublicationAccepted;
    try expectPipe(pipe[0], false);
    try relay.shutdown(.session_ended, @as(?*publication.Publication(LeaseBus), published));
    if (job.thread != null or job.deadline != null or platform.clock.monotonicMs() < cutoff or
        delay.outcome != .timed_out) return error.MissingTimeout;
    try expectPipe(pipe[0], true);
}

pub fn main(init: std.process.Init) !void {
    const args = init.minimal.args.vector;
    if (@import("builtin").os.tag == .linux and args.len == 2 and
        std.mem.eql(u8, std.mem.span(args[1]), "--synthetic-handoff-child"))
        return @import("secret_service/authority_process_fixture.zig").child(false);
    if (@import("builtin").os.tag == .linux and args.len == 2 and
        std.mem.eql(u8, std.mem.span(args[1]), "--synthetic-handoff-echo"))
        return @import("secret_service/authority_process_fixture.zig").child(true);
    // A non-serving lifecycle sink. No bus access, environment or secrets.
    const gated = args.len == 2 and std.mem.eql(u8, std.mem.span(args[1]), "--gated-sink");
    const delay_sink = gated or (args.len == 2 and std.mem.eql(u8, std.mem.span(args[1]), "--delay-sink"));
    if (delay_sink or (args.len == 2 and std.mem.eql(u8, std.mem.span(args[1]), "--sink"))) {
        var fds = [_]std.posix.pollfd{.{ .fd = 3, .events = std.posix.POLL.IN, .revents = 0 }};
        var packet: [128]u8 = undefined;
        var received = false;
        while (c.poll(&fds, 1, -1) > 0) {
            const n = c.read(3, &packet, packet.len);
            if (n == 0) break;
            if (n < 0) return error.SinkRead;
            if (delay_sink) {
                const protocol = @import("secret_service/lifecycle_channel.zig");
                const bytes = packet[0..@intCast(n)];
                if (received or (!std.mem.eql(u8, bytes, &try protocol.encode(1, .bus_lost)) and
                    !std.mem.eql(u8, bytes, &try protocol.encode(1, .session_ended)))) return error.UnexpectedDelayPacket;
                received = true;
            }
        }
        if (delay_sink and !received) return error.NoTerminalPacket;
        if (gated) {
            // Only the disposable harness supplies a duplex stderr socket.
            // The host releases this process after a real barrier refusal.
            var go: [1]u8 = undefined;
            if (c.write(2, "SINK_WAITING\n", 13) != 13 or c.read(2, &go, 1) != 1 or go[0] != 'y') return error.BadGate;
        }
        _ = c.write(2, "SINK_CLOSED\n", 12);
        return;
    }
    if (args.len != 7 or c.geteuid() == 0 or
        !std.mem.eql(u8, std.mem.span(args[1]), "--fixture-bus") or
        !std.mem.eql(u8, std.mem.span(args[3]), "--fixture-dir") or
        !std.mem.eql(u8, std.mem.span(args[5]), "--mode")) return error.ExplicitFixtureRequired;
    const root = std.mem.span(args[4]);
    if (!std.fs.path.isAbsolute(root) or !std.mem.startsWith(u8, std.fs.path.basename(root), "rediwm-authority-observer-"))
        return error.ExplicitFixtureRequired;
    const address = std.mem.span(args[2]);
    const expected = try std.fmt.allocPrint(allocator, "unix:path={s}/bus", .{root});
    defer allocator.free(expected);
    if (!std.mem.eql(u8, address, expected)) return error.ExplicitFixtureRequired;
    const mode = for (std.enums.values(Mode)) |candidate| {
        if (std.mem.eql(u8, std.mem.span(args[6]), @tagName(candidate))) break candidate;
    } else return error.ExplicitFixtureRequired;

    const asynchronous = mode == .relay_delay_async or mode == .relay_delay_replace;
    var lease_bus: LeaseBus = .{ .arena = .init(allocator), .allow_publication = mode == .relay_session or mode == .relay_delay_session or asynchronous };
    defer lease_bus.arena.deinit();
    var published = try publication.Publication(LeaseBus).init(allocator, &lease_bus, root, selected_id);
    defer published.deinit();
    try published.acquire();
    const lease = published.verifiedLease() orelse return error.FixtureLeaseFailed;
    const loop = try wl.EventLoop.create();
    defer loop.destroy();
    if (mode == .offline) {
        try @import("secret_service/seat_identity_fixture.zig").checkRoster();
        try offlineDelay(root);
        try @import("secret_service/prompt_host_fixture.zig").offline(loop);
        // Exercise the lease fence independently of transport availability.
        // Seed pending metadata only. No child, D-Bus query or grant.
        const supervision = @import("session/secret_service_supervision.zig");
        var inactive: supervision.Owned = .{ .pid = 0, .handle = null, .sender = .{ .fd = null } };
        // Repeat each pending case with checked synthetic replies and a
        // visible modal. The synthetic replies omit input confirmation.
        const faults = std.enums.values(seat_fixture.Fault);
        for (0..10 + faults.len) |index| {
            const scenario = index % 5;
            const current_lease = published.verifiedLease() orelse return error.FixtureLeaseFailed;
            var watch = transport.Observer.init(allocator, loop);
            defer watch.deinit();
            watch.status = .checking;
            watch.generation = 1;
            watch.lease = current_lease;
            watch.challenge = .{ .serial = 1, .publication_generation = 1, .lease_generation = current_lease.generation, .nonce = @splat(1) };
            var modal = try Modal.init();
            defer modal.deinit();
            defer watch.loss = null;
            const permit = if (index >= 5) blk: {
                const evidence = @import("secret_service/authority_fixture_evidence.zig");
                const verified = evidence.build(watch.challenge.?, current_lease, .missing_input) orelse return error.NoObservation;
                watch.observation = verified.observation;
                watch.status = .observed;
                if (index >= 10) {
                    const active = try prepareSynthetic(&watch, &modal);
                    try seat_fixture.exercise(&watch, &modal, active, faults[index - 10]);
                    watch.cancel();
                    try checkLoss(&watch, &modal, active);
                    continue;
                }
                break :blk try openSynthetic(&watch, &modal);
            } else null;
            var owner: supervision.Relay = .{
                .owned = &inactive,
                .watch = .{ .observer = &watch, .address = address },
                .watch_generation = 1,
                .published = true,
                .publication_generation = 1,
                .published_lease = current_lease,
            };
            try owner.dispatchObservation(&published, 0);
            if (owner.retired) return error.CurrentLeaseRefused;
            switch (scenario) {
                0 => try owner.lockChanged(true, current_lease),
                1 => try owner.suspended(),
                2 => try owner.beforePublication(),
                3 => owner.publication_generation += 1,
                else => {
                    try published.close();
                    try published.acquire();
                },
            }
            try owner.dispatchObservation(&published, 0);
            if (permit) |current| try checkLoss(&watch, &modal, current);
            if (watch.status != .retired or watch.challenge != null or owner.watch_generation != null or
                (scenario >= 3 and !owner.retired)) return error.ObservationSurvivedRevocation;
        }
        try offlineRetirement(loop, &published, address);
        return;
    }
    const delayed = std.mem.startsWith(u8, @tagName(mode), "relay_delay_");
    const primary = try C.openWithFds(allocator, loop, address, delayed);
    defer primary.destroy();
    const alternate = try C.openWithFds(allocator, loop, address, delayed);
    defer alternate.destroy();
    var mock: Mock = .{ .mode = mode, .alternate = alternate };
    defer if (mock.pipe_peer) |fd| {
        _ = c.close(fd);
    };
    try mock.install(primary);
    try mock.install(alternate);
    try hello(loop, primary);
    try hello(loop, alternate);
    try claim(loop, primary);
    var delay: Delay = .{};
    var observer = transport.Observer.init(allocator, loop);
    if (delayed) observer.delay = &delay;
    defer observer.deinit();
    var stdout = std.Io.File.stdout().writer(init.io, &.{});

    if (std.mem.startsWith(u8, @tagName(mode), "relay_")) {
        const supervision = @import("session/secret_service_supervision.zig");
        var buffer: [platform.exe.max_path]u8 = undefined;
        const path = try std.fmt.allocPrintSentinel(allocator, "{s}", .{platform.exe.path(&buffer) orelse return error.NoSelfPath}, 0);
        defer allocator.free(path);
        const argv = [_:null]?[*:0]const u8{ path.ptr, if (asynchronous) "--gated-sink" else if (delayed and mode != .relay_delay_timeout) "--delay-sink" else "--sink" };
        const envp = [_:null]?[*:0]const u8{};
        var owned = (try supervision.start(@as(?*@TypeOf(published), &published), true, true, allocator, address, "org.rediwm.SecretService.ObserverSink", path, &argv, &envp)) orelse return error.NoSink;
        defer owned.deinit();
        var relay: supervision.Relay = .{ .owned = &owned, .watch = .{ .observer = &observer, .address = address } };
        var job: supervision.Retirement = .{};
        if (asynchronous) relay.retirement = &job;
        defer relay.shutdown(.session_ended, @as(?*publication.Publication(LeaseBus), &published)) catch {};
        if (delayed and mode != .relay_delay_session and !asynchronous) {
            try relay.publishResult(true, published.verifiedLease());
            if (mode == .relay_delay_wrong or mode == .relay_delay_reader or mode == .relay_delay_stale) {
                try pump(&relay, &published, &observer, .retired);
                if (delay.outcome != .pending or delay.fd != null or observer.reason !=
                    @as(transport.Reason, if (mode == .relay_delay_stale) .lock else .bad_reply)) return error.StaleDelay;
            } else {
                try pump(&relay, &published, &observer, .observed);
                if (delay.fd == null or relay.grant.pending != null or relay.grant.accepted != null or
                    observer.observation.?.input_confirmed) return error.InvalidDelay;
                try expectPipe(mock.pipe_peer orelse return error.NoPipe, false);
                switch (mode) {
                    .relay_delay_lock => try relay.lockChanged(true, lease),
                    .relay_delay_sleep => try phaseSignal(primary, "PrepareForSleep", true),
                    .relay_delay_disconnect => {
                        try stdout.interface.print("OBSERVED\n", .{});
                        try stdout.interface.flush();
                    },
                    .relay_delay_owner => {
                        try release(loop, primary);
                        try claim(loop, alternate);
                        try relay.dispatchObservation(&published, 0);
                    },
                    .relay_delay_timeout => {
                        var reader: PipeWatch = .{ .reader = mock.pipe_peer.? };
                        const watcher = try std.Thread.spawn(.{}, PipeWatch.run, .{&reader});
                        const start = platform.clock.monotonicMs();
                        {
                            defer watcher.join();
                            // The child exits cleanly on EOF, without a terminal packet.
                            try relay.stop(null);
                        }
                        const elapsed = (reader.closed_at orelse return error.NoDelayRelease) - start;
                        if (elapsed < 4000 or elapsed >= 6000) return error.WrongDelayReleaseTime;
                    },
                    else => unreachable,
                }
                try pump(&relay, &published, &observer, .retired);
                if (mode == .relay_delay_timeout) {
                    if (delay.outcome != .timed_out) return error.FalseDelayReceipt;
                } else if (delay.outcome != .retired) return error.NoDelayReceipt;
            }
            if (mode == .relay_delay_reader) {
                // POLLERR on the retained writer proves even a stray copy
                // of the malformed reader did not survive dispatch.
                var fds = [_]std.posix.pollfd{.{ .fd = mock.pipe_peer orelse return error.NoPipe, .events = 0, .revents = 0 }};
                if (c.poll(&fds, 1, 1000) != 1 or fds[0].revents != std.posix.POLL.ERR)
                    return error.RetainedDelayReader;
            } else try expectPipe(mock.pipe_peer orelse return error.NoPipe, true);
            if (!relay.retired or owned.handle != null or try relay.retirementBarrier(lease)) return error.DelayGrantedAuthority;
        } else if (mode == .relay_session or mode == .relay_delay_session or asynchronous) {
            lease_bus.audit_revoke = &relay;
            defer lease_bus.audit_revoke = null;
            const compositor = try std.fmt.allocPrintSentinel(allocator, "{s}/rediwm-secret-compositor-fixture", .{root}, 0);
            defer allocator.free(compositor);
            var env = std.process.Environ.Map.init(allocator);
            defer env.deinit();
            const result = try @import("session/supervisor.zig").supervise(@TypeOf(published), .{
                .allocator = allocator,
                .compositor = compositor,
                .env = &env,
                .log_fd = 2,
                .publication = &published,
                .secret_relay = &relay,
            });
            if (result != 0 or !relay.retired or observer.reason != .lock or observer.conn != null or
                relay.publication_generation != 1 or owned.handle != null or owned.sender.sequence.next != 2)
                return error.SupervisorObservationFailed;
            if (delayed) {
                if (asynchronous and (!job.done.load(.acquire) or job.thread != null or job.deadline != null))
                    return error.IncompleteRetirement;
                if (mode == .relay_delay_replace) {
                    if (!job.invalidated or !job.voluntary or delay.outcome != .timed_out) return error.ReplacementAccepted;
                } else if (delay.outcome != .retired) return error.NoDelayReceipt;
                try expectPipe(mock.pipe_peer orelse return error.NoPipe, true);
            }
        } else {
            const identity = @import("secret_service/seat_identity_fixture.zig");
            const seat: identity.Seat = .{ .id = 1 };
            const device: identity.Device = .{ .seat = &seat };
            var registration_fence: @import("capture/prompt_fence.zig") = .{};
            const registration = try identity.initial(&registration_fence, &device);
            var handoff: @import("secret_service/authority_handoff_fixture.zig").Handoff = .{};
            defer {
                if (observer.loss != null) observer.cancel();
                handoff.revoke();
            }
            try relay.publishResult(true, published.verifiedLease());
            try handoff.issue(&relay, &published);
            if (observer.status != .checking) return error.UnboundSupervisorObserver;
            const linux_process = @import("builtin").os.tag == .linux;
            const Exchange = @import("secret_service/authority_process_fixture.zig").Exchange;
            var old_exchange: ?Exchange = null;
            defer if (old_exchange) |*old| old.owned.deinit();
            if (mode == .relay_stale) {
                if (linux_process) old_exchange = try Exchange.start(&published, &relay, allocator, address, path, false);
                // Destroy an outstanding Hello, then reuse the same lease.
                const first = observer.generation;
                handoff.revoke();
                try relay.beforePublication();
                if (observer.conn != null or observer.generation == first or observer.pending != null)
                    return error.PendingObservationSurvived;
                try relay.publishResult(true, published.verifiedLease());
                try handoff.issue(&relay, &published);
                if (observer.challenge.?.publication_generation != 2) return error.ReusedPublication;
            }
            try pump(&relay, &published, &observer, .observed);
            const observed = observer.observation orelse return error.NoObservation;
            const sequence = owned.sender.sequence.next;
            try relay.lockChanged(false, published.verifiedLease());
            if (!observed.stateComplete() or observed.input_confirmed or relay.grant.pending != null or
                relay.grant.accepted != null or sequence != owned.sender.sequence.next) return error.UnexpectedPositiveAuthority;

            var exchange: ?Exchange = null;
            defer {
                handoff.revoke();
                if (exchange) |*peer| peer.owned.deinit();
            }
            if (linux_process) {
                if (old_exchange) |*old| {
                    if (old.take(&published, &relay, &handoff.gate, registration)) return error.ReplacedChildGranted;
                    try old.finish();
                }
                if (mode == .relay_sleep) {
                    var echo = try Exchange.start(&published, &relay, allocator, address, path, true);
                    defer echo.owned.deinit();
                    try settleReceipt(&relay, &published, &observer, observed.ticket);
                    if (!echo.live(&relay) or echo.take(&published, &relay, &handoff.gate, registration))
                        return error.ChildEchoGranted;
                    try echo.finish();
                }
                if (mode == .relay_lock) {
                    var gone = try Exchange.start(&published, &relay, allocator, address, path, false);
                    defer gone.owned.deinit();
                    try gone.finish();
                    try settleReceipt(&relay, &published, &observer, observed.ticket);
                    if (gone.take(&published, &relay, &handoff.gate, registration)) return error.DeadChildGranted;
                }
                exchange = try Exchange.start(&published, &relay, allocator, address, path, false);
                const peer = &exchange.?;
                try settleReceipt(&relay, &published, &observer, observed.ticket);
                if (!peer.live(&relay)) return error.ProcessCustodyBeforeReceipt;
                if (!peer.take(&published, &relay, &handoff.gate, registration)) return error.FirstProcessReceiptRejected;
                if (peer.take(&published, &relay, &handoff.gate, registration)) return error.ProcessReceiptReplayed;
            }
            try handoff.respond(&relay, &published, registration);
            if (linux_process and !exchange.?.live(&relay)) return error.LostProcessCustody;
            const routing = std.mem.startsWith(u8, @tagName(mode), "relay_route_");
            if (routing and !linux_process) return error.ProcessFixtureRequiresLinux;
            if (routing or mode == .relay_owner or mode == .relay_disconnect) {
                if (!handoff.accept(&relay, &published, &device, registration.generation) or
                    handoff.pair != null or handoff.proof != null) return error.NoPrivateHandoff;
                if (mode == .relay_disconnect and
                    (handoff.accept(&relay, &published, &device, registration.generation) or !handoff.retired()))
                    return error.HandoffReplay;
            }
            if (observer.observation.?.input_confirmed or relay.grant.accepted != null or
                relay.grant.pending != null or owned.sender.sequence.next != sequence) return error.LeakedHandoff;

            var route: ?seat_fixture.Exclusive = null;
            defer if (route) |*owner| owner.deinit();
            if (routing) {
                route = .{ .modal = try Modal.init(), .fence = registration_fence, .handoff = &handoff, .peer = &exchange.?, .relay = &relay };
                try route.?.exercise(&published);
            }
            switch (mode) {
                .relay_route_generation, .relay_route_child, .relay_route_topology, .relay_route_seat, .relay_route_lock, .relay_route_observer => {
                    const owner = &route.?;
                    switch (mode) {
                        .relay_route_generation => try owner.invalidate(&published, .generation),
                        .relay_route_child => try owner.invalidate(&published, .child),
                        .relay_route_topology => try owner.invalidate(&published, .topology),
                        .relay_route_seat => owner.fence.lose(.deactivate),
                        .relay_route_lock => owner.fence.lose(.lock),
                        .relay_route_observer => {
                            if (handoff.retired() or owner.modal.phase != .visible) return error.PrematureLoss;
                        },
                        else => unreachable,
                    }
                    if (mode != .relay_route_observer and (!handoff.retired() or owner.modal.phase != .retiring))
                        return error.DeferredSeatLoss;
                    try lockSignal(primary, selected_path);
                },
                .relay_lock, .relay_sleep => {
                    if (mode == .relay_lock) try relay.lockChanged(true, lease) else try relay.suspended();
                    if (!handoff.retired() or handoff.accept(&relay, &published, &device, registration.generation))
                        return error.PendingGrantSurvived;
                    try relay.lockChanged(false, lease);
                    if (!relay.active() or owned.sender.sequence.next != sequence + 1 or relay.observationFd() >= 0 or
                        observer.conn != null or observer.observation != null) return error.LifecycleNotFenced;
                    if (try relay.retirementBarrier(lease)) return error.UnexpectedPositiveAuthority;
                },
                .relay_owner => {
                    try release(loop, primary);
                    try claim(loop, alternate);
                    try relay.dispatchObservation(&published, 0);
                },
                .relay_disconnect => {
                    try stdout.interface.print("OBSERVED\n", .{});
                    try stdout.interface.flush();
                },
                .relay_lease => {
                    try published.close();
                    try published.acquire();
                    if (handoff.accept(&relay, &published, &device, registration.generation) or !handoff.retired())
                        return error.StaleLeaseGranted;
                    try relay.dispatchObservation(&published, 0);
                },
                .relay_stale => {
                    handoff.unplug(&device);
                    if (!handoff.retired() or handoff.accept(&relay, &published, &device, registration.generation))
                        return error.UnplugGranted;
                    try lockSignal(primary, selected_path);
                },
                else => unreachable,
            }
            try pump(&relay, &published, &observer, .retired);
            if (!handoff.retired()) return error.HandoffSurvivedLoss;
            if (route) |*owner| {
                if (observer.reason != .lock) return error.WrongRouteRetirement;
                try owner.checkRetired(&published, mode == .relay_route_observer);
            }
            if (linux_process and mode != .relay_route_child) try exchange.?.finish();
            if (!relay.retired or owned.handle != null or observer.observation != null or observer.conn != null or
                relay.published_lease != null) return error.IncompleteRetirement;
            if (mode == .relay_owner and observer.reason != .owner_change) return error.WrongRetirementCause;
            if (mode == .relay_stale and observer.reason != .lock) return error.WrongRetirementCause;
        }
    } else if (mode == .foreign_seat) {
        // A valid session on another seat can be observed, never admitted.
        const challenge = try expectObserved(loop, &observer, address, lease, 1);
        var modal = try Modal.init();
        defer modal.deinit();
        defer observer.loss = null;
        if (prepareSynthetic(&observer, &modal)) |_| return error.ForeignSeatAdmitted else |err| {
            if (err != error.WrongLoginSeat) return err;
        }
        if (observer.loss != null or modal.phase != .idle or modal.guard.interactive or
            mock.path_calls != 1 or mock.property_calls != 6) return error.ForeignSeatSideEffects;
        if (observer.start(address, transport.fixture_service, lease, challenge)) |_| return error.ReusedChallenge else |err| {
            if (err != error.StaleObservation or observer.status != .retired or observer.reason != .stale_request)
                return error.WrongRetirementCause;
        }
    } else if (mode == .events or mode == .disconnect or mode == .sleep_owner_loss or mode == .sleep_malformed or mode == .sleep_disconnect) {
        _ = try expectObserved(loop, &observer, address, lease, 1);
        var modal = try Modal.init();
        defer modal.deinit();
        defer observer.loss = null;
        const old_ticket = observer.observation.?.ticket;
        var permit = try openSynthetic(&observer, &modal);
        if (mode == .disconnect) {
            try stdout.interface.print("OBSERVED\n", .{});
            try stdout.interface.flush();
            try expectDisconnected(loop, &observer);
            try checkLoss(&observer, &modal, permit);
            try expectLifecycleRefused(&observer, address, lease, 2);
        } else if (mode != .events) {
            try phaseSignal(primary, "PrepareForSleep", true);
            try waitStatus(loop, &observer, .retired);
            try checkLoss(&observer, &modal, permit);
            if (observer.reason != .sleep) return error.WrongRetirementCause;
            try expectLifecycleRefused(&observer, address, lease, 2);
            if (mode == .sleep_disconnect) {
                try stdout.interface.print("OBSERVED\n", .{});
                try stdout.interface.flush();
            } else {
                if (mode == .sleep_owner_loss) {
                    try release(loop, primary);
                    try claim(loop, alternate);
                } else {
                    const malformed: wire.Writer = .{ .allocator = allocator };
                    try primary.signal(manager_path, manager, "PrepareForSleep", "", &malformed);
                }
            }
            const loss_deadline = platform.clock.monotonicMs() + 5000;
            while (observer.lifecycle_fence != .terminal) {
                if (platform.clock.monotonicMs() >= loss_deadline) return error.MissingTerminalFence;
                try loop.dispatch(25);
            }
            if (mode == .sleep_disconnect) try expectDisconnected(loop, &observer);
            if (mode != .sleep_disconnect) {
                // The old exact sender may still emit the old matched signal.
                // Neither its resume nor a replacement owner's clears loss.
                try phaseSignal(primary, "PrepareForSleep", false);
                try phaseSignal(alternate, "PrepareForSleep", false);
                const resume_settle = platform.clock.monotonicMs() + 500;
                while (platform.clock.monotonicMs() < resume_settle) try loop.dispatch(25);
            }
            if (observer.resume_seen or mock.path_calls != 1 or mock.property_calls != 6) return error.UnexpectedResume;
            try expectLifecycleRefused(&observer, address, lease, 3);
        } else {
            try lockSignal(primary, other_path);
            const settle = platform.clock.monotonicMs() + 100;
            while (platform.clock.monotonicMs() < settle) try loop.dispatch(10);
            if (observer.status != .observed) return error.ForeignPathAffectedObservation;
            try lockSignal(primary, selected_path);
            try waitStatus(loop, &observer, .retired);
            try checkLoss(&observer, &modal, permit);
            if (observer.reason != .lock) return error.WrongRetirementCause;

            _ = try expectObserved(loop, &observer, address, lease, 2);
            if (observer.watchLoss(old_ticket, .{ .context = &modal, .revoke = loseSession })) return error.StaleWatch;
            permit = try openSynthetic(&observer, &modal);
            mock.active = false;
            try activeLost(primary);
            try waitStatus(loop, &observer, .retired);
            try checkLoss(&observer, &modal, permit);
            if (observer.reason != .selected_change) return error.WrongRetirementCause;
            mock.active = true;

            const before_sleep = try expectObserved(loop, &observer, address, lease, 3);
            permit = try openSynthetic(&observer, &modal);
            const old_generation = observer.generation;
            try phaseSignal(primary, "PrepareForSleep", true);
            try waitStatus(loop, &observer, .retired);
            try checkLoss(&observer, &modal, permit);
            if (observer.reason != .sleep) return error.WrongRetirementCause;
            try expectLifecycleRefused(&observer, address, lease, 4);
            try phaseSignal(primary, "PrepareForSleep", false);
            const resume_deadline = platform.clock.monotonicMs() + 5000;
            while (!observer.resume_seen) {
                if (platform.clock.monotonicMs() >= resume_deadline) return error.NoResumeSignal;
                try loop.dispatch(25);
            }
            if (observer.start(address, transport.fixture_service, lease, before_sleep)) |_| return error.ReusedChallenge else |err| {
                if (err != error.StaleObservation) return err;
            }
            _ = try expectObserved(loop, &observer, address, lease, 4);
            permit = try openSynthetic(&observer, &modal);
            if (observer.generation <= old_generation) return error.ReusedGeneration;
            try removed(primary);
            try waitStatus(loop, &observer, .retired);
            try checkLoss(&observer, &modal, permit);
            if (observer.reason != .removed) return error.WrongRetirementCause;

            _ = try expectObserved(loop, &observer, address, lease, 5);
            permit = try openSynthetic(&observer, &modal);
            try release(loop, primary);
            try claim(loop, alternate);
            try waitStatus(loop, &observer, .retired);
            try checkLoss(&observer, &modal, permit);
            if (observer.reason != .owner_change) return error.WrongRetirementCause;
            _ = try expectObserved(loop, &observer, address, lease, 6);
            permit = try openSynthetic(&observer, &modal);
            if (!std.mem.eql(u8, observer.observation.?.uniqueOwner(), alternate.unique_name.?)) return error.WrongNewOwner;
            try phaseSignal(alternate, "PrepareForShutdown", true);
            try waitStatus(loop, &observer, .retired);
            try checkLoss(&observer, &modal, permit);
            if (observer.reason != .shutdown) return error.WrongRetirementCause;
            try expectLifecycleRefused(&observer, address, lease, 7);
            try phaseSignal(alternate, "PrepareForShutdown", false);
            const shutdown_settle = platform.clock.monotonicMs() + 100;
            while (platform.clock.monotonicMs() < shutdown_settle) try loop.dispatch(10);
            try expectLifecycleRefused(&observer, address, lease, 8);
            if (mock.path_calls != 6 or mock.property_calls != 36) return error.IncompleteActualQueries;
        }
    } else if (mode == .query_disconnect) {
        _ = try issue(&observer, address, lease, 1);
        const query_deadline = platform.clock.monotonicMs() + 5000;
        while (mock.path_calls == 0) {
            if (platform.clock.monotonicMs() >= query_deadline or observer.status != .checking) return error.MissingPendingQuery;
            try loop.dispatch(25);
        }
        if (observer.pending == null or mock.property_calls != 0) return error.MissingPendingQuery;
        try stdout.interface.print("QUERY_PENDING\n", .{});
        try stdout.interface.flush();
        try expectDisconnected(loop, &observer);
        try expectLifecycleRefused(&observer, address, lease, 2);
    } else {
        _ = try issue(&observer, address, lease, 1);
        try waitStatus(loop, &observer, .retired);
        if ((mode == .wrong_seat or mode == .seat_sender or mode == .seat_missing or mode == .seat_lock) and mock.property_calls != 6) return error.MissingSeatQuery;
        if (mode == .denied_subscription and mock.path_calls != 0) return error.UnconfirmedSubscriptionUsed;
        if (mode == .stale_reply or mode == .seat_lock) {
            const deadline = platform.clock.monotonicMs() + 5000;
            while (observer.late_replies == 0) {
                if (platform.clock.monotonicMs() >= deadline) return error.MissingLateReply;
                try loop.dispatch(25);
            }
            if (observer.reason != .lock) return error.WrongRetirementCause;
        }
        if (mode == .wrong_serial and observer.reason != .transport) return error.WrongRetirementCause;
        if (mode != .wrong_serial and mode != .stale_reply and mode != .seat_lock and observer.reason != .bad_reply) return error.WrongRetirementCause;
        if (observer.observation) |*obs| if (obs.stateComplete() or obs.input_confirmed) return error.UnexpectedPositiveAuthority;
    }
    try stdout.interface.print("PASS {s} reason={s} path_calls={d} property_calls={d} late={d}\n", .{ @tagName(mode), @tagName(observer.reason), mock.path_calls, mock.property_calls, observer.late_replies });
    try stdout.interface.flush();
}
