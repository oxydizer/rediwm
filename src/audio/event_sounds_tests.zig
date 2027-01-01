//! The service with a player that only writes down what it was given.
const std = @import("std");
const wl = @import("wayland").server.wl;
const protocol = @import("../ipc/protocol.zig");
const catalog = @import("sound_catalog.zig");
const Service = @import("event_sounds.zig");
const t = std.testing;

const Host = struct {
    prefs: catalog.Prefs = .{ .theme = "test" },
    automatic: bool = true,
    blocked: bool = false,
    replies: u32 = 0,
    last_client: u64 = 0,
    last_error: [64]u8 = undefined,
    last_error_len: usize = 0,
    pid: ?i32 = null,

    fn from(context: *anyopaque) *Host {
        return @ptrCast(@alignCast(context));
    }
    fn getPrefs(context: *anyopaque) catalog.Prefs {
        return from(context).prefs;
    }
    fn isAutomatic(context: *anyopaque) bool {
        return from(context).automatic;
    }
    fn isBlocked(context: *anyopaque) bool {
        return from(context).blocked;
    }
    fn answered(context: *anyopaque, client: u64, _: ?protocol.RequestId, response: protocol.Response) void {
        const self = from(context);
        self.replies += 1;
        self.last_client = client;
        self.last_error_len = 0;
        self.pid = null;
        switch (response) {
            .err => |text| {
                self.last_error_len = text.len;
                @memcpy(self.last_error[0..text.len], text);
            },
            .ok => |payload| if (payload == .sound_playback) {
                self.pid = payload.sound_playback.pid;
            },
        }
    }
    fn port(self: *Host) Service.Port {
        return .{ .context = self, .prefs = getPrefs, .automatic = isAutomatic, .blocked = isBlocked };
    }
    fn reply(self: *Host) Service.Reply {
        return .{ .context = self, .client = 7, .request = .{ .string = "borrowed" }, .send = answered };
    }
};

const Fixture = struct {
    temp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    environ: std.process.Environ,
    loop: *wl.EventLoop,
    service: Service = .{},
    host: Host = .{},

    fn init(self: *Fixture, player: []const u8) !void {
        self.* = .{ .temp = t.tmpDir(.{}), .arena = .init(t.allocator), .environ = .empty, .loop = try wl.EventLoop.create() };
        const a = self.arena.allocator();
        const root = try self.temp.dir.realPathFileAlloc(t.io, ".", a);
        const values = try a.allocSentinel(?[*:0]const u8, 4, null);
        values[0] = try std.fmt.allocPrintSentinel(a, "XDG_DATA_HOME={s}", .{root}, 0);
        values[1] = try std.fmt.allocPrintSentinel(a, "XDG_DATA_DIRS={s}/none", .{root}, 0);
        values[2] = try std.fmt.allocPrintSentinel(a, "PATH={s}/bin", .{root}, 0);
        values[3] = "REDIWM_SESSION_FD=99";
        self.environ = .{ .block = .{ .slice = values } };
        try self.temp.dir.createDirPath(t.io, "bin");
        if (player.len > 0) {
            try self.temp.dir.writeFile(t.io, .{ .sub_path = "bin/paplay", .data = player });
            try self.temp.dir.setFilePermissions(t.io, "bin/paplay", .fromMode(0o755), .{});
        }
        try self.temp.dir.createDirPath(t.io, "sounds/test/stereo");
        for (std.enums.values(catalog.Event)) |event|
            try self.temp.dir.writeFile(t.io, .{ .sub_path = try std.fmt.allocPrint(a, "sounds/test/stereo/{t}.oga", .{event}), .data = "" });
        try self.service.start(t.io, self.environ, self.loop, self.host.port());
    }

    fn deinit(self: *Fixture) void {
        self.service.deinit();
        self.loop.destroy();
        self.arena.deinit();
        self.temp.cleanup();
    }

    /// Until nothing waits and no player runs.
    fn settle(self: *Fixture) !void {
        for (0..400) |_| {
            var running = self.service.waiting > 0;
            for (self.service.players) |slot| running = running or slot != null;
            if (!running) return;
            try self.loop.dispatch(25);
        }
        return error.SoundsNeverSettled;
    }

    /// The names played since the last call, in order.
    fn played(self: *Fixture) ![]const u8 {
        try self.settle();
        const a = self.arena.allocator();
        const log = self.temp.dir.readFileAlloc(t.io, "played", a, .limited(4096)) catch return "";
        try self.temp.dir.deleteFile(t.io, "played");
        return std.mem.trim(u8, log, "\n");
    }
};

/// Fails if the supervisor's descriptor number leaks into a player.
const recorder =
    \\#!/bin/sh
    \\[ -z "$REDIWM_SESSION_FD" ] || exit 3
    \\name="${4##*/}"
    \\printf '%s\n' "${name%.oga}" >> "$XDG_DATA_HOME/played"
    \\
