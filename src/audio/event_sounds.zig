//! Desktop event sounds for both compositors. One worker looks the sound up
//! and starts the player; the event loop only copies a request into a
//! bounded queue and, later, watches the player's exit.
//!
//! At idle there is no timer and no wakeup. Automatic sounds are dropped when
//! too many wait or play; a caller who asked for a sound is told instead.
const std = @import("std");
const wl = @import("wayland").server.wl;
const protocol = @import("../ipc/protocol.zig");
const catalog = @import("sound_catalog.zig");
const policy = @import("sound_policy.zig");
const Child = @import("../session/child.zig");
const child_env = @import("../child_env.zig");
const platform = @import("platform");
const Service = @This();
const Lane = @import("../config_runtime/disk_lane.zig").For(Service);
const a = std.heap.c_allocator;
const log = std.log.scoped(.sounds);

pub const Event = catalog.Event;
pub const Notice = policy.Notice;

const max_players = 4;
/// Requests on their way to the worker, listings included.
const max_waiting = 8;
/// A player that hangs, for example without a sound server, must not hold
/// its slot for good.
const player_limit_ms = 30_000;

pub const Port = struct {
    context: *anyopaque,
    /// The saved choices now. Copied before this returns to the event loop.
    prefs: *const fn (*anyopaque) catalog.Prefs,
    /// `[compositor] automatic_sounds`.
    automatic: *const fn (*anyopaque) bool,
    /// Locked, in the greeter, asking for a password or ending.
    blocked: *const fn (*anyopaque) bool,
};

/// Whom to answer once the worker is done.
pub const Reply = struct {
    context: *anyopaque,
    client: u64,
    request: ?protocol.RequestId = null,
    send: *const fn (*anyopaque, u64, ?protocol.RequestId, protocol.Response) void,

    fn own(self: Reply, allocator: std.mem.Allocator) !Reply {
        var result = self;
        if (self.request) |id| result.request = try id.clone(allocator);
        return result;
    }
};

const Player = struct { child: *Child, started_ms: i64 };

io: std.Io = undefined,
environ: std.process.Environ = undefined,
loop: *wl.EventLoop = undefined,
port: ?Port = null,
lane: ?*Lane = null,
timer: ?*wl.EventSource = null,
players: [max_players]?Player = @splat(null),
/// Requests not completed yet, and those of them that start a player.
waiting: u32 = 0,
starting: u32 = 0,
/// The session's programs may start; before this, hardware is only listed.
ready: bool = false,
login_played: bool = false,
screen_locked: bool = false,
bell: policy.Limiter = .{ .interval_ms = 250 },
power: policy.Power = .{},
volume: policy.Volume = .{},
devices: policy.Devices = .{},
notices: policy.Limiter = .{ .interval_ms = 250 },

/// Before the compositor raises its own priority, which the worker and the
/// players must not inherit.
pub fn start(self: *Service, io: std.Io, environ: std.process.Environ, loop: *wl.EventLoop, port: Port) !void {
    if (self.lane != null) return;
    self.io = io;
    self.environ = environ;
    self.loop = loop;
    self.timer = try loop.addTimer(*Service, expirePlayers, self);
    errdefer {
        self.timer.?.remove();
        self.timer = null;
    }
    self.lane = try Lane.createWith(self, io, loop);
    self.port = port;
}

/// Players that are still running are left alone and end by themselves.
pub fn deinit(self: *Service) void {
    if (self.lane) |lane| lane.destroy();
    if (self.timer) |timer| timer.remove();
    for (&self.players) |*slot| if (slot.*) |player| {
        player.child.detach();
        slot.* = null;
    };
    self.lane = null;
    self.timer = null;
    self.port = null;
}

// ----- signals from the host -----

const now = platform.clock.monotonicMs;

/// Session programs may run now. `login`: the user has just signed in, which
/// a restarted compositor is not.
pub fn sessionReady(self: *Service, login: bool) void {
    self.ready = true;
    if (login and !self.login_played) self.emit(.@"desktop-login");
    self.login_played = true;
}

