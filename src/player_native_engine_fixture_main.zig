//! Noninstalled paced-null miniaudio fixture for the Zig engine owner.
const std = @import("std");
const audio = @import("player/engine.zig");

fn readable(fd: c_int, ms: c_int) !bool {
    var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    while (true) {
        const result = std.posix.system.poll(&fds, 1, ms);
        switch (std.posix.errno(result)) {
            .SUCCESS => return result > 0 and fds[0].revents & std.posix.POLL.IN != 0,
            .INTR => continue,
            else => return error.PollFailed,
        }
    }
}

pub fn main(init: std.process.Init) !void {
    if (init.minimal.environ.getPosix("REDIWM_TEST_AUDIO_ENGINE") == null) return error.FixtureOnly;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4) return error.ExpectedFixturePaths;
    const engine = try audio.Engine.create(std.heap.c_allocator);
    defer engine.destroy();
    try engine.open(args[1], false, 1);
    if (engine.playing() or engine.length() <= 0 or try readable(engine.wakeFd(), 150)) return error.PausedEngineNotIdle;
    try engine.play();
    if (!try readable(engine.wakeFd(), 5000)) return error.ShortTrackTimeout;
    // Leave the old notification pending while replacing the engine track.
    try engine.open(args[2], false, 2);
    if (engine.takeEnded() != 1) return error.OldCompletionMislabeled;
    if (engine.playing() or engine.position() != 0 or engine.length() < 1_000_000) return error.ReplacementState;
    const length = engine.length();
    if (engine.open(args[3], true, 3)) |_| return error.BadFileAccepted else |err| {
        if (err != error.CannotDecode) return err;
    }
    if (engine.length() != length or engine.playing() or engine.position() != 0) return error.FailedOpenChangedTrack;
    engine.setVolume(2);
    if (engine.volume() != 1.5) return error.VolumeClamp;
    engine.seek(std.math.maxInt(i64));
    if (engine.position() < 0 or engine.position() > length) return error.SeekClamp;
    engine.seek(length - 40_000);
    try engine.play();
    if (!try readable(engine.wakeFd(), 5000) or engine.takeEnded() != 2) return error.NewTrackCompletion;
    engine.pause();
    if (try readable(engine.wakeFd(), 200)) return error.DuplicateCompletion;
    std.debug.print("PASS: native engine ownership, paused idle, stale completion generation, failed open, seek and volume\n", .{});
}
