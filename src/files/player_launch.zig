//! Launch the audio helper with the Files process I/O and environment.
//! The caller owns the child and must arrange its retirement.
const std = @import("std");

pub fn spawn(process_io: std.Io, executable: []const u8, scope: bool, path: []const u8) !std.process.Child {
    const argv = [_][]const u8{ executable, if (scope) "--scope" else "--no-scope", "--", path };
    return std.process.spawn(process_io, .{ .argv = &argv });
}

test "player launch can allocate arguments through the supplied process I/O" {
    // The real private-bus Files audio test covers launch of the actual player.
    // This test also catches using the allocation-free global I/O to spawn.
    for ([_]bool{ false, true }) |scope| {
        var child = try spawn(std.testing.io, "/bin/true", scope, "/synthetic path/track.wav");
        defer child.kill(std.testing.io);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(std.testing.io));
    }
}
