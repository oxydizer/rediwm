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

const Mode = enum { events, wrong_sender, wrong_serial, wrong_path, wrong_identity, inactive, stale_reply, denied_subscription, disconnect, sleep_owner_loss, sleep_malformed, sleep_disconnect, query_disconnect };

const LeaseBus = struct {
    pub fn conflict(_: *LeaseBus, _: std.mem.Allocator, _: []const u8) !?[]const u8 {
        return null;
    }
    pub fn environment(_: *LeaseBus, _: std.mem.Allocator) !publication.Env {
        return error.FixturePublicationForbidden;
    }
    pub fn systemd(_: *LeaseBus, _: []const publication.Pair, _: []const []const u8) !void {
        return error.FixturePublicationForbidden;
    }
    pub fn activation(_: *LeaseBus, _: []const publication.Pair) !void {
        return error.FixturePublicationForbidden;
    }
};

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

    fn install(self: *Mock, conn: *C) !void {
        try conn.register(.{ .path = manager_path, .interface = manager, .member = "GetSession", .owner = self, .callback = method });
        try conn.register(.{ .path = selected_path, .interface = properties, .member = "Get", .owner = self, .callback = method });
    }

    fn method(owner: ?*anyopaque, conn: *C, request: wire.Message) !void {
        const self: *Mock = @ptrCast(@alignCast(owner orelse return error.InvalidFixture));
        if (request.flags & wire.flag_no_auto_start == 0) return error.UnexpectedActivation;
        var reader = request.body;
        var body: wire.Writer = .{ .allocator = allocator };
        defer body.deinit();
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
        } else if (std.mem.eql(u8, field, "Active")) {
            try body.variant("b");
            try body.boolean(self.mode != .inactive and self.active);
            if (self.mode == .stale_reply) try lockSignal(conn, selected_path);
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

pub fn main(init: std.process.Init) !void {
    const args = init.minimal.args.vector;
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

    var lease_bus: LeaseBus = .{};
    var published = try publication.Publication(LeaseBus).init(allocator, &lease_bus, root, selected_id);
    defer published.deinit();
    try published.acquire();
    const lease = published.verifiedLease() orelse return error.FixtureLeaseFailed;
    const loop = try wl.EventLoop.create();
    defer loop.destroy();
    const primary = try C.open(allocator, loop, address);
    defer primary.destroy();
    const alternate = try C.open(allocator, loop, address);
    defer alternate.destroy();
    var mock: Mock = .{ .mode = mode, .alternate = alternate };
    try mock.install(primary);
    try mock.install(alternate);
    try hello(loop, primary);
    try hello(loop, alternate);
    try claim(loop, primary);
    var observer = transport.Observer.init(allocator, loop);
    defer observer.deinit();
    var stdout = std.Io.File.stdout().writer(init.io, &.{});

    if (mode == .events or mode == .disconnect or mode == .sleep_owner_loss or mode == .sleep_malformed or mode == .sleep_disconnect) {
        _ = try expectObserved(loop, &observer, address, lease, 1);
        if (mode == .disconnect) {
            try stdout.interface.print("OBSERVED\n", .{});
            try stdout.interface.flush();
            try expectDisconnected(loop, &observer);
            try expectLifecycleRefused(&observer, address, lease, 2);
        } else if (mode != .events) {
            try phaseSignal(primary, "PrepareForSleep", true);
            try waitStatus(loop, &observer, .retired);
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
            if (observer.resume_seen or mock.path_calls != 1 or mock.property_calls != 5) return error.UnexpectedResume;
            try expectLifecycleRefused(&observer, address, lease, 3);
        } else {
            try lockSignal(primary, other_path);
            const settle = platform.clock.monotonicMs() + 100;
            while (platform.clock.monotonicMs() < settle) try loop.dispatch(10);
            if (observer.status != .observed) return error.ForeignPathAffectedObservation;
            try lockSignal(primary, selected_path);
            try waitStatus(loop, &observer, .retired);
            if (observer.reason != .lock) return error.WrongRetirementCause;

            _ = try expectObserved(loop, &observer, address, lease, 2);
            mock.active = false;
            try activeLost(primary);
            try waitStatus(loop, &observer, .retired);
            if (observer.reason != .selected_change) return error.WrongRetirementCause;
            mock.active = true;

            const before_sleep = try expectObserved(loop, &observer, address, lease, 3);
            const old_generation = observer.generation;
            try phaseSignal(primary, "PrepareForSleep", true);
            try waitStatus(loop, &observer, .retired);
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
            if (observer.generation <= old_generation) return error.ReusedGeneration;
            try removed(primary);
            try waitStatus(loop, &observer, .retired);
            if (observer.reason != .removed) return error.WrongRetirementCause;

            _ = try expectObserved(loop, &observer, address, lease, 5);
            try release(loop, primary);
            try claim(loop, alternate);
            try waitStatus(loop, &observer, .retired);
            if (observer.reason != .owner_change) return error.WrongRetirementCause;
            _ = try expectObserved(loop, &observer, address, lease, 6);
            if (!std.mem.eql(u8, observer.observation.?.uniqueOwner(), alternate.unique_name.?)) return error.WrongNewOwner;
            try phaseSignal(alternate, "PrepareForShutdown", true);
            try waitStatus(loop, &observer, .retired);
            if (observer.reason != .shutdown) return error.WrongRetirementCause;
            try expectLifecycleRefused(&observer, address, lease, 7);
            try phaseSignal(alternate, "PrepareForShutdown", false);
            const shutdown_settle = platform.clock.monotonicMs() + 100;
            while (platform.clock.monotonicMs() < shutdown_settle) try loop.dispatch(10);
            try expectLifecycleRefused(&observer, address, lease, 8);
            if (mock.path_calls != 6 or mock.property_calls != 30) return error.IncompleteActualQueries;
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
        if (mode == .denied_subscription and mock.path_calls != 0) return error.UnconfirmedSubscriptionUsed;
        if (mode == .stale_reply) {
            const deadline = platform.clock.monotonicMs() + 5000;
            while (observer.late_replies == 0) {
                if (platform.clock.monotonicMs() >= deadline) return error.MissingLateReply;
                try loop.dispatch(25);
            }
            if (observer.reason != .lock) return error.WrongRetirementCause;
        }
        if (mode == .wrong_serial and observer.reason != .transport) return error.WrongRetirementCause;
        if (mode != .wrong_serial and mode != .stale_reply and observer.reason != .bad_reply) return error.WrongRetirementCause;
        if (observer.observation) |*obs| if (obs.stateComplete() or obs.input_confirmed) return error.UnexpectedPositiveAuthority;
    }
    try stdout.interface.print("PASS {s} reason={s} path_calls={d} property_calls={d} late={d}\n", .{ @tagName(mode), @tagName(observer.reason), mock.path_calls, mock.property_calls, observer.late_replies });
    try stdout.interface.flush();
}
