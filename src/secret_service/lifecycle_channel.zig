//! Private supervisor-to-provider lifecycle protocol, not a public API.
//! The session supervisor owns the peer of a newly created inherited
//! SOCK_SEQPACKET channel. The future daemon must read exactly one packet
//! at a time, report truncation/EOF/errors, and drain control before any
//! credential dispatch or authentication result. Never feed public IPC,
//! environment variables or client-provided descriptors into this channel.
//! No transport, provider startup or live secrets are enabled here.
const std = @import("std");
const policy = @import("session_guard.zig");

pub const Event = enum(u8) {
    ready_unlocked = 1,
    screen_locked = 2,
    suspended = 3,
    compositor_lost = 4,
    bus_lost = 5,
    session_ended = 6,
};

const magic = "RDSL";
const version = 1;
pub const packet_len = 16;
pub const Packet = [packet_len]u8;

pub fn encode(sequence: u64, event: Event) !Packet {
    if (sequence == 0 or sequence == std.math.maxInt(u64)) return error.InvalidSequence;
    var bytes: Packet = @splat(0);
    @memcpy(bytes[0..4], magic);
    bytes[4] = version;
    bytes[5] = @backingInt(event);
    std.mem.writeInt(u64, bytes[8..16], sequence, .little);
    return bytes;
}

const Report = struct { sequence: u64, event: Event };
fn decode(bytes: []const u8) !Report {
    if (bytes.len != packet_len or !std.mem.eql(u8, bytes[0..4], magic) or
        bytes[4] != version or bytes[6] != 0 or bytes[7] != 0)
        return error.InvalidPacket;
    const sequence = std.mem.readInt(u64, bytes[8..16], .little);
    if (sequence == 0 or sequence == std.math.maxInt(u64)) return error.InvalidSequence;
    const event = std.enums.fromInt(Event, bytes[5]) orelse return error.InvalidPacket;
    return .{ .sequence = sequence, .event = event };
}

/// Only one sender lives for the entire private connection. A failed or
/// partial send must close that channel and stop its owned daemon.
pub const Sender = struct {
    next: u64 = 1,

    pub fn take(self: *Sender, event: Event) !Packet {
        const packet = try encode(self.next, event);
        self.next += 1;
        return packet;
    }
};

/// Single-worker receiver. Actor is the private daemon adapter: its
/// retireRoutesAndPrompt method unregisters all item/session/prompt routes,
/// retires the trusted child/pipe and discards queued results; dropConnection
/// synchronously closes the public provider connection and makes it unusable.
/// Both are required to be idempotent. The model locks FIRST, so a failing
/// route retirement cannot retain authenticated snapshots or transport keys.
pub const Lifecycle = struct {
    guard: policy.Guard = .{},
    expected: u64 = 1,
    terminal: bool = false,

    fn retire(self: *Lifecycle, state: anytype, actor: anytype, terminal: bool) policy.Action {
        state.retireForLifecycle();
        actor.retireRoutesAndPrompt() catch {
            self.terminal = true;
            _ = self.guard.event(.session_ended);
            actor.dropConnection();
            return .stop_locked;
        };
        if (terminal) {
            actor.dropConnection();
            return .stop_locked;
        }
        return .lock_and_retire;
    }

    fn terminate(self: *Lifecycle, state: anytype, actor: anytype) policy.Action {
        self.terminal = true;
        _ = self.guard.event(.session_ended);
        return self.retire(state, actor, true);
    }

    /// Exact packet boundary. A truncated packet, gap, replay, unknown
    /// version/event or unexpected EOF is loss of trusted lifecycle authority.
    pub fn packet(self: *Lifecycle, state: anytype, actor: anytype, bytes: []const u8, truncated: bool) policy.Action {
        if (self.terminal or truncated) return self.terminate(state, actor);
        const report = decode(bytes) catch return self.terminate(state, actor);
        if (report.sequence != self.expected) return self.terminate(state, actor);
        self.expected += 1;
        switch (report.event) {
            .ready_unlocked => {
                _ = self.guard.event(.desktop_confirmed_unlocked);
                // Ready/resume never unlocks a vault.
                return .none;
            },
            .screen_locked, .suspended => {
                _ = self.guard.event(if (report.event == .screen_locked) .screen_locked else .suspended);
                return self.retire(state, actor, false);
            },
            // A lost session owner or lost public bus requires fresh startup,
            // not a reconnect/takeover by this process.
            .compositor_lost, .bus_lost, .session_ended => return self.terminate(state, actor),
        }
    }

    pub fn lost(self: *Lifecycle, state: anytype, actor: anytype) policy.Action {
        return self.terminate(state, actor);
    }

    pub fn beginLocal(self: *Lifecycle) ?policy.Ticket {
        if (self.terminal) return null;
        return self.guard.beginPrompt();
    }

    /// Call after the separate authenticated local store operation AND after
    /// draining the private lifecycle channel. A stale successful operation
    /// must not resurrect unlocked data or communicate success.
    pub fn finishLocal(self: *Lifecycle, state: anytype, actor: anytype, ticket: policy.Ticket) bool {
        if (!self.terminal and self.guard.completeLocal(ticket, !state.isLocked())) return true;
        if (!state.isLocked()) _ = self.terminate(state, actor);
        return false;
    }
};

