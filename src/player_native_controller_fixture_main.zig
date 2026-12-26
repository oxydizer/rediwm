//! Noninstalled real engine + Zig playback controller fixture, paced null.
const std = @import("std");
const Controller = @import("player/controller.zig").Controller;

fn waitEnded(fd: c_int) !void {
    var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    while (true) {
        const result = std.posix.system.poll(&fds, 1, 5000);
        switch (std.posix.errno(result)) {
            .SUCCESS => {
                if (result > 0 and fds[0].revents & std.posix.POLL.IN != 0) return;
                return error.EndTimeout;
            },
            .INTR => continue,
            else => return error.PollFailed,
        }
    }
}

pub fn main(init: std.process.Init) !void {
    if (init.minimal.environ.getPosix("REDIWM_TEST_AUDIO_ENGINE") == null) return error.FixtureOnly;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4) return error.ExpectedFixturePaths;
    var controller = try Controller.init(std.heap.c_allocator);
    defer controller.deinit();
    // Start the two-second track and construct its dynamic queue from a
    // synthetic successful directory listing.
    try controller.openPath(args[2]);
    const old_id = controller.tracks.current orelse return error.MissingCurrent;
    if (!controller.command(.pause) or controller.playback.status != .paused) return error.PauseFailed;
    try controller.reconcile(controller.tracks.beginListing(), &.{ args[2], args[1] });
    if (!controller.command(.next) or controller.playback.status != .paused) return error.PausedNextFailed;
    const short_id = controller.tracks.current orelse return error.MissingCurrent;
    if (short_id == old_id or controller.engine.position() != 0) return error.WrongTrack;
    _ = controller.command(.{ .set_position = .{ .id = old_id, .position_us = 20_000 } });
    if (controller.engine.position() != 0) return error.StaleSeek;
    _ = controller.command(.{ .set_position = .{ .id = short_id, .position_us = 20_000 } });
    if (controller.engine.position() < 19_000 or controller.seek_serial == 0) return error.ValidSeekFailed;
    if (controller.openPath(args[3])) |_| return error.BadFileAccepted else |err| {
        if (err != error.CannotDecode) return err;
    }
    if (controller.tracks.current != short_id or controller.playback.status != .paused) return error.FailedOpenChangedTrack;
    if (controller.command(.{ .open_uri = "https://example.invalid/music.mp3" })) return error.RemoteUriAccepted;
    const uri = try std.fmt.allocPrint(init.arena.allocator(), "file://{s}", .{args[2]});
    if (!controller.command(.{ .open_uri = uri }) or controller.tracks.current != old_id) return error.LocalUriFailed;
    _ = controller.command(.pause);
    _ = controller.command(.{ .set_loop = .playlist });
    _ = controller.command(.{ .set_volume = 2 });
    if (!controller.settings_dirty or controller.playback.repeat != .playlist or controller.engine.volume() != 1.5) return error.SettingsFailed;
    _ = controller.command(.{ .set_loop = .none });
    _ = controller.command(.next);
    if (controller.tracks.current != short_id or controller.playback.status != .paused) return error.WrongReplayTrack;
    _ = controller.command(.play);
    try waitEnded(controller.engine.wakeFd());
    controller.drainEngine();
    if (!controller.quit or controller.playback.status != .stopped or controller.tracks.current != null) return error.EndNotStopped;
    std.debug.print("PASS: native playback controller, paused traversal, local URI, stale seek, decoder rejection, repeat/volume and natural end\n", .{});
}
