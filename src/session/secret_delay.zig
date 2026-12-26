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
    generation: u64 = 0,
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
        // This private Linux fixture uses a pipe writer. POLLERR reports
        // a missing reader without writing or changing shared file flags.
        const stat = @import("platform").fs.statFd(borrowed) orelse return error.InvalidInhibitor;
        if (stat.mode & std.posix.S.IFMT != std.posix.S.IFIFO) return error.InvalidInhibitor;
        const raw = c.fcntl(borrowed, std.posix.F.GETFL);
        if (raw < 0) return error.InvalidInhibitor;
        const flags: std.posix.O = @bitCast(@as(u32, @intCast(raw)));
        if (flags.ACCMODE != .WRONLY) return error.InvalidInhibitor;
        var fds = [_]std.posix.pollfd{.{ .fd = borrowed, .events = 0, .revents = 0 }};
        if (c.poll(&fds, 1, 0) != 0) return error.InvalidInhibitor;

        const copy = c.fcntl(borrowed, std.posix.F.DUPFD_CLOEXEC, @as(c_int, 3));
        if (copy < 0) return error.InhibitorDupFailed;
        self.fd = copy;
        self.generation = generation;
    }

    /// A negative result must leave the descriptor in custody until cutoff.
    pub fn advance(self: *Delay, voluntary: bool, deadline: i64) bool {
        const fd = self.fd orelse return true;
        const expired = clock.monotonicMs() >= deadline;
        if (!voluntary and !expired) return false;
        self.outcome = if (expired) .timed_out else .retired;
        self.fd = null;
        _ = c.close(fd);
        return true;
    }

    /// Synchronous fixtures and final teardown reuse the original cutoff.
    pub fn finish(self: *Delay, voluntary: bool, deadline: i64) void {
        while (!self.advance(voluntary, deadline)) {
            const left = deadline - clock.monotonicMs();
            if (left <= 0) continue;
            var ignored = [_]std.posix.pollfd{.{ .fd = -1, .events = 0, .revents = 0 }};
            _ = c.poll(&ignored, 1, @intCast(left));
        }
    }
};