/// Called at irrevocable session lock entry, before the host blocks audio,
/// and after release. Remember muted and startup edges without replaying them.
pub fn lockChanged(self: *Service, locked: bool, quiet: bool) void {
    if (self.screen_locked == locked) return;
    self.screen_locked = locked;
    if (!quiet) self.emit(if (locked) .@"screen-lock" else .@"screen-unlock");
}

pub fn windowChanged(self: *Service, cue: @import("window_sound.zig").Cue, quiet: bool) void {
    if (quiet) return;
    self.emit(switch (cue) {
        .open => .@"window-open",
        .close => .@"window-close",
        .maximize => .@"window-maximize",
        .minimize => .@"window-minimize",
    });
}

/// Right before the desktop is covered or torn down. Best effort: nothing
/// waits for it, so a session that ends at once may end without the sound.
pub fn loggingOut(self: *Service) void {
    self.emit(.@"desktop-logout");
    self.ready = false;
}

/// xdg-system-bell. Limited over all clients, also for a sound that is off.
pub fn ringBell(self: *Service) void {
    const port = self.port orelse return;
    if (!self.bell.pass(now()) or port.blocked(port.context)) return;
    self.queue(.{ .play = .{ .event = .bell } }, null) catch {};
}

pub fn powerChanged(self: *Service, present: bool, external: ?bool, warned: bool) void {
    if (self.power.update(present, external, warned)) |event| self.emit(event);
}

/// The user moved a volume control or pressed a volume key.
pub fn volumeAsked(self: *Service) void {
    if (self.volume.asked(now())) |event| self.emit(event);
}

pub fn volumeConfirmed(self: *Service, level: ?f32, muted: bool) void {
    if (self.volume.confirmed(level, muted, now())) |event| self.emit(event);
}

pub fn deviceChanged(self: *Service, plugged: bool) void {
    if (!self.ready) return;
    if (self.devices.changed(plugged, now())) |event| self.emit(event);
}

/// This session has the console again.
pub fn consoleResumed(self: *Service) void {
    self.devices.resumed(now());
}

/// A new notification is on screen: do not disturb, rules and the lock have
/// had their say.
pub fn notificationShown(self: *Service, notice: Notice) void {
    const event = notice.event() orelse return;
    if (self.notices.pass(now())) self.emit(event);
}

fn emit(self: *Service, event: Event) void {
    const port = self.port orelse return;
    if (!self.ready or !port.automatic(port.context) or port.blocked(port.context)) return;
    self.queue(.{ .play = .{ .event = event } }, null) catch |err| log.debug("{t} not played: {t}", .{ event, err });
}

// ----- requests -----

/// `play_sound`: answers with the player's pid, or why there is none.
pub fn play(self: *Service, name: []const u8, reply: Reply) !void {
    const event = Event.parse(name) orelse return error.UnknownSoundEvent;
    try self.queue(.{ .play = .{ .event = event } }, reply);
}

/// Settings' preview, also of a sound that is turned off.
pub fn preview(self: *Service, name: []const u8, reply: Reply) !void {
    const event = Event.parse(name) orelse return error.UnknownSoundEvent;
    try self.queue(.{ .play = .{ .event = event, .audition = true } }, reply);
}

/// `get_sounds`.
pub fn inspect(self: *Service, reply: Reply) !void {
    try self.queue(.inspect, reply);
}

const Work = union(enum) {
    play: struct { event: Event, audition: bool = false },
    inspect,
};

fn queue(self: *Service, work: Work, reply: ?Reply) !void {
    const lane = self.lane orelse return error.SoundPlayerUnavailable;
    const port = self.port.?;
    if (self.waiting >= max_waiting) return error.SoundQueueFull;
    const prefs = port.prefs(port.context);
    if (work == .play) {
        // Nothing to look up for a sound the user turned off.
        if (!work.play.audition and !prefs.allows(work.play.event)) return error.SoundEventDisabled;
        if (self.starting + self.playing() >= max_players) return error.SoundPlayersBusy;
    }
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const owned = try prefs.dupe(arena.allocator());
    const answer = if (reply) |target| try target.own(arena.allocator()) else null;
    try lane.submit(Job, .{ .arena = arena, .environ = self.environ, .prefs = owned, .work = work, .reply = answer });
    self.waiting += 1;
    if (work == .play) self.starting += 1;
}

