//! A desktop session that rediwm-dm starts on its own VT while the greeter
//! still shows its last frame on the login VT (`plans/greeter-handover.md`,
//! stage 2). rediwm-dm marks it with `REDIWM_DM_READY_FD`, a pipe, on which
//! the session writes two one-byte messages:
//!
//! * `V` (switch to my VT), from an idle callback queued just before
//!   `wlr_backend_autocreate`. wlroots waits there for the seat to become
//!   active and dispatches the event loop meanwhile, so the byte goes out
//!   right after libseat's TakeControl has put this session's VT into
//!   graphics mode. rediwm-dm (root) then activates that VT: nothing
//!   repaints, the greeter's frame stays on the plane, and logind hands the
//!   seat over. The session cannot switch by itself: logind allows that only
//!   to the active session (polkit `chvt`).
//! * `R` (ready), once the first frame reached a screen, after which
//!   rediwm-dm stops the greeter.
//! * `L` (leaving), at logout, once the desktop has faded to its wallpaper
//!   (`session/logout.zig`, stage 6): rediwm-dm starts a greeter beside the
//!   session, which inherits that frame, and stops the session once the
//!   greeter is ready.
//!
//! A greeter that rediwm-dm starts beside a logging-out session gets the
//! pipe too, only to ask for its VT with `V`, and inherits the session's
//! last frame.
//!
//! rediwm-dm only ever activates the VT it gave this session. Without the
//! variable (direct starts, other display managers) nothing happens.
//!
//! `REDIWM_DM_SPLASH` (stage 5) says that Plymouth's deactivated splash is on
//! screen: rediwm-dm sets it only for the first greeter, or an autologin
//! session, started over that splash. Its outputs then start from that frame
//! too. Never set over a console, whose framebuffer must not be inherited.

const std = @import("std");
const wl = @import("wayland").server.wl;

const log = std.log.scoped(.session);

/// The pipe's write end, until `leaving` has written to it.
var ready_fd: i32 = -1;
/// Started by rediwm-dm beside a live greeter, whose last frame is on screen.
var beside_greeter = false;
/// Started by rediwm-dm over Plymouth's deactivated splash.
var over_splash = false;

/// Another owner's last frame is on screen (the greeter's, or Plymouth's
/// splash): this process's outputs show it when they come up
/// (`output/inherit.zig`).
pub fn active() bool {
    return beside_greeter or over_splash;
}

/// Before `wlr_backend_autocreate`: notes the splash, takes the pipe and
/// queues the switch request on `loop`.
pub fn requestVt(loop: *wl.EventLoop, environ: std.process.Environ) void {
    over_splash = environ.getPosix("REDIWM_DM_SPLASH") != null;
    if (over_splash) log.info("rediwm-dm kept the boot splash on screen; starting from it", .{});
    const text = environ.getPosix("REDIWM_DM_READY_FD") orelse return;
    const fd = std.fmt.parseInt(i32, text, 10) catch return log.warn("REDIWM_DM_READY_FD is not a descriptor: {s}", .{text});
    // Apps and helpers must not inherit it.
    if (fd < 3 or std.posix.system.fcntl(fd, std.posix.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC)) != 0)
        return log.warn("the ready pipe (fd {d}) is not open; rediwm-dm will wait for its deadline", .{fd});
    ready_fd = fd;
    beside_greeter = true;
    _ = loop.addIdle(?*anyopaque, askForVt, null) catch {
        log.warn("cannot queue the VT switch; rediwm-dm will switch after its deadline", .{});
    };
}

fn askForVt(_: ?*anyopaque) void {
    if (!send("V")) return;
    log.info("asked rediwm-dm to bring this session's VT to the front", .{});
}

/// The first frame is on screen: rediwm-dm may stop the greeter. The pipe
/// stays open for `leaving`.
pub fn ready() void {
    _ = send("R");
}

/// Whether rediwm-dm can take over at logout (`leaving`).
pub fn canLeave() bool {
    return ready_fd >= 0;
}

/// Logout: the desktop has faded to its wallpaper, which stays on screen.
/// rediwm-dm starts the greeter beside this session and then stops it.
/// False when rediwm-dm cannot be told: the caller exits at once.
pub fn leaving() bool {
    const sent = send("L");
    if (ready_fd >= 0) _ = std.posix.system.close(ready_fd);
    ready_fd = -1;
    return sent;
}

fn send(byte: *const [1]u8) bool {
    if (ready_fd < 0) return false;
    return std.posix.system.write(ready_fd, byte, 1) == 1;
}