const model = @import("daemon_state.zig");
const wire = @import("dbus").wire;
const TestState = model.StateType(wire);
const SyntheticActor = struct {
    state: *TestState,
    live_routes: usize = 0,
    prompt_running: bool = false,
    dropped: bool = false,
    fail_retire: bool = false,

    fn retireRoutesAndPrompt(self: *SyntheticActor) !void {
        if (!self.state.isLocked()) return error.ModelNotLockedFirst;
        if (self.fail_retire) return error.RetirementFailed;
        self.live_routes = 0;
        self.prompt_running = false;
    }

    fn dropConnection(self: *SyntheticActor) void {
        self.dropped = true;
        self.live_routes = 0;
        self.prompt_running = false;
    }
};

const password = "synthetic lifecycle control password";

fn initTest(dir: std.Io.Dir) !TestState {
    const io = std.testing.io;
    var state = try TestState.init(dir, io, std.testing.allocator);
    errdefer state.deinit();
    try state.initialize(password);
    state.lock();
    return state;
}

fn ready(lifecycle: *Lifecycle, sender: *Sender, state: *TestState, actor: *SyntheticActor) !void {
    const packet_bytes = try sender.take(.ready_unlocked);
    try std.testing.expectEqual(policy.Action.none, lifecycle.packet(state, actor, &packet_bytes, false));
    try std.testing.expect(state.isLocked());
}

fn authenticate(lifecycle: *Lifecycle, state: *TestState, actor: *SyntheticActor) !u64 {
    const ticket = lifecycle.beginLocal().?;
    try state.unlock(password);
    try std.testing.expect(lifecycle.finishLocal(state, actor, ticket));
    const key: [16]u8 = @splat(0x42);
    const id = try state.sessions.insert(":1.25", &key);
    const prompt = try state.prompts.offer(":1.38");
    try state.prompts.start(":1.38", prompt);
    state.prompt_to_start = prompt;
    actor.live_routes = 3;
    actor.prompt_running = true;
    return id;
}

test "private lifecycle lock/suspend retires model and actor, resume stays locked" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "vault", .fromMode(0o700));
    const dir = try tmp.dir.openDir(io, "vault", .{ .follow_symlinks = false });
    defer dir.close(io);
    var state = try initTest(dir);
    defer state.deinit();
    var actor: SyntheticActor = .{ .state = &state };
    var lifecycle: Lifecycle = .{};
    var sender: Sender = .{};
    try std.testing.expect(lifecycle.beginLocal() == null);
    for ([_]Event{ .screen_locked, .suspended }) |event| {
        try ready(&lifecycle, &sender, &state, &actor);
        const id = try authenticate(&lifecycle, &state, &actor);
        const report = try sender.take(event);
        try std.testing.expectEqual(policy.Action.lock_and_retire, lifecycle.packet(&state, &actor, &report, false));
        try std.testing.expectError(error.NoSession, state.sessions.lookup(":1.25", id));
        try std.testing.expect(state.prompts.pending == null);
        try std.testing.expect(state.prompt_to_start == null);
        try std.testing.expect(state.prompt_completion.?.dismissed);
        try std.testing.expectEqual(@as(usize, 0), actor.live_routes);
        try std.testing.expect(!actor.prompt_running and !actor.dropped);
        try std.testing.expect(state.isLocked());
        try std.testing.expect(lifecycle.beginLocal() == null);
    }
    try ready(&lifecycle, &sender, &state, &actor);
    const stale = lifecycle.beginLocal().?;
    const lock_report = try sender.take(.screen_locked);
    _ = lifecycle.packet(&state, &actor, &lock_report, false);
    try state.unlock(password); // model a late result independent of the retired ticket
    try std.testing.expect(!lifecycle.finishLocal(&state, &actor, stale));
    try std.testing.expect(state.isLocked() and actor.dropped);
}

