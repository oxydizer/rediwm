//! Test-only private session-bus discovery qualification.
const std = @import("std");
const wl = @import("wayland").server.wl;
const dbus = @import("dbus");
const media = @import("media/client.zig");
const Client = media.Client;
const C = dbus.Connection;
const wire = dbus.wire;
const player_path = "/org/mpris/MediaPlayer2";
const properties = "org.freedesktop.DBus.Properties";
const player_iface = "org.mpris.MediaPlayer2.Player";
const name = "org.mpris.MediaPlayer2.rediwm_test";

const Fixture = struct {
    command_count: usize = 0,
    drop_command: bool = false,
    root_calls: usize = 0,
    drop_root: bool = false,
    drop_snapshot: bool = false,
    identity: []const u8 = "Fixture player",
    report_commands: bool = false,
    expected_method: ?[]const u8 = null,
    ready: bool = false,
    status: []const u8 = "Playing",
    track: []const u8 = "/fixture/track",
    hold: bool = false,
    calls: usize = 0,
    deferred: ?C.Deferred = null,
    failed: bool = false,

    fn install(self: *Fixture, conn: *C) !void {
        try conn.register(.{ .path = player_path, .interface = properties, .member = "GetAll", .owner = self, .callback = getAll });
        inline for (.{ "Play", "Pause", "PlayPause", "Stop", "Next", "Previous", "Seek", "SetPosition" }) |method| {
            try conn.register(.{ .path = player_path, .interface = player_iface, .member = method, .owner = self, .callback = command });
        }
    }

    fn command(owner: ?*anyopaque, conn: *C, request: wire.Message) !void {
        const self: *Fixture = @ptrCast(@alignCast(owner.?));
        var reader = request.body;
        const method = request.headers.member.?;
        if (self.expected_method) |expected| {
            if (!std.mem.eql(u8, method, expected)) return error.WrongPlaybackMethod;
        }
        if (std.mem.eql(u8, method, "Seek")) {
            if (try reader.int(i64) != -25) return error.WrongOffset;
        } else if (std.mem.eql(u8, method, "SetPosition")) {
            if (!std.mem.eql(u8, try reader.objectPath(), "/fixture/track")) return error.WrongTrack;
            const position = try reader.int(i64);
            if (self.report_commands) {
                if (position < 0 or position > 10_000_000) return error.WrongPosition;
            } else if (position != 250) return error.WrongPosition;
        }
        try reader.done();
        self.command_count += 1;
        if (self.report_commands) std.debug.print("MEDIA: command {d} {s}\n", .{ self.command_count, method });
        if (self.drop_command) {
            var dropped = try conn.deferReply(request);
            conn.releaseDeferred(&dropped);
            return;
        }
        var body: wire.Writer = .{ .allocator = std.heap.c_allocator };
        defer body.deinit();
        try conn.reply(request, "", &body);
    }

    fn values(body: *wire.Writer, status: []const u8, interactive: bool, track: []const u8) !void {
        const props = try body.beginArray(8);
        try body.alignTo(8);
        try body.string("PlaybackStatus");
        try body.variant("s");
        try body.string(status);
        inline for (.{ "CanControl", "CanPlay", "CanPause", "CanSeek", "CanGoNext", "CanGoPrevious" }) |key| {
            try body.alignTo(8);
            try body.string(key);
            try body.variant("b");
            try body.boolean(true);
        }
        try body.alignTo(8);
        try body.string("Metadata");
        try body.variant("a{sv}");
        const metadata = try body.beginArray(8);
        try body.alignTo(8);
        try body.string("xesam:title");
        try body.variant("s");
        try body.string("Fixture track");
        try body.alignTo(8);
        try body.string("mpris:trackid");
        try body.variant("o");
        try body.objectPath(track);
        if (interactive) {
            try body.alignTo(8);
            try body.string("mpris:length");
            try body.variant("x");
            try body.int(i64, 10_000_000);
        }
        try body.endArray(metadata);
        try body.alignTo(8);
        try body.string("Position");
        try body.variant("x");
        try body.int(i64, 100);
        try body.endArray(props);
    }

    fn getAll(owner: ?*anyopaque, conn: *C, request: wire.Message) !void {
        const self: *Fixture = @ptrCast(@alignCast(owner.?));
        var reader = request.body;
        const iface = try reader.string();
        try reader.done();
        if (std.mem.eql(u8, iface, "org.mpris.MediaPlayer2")) {
            self.root_calls += 1;
            if (self.drop_root) {
                var dropped = try conn.deferReply(request);
                conn.releaseDeferred(&dropped);
                return;
            }
            var root: wire.Writer = .{ .allocator = std.heap.c_allocator };
            defer root.deinit();
            const props = try root.beginArray(8);
            try root.alignTo(8);
            try root.string("Identity");
            try root.variant("s");
            try root.string(self.identity);
            try root.endArray(props);
            try conn.reply(request, "a{sv}", &root);
            return;
        }
        if (!std.mem.eql(u8, iface, player_iface)) return error.WrongInterface;
        self.calls += 1;
        if (self.drop_snapshot) {
            var dropped = try conn.deferReply(request);
            conn.releaseDeferred(&dropped);
            return;
        }
        if (self.hold) {
            if (self.deferred != null) return error.DuplicateRequest;
            self.deferred = try conn.deferReply(request);
            return;
        }
        var body: wire.Writer = .{ .allocator = std.heap.c_allocator };
        defer body.deinit();
        try values(&body, self.status, self.report_commands, self.track);
        try conn.reply(request, "a{sv}", &body);
    }

    fn release(self: *Fixture, conn: *C, status: []const u8) !void {
        const reply = &self.deferred.?;
        defer {
            conn.releaseDeferred(reply);
            self.deferred = null;
        }
        var body: wire.Writer = .{ .allocator = std.heap.c_allocator };
        defer body.deinit();
        try values(&body, status, self.report_commands, self.track);
        try conn.replyDeferred(reply, "a{sv}", &body);
    }

    fn emit(self: *Fixture, conn: *C, invalidate: bool) !void {
        var body: wire.Writer = .{ .allocator = std.heap.c_allocator };
        defer body.deinit();
        try body.string(player_iface);
        try values(&body, self.status, self.report_commands, self.track);
        const invalid = try body.beginArray(4);
        if (invalidate) try body.string("CanPause");
        try body.endArray(invalid);
        try conn.signal(player_path, properties, "PropertiesChanged", "sa{sv}as", &body);
    }

    fn emitTrack(self: *Fixture, conn: *C, track: []const u8) !void {
        self.track = track;
        var body: wire.Writer = .{ .allocator = std.heap.c_allocator };
        defer body.deinit();
        try body.string(player_iface);
        const props = try body.beginArray(8);
        try body.alignTo(8);
        try body.string("Metadata");
        try body.variant("a{sv}");
        const metadata = try body.beginArray(8);
        try body.alignTo(8);
        try body.string("mpris:trackid");
        try body.variant("o");
        try body.objectPath(track);
        try body.endArray(metadata);
        try body.endArray(props);
        const invalid = try body.beginArray(4);
        try body.endArray(invalid);
        try conn.signal(player_path, properties, "PropertiesChanged", "sa{sv}as", &body);
    }

    fn invalidateIdentity(conn: *C) !void {
        var body: wire.Writer = .{ .allocator = std.heap.c_allocator };
        defer body.deinit();
        try body.string("org.mpris.MediaPlayer2");
        const changed = try body.beginArray(8);
        try body.endArray(changed);
        const invalid = try body.beginArray(4);
        try body.string("Identity");
        try body.endArray(invalid);
        try conn.signal(player_path, properties, "PropertiesChanged", "sa{sv}as", &body);
    }

    fn emitSeek(conn: *C, position: i64) !void {
        var body: wire.Writer = .{ .allocator = std.heap.c_allocator };
        defer body.deinit();
        try body.int(i64, position);
        try conn.signal(player_path, player_iface, "Seeked", "x", &body);
    }

    fn hello(owner: ?*anyopaque, conn: *C, result: C.Failure!dbus.wire.Message) void {
        const self: *Fixture = @ptrCast(@alignCast(owner.?));
        _ = result catch {
            self.failed = true;
            return;
        };
        _ = conn.requestName(name, 4, self, named) catch {
            self.failed = true;
        };
    }
    fn named(owner: ?*anyopaque, _: *C, result: C.Failure!dbus.wire.Message) void {
        const self: *Fixture = @ptrCast(@alignCast(owner.?));
        var msg = result catch {
            self.failed = true;
            return;
        };
        self.ready = msg.kind == .method_return and (msg.body.uint32() catch 0) == 1;
        self.failed = !self.ready;
    }
};

