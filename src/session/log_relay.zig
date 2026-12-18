//! Keep regular-file writes off the managed compositor's event loop.
//! The producer never waits for the disk: a full socket drops new output.
const std = @import("std");
const c = std.c;
const sys = @import("login_sys.zig");

const drain_timeout_ms = 250;

pub const Relay = struct {
    producer: c_int,
    worker: std.Thread,

    /// Start after the supervisor blocks its signals; the worker inherits
    /// that mask. Only the producer endpoint is nonblocking.
    pub fn init(sink: c_int) !Relay {
        var pair: [2]c_int = undefined;
        _ = try sys.retry(c.socketpair, .{ std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC, 0, &pair });
        errdefer sys.close(pair[0]);
        errdefer sys.close(pair[1]);
        const flags: c_int = @intCast(try sys.retry(c.fcntl, .{ pair[0], c.F.GETFL }));
        const nonblocking: c_int = @bitCast(std.posix.O{ .NONBLOCK = true });
        _ = try sys.retry(c.fcntl, .{ pair[0], c.F.SETFL, flags | nonblocking });
        const owned_sink: c_int = @intCast(try sys.retry(c.fcntl, .{ sink, c.F.DUPFD_CLOEXEC, @as(c_int, 3) }));
        errdefer sys.close(owned_sink);
        return .{ .producer = pair[0], .worker = try std.Thread.spawn(.{}, drain, .{ pair[1], owned_sink }) };
    }

    pub fn deinit(self: Relay) void {
        defer sys.close(self.producer);
        // End the stream even if a descendant still has stdout or stderr.
        _ = sys.retry(c.shutdown, .{ self.producer, c.SHUT.WR }) catch {};
        const deadline = sys.monotonicMs() + drain_timeout_ms;
        var fds = [_]c.pollfd{.{ .fd = self.producer, .events = c.POLL.IN, .revents = 0 }};
        while (true) {
            const remaining = deadline - sys.monotonicMs();
            if (remaining <= 0) break;
            const result = c.poll(&fds, 1, @intCast(remaining));
            if (result > 0 and fds[0].revents & (c.POLL.IN | c.POLL.HUP) != 0) {
                self.worker.join();
                return;
            }
            if (result >= 0 or std.posix.errno(result) != .INTR) break;
        }
        // The worker owns its descriptors and borrows no supervisor state.
        self.worker.detach();
    }
};

fn drain(source: c_int, sink: c_int) void {
    defer sys.close(source);
    defer sys.close(sink);
    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        const n = sys.retry(c.read, .{ source, &buf, buf.len }) catch return;
        if (n == 0) return;
        // Keep consuming after a sink error. Closing the source would turn
        // a disk error into EPIPE (or SIGPIPE) for the compositor.
        sys.writeAll(sink, buf[0..n]) catch {};
    }
}
