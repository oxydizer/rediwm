//! Logging out of a session that rediwm-dm started on its own VT, without a
//! black frame (`plans/greeter-handover.md`, stage 6): the reverse of login.
//!
//! A lock covers the desktop at once, so apps get no more input and no
//! window is drawn into the frame that is handed over: the next DRM master,
//! the greeter, can read it back. Its account wallpaper fades in over the
//! desktop (`greeter_leave.zig`, `from_desktop`). Once every lit output
//! shows it, the session writes `L` to rediwm-dm (`dm_handoff.leaving`),
//! which starts a greeter on the login VT that inherits this frame, and
//! stops this session with SIGTERM once the greeter is ready. A bound timer
//! ends the session if that never comes.
//!
//! Without rediwm-dm's pipe (direct starts, other display managers, a
//! session that shares the greeter's VT), or when the lock cannot be
//! created, logout terminates at once as it always did.

const std = @import("std");
const wl = @import("wayland").server.wl;
const Server = @import("../Server.zig");
const Lock = @import("lock.zig").Lock;
const dm_handoff = @import("dm_handoff.zig");

const log = std.log.scoped(.session);

/// After telling rediwm-dm, how long the wallpaper may stay up before the
/// session ends by itself. Longer than rediwm-dm's own bound (10 s), so it
/// is only a backstop.
const wait_ms = 15_000;

var backstop: ?*wl.EventSource = null;

/// The power menu's "Log Out" and the `quit` binding.
pub fn request(server: *Server) void {
    if (server.shutting_down) return;
    if (server.greeter_mode or server.locker != null or !dm_handoff.canLeave()) return server.terminate();
    const lock = Lock.create(server, .builtin) catch |err| {
        log.warn("cannot cover the desktop for logout ({}); exiting at once", .{err});
        return server.terminate();
    };
    log.info("logging out: fading to the wallpaper for rediwm-dm's greeter", .{});
    lock.leave.from_desktop = true;
    lock.leave.released = true;
    @import("greeter_leave.zig").begin(lock, shown);
}

/// Every lit output shows the wallpaper alone (or none is lit).
fn shown(server: *Server) void {
    if (!dm_handoff.leaving()) {
        log.warn("rediwm-dm could not be told about the logout; exiting", .{});
        return server.terminate();
    }
    log.info("the wallpaper is on screen; rediwm-dm starts the greeter beside this session", .{});
    backstop = server.wl_server.getEventLoop().addTimer(*Server, expired, server) catch return;
    backstop.?.timerUpdate(wait_ms) catch {};
}

fn expired(server: *Server) c_int {
    log.warn("rediwm-dm did not stop this session within {d} ms; exiting", .{wait_ms});
    server.terminate();
    return 0;
}

/// From teardown: the timer belongs to the event loop being destroyed.
pub fn deinit() void {
    if (backstop) |timer| timer.remove();
    backstop = null;
}
