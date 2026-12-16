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

/// As long as the fade to black it replaces (`reveal.zig` `cover_ms`).
const fade_ms = 200;
/// Past the fade: a display that stops presenting must not keep the greeter
/// from exiting.
const slack_ms = 500;

pub const State = struct {
    active: bool = false,
    /// Every lit output shows the quiet frame (or the bound timer ran out).
    shown: bool = false,
    /// rediwm-dm closed the connection after accepting the session.
    released: bool = false,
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
    state.fade = .initCurve(0, 1, anim.nowMs(), .{ .duration = .{ .ms = fade_ms, .ease = .in_out_sine } });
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
    const length: f32 = @as(f32, fade_ms) / @max(anim.speed(), 0.25);
    const bound = @as(c_int, @intFromFloat(length)) + slack_ms;
    state.timer = server.wl_server.getEventLoop().addTimer(*Lock, expired, lock) catch null;
    const timer = state.timer orelse return;
    timer.timerUpdate(bound) catch {};
}

pub fn deinit(lock: *Lock) void {
    if (lock.leave.timer) |timer| timer.remove();
    lock.leave.timer = null;
}

/// From `View.sync`, after the screen's content is current: fades the UI
/// out and the wallpaper to full strength. True while frames are wanted.
pub fn apply(view: *View, output: *Output, lock: *const Lock) bool {
    const now = anim.nowMs();
    const progress = lock.leave.fade.value(now);
    view.leaving = true;
    view.caret.hide();
    view.trace.hide();
    view.hideControls();
    view.ui_node.setOpacity(1 - progress);
    const base = ui.theme.global.lock_wallpaper_opacity;
    view.wallpaper.setOpacity(base + (1 - base) * progress);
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
    if (!lock.leave.active) return;
    var outputs = server.outputs.iterator(.forward);
    while (outputs.next()) |output| {
        if (lit(output) and output.greeter_quiet != .shown) return;
    }
    log.info("the quiet frame is on screen", .{});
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
    log.info("released by rediwm-dm; exiting", .{});
    done(lock.server);
}
