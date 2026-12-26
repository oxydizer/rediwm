//! How a login proceeds in Clint: rediwm-dm is told, and with
//! `REDIWM_STARTUP_TIMING=1` the log says when each step was reached.
//!
//! The greeter stays in front until this session asks for its VT, and lives
//! until the first frame is on screen (`session/dm_handoff.zig`). Without
//! these two messages rediwm-dm waits ten seconds before it switches.
const std = @import("std");
const native = @import("c_native");
const pipe = @import("session/dm_pipe.zig");
const monotonicNs = @import("platform").clock.monotonicNs;
const Startup = @This();
const log = std.log.scoped(.startup);

pub const Step = enum(c_uint) {
    seat_open = native.STARTUP_SEAT_OPEN,
    seat_active = native.STARTUP_SEAT_ACTIVE,
    first_frame = native.STARTUP_FIRST_FRAME,
    /// In the desktop's picture; the next frame shows it.
    wallpaper = native.STARTUP_WALLPAPER,
    session_ready = native.STARTUP_SESSION_READY,
};

fd: ?i32 = null,
timing: bool = false,
began_ns: u64 = 0,
/// When the user signed in, by rediwm-dm's clock, which is this one.
login_ns: u64 = 0,
seen: std.EnumSet(Step) = .empty,

pub fn init(env: std.process.Environ) Startup {
    const now = monotonicNs();
    const login = if (env.getPosix("REDIWM_LOGIN_STARTED_NS")) |text| std.fmt.parseInt(u64, text, 10) catch 0 else 0;
    return .{
        .fd = pipe.take(env) catch |err| blk: {
            log.warn("cannot tell rediwm-dm when this session is ready: {t}", .{err});
            break :blk null;
        },
        .timing = std.mem.eql(u8, env.getPosix("REDIWM_STARTUP_TIMING") orelse "", "1"),
        .began_ns = now,
        .login_ns = if (login <= now) login else 0,
    };
}

/// Each step counts once in this process: coming back from another session is
/// no login. After a crash the next process tells rediwm-dm again, which by
/// then no longer waits and ignores it.
pub fn reached(self: *Startup, step: Step) void {
    if (self.seen.contains(step)) return;
    self.seen.insert(step);
    if (self.fd) |fd| switch (step) {
        .seat_open => _ = pipe.send(fd, .show),
        .first_frame => _ = pipe.send(fd, .ready),
        else => {},
    };
    if (!self.timing) return;
    const now = monotonicNs();
    const ms = std.time.ns_per_ms;
    if (self.login_ns != 0) {
        log.info("clint-startup {t} process_ms={d} login_ms={d}", .{ step, (now - self.began_ns) / ms, (now - self.login_ns) / ms });
    } else log.info("clint-startup {t} process_ms={d}", .{ step, (now - self.began_ns) / ms });
}