test "private lifecycle logout, bus or compositor loss and EOF terminate locked" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "vault", .fromMode(0o700));
    const dir = try tmp.dir.openDir(io, "vault", .{ .follow_symlinks = false });
    defer dir.close(io);
    var state = try initTest(dir);
    defer state.deinit();
    for ([_]?Event{ .session_ended, .bus_lost, .compositor_lost, null }) |event| {
        var lifecycle: Lifecycle = .{};
        var sender: Sender = .{};
        var actor: SyntheticActor = .{ .state = &state };
        try ready(&lifecycle, &sender, &state, &actor);
        const id = try authenticate(&lifecycle, &state, &actor);
        const result = if (event) |e| blk: {
            const bytes = try sender.take(e);
            break :blk lifecycle.packet(&state, &actor, &bytes, false);
        } else lifecycle.lost(&state, &actor);
        try std.testing.expectEqual(policy.Action.stop_locked, result);
        try std.testing.expect(state.isLocked());
        try std.testing.expectError(error.NoSession, state.sessions.lookup(":1.25", id));
        try std.testing.expect(state.prompts.pending == null and state.prompt_to_start == null);
        try std.testing.expect(actor.dropped and actor.live_routes == 0 and !actor.prompt_running);
        const after = try sender.take(.ready_unlocked);
        try std.testing.expectEqual(policy.Action.stop_locked, lifecycle.packet(&state, &actor, &after, false));
        try std.testing.expect(lifecycle.beginLocal() == null);
    }
}

// A cheap synthetic state for malformed transport and failure tests: the
// real encrypted state and owner-bound keys are exercised above.
const TestRetirement = struct {
    locked: bool = false,
    routes: bool = true,
    child: bool = true,
    dropped: bool = false,
    bad_route: bool = false,

    fn retireForLifecycle(self: *TestRetirement) void {
        self.locked = true;
    }
    fn isLocked(self: *const TestRetirement) bool {
        return self.locked;
    }
    fn retireRoutesAndPrompt(self: *TestRetirement) !void {
        if (!self.locked or self.bad_route) return error.SyntheticRouteFailure;
        self.routes = false;
        self.child = false;
    }
    fn dropConnection(self: *TestRetirement) void {
        self.dropped = true;
        self.routes = false;
        self.child = false;
    }
};

test "malformed, repeated, skipped or truncated control packets close provider" {
    const good = try encode(1, .ready_unlocked);
    for (0..packet_len) |n| {
        var lifecycle: Lifecycle = .{};
        var actor: TestRetirement = .{};
        try std.testing.expectEqual(policy.Action.stop_locked, lifecycle.packet(&actor, &actor, good[0..n], false));
        try std.testing.expect(actor.locked and actor.dropped and !actor.routes and !actor.child);
    }
    for ([_]usize{ 0, 4, 5, 6 }) |i| {
        var malformed = good;
        malformed[i] = 0xff;
        var lifecycle: Lifecycle = .{};
        var actor: TestRetirement = .{};
        try std.testing.expectEqual(policy.Action.stop_locked, lifecycle.packet(&actor, &actor, &malformed, false));
    }
    const skipped = try encode(2, .screen_locked);
    var lifecycle: Lifecycle = .{};
    var actor: TestRetirement = .{};
    try std.testing.expectEqual(policy.Action.stop_locked, lifecycle.packet(&actor, &actor, &skipped, false));
    lifecycle = .{};
    actor = .{};
    try std.testing.expectEqual(policy.Action.none, lifecycle.packet(&actor, &actor, &good, false));
    try std.testing.expectEqual(policy.Action.stop_locked, lifecycle.packet(&actor, &actor, &good, false));
    lifecycle = .{};
    actor = .{};
    try std.testing.expectEqual(policy.Action.stop_locked, lifecycle.packet(&actor, &actor, &good, true));
    try std.testing.expectError(error.InvalidSequence, encode(0, .screen_locked));
    try std.testing.expectError(error.InvalidSequence, encode(std.math.maxInt(u64), .screen_locked));
}

test "route retirement error still drops the connection and cannot resume" {
    var lifecycle: Lifecycle = .{};
    var actor: TestRetirement = .{ .bad_route = true };
    const report = try encode(1, .screen_locked);
    try std.testing.expectEqual(policy.Action.stop_locked, lifecycle.packet(&actor, &actor, &report, false));
    try std.testing.expect(actor.locked and actor.dropped and !actor.routes and !actor.child);
    try std.testing.expect(lifecycle.beginLocal() == null);
}