;

test "event sounds: transitions reach the player once, and nothing plays before login, muted or locked" {
    var f: Fixture = undefined;
    try f.init(recorder);
    defer f.deinit();
    const s = &f.service;
    // Hardware found while starting.
    s.deviceChanged(true);
    s.powerChanged(true, true, false);
    s.powerChanged(true, false, false);
    try t.expectEqualStrings("", try f.played());
    s.sessionReady(true);
    s.sessionReady(true);
    try t.expectEqualStrings("desktop-login", try f.played());
    s.powerChanged(true, true, false);
    s.powerChanged(true, true, false);
    try t.expectEqualStrings("power-plug", try f.played());
    s.deviceChanged(true);
    s.deviceChanged(true);
    try t.expectEqualStrings("device-added", try f.played());
    s.volumeConfirmed(0.4, false);
    s.volumeAsked();
    s.volumeConfirmed(0.5, false);
    try t.expectEqualStrings("audio-volume-change", try f.played());
    s.notificationShown(.{ .sound_name = "message-new-email" });
    s.notificationShown(.{});
    try t.expectEqualStrings("message-new-email", try f.played());

    f.host.blocked = true;
    s.powerChanged(true, false, true);
    s.ringBell();
    try t.expectEqualStrings("", try f.played());
    f.host.blocked = false;
    f.host.prefs.enabled = false;
    s.powerChanged(true, true, false);
    try t.expectEqualStrings("", try f.played());
    f.host.prefs.enabled = true;
    f.host.prefs.disabled_events = &.{"power-unplug"};
    s.powerChanged(true, false, false);
    try t.expectEqualStrings("", try f.played());
    // The bell does not need the automatic sounds.
    f.host.automatic = false;
    s.powerChanged(true, true, false);
    s.bell = .{ .interval_ms = 250 };
    s.ringBell();
    s.ringBell();
    try t.expectEqualStrings("bell", try f.played());
    f.host.automatic = true;
    s.loggingOut();
    s.deviceChanged(false);
    try t.expectEqualStrings("desktop-logout", try f.played());
}

test "event sounds: ordinary window lifecycle, committed placement and silent edges" {
    const Window = @import("window_sound.zig");
    var f: Fixture = undefined;
    try f.init(recorder);
    defer f.deinit();
    const s = &f.service;
    var state: u8 = 0;
    s.windowChanged(Window.observe(&state, .map, false, true).?, false);
    s.sessionReady(false);
    try t.expect(Window.observe(&state, .map, false, true) == null);
    try t.expect(Window.observe(&state, .unmap, false, false) == null);
    try t.expectEqualStrings("", try f.played());

    s.windowChanged(Window.observe(&state, .map, true, true).?, false);
    try t.expect(Window.observe(&state, .commit, true, true) == null);
    try t.expectEqualStrings("window-open", try f.played());
    try t.expect(Window.observe(&state, .commit, false, true) == null);
    s.windowChanged(Window.observe(&state, .commit, true, true).?, false);
    try t.expect(Window.observe(&state, .commit, true, true) == null);
    try t.expectEqualStrings("window-maximize", try f.played());
    s.windowChanged(Window.observe(&state, .minimize, true, true).?, false);
    try t.expectEqualStrings("window-minimize", try f.played());
    // A hidden close is consumed. A subsequent map is a new lifetime.
    try t.expect(Window.observe(&state, .unmap, false, false) == null);
    s.windowChanged(Window.observe(&state, .map, false, true).?, true);
    try t.expectEqualStrings("", try f.played());
    s.windowChanged(Window.observe(&state, .unmap, false, true).?, false);
    try t.expect(Window.observe(&state, .unmap, false, true) == null);
    try t.expectEqualStrings("window-close", try f.played());

    f.host.prefs.disabled_events = &.{"window-open"};
    s.windowChanged(.open, false);
    f.host.automatic = false;
    s.windowChanged(.close, false);
    try t.expectEqualStrings("", try f.played());
    for ([_][]const u8{ "window-open", "window-close", "window-maximize", "window-minimize" }) |name| {
        const notice: Service.Notice = .{ .sound_name = name };
        try t.expect(notice.event().? == .@"dialog-information");
    }
}

test "event sounds: lock transitions are consumed once even when silent" {
    var f: Fixture = undefined;
    try f.init(recorder);
    defer f.deinit();
    const s = &f.service;
    s.lockChanged(true, false); // restarted locked
    s.sessionReady(false);
    s.consoleResumed();
    s.lockChanged(true, false);
    try t.expectEqualStrings("", try f.played());
    s.lockChanged(false, false);
    s.lockChanged(false, false);
    try t.expectEqualStrings("screen-unlock", try f.played());
    s.lockChanged(true, false);
    s.lockChanged(true, false);
    try t.expectEqualStrings("screen-lock", try f.played());

    s.lockChanged(false, true); // DND
    s.lockChanged(false, false);
    f.host.automatic = false;
    s.lockChanged(true, false);
    f.host.automatic = true;
    f.host.prefs.disabled_events = &.{"screen-unlock"};
    s.lockChanged(false, false);
    f.host.blocked = true;
    s.lockChanged(true, false);
    try t.expectEqualStrings("", try f.played());
    for ([_][]const u8{ "screen-lock", "screen-unlock" }) |name| {
        const notice: Service.Notice = .{ .sound_name = name };
        try t.expect(notice.event().? == .@"dialog-information");
    }
}