fn waitFixture(loop: *wl.EventLoop, fixture: *Fixture) !void {
    for (0..100) |_| {
        if (fixture.failed) return error.FixtureFailed;
        if (fixture.ready) return;
        try loop.dispatch(50);
    }
    return error.FixtureTimeout;
}

fn waitState(loop: *wl.EventLoop, client: *Client, status: @import("media/selection.zig").Playback, can_pause: bool) !void {
    for (0..100) |_| {
        if (client.failed) return error.DiscoveryFailed;
        const registry = client.playerRegistry();
        if (registry.count == 1 and registry.entries[0].state.playback == status and registry.entries[0].state.can_pause == can_pause) return;
        try loop.dispatch(50);
    }
    return error.StateTimeout;
}

fn waitCalls(loop: *wl.EventLoop, fixture: *Fixture, count: usize) !void {
    for (0..100) |_| {
        if (fixture.calls >= count) return;
        try loop.dispatch(50);
    }
    return error.RequestTimeout;
}

fn waitCount(loop: *wl.EventLoop, client: *Client, count: usize) !void {
    // Each NameOwnerChanged signal can require its own loop dispatch.
    // In particular, closing a service with 128 aliases produces at least
    // 128 ownership-loss signals. A 100-iteration cap reports a false
    // timeout with 28 names left, even when teardown is progressing.
    const dispatch_budget = 4 * @import("media/registry.zig").max_players;
    for (0..dispatch_budget) |_| {
        if (client.failed) return error.DiscoveryFailed;
        if (client.playerRegistry().count == count) return;
        try loop.dispatch(50);
    }
    std.debug.print(
        "MPRIS registry timeout: expected={d} actual={d} failed={} listing={} reconcile_needed={} pending_calls={d}\n",
        .{ count, client.playerRegistry().count, client.failed, client.listing, client.reconcile_needed, client.connection.pending.items.len },
    );
    for (client.playerRegistry().entries[0..@min(client.playerRegistry().count, 6)]) |*entry| {
        std.debug.print("  remaining: {s} owner={s} token={d}\n", .{
            entry.busName(), entry.destination(), entry.state.token,
        });
    }
    return error.DiscoveryTimeout;
}

