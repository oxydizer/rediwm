//! Tearing on a `Head`: asynchronous page flips for a game window
//! (`game.zig`) that asks for them with the `wp_tearing_control_v1` hint
//! `async`, while `[compositor] allow_tearing` is on. Refused flips fall back
//! to a synchronous flip for that frame; `tearing_policy.zig` decides when a
//! run of refusals pauses attempts.

const std = @import("std");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const Output = @import("../Output.zig");
const Head = @import("../Head.zig");
const game = @import("../output/game.zig");
const tearing_policy = @import("tearing_policy.zig");
const stats = @import("../ipc/stats.zig");
const extra_protocols = @import("../extra_protocols.zig");
const log = std.log.scoped(.output);

pub const State = struct {
    backoff: tearing_policy.Backoff = .{},
    /// The last committed buffer was flipped asynchronously.
    active: bool = false,
    idle: ?*wl.EventSource = null,
};

/// The policy alone: a game window on this output asks to tear and nothing
/// forbids it. Refusals by the driver do not change this (`allowed` does).
pub fn wanted(head: *Head) bool {
    const server = head.server;
    // A torn flip would tear every monitor of a split display, not only the game's.
    if (!server.config.compositor.allow_tearing or server.locker != null or server.polkit_dialog != null or
        server.greeter_mode or head.power_off or !head.wlr_output.enabled or head.isSplit()) return false;
    const top = game.onHead(head) orelse return false;
    return extra_protocols.rediwm_protocols_tearing(server.extra_protocols, top.surface());
}

/// Whether this output tries asynchronous flips now: wanted, and not paused
/// after a run of refusals.
pub fn allowed(head: *Head) bool {
    const backoff = &head.tearing.backoff;
    if (backoff.gaveUp() or !wanted(head)) return false;
    return backoff.paused_until_ns == 0 or !backoff.paused(stats.nowNs());
}

/// Whether the output should draw into buffers it can flip asynchronously
/// (`scene_output_async.c`): a game wants to tear and the driver has not
/// shown that it cannot.
pub fn buffersWanted(head: *Head) bool {
    return !head.tearing.backoff.gaveUp() and wanted(head);
}

/// Whether tearing is paused now, or given up for the session.
pub fn paused(head: *Head) bool {
    const backoff = &head.tearing.backoff;
    return backoff.gaveUp() or (backoff.paused_until_ns != 0 and backoff.paused(stats.nowNs()));
}

/// Whether this frame may flip asynchronously at all. Atomic async flips may
/// change only the primary plane's buffer, so a frame that also changes the
/// mode, colour, image description or hardware cursor would be refused:
/// flip it synchronously without spending a test commit.
pub fn frameCanTear(head: *Head, state: *const wlr.Output.State) bool {
    const c = state.committed;
    if (!c.buffer or c.mode or c.enabled or c.scale or c.transform or c.adaptive_sync_enabled or
        c.render_format or c.color_transform or c.image_description) return false;
    return std.meta.eql(Head.CursorState.of(head.wlr_output), head.committed_cursor);
}

/// The driver refused an asynchronous flip (test or commit).
pub fn refused(head: *Head) void {
    stats.global_stats.tearing_refused_flips +%= 1;
    const pause = head.tearing.backoff.failed(stats.nowNs()) orelse return;
    if (head.tearing.backoff.gaveUp()) {
        log.info("output '{s}': {d} asynchronous page flips refused and none ever taken; tearing disabled on this output until restart", .{
            head.wlr_output.name, tearing_policy.tuning.failures_before_pause,
        });
        return;
    }
    // Once per run: later pauses of the same run are only debug noise.
    if (pause == tearing_policy.tuning.first_pause_ns) {
        log.info("output '{s}': {d} asynchronous page flips refused in a row; tearing paused, retrying with backoff", .{
            head.wlr_output.name, tearing_policy.tuning.failures_before_pause,
        });
    } else {
        log.debug("output '{s}': tearing paused for {d} ms", .{ head.wlr_output.name, pause / std.time.ns_per_ms });
    }
}

/// A frame state was committed.
pub fn committed(head: *Head, state: *const wlr.Output.State) void {
    if (!state.committed.buffer) return;
    head.tearing.active = state.tearing_page_flip;
    if (state.tearing_page_flip) {
        head.tearing.backoff.succeeded();
        stats.global_stats.tearing_async_flips +%= 1;
    }
}

// A client commit can render before the next vblank when the previous flip is
// complete. Coalesce commits at idle, after wlroots has updated scene damage.
pub fn queue(head: *Head) void {
    if (head.tearing.idle != null or !allowed(head)) return;
    head.tearing.idle = head.server.wl_server.getEventLoop().addIdle(*Head, onIdle, head) catch null;
}

fn onIdle(head: *Head) void {
    head.tearing.idle = null;
    if (!allowed(head) or head.wlr_output.frame_pending or head.vblank_armed) return;
    head.runFrame();
}

pub fn deinit(head: *Head) void {
    if (head.tearing.idle) |source| source.remove();
    head.tearing.idle = null;
}
