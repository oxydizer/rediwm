//! A desktop session that rediwm-dm starts on its own VT while the greeter
//! still shows its last frame on the login VT (`plans/greeter-handover.md`,
//! stage 2). rediwm-dm marks it with `REDIWM_DM_READY_FD`, a pipe.
//!
//! * `activate`, before the backend starts: logind's TakeControl has put this
//!   session's VT in graphics mode, so switching to it repaints nothing and
//!   the greeter's frame stays on the plane. Then the session waits (bounded)
//!   to become active, so the backend starts as DRM master.
//! * `ready`, once the first frame reached a screen: one byte on the pipe,
//!   after which rediwm-dm stops the greeter.
//!
//! Without the variable (direct starts, other display managers) both do
//! nothing.

const std = @import("std");
const platform = @import("platform");
const Server = @import("../Server.zig");

const log = std.log.scoped(.session);

/// How long the session waits for its VT before starting the backend
/// anyway; rediwm-dm switches to it after its own deadline.
const activation_ms = 2000;

/// The ready pipe's write end, until `ready` has written to it.
var ready_fd: i32 = -1;

pub fn activate(server: *Server, environ: std.process.Environ) void {
    const text = environ.getPosix("REDIWM_DM_READY_FD") orelse return;
    const fd = std.fmt.parseInt(i32, text, 10) catch return log.warn("REDIWM_DM_READY_FD is not a descriptor: {s}", .{text});
    // Apps and helpers must not inherit it.
    if (fd < 3 or std.posix.system.fcntl(fd, std.posix.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC)) != 0)
        return log.warn("the ready pipe (fd {d}) is not open; rediwm-dm will wait for its deadline", .{fd});
    ready_fd = fd;

    const session = server.session orelse return log.warn("no seat session; rediwm-dm will switch VTs", .{});
    const vt_text = environ.getPosix("XDG_VTNR") orelse return log.warn("XDG_VTNR is unset; rediwm-dm will switch VTs", .{});
    const vt = std.fmt.parseInt(c_uint, vt_text, 10) catch return log.warn("XDG_VTNR is not a number: {s}", .{vt_text});
    // libseat's logind backend can report the seat enabled right after
    // TakeControl on a VT that is not in front: ask the kernel instead.
    if (foregroundVt(server.io) == vt) return log.info("VT {d} is already in front", .{vt});
    session.changeVt(vt) catch return log.warn("cannot switch to VT {d}; rediwm-dm will", .{vt});
    const loop = server.wl_server.getEventLoop();
    const deadline = platform.clock.monotonicMs() + activation_ms;
    while (foregroundVt(server.io) != vt or !session.active) {
        const left = deadline - platform.clock.monotonicMs();
        if (left <= 0) return log.warn("VT {d} did not come to the front within {d} ms; starting anyway", .{ vt, activation_ms });
        // The switch has no event of its own that reaches here; the seat's
        // events dispatch meanwhile.
        loop.dispatch(@intCast(@min(left, poll_ms))) catch return;
    }
    log.info("switched to VT {d} beside the greeter", .{vt});
}

/// How often the VT switch is checked while it is pending.
const poll_ms = 10;

/// The kernel's foreground VT, or 0 when it cannot be read.
fn foregroundVt(io: std.Io) c_uint {
    var buf: [16]u8 = undefined;
    const text = std.Io.Dir.cwd().readFile(io, "/sys/class/tty/tty0/active", &buf) catch return 0;
    const name = std.mem.trim(u8, text, " \n");
    if (!std.mem.startsWith(u8, name, "tty")) return 0;
    return std.fmt.parseInt(c_uint, name[3..], 10) catch 0;
}

/// The first frame is on screen: rediwm-dm may stop the greeter.
pub fn ready() void {
    if (ready_fd < 0) return;
    _ = std.posix.system.write(ready_fd, "1", 1);
    _ = std.posix.system.close(ready_fd);
    ready_fd = -1;
}