fn waitSnapshots(loop: *wl.EventLoop, client: *Client, expected: usize) !void {
    const budget = 4 * @import("media/registry.zig").max_players;
    for (0..budget) |_| {
        if (client.failed) return error.DiscoveryFailed;
        var settled = client.playerRegistry().count == expected;
        for (client.playerRegistry().entries[0..client.playerRegistry().count]) |*entry| {
            if (entry.revision == 0 or entry.identity_revision == 0 or entry.identity_needed) settled = false;
        }
        for (&client.pending_owners) |*slot| {
            if (slot.client != null) settled = false;
        }
        for (&client.pending_snapshots) |*slot| {
            if (slot.client != null) settled = false;
        }
        for (client.deferred_snapshots) |token| {
            if (token != 0) settled = false;
        }
        if (settled) return;
        try loop.dispatch(50);
    }
    var pending_snapshots: usize = 0;
    var pending_owners: usize = 0;
    var deferred: usize = 0;
    for (&client.pending_snapshots) |*slot| if (slot.client != null) {
        pending_snapshots += 1;
    };
    for (&client.pending_owners) |*slot| if (slot.client != null) {
        pending_owners += 1;
    };
    for (client.deferred_snapshots) |token| if (token != 0) {
        deferred += 1;
    };
    std.debug.print(
        "MPRIS snapshot drain timeout: players={d}/{d} pending_snapshots={d} pending_owners={d} deferred={d} transport_pending={d}\n",
        .{ client.playerRegistry().count, expected, pending_snapshots, pending_owners, deferred, client.connection.pending.items.len },
    );
    return error.SnapshotDrainTimeout;
}

const CapacityReply = struct {
    done: bool = false,
    ok: bool = false,
    fn complete(owner: ?*anyopaque, _: *C, result: C.Failure!wire.Message) void {
        const self: *CapacityReply = @ptrCast(@alignCast(owner.?));
        self.done = true;
        var msg = result catch return;
        self.ok = msg.kind == .method_return and (msg.body.uint32() catch 0) == 1;
    }
};