fn playing(self: *const Service) u32 {
    var count: u32 = 0;
    for (self.players) |slot| count += @intFromBool(slot != null);
    return count;
}

const Job = struct {
    arena: std.heap.ArenaAllocator,
    environ: std.process.Environ,
    prefs: catalog.Prefs,
    work: Work,
    reply: ?Reply,
    pid: ?std.posix.pid_t = null,
    result: anyerror!protocol.Response = error.SoundEventUnavailable,

    pub fn run(self: *Job, io: std.Io) void {
        self.result = self.perform(io);
    }

    fn perform(self: *Job, io: std.Io) !protocol.Response {
        const allocator = self.arena.allocator();
        const context: catalog.Context = .{ .io = io, .environ = self.environ, .prefs = self.prefs };
        switch (self.work) {
            .inspect => return .{ .ok = .{ .sounds = try catalog.inspect(context, allocator) } },
            .play => |request| {
                const argv = try catalog.playbackArgs(context, allocator, request.event, request.audition);
                var env = try self.environ.createMap(allocator);
                // Without the supervisor's private fields and the host's X11.
                try child_env.apply(&env, .{});
                const child = try std.process.spawn(io, .{ .argv = argv, .environ_map = &env, .stdin = .ignore, .stdout = .ignore });
                self.pid = child.id;
                return .{ .ok = .{ .sound_playback = .{ .event = @tagName(request.event), .pid = child.id } } };
            },
        }
    }

    pub fn complete(self: *Job, service: *Service) void {
        service.waiting -= 1;
        if (self.work == .play) service.starting -= 1;
        if (self.pid) |pid| service.watch(pid);
        if (self.result) |_| {} else |err| if (self.reply == null) switch (err) {
            // The usual ways to stay silent.
            error.SoundPlayerUnavailable, error.SoundEventDisabled, error.SoundEventUnavailable => {},
            else => log.warn("could not play a sound: {t}", .{err}),
        };
        const reply = self.reply orelse return;
        reply.send(reply.context, reply.client, reply.request, self.result catch |err| .{ .err = @errorName(err) });
    }

    pub fn deinit(self: *Job) void {
        self.arena.deinit();
    }
};

fn watch(self: *Service, pid: std.posix.pid_t) void {
    const child = Child.watch(a, self.loop, pid, self, exited) catch |err| {
        // Without a watch it could never be collected.
        log.warn("cannot watch the sound player: {t}", .{err});
        std.posix.kill(pid, .KILL) catch {};
        _ = platform.child.reap(pid);
        return;
    };
    for (&self.players) |*slot| if (slot.* == null) {
        slot.* = .{ .child = child, .started_ms = now() };
        break;
    };
    self.arm();
}

fn exited(owner: ?*anyopaque, child: *Child, _: ?u32) void {
    const self: *Service = @ptrCast(@alignCast(owner.?));
    for (&self.players) |*slot| if (slot.*) |player| if (player.child == child) {
        slot.* = null;
    };
    self.arm();
}

/// For the oldest player; off while none runs.
fn arm(self: *Service) void {
    const timer = self.timer orelse return;
    var oldest: ?i64 = null;
    for (self.players) |slot| if (slot) |player| {
        oldest = @min(oldest orelse player.started_ms, player.started_ms);
    };
    const delay = if (oldest) |started| @max(1, started + player_limit_ms - now()) else 0;
    timer.timerUpdate(@intCast(delay)) catch {};
}

fn expirePlayers(self: *Service) c_int {
    for (&self.players) |*slot| if (slot.*) |*player| if (now() - player.started_ms >= player_limit_ms) {
        log.warn("sound player {d} still running after {d} s; stopping it", .{ player.child.pid, player_limit_ms / 1000 });
        player.child.signal(.KILL);
        // Its exit frees the slot. Do not ask again at once.
        player.started_ms = now();
    };
    self.arm();
    return 0;
}

test {
    _ = policy;
    _ = catalog;
    _ = @import("event_sounds_tests.zig");
}
