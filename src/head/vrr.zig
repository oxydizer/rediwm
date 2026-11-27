//! Adaptive sync (VRR) on a `Head`: the `[[outputs]] adaptive_sync` mode
//! applied through `vrr_policy.zig`, decided before each frame and carried by
//! that frame's commit, never a separate one.
//!
//! A driver that cannot switch VRR_ENABLED without a modeset fails the test
//! commit. `auto` then stops switching on this output and mode (reported as
//! `needs_modeset`, Settings recommends Always or Off); an explicit `always`
//! or `off` is applied with a modeset of the current mode. A switch the
//! driver refuses, or enabling that comes back disabled, is remembered per
//! mode.

const std = @import("std");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const Output = @import("../Output.zig");
const Head = @import("../Head.zig");
const game = @import("../output/game.zig");
const policy = @import("vrr_policy.zig");
const stats = @import("../ipc/stats.zig");
const log = std.log.scoped(.output);

pub const Mode = policy.Mode;

const ModeKey = struct { width: i32 = 0, height: i32 = 0, refresh: i32 = 0 };

pub const State = struct {
    debounce: policy.Debounce = .{},
    /// The adaptive sync state the next commit requests.
    pending: ?bool = null,
    /// `auto` cannot switch here without a modeset (this mode).
    needs_modeset: bool = false,
    /// Switching failed in this mode even with a modeset, or enabling came
    /// back off: no more attempts until the mode or the setting changes.
    refused: bool = false,
    /// The display mode and setting the two flags above belong to.
    key: ModeKey = .{},
    mode: Mode = .auto,
    timer: ?*wl.EventSource = null,
};

/// The configured mode for this output.
pub fn mode(head: *Head) Mode {
    return if (Output.configured(head.server, head.wlr_output)) |config| config.adaptive_sync else .auto;
}

pub fn supported(head: *Head) bool {
    return head.wlr_output.adaptive_sync_supported;
}

pub fn active(head: *Head) bool {
    return head.wlr_output.adaptive_sync_status == .enabled;
}

/// What the setting asks for now, whether or not the display can.
pub fn wanted(head: *Head) bool {
    const server = head.server;
    return policy.wanted(.{
        .mode = mode(head),
        // A game on one monitor of a split display would pace them all: only
        // `always` turns adaptive sync on there.
        .game = !head.isSplit() and game.onHead(head) != null,
        .blocked = server.greeter_mode or head.power_off or !head.wlr_output.enabled,
    });
}

/// Before a frame: decides whether its commit changes adaptive sync, and
/// returns true if so (the frame must then commit).
pub fn prepare(head: *Head) bool {
    const state = &head.vrr;
    const wlr_output = head.wlr_output;
    const key: ModeKey = .{ .width = wlr_output.width, .height = wlr_output.height, .refresh = wlr_output.refresh };
    const configured = mode(head);
    if (!std.meta.eql(key, state.key) or configured != state.mode) {
        state.* = .{ .timer = state.timer, .key = key, .mode = configured };
    }
    state.pending = null;
    if (state.refused or (configured == .auto and state.needs_modeset)) return false;
    const want = wanted(head) and (supported(head) or active(head));
    const now = stats.nowNs();
    if (want and !active(head) and now < head.timed_vsync_until) {
        // The current frame was prepared against a fixed vblank. A content
        // hint in the very commit we released may have just requested VRR.
        arm(head, head.timed_vsync_until);
        return false;
    }
    const step = state.debounce.step(want, active(head), now);
    if (step.wake_ns) |due| arm(head, due);
    state.pending = step.apply;
    return state.pending != null;
}

/// Puts the decided change on the frame state, if the driver takes it.
pub fn apply(head: *Head, state: *wlr.Output.State) void {
    const enable = head.vrr.pending orelse return;
    head.vrr.pending = null;
    const wlr_output = head.wlr_output;
    var copy = state.*;
    copy.setAdaptiveSyncEnabled(enable);
    if (wlr_output.testState(&copy)) {
        state.setAdaptiveSyncEnabled(enable);
        return;
    }
    const name = wlr_output.name;
    if (head.vrr.mode == .auto) {
        head.vrr.needs_modeset = true;
        log.info("output '{s}': adaptive sync cannot be switched without a modeset; Automatic leaves it {s}", .{ name, if (active(head)) "on" else "off" });
        return;
    }
    // An explicit choice may cost a modeset: commit the current mode with it.
    if (wlr_output.current_mode) |current| {
        copy.setMode(current);
        if (wlr_output.testState(&copy)) {
            state.setMode(current);
            state.setAdaptiveSyncEnabled(enable);
            log.info("output '{s}': adaptive sync {s} with a modeset", .{ name, if (enable) "on" else "off" });
            return;
        }
    }
    // Stop for this mode either way: each retry costs two test commits.
    head.vrr.refused = true;
    log.warn("output '{s}': the driver refused to turn adaptive sync {s} in this mode", .{ name, if (enable) "on" else "off" });
}

/// A frame state was committed.
pub fn committed(head: *Head, state: *const wlr.Output.State) void {
    if (!state.committed.adaptive_sync_enabled) return;
    head.commit_refresh = .{};
    if (state.adaptive_sync_enabled and !active(head)) {
        head.vrr.refused = true;
        log.warn("output '{s}': adaptive sync was requested but stays off in this mode", .{head.wlr_output.name});
        return;
    }
    log.debug("output '{s}': adaptive sync {s}", .{ head.wlr_output.name, if (active(head)) "on" else "off" });
}

/// Wakes the output when a delayed change falls due (no frames may come).
fn arm(head: *Head, due_ns: u64) void {
    const timer = head.vrr.timer orelse blk: {
        const source = head.server.wl_server.getEventLoop().addTimer(*Head, onTimer, head) catch return;
        head.vrr.timer = source;
        break :blk source;
    };
    const now = stats.nowNs();
    const delay_ms: i32 = @intCast(@min((due_ns -| now) / std.time.ns_per_ms + 1, std.math.maxInt(i32)));
    timer.timerUpdate(delay_ms) catch {};
}

fn onTimer(head: *Head) c_int {
    head.wlr_output.scheduleFrame();
    return 0;
}

pub fn deinit(head: *Head) void {
    if (head.vrr.timer) |source| source.remove();
    head.vrr.timer = null;
}