fn waitCapacityReply(loop: *wl.EventLoop, reply: *CapacityReply) !void {
    for (0..100) |_| {
        if (reply.done) {
            if (!reply.ok) return error.CapacityRequestFailed;
            return;
        }
        try loop.dispatch(50);
    }
    return error.CapacityRequestTimeout;
}

const CommandReply = struct {
    count: usize = 0,
    result: ?Client.CommandResult = null,
    fn complete(owner: ?*anyopaque, result: Client.CommandResult) void {
        const self: *CommandReply = @ptrCast(@alignCast(owner.?));
        self.count += 1;
        self.result = result;
    }
};

fn testCommands(loop: *wl.EventLoop, client: *Client, fixture: *Fixture, token: u64) !void {
    const commands = [_]Client.Command{
        .{ .playback = .play }, .{ .playback = .pause }, .{ .playback = .play_pause },
        .{ .playback = .stop }, .{ .playback = .next }, .{ .playback = .previous },
        .{ .seek = -25 }, .{ .set_position = .{ .track = "/fixture/track", .position = 250 } },
    };
    const methods = [_][]const u8{ "Play", "Pause", "PlayPause", "Stop", "Next", "Previous", "Seek", "SetPosition" };
    defer fixture.expected_method = null;
    for (commands, 0..) |action, i| {
        fixture.expected_method = methods[i];
        var reply: CommandReply = .{};
        try client.command(if (i < 6) null else token, action, &reply, CommandReply.complete);
        for (0..100) |_| {
            if (reply.result != null) break;
            try loop.dispatch(50);
        }
        if (reply.result != .accepted or reply.count != 1 or fixture.command_count != i + 1) return error.CommandFailed;
    }
    var reply: CommandReply = .{};
    if (client.command(token, .{ .set_position = .{ .track = "/wrong", .position = 250 } }, &reply, CommandReply.complete)) |_| {
        return error.StaleTrackAccepted;
    } else |err| {
        if (err != error.StaleTrack) return err;
    }
    if (fixture.command_count != commands.len or reply.result != null) return error.UnexpectedCommand;
}

fn testLifecycleAuthCancellation(loop: *wl.EventLoop) !void {
    const c = std.posix.system;
    const allocator = std.heap.c_allocator;
    const Lifecycle = @import("media/lifecycle.zig").Lifecycle;
    const listener = c.socket(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC, 0);
    if (listener < 0) return error.SocketFailed;
    defer _ = c.close(listener);
    var socket: std.posix.sockaddr.un = .{ .family = std.posix.AF.UNIX, .path = @splat(0) };
    if (c.bind(listener, @ptrCast(&socket), @offsetOf(std.posix.sockaddr.un, "path")) != 0) return error.BindFailed;
    var len: std.posix.socklen_t = @sizeOf(@TypeOf(socket));
    if (c.getsockname(listener, @ptrCast(&socket), &len) != 0) return error.AddressFailed;
    if (c.listen(listener, 4) != 0) return error.ListenFailed;
    const addresses = try std.fmt.allocPrint(allocator, "unix:abstract={s}", .{socket.path[1..len - @offsetOf(std.posix.sockaddr.un, "path")]});
    defer allocator.free(addresses);
    const lifecycle = try Lifecycle.create(allocator, loop, addresses, null, null);
    var owned = true;
    defer if (owned) lifecycle.destroy();
    for (0..100) |_| {
        if (lifecycle.startup.callback != null) break;
        try loop.dispatch(10);
    }
    if (lifecycle.startup.callback == null) return error.AuthenticationNotStarted;
    const peer = c.accept(listener, null, null);
    if (peer < 0) return error.AcceptFailed;
    defer _ = c.close(peer);
    try loop.dispatch(0);
    var buf: [128]u8 = undefined;
    const n = c.recv(peer, &buf, buf.len, std.posix.MSG.DONTWAIT);
    if (n <= 0 or !std.mem.startsWith(u8, buf[0..@intCast(n)], "\x00AUTH EXTERNAL ")) return error.AuthenticationNotSent;
    if (lifecycle.active() != null) return error.PrematureReadiness;
    lifecycle.destroy();
    owned = false;
    try loop.dispatch(0);
    if (c.recv(peer, &buf, buf.len, std.posix.MSG.DONTWAIT) != 0) return error.AuthenticationSocketLeaked;
    std.debug.print("PASS: lifecycle destruction during stalled authentication\n", .{});
}

