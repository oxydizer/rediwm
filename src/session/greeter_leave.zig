//! The greeter's way out after rediwm-dm accepted a session: the login UI
//! fades away and leaves the account's wallpaper alone, at the full strength
//! the desktop draws it, with the cursor hidden. That quiet frame stays on
//! screen when the greeter exits, because nothing on the way out commits a
//! black or disabled output (the DRM backend leaves CRTCs on at destroy).
//! The greeter exits once every lit output has presented the frame (a bound
//! timer covers a display that stops presenting) and rediwm-dm has released
//! it by closing the connection, or on SIGTERM. A rediwm session starting on
//! its own VT keeps the greeter, and so its frame, until the session's
//! first frame is on screen (`plans/greeter-handover.md`, stages 1 and 2).
//!
//! A session logging out takes the same way out in reverse (`logout.zig`,
//! stage 6): a lock covers the desktop with the account's wallpaper, which
//! fades in from nothing over the windows and panels (`from_desktop`), the
//! login UI never shows, and night light eases off. Its `done` tells
//! rediwm-dm, which starts the greeter beside it.
//!
//! Each output steps through `Quiet`: `.settled` once a frame is built with
//! the fade finished, `.flipping` once that frame is committed, `.shown`
//! once it is presented (or when the frame had nothing to commit, as the
//! screen already shows it).

const std = @import("std");
const wl = @import("wayland").server.wl;
const ui = @import("ui");
const anim = ui.anim;
const Server = @import("../Server.zig");
const Output = @import("../Output.zig");
const Lock = @import("lock.zig").Lock;
const View = @import("lock_view.zig").View;

const log = std.log.scoped(.greeter);

/// About 19 refresh intervals at 60 Hz for the login controls to disappear.
const login_fade_ms = 320;
const logout_fade_ms = 200;
/// Past the fade: a display that stops presenting must not keep the greeter
/// from exiting.
const slack_ms = 500;

pub const State = struct {
    active: bool = false,
    /// Every lit output shows the quiet frame (or the bound timer ran out).
    shown: bool = false,
    /// rediwm-dm closed the connection after accepting the session. A
    /// logging-out session starts released: nothing else holds it.
    released: bool = false,
    /// A session logging out: the wallpaper fades in over the desktop
    /// instead of the login UI fading off it.
    from_desktop: bool = false,
    started: bool = false,
    fade: anim.Anim = .{},
    timer: ?*wl.EventSource = null,
    done: ?*const fn (*Server) void = null,
};

pub const Quiet = enum { none, settled, flipping, shown };

fn lit(output: *const Output) bool {
    return output.wlr_output.enabled and !output.power_off;
}

/// Fades the login UI out over the account wallpaper, then calls `done` (the
/// greeter's exit) once every lit output shows the result and rediwm-dm has
/// released the greeter. With no lit output there is no frame to keep: `done`
/// runs at once.
pub fn begin(lock: *Lock, done: *const fn (*Server) void) void {
    const state = &lock.leave;
    if (state.active) return;
    const server = lock.server;
    state.active = true;
    state.done = done;
    const fade_ms: i64 = if (state.from_desktop) logout_fade_ms else login_fade_ms;
    state.fade = .initDuration(0, 1, anim.nowMs(), fade_ms, .in_out_sine);
    state.fade.property = .opacity;
    var any = false;
    var outputs = server.outputs.iterator(.forward);
    while (outputs.next()) |output| {
        output.greeter_quiet = .none;
        if (!lit(output)) continue;
        any = true;
        output.wlr_output.scheduleFrame();
    }
    if (!any) return done(server);
    server.input.setCursorHeld(.greeter_leave, true);
    const length: f32 = @as(f32, @floatFromInt(fade_ms)) / @max(anim.speed(), 0.25);
    const bound = @as(c_int, @intFromFloat(length)) + slack_ms;
    state.timer = server.wl_server.getEventLoop().addTimer(*Lock, expired, lock) catch null;
    const timer = state.timer orelse return;
    timer.timerUpdate(bound) catch {};
}

