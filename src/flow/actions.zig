//! Execute one validated sequence in order. Event values are data, never
//! part of a command line or an expression. A failed step stops the sequence.
const std = @import("std");
const platform = @import("platform");
const rules = @import("rules.zig");
const files = @import("files.zig");
const ipc = @import("../app_ipc.zig");
const eq = @import("../utility.zig").eq;
const a = std.heap.c_allocator;

extern fn rediflow_set_profile(guard: *Guard, name: [*:0]const u8) bool;
extern fn rediflow_audio_change(guard: *Guard, sink: [*:0]const u8, port: ?[*:0]const u8, volume: c_int) bool;

const kit = @import("app_kit");
const history = @import("history.zig");
pub const Event = history.Event;
extern fn rediflow_transport(guard: *Guard, method: [*:0]const u8) c_int;

pub fn notify(env: std.process.Environ, name: []const u8, message: []const u8) !void {
    var client = @import("dbus").NotifyClient.init(env.getPosix("DBUS_SESSION_BUS_ADDRESS") orelse return error.NoSessionBus);
    defer client.finish();
    try client.enqueue("RediFlow", "rediwm-flow", name, message);
}

// A dispatched operation may finish. Never start another effect after
// cancellation, loss of the compositor, or a locked session.
pub const Stop = std.atomic.Value(bool);
const Guard = struct {
    env: std.process.Environ,
    stop: ?*const Stop,
    denied: ?anyerror = null,

    pub fn check(self: *Guard) !void {
        if (self.stop) |stop| if (stop.load(.acquire)) return error.Canceled;
        try ipc.call(self.env, "version", struct {}{});
        if (self.stop) |stop| if (stop.load(.acquire)) return error.Canceled;
    }
};

// The synchronous adapters may block while connecting or enumerating.
// Recheck on their calling thread immediately before each mutation.
export fn rediflow_allowed(guard: *Guard) bool {
    guard.check() catch |err| {
        guard.denied = err;
        return false;
    };
    return true;
}

pub fn run(io: std.Io, env: std.process.Environ, rule: rules.Rule, event: Event, stop: ?*const Stop) !history.Status {
    try rule.validate(env);
    var kinds: [rules.max_steps]rules.Kind = undefined;
    for (rule.actions, 0..) |step, i| kinds[i] = step.kind;
    const start = platform.clock.monotonicMs();
    var entry = history.Entry{
        .id = platform.clock.monotonicNs(),
        .time = kit.c.time(null),
        .event = if (event.valid()) event else .{},
        .steps = kinds[0..rule.actions.len],
        .trigger = rule.trigger,
        .name = rule.name,
    };
    defer {
        entry.duration = platform.clock.monotonicMs() - start;
        history.write(io, env, entry) catch |err| std.log.warn("Cannot write run history: {s}", .{@errorName(err)});
    }
    var guard = Guard{ .env = env, .stop = stop };
    execute(io, env, rule, event, &entry, &guard) catch |failure| {
        const err = guard.denied orelse failure;
        if (err == error.Canceled or err == error.SessionLocked) entry.failed_step = null;
        entry.reason = rules.explain(err);
        entry.status = .failed;
        return err;
    };
    return entry.status;
}

fn execute(io: std.Io, env: std.process.Environ, rule: rules.Rule, event: Event, entry: *history.Entry, guard: *Guard) !void {
    try guard.check();
    if (rule.conditions.len > 0) {
        const zone = @import("../clock/timezone.zig").Zone.local();
        defer zone.deinit();
        const local = zone.civil(entry.time) orelse return error.InvalidTime;
        if (!try @import("conditions.zig").matches(rule.conditions, env, @intCast(local.tm_wday), @intCast(local.tm_hour * 60 + local.tm_min))) {
            entry.status = .skipped;
            entry.reason = kit.i18n.tr("Conditions did not match");
            return;
        }
    }
    // Check event requirements before changing anything in a manual run.
    for (rule.actions, 0..) |action, i| {
        entry.failed_step = i;
        switch (action.kind) {
            .webp, .organize => if (event.path.len == 0) return error.FileEventRequired,
            .offer_backup => if (event.drive.len == 0) return error.ConnectedDriveRequired,
            .audio_output => if (action.value.len == 0 and event.sink.len == 0) return error.ConnectedHeadphonesRequired,
            else => {},
        }
    }
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    var selected: ?[:0]const u8 = null;
    for (rule.actions, 0..) |step, i| {
        entry.failed_step = i;
        try guard.check();
        const value = step.value;
        switch (step.kind) {
            .launch => if (rules.desktopId(value))
                try ipc.call(env, "launch_app", .{ .desktop_id = value })
            else
                try ipc.launch(env, try rules.arguments(scratch, env, value)),
            .music => {
                var buffer: [platform.exe.max_path]u8 = undefined;
                if (eq(value, "Play") or eq(value, "Pause")) {
                    if (rediflow_transport(guard, if (eq(value, "Play")) "Play" else "Pause") == 0) return error.NoPlayer;
                } else if (value.len == 0) {
                    const dir = try files.userDir(io, env, "XDG_MUSIC_DIR", "Music");
                    defer a.free(dir);
                    try ipc.launch(env, &.{ platform.exe.siblingOrName(&buffer, "rediwm-files"), dir });
                } else {
                    if ((try std.Io.Dir.cwd().statFile(io, value, .{})).kind != .file) return error.ExpectedRegularFile;
                    try ipc.launch(env, &.{ platform.exe.siblingOrName(&buffer, "rediwm-player"), "--", value });
                }
            },
            .volume => {
                const level = try rules.volume(value);
                if (selected) |sink| {
                    // The compositor may not have seen the default-sink event
                    // yet. Address the just-selected device directly.
                    if (!rediflow_audio_change(guard, sink.ptr, null, level)) return error.AudioChangeFailed;
                } else try ipc.call(env, "set_master_volume", .{ .volume = @as(f64, @floatFromInt(level)) / 100 });
            },
            .audio_output => {
                const sink = try scratch.dupeSentinel(u8, if (value.len == 0) event.sink else value, 0);
                const port = try scratch.dupeSentinel(u8, if (value.len == 0) event.port else "", 0);
                if (!rediflow_audio_change(guard, sink.ptr, port.ptr, -1)) return error.AudioChangeFailed;
                selected = sink;
            },
            .dnd => try ipc.call(env, "set_dnd", .{ .enabled = eq(value, "on") }),
            .night_light => try ipc.call(env, "set_night_light", .{ .enabled = eq(value, "on"), .persist = false }),
            .theme => try ipc.call(env, "theme.apply", .{ .id = value }),
            .power_profile => {
                if (!rediflow_set_profile(guard, try scratch.dupeSentinel(u8, value, 0))) return error.PowerProfileUnavailable;
            },
            .webp => try files.convert(io, event.path, guard),
            .organize => try files.organize(io, event.path, guard),
            .offer_backup => {
                var buffer: [platform.exe.max_path]u8 = undefined;
                const executable = platform.exe.siblingOrName(&buffer, "rediwm-flow");
                try ipc.launch(env, &.{ executable, "--offer-backup", event.drive, event.object });
            },
            .notify => try notify(env, rule.name, value),
        }
        entry.completed += 1;
        entry.failed_step = null;
    }
}