fn testDaemonRestart(loop: *wl.EventLoop, environ: std.process.Environ) !void {
    const allocator = std.heap.c_allocator;
    const Lifecycle = @import("media/lifecycle.zig").Lifecycle;
    const addresses = environ.getPosix("DBUS_SESSION_BUS_ADDRESS") orelse return error.NoSessionBus;
    const lifecycle = try Lifecycle.create(allocator, loop, addresses, null, null);
    defer lifecycle.destroy();
    for (0..100) |_| {
        if (lifecycle.active() != null) break;
        try loop.dispatch(50);
    }
    const first = lifecycle.active() orelse return error.InitialBusTimeout;
    const service = try C.openSession(allocator, loop, environ);
    defer service.destroy();
    var fixture: Fixture = .{};
    try fixture.install(service);
    _ = try service.hello(&fixture, Fixture.hello);
    try waitFixture(loop, &fixture);
    try waitCount(loop, first, 1);
    const token = first.registry.entries[0].state.token;
    std.debug.print("RESTART: ready\n", .{});
    for (0..100) |_| {
        if (lifecycle.active() == null) break;
        try loop.dispatch(50);
    }
    if (lifecycle.active() != null) return error.BusLossNotDetected;
    // Wait for at least one unsuccessful reconnect while the daemon is absent.
    for (0..100) |_| {
        if (lifecycle.delay_ms >= 1000) break;
        try loop.dispatch(50);
    }
    if (lifecycle.delay_ms < 1000 or lifecycle.active() != null) return error.MissingRetry;
    std.debug.print("RESTART: disconnected\n", .{});
    for (0..200) |_| {
        if (lifecycle.active() != null) break;
        try loop.dispatch(50);
    }
    const recovered = lifecycle.active() orelse return error.RestartTimeout;
    if (lifecycle.delay_ms != 250) return error.BackoffNotReset;
    const replacement = try C.openSession(allocator, loop, environ);
    defer replacement.destroy();
    var fresh: Fixture = .{};
    try fresh.install(replacement);
    _ = try replacement.hello(&fresh, Fixture.hello);
    try waitFixture(loop, &fresh);
    try waitCount(loop, recovered, 1);
    if (recovered.registry.entries[0].state.token <= token or recovered.registry.find(token) != null) return error.ReusedLifecycleToken;
    std.debug.print("PASS: full daemon restart and token continuity\n", .{});
}

fn testTransportRecovery(loop: *wl.EventLoop, client: *Client, conn: *C, fixture: *Fixture, token: u64) !void {
    const initial = @import("media/recovery.zig").initial_ms;
    const roots = fixture.root_calls;
    const snapshots = fixture.calls;
    const commands = fixture.command_count;
    fixture.drop_root = true;
    fixture.drop_snapshot = true;
    fixture.drop_command = true;
    var command_reply: CommandReply = .{};
    try client.command(token, .{ .playback = .pause }, &command_reply, CommandReply.complete);
    try Fixture.invalidateIdentity(conn);
    try fixture.emit(conn, true);
    for (0..100) |_| {
        if (fixture.root_calls == roots + 1 and fixture.calls == snapshots + 1 and fixture.command_count == commands + 1) break;
        try loop.dispatch(50);
    }
    if (fixture.root_calls != roots + 1 or fixture.calls != snapshots + 1 or fixture.command_count != commands + 1) return error.MissingRecoveryRequests;
    // A second invalidation must be retained while the older calls time out.
    try Fixture.invalidateIdentity(conn);
    try fixture.emit(conn, true);
    for (0..200) |_| {
        const entry = client.registry.find(token) orelse return error.LostRecoveryOwner;
        if (entry.identity_retry.deadline != null and entry.snapshot_retry.deadline != null and command_reply.count == 1) break;
        try loop.dispatch(50);
    }
    const entry = client.registry.find(token) orelse return error.LostRecoveryOwner;
    if (entry.identity_retry.deadline == null or entry.snapshot_retry.deadline == null or !entry.identity_needed) return error.MissingRecoveryBackoff;
    if (entry.identity_retry.delay_ms <= initial or entry.snapshot_retry.delay_ms <= initial) return error.BackoffNotElevated;
    if (command_reply.count != 1 or command_reply.result != .transport_failure) return error.CommandTimeoutNotCompleted;
    if (fixture.root_calls != roots + 1 or fixture.calls != snapshots + 1) return error.PrematureRecovery;
    fixture.drop_root = false;
    fixture.drop_snapshot = false;
    fixture.drop_command = false;
    fixture.identity = "Recovered player";
    for (0..100) |_| {
        const current = client.registry.find(token) orelse return error.LostRecoveryOwner;
        if (std.mem.eql(u8, current.identity.slice(), fixture.identity) and current.state.can_pause and current.identity_retry.delay_ms == initial and current.snapshot_retry.delay_ms == initial) break;
        try loop.dispatch(50);
    }
    try waitSnapshots(loop, client, 1);
    const recovered = client.registry.find(token) orelse return error.LostRecoveryOwner;
    if (!std.mem.eql(u8, recovered.identity.slice(), fixture.identity) or !recovered.state.can_pause or recovered.identity_retry.delay_ms != initial or recovered.snapshot_retry.delay_ms != initial) return error.RecoveryNotCompleted;
    if (fixture.root_calls != roots + 2 or fixture.calls != snapshots + 2 or fixture.command_count != commands + 1 or command_reply.count != 1) return error.UnexpectedRecoveryCount;
    std.debug.print("PASS: transport timeouts, coalesced recovery, backoff reset and no playback retry\n", .{});
}

