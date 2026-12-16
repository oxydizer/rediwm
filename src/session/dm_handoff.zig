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
    const fd = std.fmt.parseInt(i32, text, 10) catch return;
    if (fd < 3) return;
    // Apps and helpers must not inherit it.
    if (std.posix.system.fcntl(fd, std.posix.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC)) != 0) return;
    ready_fd = fd;

    const session = server.session orelse return;
    if (session.active) return;
    const vt = std.fmt.parseInt(c_uint, environ.getPosix("XDG_VTNR") orelse return, 10) catch return;
    session.changeVt(vt) catch {
        log.warn("cannot switch to VT {d}; rediwm-dm will", .{vt});
        return;
    };
    const loop = server.wl_server.getEventLoop();
    const deadline = platform.clock.monotonicMs() + activation_ms;
    while (!session.active) {
        const left = deadline - platform.clock.monotonicMs();
        if (left <= 0) {
            log.warn("VT {d} did not become active within {d} ms; starting anyway", .{ vt, activation_ms });
            return;
        }
        loop.dispatch(@intCast(left)) catch return;
    }
    log.info("switched to VT {d} beside the greeter", .{vt});
}

/// The first frame is on screen: rediwm-dm may stop the greeter.
pub fn ready() void {
    if (ready_fd < 0) return;
    _ = std.posix.system.write(ready_fd, "1", 1);
    _ = std.posix.system.close(ready_fd);
    ready_fd = -1;
}