/// How much of night light a logging-out session still shows: it eases off
/// with the fade, because the greeter has none and its first frame is the
/// session's last (the HDR encode bakes the adjustment into it).
pub fn nightLightStrength(server: *Server) f64 {
    const lock = server.locker orelse return 1;
    if (!lock.leave.active or !lock.leave.from_desktop) return 1;
    return 1 - std.math.clamp(@as(f64, lock.leave.fade.value(anim.nowMs())), 0, 1);
}

pub fn deinit(lock: *Lock) void {
    if (lock.leave.timer) |timer| timer.remove();
    lock.leave.timer = null;
}

/// From `View.sync`, after the screen's content is current: fades the UI
/// out and the wallpaper to full strength. True while frames are wanted.
pub fn apply(view: *View, output: *Output, lock: *Lock) bool {
    const now = anim.nowMs();
    // The final status raster can take a frame on a high-density panel.
    // Start the shared login fade only when the first output can draw it.
    if (!lock.leave.from_desktop and !lock.leave.started) {
        lock.leave.fade.start_ms = now;
        lock.leave.started = true;
    }
    const progress = lock.leave.fade.value(now);
    view.leaving = true;
    view.caret.hide();
    view.trace.hide();
    view.hideControls();
    if (lock.leave.from_desktop) {
        // No lock background and no UI: only the wallpaper, rising over
        // the desktop, so the screen crossfades to it.
        view.guard.node.setEnabled(false);
        view.ui_node.setOpacity(0);
        view.wallpaper.setOpacity(progress);
        output.server.night_light.retargetOutput(output);
    } else {
        view.ui_node.setOpacity(1 - progress);
        const base = ui.theme.global.lock_wallpaper_opacity;
        view.wallpaper.setOpacity(base + (1 - base) * progress);
    }
    if (!lock.leave.fade.settled(now)) return true;
    if (output.greeter_quiet == .none) output.greeter_quiet = .settled;
    // A settled frame whose commit failed asks for another.
    return output.greeter_quiet == .settled;
}

/// After `presentScene` for an output whose settled frame was just built.
pub fn framed(output: *Output, should_commit: bool, committed: bool) void {
    if (output.greeter_quiet != .settled) return;
    if (!should_commit) {
        // Nothing changed: the screen already shows the quiet frame.
        output.greeter_quiet = .shown;
        return check(output.server);
    }
    if (!committed) return;
    output.greeter_quiet = .flipping;
    output.greeter_quiet_seq = output.wlr_output.commit_seq;
}

/// From the output's present event.
pub fn presented(output: *Output, commit_seq: u32) void {
    if (output.greeter_quiet != .flipping) return;
    if (@as(i32, @bitCast(commit_seq -% output.greeter_quiet_seq)) < 0) return;
    output.greeter_quiet = .shown;
    check(output.server);
}

fn check(server: *Server) void {
    const lock = server.locker orelse return;
    if (!lock.leave.active or lock.leave.shown) return;
    var outputs = server.outputs.iterator(.forward);
    while (outputs.next()) |output| {
        if (lit(output) and output.greeter_quiet != .shown) return;
    }
    log.info("the quiet frame is on screen", .{});
    if (lock.greeter) |greeter| greeter.reportQuiet();
    shown(lock);
}

fn expired(lock: *Lock) c_int {
    log.warn("an output did not present the quiet frame in time", .{});
    shown(lock);
    return 0;
}

fn shown(lock: *Lock) void {
    if (lock.leave.shown) return;
    lock.leave.shown = true;
    if (lock.leave.timer) |timer| timer.timerUpdate(0) catch {};
    finish(lock);
}

/// rediwm-dm closed the connection: from `.released`.
pub fn release(lock: *Lock) void {
    lock.leave.released = true;
    finish(lock);
}

fn finish(lock: *Lock) void {
    if (!lock.leave.shown or !lock.leave.released) return;
    const done = lock.leave.done orelse return;
    lock.leave.done = null;
    if (!lock.leave.from_desktop) log.info("released by rediwm-dm; exiting", .{});
    done(lock.server);
}
