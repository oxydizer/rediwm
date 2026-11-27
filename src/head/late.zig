//! Late rendering on a `Head`: connects `late_render.State` to the frame
//! loop. Off unless `[compositor] late_render` is set; with it off every entry
//! point returns before touching anything, and frames run as they always did.
//!
//! A frame event that finds work to do and a trusted presentation timeline is
//! not rendered at once. Frame callbacks go out right then, so clients draw
//! during the wait and their commits join the frame, and `late_timer` starts
//! `runFrame` at the planned time. Further frame events are ignored while it
//! waits: they are only damage asking for a frame it is about to produce.

const std = @import("std");
const wlr = @import("wlroots");
const Output = @import("../Output.zig");
const Head = @import("../Head.zig");
const late_render = @import("late_render.zig");
const stats = @import("../ipc/stats.zig");
const log = std.log.scoped(.late_render);

pub fn enabled(head: *const Head) bool {
    const server = head.server;
    return server.config.compositor.late_render and head.late_timer != null and !server.greeter_mode;
}

fn floorNs(head: *const Head) u64 {
    const margin_ms: f64 = head.server.config.compositor.late_render_margin_ms;
    return @intFromFloat(@round(margin_ms * std.time.ns_per_ms));
}

/// Called for a frame event. True: a frame is deferred (frame callbacks are
/// sent, the timer is armed); false: render now.
pub fn tryDefer(head: *Head) bool {
    if (!enabled(head) or !head.late.timeline_valid) return false;
    const wlr_output = head.wlr_output;
    if (!wlr_output.enabled or head.power_off or wlr_output.adaptive_sync_status == .enabled or head.tearingAllowed()) return false;
    const server = head.server;
    const scene_output = server.scene_outputs.get(wlr_output) orelse return false;
    // Only a frame that will change something is worth waiting for.
    if (!head.late_animating and head.commitIsRedundant(scene_output)) return false;

    const now = stats.nowNs();
    server.keepGpuTimer(now);
    const gpu_known = server.gpu_timer != null and server.gpu_recent.len() >= late_render.tuning.min_samples;
    const plan = switch (head.late.plan(now, floorNs(head), gpu_known)) {
        .immediate => return false,
        .wait => |p| p,
    };
    // Whole milliseconds, rounded down: starting early costs a little
    // freshness, starting late could cost the vblank.
    const delay_ms: c_int = @intCast(@max(1, (plan.start_ns - now) / std.time.ns_per_ms));
    head.late_timer.?.timerUpdate(delay_ms) catch return false;
    head.late_armed = true;
    head.late_plan = plan;
    head.sendFrameDone();
    return true;
}

/// `late_timer`: the deferred frame's time has come.
pub fn fire(head: *Head) c_int {
    head.late_armed = false;
    const wlr_output = head.wlr_output;
    if (!wlr_output.enabled) {
        head.late_plan = null;
    } else if (wlr_output.frame_pending) {
        head.late_plan = null;
        wlr_output.scheduleFrame();
    } else {
        head.runFrame();
    }
    return 0;
}

/// The plan of the frame `runFrame` is starting, if it was deferred.
pub fn takePlan(head: *Head) ?late_render.Plan {
    const plan = head.late_plan;
    head.late_plan = null;
    return plan;
}

/// A frame committed; its stage times feed the cost estimate.
pub fn noteCommitted(head: *Head, commit_seq: u32, start_ns: u64, built_ns: u64, done_ns: u64, plan: ?late_render.Plan) void {
    if (!enabled(head)) return;
    head.late.committed(commit_seq, start_ns, built_ns, done_ns, head.server.gpu_recent.peak(), plan);
}

/// The display reported a presentation: the timeline, and the verdict on a
/// deferred frame's deadline.
pub fn notePresent(head: *Head, event: *const wlr.Output.event.Present) void {
    if (!enabled(head)) return;
    const refresh_ns: u64 = if (event.refresh > 0) @intCast(event.refresh) else 0;
    const when_ns = @as(u64, @intCast(@max(event.when.sec, 0))) *% std.time.ns_per_s +% @as(u64, @intCast(@max(event.when.nsec, 0)));
    const trips = head.late.trips;
    head.late.presented(stats.nowNs(), .{
        .when_ns = when_ns,
        .refresh_ns = refresh_ns,
        .flags = event.flags,
        .presented = event.presented,
        .commit_seq = event.commit_seq,
    }, head.refreshPeriodNs());
    if (head.late.trips != trips) {
        log.warn("{s}: late rendering paused for {d} ms after repeated missed deadlines (margin now {d:.2} ms)", .{
            head.wlr_output.name,
            (head.late.fallback_until_ns -| stats.nowNs()) / std.time.ns_per_ms,
            @as(f64, @floatFromInt(head.late.margin_ns)) / std.time.ns_per_ms,
        });
    }
}

/// A mode change or similar: the old timeline says nothing about the new one.
pub fn reset(head: *Head) void {
    head.late.invalidate();
    head.commit_refresh = .{};
}
