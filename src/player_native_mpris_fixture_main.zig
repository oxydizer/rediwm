//! Noninstalled, synthetic provider fixture. No file I/O or audio devices.
const std = @import("std");
const wl = @import("wayland").server.wl;
const dbus = @import("dbus");
const wire = dbus.wire;
const queue = @import("player/queue_model.zig");
const policy = @import("player/playback_policy.zig");
const codec = @import("player/mpris_codec.zig");
const service = @import("player/mpris_service.zig");
const signals = @import("player/mpris_signals.zig");

const name = "org.mpris.MediaPlayer2.rediwm_native_fixture";
const Fixture = struct {
    tracks: queue.Queue,
    playback: policy.Playback = .{},
    publisher: signals.Publisher = .{},
    position: i64 = 0,
    seek_serial: u64 = 0,
    changed: bool = true,
    ready: bool = false,
    failed: bool = false,
    quit: bool = false,

    fn snapshot(ptr: *anyopaque) codec.Snapshot {
        const self: *Fixture = @ptrCast(@alignCast(ptr));
        return .{ .queue = &self.tracks, .playback = self.playback, .position_us = self.position, .length_us = 5_000_000 };
    }

    fn select(self: *Fixture, id: queue.TrackId, playing: bool) void {
        if (!self.tracks.select(id)) return;
        _ = self.playback.opened(playing);
        self.position = 0;
    }

    fn step(self: *Fixture, forward: bool) bool {
        var cursor = policy.StepCursor.init(&self.tracks, forward, self.playback.repeat) orelse return false;
        const target = cursor.next(&self.tracks) orelse return false;
        self.select(target.id, self.playback.status == .playing);
        return true;
    }

    fn action(self: *Fixture, plan: policy.Action) void {
        switch (plan) {
            .ignore => {},
            .seek => |position| {
                self.position = position;
                self.seek_serial +%= 1;
            },
            .advance => if (!self.step(true)) {
                self.playback.stopped();
                self.quit = true;
            },
            .stop => {
                self.playback.stopped();
                self.quit = true;
            },
        }
    }

    fn command(ptr: *anyopaque, cmd: service.Command) bool {
        const self: *Fixture = @ptrCast(@alignCast(ptr));
        switch (cmd) {
            .play => self.playback.resumed(),
            .pause => self.playback.paused(),
            .toggle => if (self.playback.status == .playing) self.playback.paused() else self.playback.resumed(),
            .stop => {
                self.playback.stopped();
                self.quit = true;
            },
            .next => _ = self.step(true),
            .previous => _ = self.step(false),
            .seek => |offset| self.action(self.playback.seek(self.position, 5_000_000, offset, true)),
            .set_position => |arg| self.action(self.playback.setPosition(self.tracks.current, arg.id, arg.position_us, 5_000_000)),
            .go_to => |id| self.select(id, true),
            .set_loop => |value| self.playback.repeat = value,
            .set_volume => |value| _ = self.playback.setVolume(value),
            .open_uri => |uri| {
                if (!std.mem.eql(u8, uri, "file:///fixture/c.flac")) return false;
                const id = self.tracks.enter("/fixture/c.flac") catch return false;
                self.select(id, true);
            },
        }
        self.changed = true;
        return true;
    }

    fn hello(ptr: ?*anyopaque, conn: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const self: *Fixture = @ptrCast(@alignCast(ptr.?));
        _ = result catch {
            self.failed = true;
            return;
        };
        _ = conn.requestName(name, 4, self, named) catch {
            self.failed = true;
        };
    }

    fn named(ptr: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const self: *Fixture = @ptrCast(@alignCast(ptr.?));
        const msg = result catch {
            self.failed = true;
            return;
        };
        var body = msg.body;
        self.ready = msg.kind == .method_return and std.mem.eql(u8, msg.headers.signature, "u") and (body.uint32() catch 0) == 1;
        self.failed = !self.ready;
    }
};

pub fn main(init: std.process.Init) !void {
    const environ = init.minimal.environ;
    if (environ.getPosix("REDIWM_TEST_AUDIO_PROVIDER") == null) return error.FixtureOnly;
    const a = std.heap.c_allocator;
    const loop = try wl.EventLoop.create();
    defer loop.destroy();
    var fixture = Fixture{ .tracks = .{ .allocator = a } };
    defer fixture.tracks.deinit();
    _ = try fixture.tracks.enter("/fixture/a.mp3");
    _ = try fixture.tracks.reconcile(fixture.tracks.beginListing(), &.{ "/fixture/a.mp3", "/fixture/b.wav" });
    _ = fixture.playback.opened(true);
    var provider = service.Provider{ .owner = &fixture, .snapshot = Fixture.snapshot, .command = Fixture.command };
    const conn = try dbus.Connection.openSession(a, loop, environ);
    defer conn.destroy();
    try provider.install(conn);
    defer provider.uninstall(conn);
    _ = try conn.hello(&fixture, Fixture.hello);
    for (0..100) |_| {
        if (fixture.ready or fixture.failed or conn.closed) break;
        try loop.dispatch(50);
    }
    if (!fixture.ready) return error.FixtureNameFailed;
    std.debug.print("NATIVE-PLAYER: ready\n", .{});
    while (!conn.closed) {
        if (fixture.changed) {
            try fixture.publisher.notify(conn, Fixture.snapshot(&fixture), fixture.seek_serial);
            fixture.changed = false;
        }
        if (fixture.quit) {
            // Reply and final properties must be queued before exiting.
            for (0..100) |_| {
                if (conn.write_offset == conn.write_buf.items.len) break;
                try loop.dispatch(20);
            }
            if (conn.write_offset != conn.write_buf.items.len) return error.FixtureFlushFailed;
            return;
        }
        try loop.dispatch(-1);
    }
    return error.FixtureDisconnected;
}
