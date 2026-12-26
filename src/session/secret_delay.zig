//! Single-use custody for the private login-manager fixture. The connection
//! owns received descriptors only until the callback returns. Custody lives
//! past observer cancellation and never participates in input authority.
const std = @import("std");
const wire = @import("dbus").wire;
const checked = @import("authority_observation.zig");
const clock = @import("platform").clock;
const c = std.c;

pub const Delay = struct {
    fd: ?c_int = null,
    outcome: enum { pending, retired, timed_out } = .pending,

    pub fn accept(self: *Delay, msg: wire.Message, owner: []const u8, serial: u32, generation: u64, current: u64) !void {
        if (self.fd != null or self.outcome != .pending or generation == 0 or generation != current or
            !checked.uniqueOwner(owner) or !std.mem.eql(u8, msg.headers.sender orelse "", owner) or
            serial == 0 or msg.headers.reply_serial != serial or msg.kind != .method_return or
            !std.mem.eql(u8, msg.headers.signature, "h") or msg.headers.unix_fds != 1 or msg.body.fds.len != 1)
            return error.InvalidInhibitor;
        var body = msg.body;
        const borrowed = try body.unixFd();
        try body.done();
        const copy = c.fcntl(borrowed, std.posix.F.DUPFD_CLOEXEC, @as(c_int, 3));
        if (copy < 0) return error.InhibitorDupFailed;
        self.fd = copy;
    }

    /// A missing receipt keeps the delay until the absolute cutoff. No
    /// retries of the provider, new authorization, or success on timeout.
    pub fn finish(self: *Delay, voluntary: bool, deadline: i64) void {
        const fd = self.fd orelse return;
        while (!voluntary) {
            const left = deadline - clock.monotonicMs();
            if (left <= 0) break;
            var ignored = [_]std.posix.pollfd{.{ .fd = -1, .events = 0, .revents = 0 }};
            _ = c.poll(&ignored, 1, @intCast(left));
        }
        self.outcome = if (voluntary and clock.monotonicMs() < deadline) .retired else .timed_out;
        self.fd = null;
        _ = c.close(fd);
    }
};