test "event sounds: a restarted compositor is no login" {
    var f: Fixture = undefined;
    try f.init(recorder);
    defer f.deinit();
    f.service.sessionReady(false);
    f.service.sessionReady(true);
    try t.expectEqualStrings("", try f.played());
}

test "event sounds: requests are answered, bounded and still answered without a player" {
    var f: Fixture = undefined;
    try f.init("#!/bin/sh\nexec /bin/sleep 30\n");
    defer f.deinit();
    const s = &f.service;
    try t.expectError(error.UnknownSoundEvent, s.play("../bell", f.host.reply()));
    f.host.prefs.disabled_events = &.{"complete"};
    try t.expectError(error.SoundEventDisabled, s.play("complete", f.host.reply()));
    // A preview plays what the user turned off.
    try s.preview("complete", f.host.reply());
    for (0..3) |_| try s.play("bell", f.host.reply());
    try t.expectError(error.SoundPlayersBusy, s.play("bell", f.host.reply()));
    for (0..4) |_| try s.inspect(f.host.reply());
    try t.expectError(error.SoundQueueFull, s.inspect(f.host.reply()));
    for (0..400) |_| if (s.waiting > 0) try f.loop.dispatch(25);
    try t.expectEqual(8, f.host.replies);
    try t.expectEqual(7, f.host.last_client);
    try t.expectError(error.SoundPlayersBusy, s.play("bell", f.host.reply()));
    // A hung player loses its slot.
    for (&s.players) |*slot| slot.*.?.started_ms -= 60_000;
    s.timer.?.timerUpdate(1) catch unreachable;
    try f.settle();
    try f.temp.dir.deleteFile(t.io, "bin/paplay");
    try s.play("bell", f.host.reply());
    try f.settle();
    try t.expectEqualStrings("SoundPlayerUnavailable", f.host.last_error[0..f.host.last_error_len]);
}

extern "c" fn mkfifo([*:0]const u8, std.c.mode_t) c_int;

test "event sounds: a theme whose index is a pipe does not hold the worker" {
    var f: Fixture = undefined;
    try f.init(recorder);
    defer f.deinit();
    const root = try f.temp.dir.realPathFileAlloc(t.io, ".", f.arena.allocator());
    try t.expectEqual(0, mkfifo(try std.fmt.allocPrintSentinel(f.arena.allocator(), "{s}/sounds/test/index.theme", .{root}, 0), 0o600));
    try f.service.inspect(f.host.reply());
    try f.service.play("bell", f.host.reply());
    try t.expectEqualStrings("bell", try f.played());
    try t.expectEqual(2, f.host.replies);
    try t.expect(f.host.pid != null);
}

test "event sounds: ending with work queued and a player running" {
    var f: Fixture = undefined;
    try f.init("#!/bin/sh\nexec /bin/sleep 1\n");
    defer f.deinit();
    try f.service.play("bell", f.host.reply());
    while (f.service.waiting > 0) try f.loop.dispatch(25);
    try f.service.play("bell", f.host.reply());
    try f.service.inspect(f.host.reply());
}


test "event sounds: hidden native panel during lock does not suppress unlock" {
    var f: Fixture = undefined;
    try f.init(recorder);
    defer f.deinit();
    const s = &f.service;
    var quiet: @import("sound_policy.zig").LockQuiet = .{};
    s.sessionReady(false);
    // Ordinary desktop: lock hides the panel and sets the presentation
    // game_dnd bit. Its duplicate lock receipt must not replace the snapshot.
    s.lockChanged(true, quiet.changed(true, false, false));
    try t.expectEqualStrings("screen-lock", try f.played());
    f.host.blocked = true;
    s.lockChanged(true, quiet.changed(true, false, true));
    f.host.blocked = false;
    s.lockChanged(false, quiet.changed(false, false, true));
    try t.expectEqualStrings("screen-unlock", try f.played());
    // Real DND and a previously quiet fullscreen game remain silent.
    s.lockChanged(true, quiet.changed(true, true, false));
    s.lockChanged(false, quiet.changed(false, true, true));
    s.lockChanged(true, quiet.changed(true, false, true));
    s.lockChanged(false, quiet.changed(false, false, true));
    try t.expectEqualStrings("", try f.played());
}