pub fn main(init: std.process.Init) !void {
    const allocator = std.heap.c_allocator;
    const display = try wl.Server.create();
    defer display.destroy();
    const loop = display.getEventLoop();
    const environ = init.minimal.environ;
    if (environ.getPosix("REDIWM_TEST_MEDIA_FIXTURE") != null) {
        const conn = try C.openSession(allocator, loop, environ);
        defer conn.destroy();
        var fixture: Fixture = .{ .report_commands = true };
        try fixture.install(conn);
        _ = try conn.hello(&fixture, Fixture.hello);
        try waitFixture(loop, &fixture);
        std.debug.print("MEDIA: ready\n", .{});
        while (!conn.closed) try loop.dispatch(-1);
        return error.FixtureDisconnected;
    }
    if (environ.getPosix("REDIWM_TEST_BUS_RESTART") != null) return testDaemonRestart(loop, environ);
    try testLifecycleAuthCancellation(loop);
    const first = try C.openSession(allocator, loop, environ);
    defer first.destroy();
    var fixture: Fixture = .{};
    try fixture.install(first);
    defer if (fixture.deferred) |*reply| first.releaseDeferred(reply);
    _ = try first.hello(&fixture, Fixture.hello);
    try waitFixture(loop, &fixture);

    const StartupResult = struct {
        count: usize = 0,
        result: ?anyerror!*Client = null,
        fn complete(context: ?*anyopaque, result: anyerror!*Client) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.count += 1;
            self.result = result;
        }
    };
    var startup: media.Startup = .{};
    defer startup.cancel();
    var started: StartupResult = .{};
    try startup.start(allocator, loop, environ, &started, null, StartupResult.complete);
    startup.cancel();
    try loop.dispatch(0);
    if (started.count != 0) return error.CancelledStartupCompleted;
    try startup.start(allocator, loop, environ, &started, null, StartupResult.complete);
    if (started.count != 0) return error.SynchronousStartup;
    for (0..100) |_| {
        if (started.count != 0) break;
        try loop.dispatch(50);
    }
    const client = try (started.result orelse return error.StartupTimeout);
    defer client.destroy();
    if (started.count != 1 or client.ready()) return error.PrematureReadiness;
    try waitCount(loop, client, 1);
    if (!client.ready() or started.count != 1) return error.StartupNotReady;
    std.debug.print("PASS: asynchronous media startup, cancellation and readiness\n", .{});
    const old_token = client.playerRegistry().entries[0].state.token;
    if (!std.mem.eql(u8, client.playerRegistry().entries[0].destination(), first.unique_name.?)) return error.WrongOwner;
    try waitState(loop, client, .playing, true);
    if (!std.mem.eql(u8, client.playerRegistry().entries[0].snapshot.metadata.title.slice(), "Fixture track")) return error.MissingMetadata;
    if (client.playerRegistry().entries[0].snapshot.position_us != 100) return error.MissingPosition;
    try Fixture.emitSeek(first, 500);
    for (0..100) |_| {
        if (client.playerRegistry().entries[0].snapshot.position_us == 500) break;
        try loop.dispatch(50);
    }
    if (client.playerRegistry().entries[0].snapshot.position_us != 500) return error.SeekSignalMissing;
    try waitSnapshots(loop, client, 1);
    if (!std.mem.eql(u8, client.playerRegistry().entries[0].identity.slice(), "Fixture player")) return error.MissingIdentity;
    // Metadata-only transitions must recover position without a status change.
    for ([_][]const u8{ "/fixture/next", "/fixture/track" }) |track| {
        const calls_before = fixture.calls;
        try fixture.emitTrack(first, track);
        for (0..100) |_| {
            const entry = &client.playerRegistry().entries[0];
            if (std.mem.eql(u8, entry.snapshot.metadata.track_id.slice(), track) and
                entry.snapshot.position_us == 100 and fixture.calls > calls_before) break;
            try loop.dispatch(50);
        }
        const entry = &client.playerRegistry().entries[0];
        if (!std.mem.eql(u8, entry.snapshot.metadata.track_id.slice(), track) or
            entry.snapshot.position_us != 100 or entry.state.playback != .playing or
            entry.state.token != old_token or fixture.calls != calls_before + 1)
            return error.TrackPositionRefreshMissing;
    }
    std.debug.print("PASS: metadata-only track changes recover position while playing\n", .{});
    try testCommands(loop, client, &fixture, old_token);
    try testTransportRecovery(loop, client, first, &fixture, old_token);
    fixture.status = "Paused";
    try fixture.emit(first, false);
    try waitState(loop, client, .paused, true);

    fixture.hold = true;
    const before = fixture.calls;
    try fixture.emit(first, true);
    try waitState(loop, client, .paused, false);
    try waitCalls(loop, &fixture, before + 1);
    try fixture.emit(first, true);
    try fixture.emit(first, true);
    fixture.status = "Playing";
    try fixture.emit(first, true);
    try waitState(loop, client, .playing, false);
    if (fixture.calls != before + 1) return error.UncoalescedRefresh;
    fixture.hold = false;
    try fixture.release(first, "Paused");
    try waitState(loop, client, .playing, true);
    if (fixture.calls != before + 2) return error.UnexpectedRefreshCount;

    fixture.hold = true;
    try fixture.emit(first, true);
    try waitCalls(loop, &fixture, before + 3);
    first.close();
    try waitCount(loop, client, 0);

    const second = try C.openSession(allocator, loop, environ);
    defer second.destroy();
    var replacement: Fixture = .{};
    try replacement.install(second);
    _ = try second.hello(&replacement, Fixture.hello);
    try waitFixture(loop, &replacement);
    try waitCount(loop, client, 1);
    if (client.playerRegistry().entries[0].state.token <= old_token) return error.StaleToken;
    if (!std.mem.eql(u8, client.playerRegistry().entries[0].destination(), second.unique_name.?)) return error.WrongOwner;
    try waitState(loop, client, .playing, true);
    // Use multiple well-known names on one service to exercise the actual
    // registry limit without opening 129 sockets.
    const limit = @import("media/registry.zig").max_players;
    var name_buf: [255]u8 = undefined;
    for (0..limit) |i| {
        const alias = try std.fmt.bufPrint(&name_buf, "org.mpris.MediaPlayer2.capacity_{d}", .{i});
        var reply: CapacityReply = .{};
        _ = try second.requestName(alias, 4, &reply, CapacityReply.complete);
        try waitCapacityReply(loop, &reply);
    }
    try waitCount(loop, client, limit);
    try waitSnapshots(loop, client, limit);
    // Release the original name. The excluded alias must be discovered
    // without any further appearance signal.
    var release: CapacityReply = .{};
    var release_body: wire.Writer = .{ .allocator = allocator };
    defer release_body.deinit();
    try release_body.string(name);
    _ = try second.call("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "ReleaseName", "s", &release_body, &release, CapacityReply.complete, 5000);
    try waitCapacityReply(loop, &release);
    for (0..100) |_| {
        if (client.failed) return error.DiscoveryFailed;
        if (client.playerRegistry().count == limit and client.playerRegistry().index(name) == null) break;
        try loop.dispatch(50);
    }
    if (client.playerRegistry().count != limit or client.playerRegistry().index(name) != null) return error.CapacityRecoveryFailed;
    second.close();
    try waitCount(loop, client, 0);
    // The registry must be clean before another ownership epoch begins.
    if (client.playerRegistry().selected != null) return error.StaleSelectionAfterDisconnect;

    // Repeatedly reuse the same well-known MPRIS name across fresh D-Bus
    // connections. Every ownership epoch must receive a strictly newer token,
    // and every disconnect must drain the registry and explicit selection.
    var last_serial = client.playerRegistry().serial;
    for (0..4) |_| {
        const churn = try C.openSession(allocator, loop, environ);
        defer churn.destroy();
        var churn_fixture: Fixture = .{};
        try churn_fixture.install(churn);
        _ = try churn.hello(&churn_fixture, Fixture.hello);
        try waitFixture(loop, &churn_fixture);
        try waitCount(loop, client, 1);
        const token = client.playerRegistry().entries[0].state.token;
        if (token <= last_serial) return error.StaleToken;
        last_serial = token;
        if (!std.mem.eql(u8, client.playerRegistry().entries[0].destination(), churn.unique_name.?)) return error.WrongOwner;
        client.registry.selected = token;
        churn.close();
        try waitCount(loop, client, 0);
        if (client.playerRegistry().selected != null) return error.StaleSelectionAfterDisconnect;
    }

    // Exercise a replacement transport, not just a replacement player.
    const Lifecycle = @import("media/lifecycle.zig").Lifecycle;
    const addresses = environ.getPosix("DBUS_SESSION_BUS_ADDRESS") orelse return error.NoSessionBus;
    const lifecycle = try Lifecycle.create(allocator, loop, addresses, null, null);
    var lifecycle_owned = true;
    defer if (lifecycle_owned) lifecycle.destroy();
    lifecycle.delay_ms = 8000;
    for (0..100) |_| {
        if (lifecycle.active() != null) break;
        try loop.dispatch(50);
    }
    const empty = lifecycle.active() orelse return error.LifecycleStartupTimeout;
    if (empty.registry.count != 0 or lifecycle.delay_ms != 250) return error.EmptyRegistryBackoff;
    const service = try C.openSession(allocator, loop, environ);
    defer service.destroy();
    var live_fixture: Fixture = .{};
    try live_fixture.install(service);
    _ = try service.hello(&live_fixture, Fixture.hello);
    try waitFixture(loop, &live_fixture);
    try waitCount(loop, empty, 1);
    const previous = empty.registry.entries[0].state.token;
    empty.connection.close();
    if (lifecycle.active() != null) return error.DisconnectedClientActive;
    for (0..100) |_| {
        if (lifecycle.active() != null) break;
        try loop.dispatch(50);
    }
    const recovered = lifecycle.active() orelse return error.ReconnectTimeout;
    try waitCount(loop, recovered, 1);
    if (recovered.registry.entries[0].state.token <= previous or recovered.registry.find(previous) != null)
        return error.ReusedLifecycleToken;
    try waitState(loop, recovered, .playing, true);
    var stale: CommandReply = .{};
    if (recovered.command(previous, .{ .playback = .pause }, &stale, CommandReply.complete)) |_| {
        return error.StaleLifecycleCommandAccepted;
    } else |err| {
        if (err != error.StaleOwner) return err;
    }
    try loop.dispatch(0);
    if (stale.result != null or live_fixture.command_count != 0) return error.StaleLifecycleCommandDelivered;
    var pending: CommandReply = .{};
    try recovered.command(recovered.registry.entries[0].state.token, .{ .playback = .pause }, &pending, CommandReply.complete);
    recovered.connection.close();
    if (lifecycle.active() != null) return error.DisconnectedClientActive;
    if (pending.result != .transport_failure or pending.count != 1) return error.PendingCommandNotCompleted;
    // Destroy another lifecycle before its initial timer can run.
    const cancelled = try Lifecycle.create(allocator, loop, addresses, null, null);
    cancelled.destroy();
    try loop.dispatch(0);
    std.debug.print("PASS: stale lifecycle command rejection and pending command completion\n", .{});
    lifecycle.destroy();
    lifecycle_owned = false;
    try loop.dispatch(0);
    if (pending.count != 1 or stale.count != 0) return error.DuplicateCommandCompletion;
    std.debug.print("PASS: exactly-once completion through lifecycle destruction\n", .{});
    std.debug.print("PASS: lifecycle reconnect, empty readiness and token continuity\n", .{});

    std.debug.print("PASS: private bus registry capacity and excluded player recovery\n", .{});
    std.debug.print("PASS: private bus discovery, owner epochs, snapshots, signals, invalidation and coalesced refresh\n", .{});
}
