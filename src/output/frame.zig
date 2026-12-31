//! Output frames: committing, frame scheduling and presentation.

const std = @import("std");
const Output = @import("../Output.zig");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const SceneOutput = @import("../scene_outputs.zig").SceneOutput;
const Taskbar = @import("../Taskbar.zig");
const anim = @import("ui").anim;
const glass = @import("../glass.zig");
const stats = @import("../ipc/stats.zig");
const trace = @import("frame_trace.zig");
const late = @import("late.zig");
const tearing = @import("tearing.zig");
const vrr = @import("vrr.zig");
const hdr = @import("hdr.zig");
const wlr_color_transform_unref = Output.wlr_color_transform_unref;
const log = std.log.scoped(.output);
const CursorState = Output.CursorState;
const syncLayout = Output.syncLayout;
const scaled = Output.scaled;
const timestamp = Output.timestamp;

extern fn rediwm_prompt_output_isolated(output: *wlr.Output) bool;
const isolatedOutput = rediwm_prompt_output_isolated;

// Recheck the frozen roster after backend testing, before consuming the
// one-use submission. A sibling head can invalidate the entire batch.
fn stillIsolated(output: *Output, ids: []const usize) bool {
    var it = output.server.outputs.iterator(.forward);
    var i: usize = 0;
    var found = false;
    while (it.next()) |item| {
        if (i >= ids.len or item.id != ids[i] or !item.isAvailable() or
            !isolatedOutput(item.wlr_output)) return false;
        if (item == output) found = true;
        i += 1;
    }
    return found and i == ids.len;
}

// Private compositor-thread entry, once per head of an already attached
// batch. No production caller. The owner keeps the batch alive across
// synchronous callbacks. Success means commit observed, never presentation.
pub fn submitPrivateEmpty(output: *Output) error{ProtectedOutputRejected}!void {
    return submitEmpty(output, false);
}

// Uses the same headless backend constraints and actual commit listeners.
// No caller-supplied output state, lock substitution or ordinary fallback.
pub fn submitCleanReplacement(output: *Output) error{ProtectedOutputRejected}!void {
    return submitEmpty(output, true);
}

fn submitEmpty(output: *Output, clean: bool) error{ProtectedOutputRejected}!void {
    const server = output.server;
    const fence = &server.prompt_capture;
    const ledger = (if (clean) fence.pendingReplacement() else fence.presentation) orelse
        return error.ProtectedOutputRejected;
    ledger.output_transaction = true;
    if (fence.outputBatch() != ledger) {
        fence.invalidateLease();
        return error.ProtectedOutputRejected;
    }
    errdefer if (fence.presentation == ledger or fence.replacement != null) fence.invalidateLease();
    const raw = output.wlr_output;
    const id = output.id;
    if (server.locker != null or server.greeter_mode or fence.lease != null or
        !output.isAvailable() or raw.frame_pending or output.flip_pending)
        return error.ProtectedOutputRejected;

    var ids: [64]usize = undefined;
    var count: usize = 0;
    var it = server.outputs.iterator(.forward);
    while (it.next()) |item| {
        if (!item.isAvailable() or !isolatedOutput(item.wlr_output) or count == ids.len)
            return error.ProtectedOutputRejected;
        ids[count] = item.id;
        count += 1;
    }
    var state: wlr.Output.State = undefined;
    if (!isolatedOutput(raw) or !ledger.prepareOutput(ids[0..count], id, raw.commit_seq, raw.width, raw.height, &state))
        return error.ProtectedOutputRejected;
    defer state.finish();
    // Never fall back to the ordinary scene, retry or synthesize feedback.
    if (!raw.testState(&state) or fence.outputBatch() != ledger or !stillIsolated(output, ids[0..count]) or
        server.locker != null or fence.lease != null or !output.isAvailable() or
        !ledger.takePrivate(ids[0..count], id, raw.commit_seq, raw.width, raw.height, &state) or
        !raw.commitState(&state) or fence.outputBatch() != ledger or !ledger.observedCommit(id))
        return error.ProtectedOutputRejected;
}

pub fn commitFrameState(output: *Output, state: *wlr.Output.State) bool {
    // This path has no protected scene classification, including retries.
    if (!output.server.prompt_capture.ordinaryAllowed()) return false;
    if (output.server.prompt_capture.presentation != null) output.server.prompt_capture.invalidateLease();
    if (output.color.pending) {
        var copy = state.*;
        // The test borrows the rest of the state and owns only its LUT reference.
        copy.color_transform = null;
        copy.setColorTransform(output.color.transform);
        if (output.wlr_output.testState(&copy)) {
            state.setColorTransform(output.color.transform);
        } else {
            output.color.status = .rejected;
            output.color.pending = false;
            output.color.consecutive_failures = 0;
            if (output.color.external) |control| control.fail();
            if (!output.color.logged_rejected) {
                output.color.logged_rejected = true;
                log.warn("output '{s}' rejected color transform", .{output.wlr_output.name});
            }
        }
        if (copy.color_transform) |transform| {
            wlr_color_transform_unref(transform);
        }
    }

    vrr.apply(output, state);
    const had_transform = state.committed.color_transform;
    state.tearing_page_flip = state.committed.buffer and output.tearingAllowed() and
        (output.timed_vsync_until == 0 or stats.nowNs() >= output.timed_vsync_until) and tearing.frameCanTear(output, state);
    if (state.tearing_page_flip and !output.wlr_output.testState(state)) {
        state.tearing_page_flip = false;
        tearing.refused(output);
    }
    var success = output.server.prompt_capture.commitOrdinary(output.wlr_output, state);
    if (!success and state.tearing_page_flip) {
        state.tearing_page_flip = false;
        tearing.refused(output);
        success = output.server.prompt_capture.commitOrdinary(output.wlr_output, state);
    }
    hdr.committed(output, state, success);
    if (success) {
        tearing.committed(output, state);
        vrr.committed(output, state);
        // A torn flip is not a refresh boundary (fifo-v1 D3).
        if (state.committed.buffer and !state.tearing_page_flip) latched(output, true);
    }
    if (had_transform) {
        if (success) {
            output.color.status = if (output.color.transform != null) .applied else .neutral;
            output.color.pending = false;
            output.color.consecutive_failures = 0;
        } else {
            if (output.color.transform != null) {
                output.color.consecutive_failures +%= 1;
                if (output.color.consecutive_failures >= 3) {
                    output.color.status = .rejected;
                    output.color.pending = false;
                    if (output.color.external) |control| control.fail();
                    if (!output.color.logged_rejected) {
                        output.color.logged_rejected = true;
                        log.warn("output '{s}' rejected color transform after 3 failures", .{output.wlr_output.name});
                    }
                }
            }
        }
    }
    if (!success and state.committed.buffer) {
        if (output.server.scene_outputs.get(output.wlr_output)) |scene_output| scene_output.damageWhole();
    }
    return success;
}

/// Whether this frame would present exactly what is already on screen.
///
/// A client that asks for a frame callback makes wlroots latch
/// `wlr_output.needs_frame`, which otherwise forces a scene build and a page
/// flip every refresh even with no damage. That is the whole cost of an idle
/// desktop with one such client. Anything else that raises `needs_frame`
/// without scene damage is checked here: hardware cursor moves, output
/// capture (which holds an attach-render lock) and gamma changes.
pub fn commitIsRedundant(output: *Output, scene_output: *SceneOutput) bool {
    if (output.vblank_timer == null or output.color.pending or output.vrr.pending != null or
        output.hdr.policy.pending != null) return false;
    const wlr_output = output.wlr_output;
    if (!wlr_output.enabled or wlr_output.attach_render_locks > 0) return false;
    if (scene_output.hasPendingDamage()) return false;
    return std.meta.eql(CursorState.of(wlr_output), output.committed_cursor);
}

pub fn refreshPeriodNs(output: *Output) u64 {
    const mhz: u64 = if (output.wlr_output.refresh > 0) @intCast(output.wlr_output.refresh) else 60_000;
    return 1_000_000_000_000 / mhz;
}

/// Delivers frame callbacks at the next estimated vblank instead of now.
/// Sending them immediately would let a client's next empty commit schedule
/// another frame at once: with no page flip pending nothing would pace it.
pub fn deferFrameDone(output: *Output) void {
    const timer = output.vblank_timer.?;
    const period = refreshPeriodNs(output);
    const now = stats.nowNs();
    const last = output.last_vblank_ns;
    const target = if (last == 0 or last > now) now + period else last + ((now - last) / period + 1) * period;
    const delay_ms: c_int = @intCast(@max(1, std.math.divCeil(u64, target - now, std.time.ns_per_ms) catch 1));
    timer.timerUpdate(delay_ms) catch {
        sendFrameDone(output);
        return;
    };
    output.vblank_armed = true;
    output.vblank_target_ns = target;
    output.vblank_scene_serial = output.server.nodes.serial;
}

/// A client surface committed with frame callbacks waiting (node_surface.c).
/// A commit that changed nothing must not build a frame just to find it
/// redundant: once every commit handler of this dispatch has run, deliver the
/// callbacks at the next vblank unless a frame is coming anyway.
pub fn frameCallbacksWanted(wlr_output: *wlr.Output) callconv(.c) void {
    const output: *Output = @ptrCast(@alignCast(wlr_output.data orelse {
        wlr_output.scheduleFrame();
        return;
    }));
    if (output.vblank_armed or output.callback_idle != null) return;
    output.callback_frame_seq = output.frame_seq;
    output.callback_idle = output.server.wl_server.getEventLoop().addIdle(*Output, callbacksIdle, output) catch {
        wlr_output.scheduleFrame();
        return;
    };
}

fn callbacksIdle(output: *Output) void {
    output.callback_idle = null;
    const wlr_output = output.wlr_output;
    // A frame since the request sent them; a scheduled one or the timer will.
    if (output.frame_seq != output.callback_frame_seq or output.vblank_armed or wlr_output.needs_frame) return;
    const scene_output = output.server.scene_outputs.get(wlr_output) orelse return wlr_output.scheduleFrame();
    // A frame waiter (IPC) counts on client frames reaching the output.
    const waiting = if (output.server.ipc) |ipc| ipc.wait_mgr.waitsForFrame() else false;
    if (wlr_output.frame_pending or waiting or !commitIsRedundant(output, scene_output)) return wlr_output.scheduleFrame();
    stats.global_stats.output_skipped_commits +%= 1;
    deferFrameDone(output);
}

/// The output has latched what it shows for the coming refresh.
fn latched(output: *Output, content_current: bool) void {
    output.latch_seq +%= 1;
    if (output.server.fifo) |fifo| fifo.latched(output.wlr_output, output.latch_seq, content_current);
}

pub fn handleVblank(output: *Output) c_int {
    output.vblank_armed = false;
    output.last_vblank_ns = output.vblank_target_ns;
    // A timed surface can acquire new pixels during a skipped frame's wait.
    // That synthetic refresh only repeated the old picture: the new FIFO
    // barrier must wait for a frame that can actually sample those pixels.
    const scene = output.server.scene_outputs.get(output.wlr_output);
    latched(output, output.server.nodes.serial == output.vblank_scene_serial and
        (scene == null or !scene.?.hasPendingDamage()));
    sendFrameDone(output);
    if (output.frame_wanted) {
        output.frame_wanted = false;
        output.wlr_output.scheduleFrame();
    }
    return 0;
}

pub fn sendFrameDone(output: *Output) void {
    if (output.server.scene_outputs.get(output.wlr_output)) |scene_output| {
        var now = timestamp();
        output.server.sendFrameDone(scene_output, &now);
    }
    var preview_time = timestamp();
    output.server.switcher.frameDone(output, &preview_time);
    @import("../taskbar/preview.zig").frameDone(output, &preview_time);
    if (output.start_menu) |menu| menu.previews.frameDone(&preview_time);
}

pub fn handleFrame(listener: *wl.Listener(*wlr.Output), _: *wlr.Output) void {
    const output: *Output = @fieldParentPtr("frame", listener);
    if (!output.server.prompt_capture.ordinaryAllowed()) return;
    // A deferred frame is on its way; this event is damage asking for it.
    // (Not traced: the frame's event is the one that deferred it.)
    if (output.late_armed or output.frame_retry.paused(output)) return;
    trace.frameEvent(output.wlr_output);
    // Only the vblank timer paces frames after a skipped commit.
    if (output.vblank_armed) {
        output.frame_wanted = true;
        return;
    }
    if (output.flip_pending) {
        output.flip_pending = false;
        output.last_vblank_ns = stats.nowNs();
    }
    if (late.tryDefer(output)) return;
    runFrame(output);
}

pub fn runFrame(output: *Output) void {
    if (!output.server.prompt_capture.ordinaryAllowed()) return;
    const frame_started = stats.nowNs();
    const late_plan = late.takePlan(output);
    // Tearing and late rendering can enter here without a frame event.
    if (output.frame_retry.paused(output)) return;
    if (output.server.output_renderer.deferIfBusy(output.wlr_output)) return;
    if (output.server.commit_timing) |timing| timing.beforeFrame(output, frame_started);
    // Stage timing costs a clock read per boundary (and two per animation
    // sample); only pay it while someone is reading the stats.
    const observing = output.server.observingStats(frame_started);
    anim.beginFrame(output.animation_budget.coarse, if (observing) stats.nowNs else null, @intCast(frame_started / std.time.ns_per_ms));
    defer {
        const sampling_ns = anim.endFrame();
        if (observing) stats.global_stats.anim_cpu.record(sampling_ns);
        const elapsed = stats.nowNs() -% frame_started;
        stats.global_stats.cpu_frame.record(elapsed);
        output.animation_budget.record(elapsed, output.wlr_output.refresh);
    }
    output.server.expireGpuTimer();
    if (output.server.gpu_timer) |timer| timer.collect(&output.server.gpu_recent);

    output.server.screenshot_selector.flush(output);
    if (output.server.text_input) |relay| @import("../input/shell_text_input.zig").sync(relay);
    const now_ms = Taskbar.nowMs();
    // Shell windows apply sizes synchronously. Flush before painting their
    // content so the body and chrome reach this frame at the same size.
    output.server.input.flushResizeConfigure(output);
    anim.observeBegin();
    const switcher_animating = output.server.switcher.tick(output, now_ms);
    const dock_animating = output.dock.tick(output, now_ms);
    const taskbar_started = if (observing) stats.nowNs() else 0;
    var bar_animating = false;
    if (output.taskbar) |bar| {
        const target = if (late_plan) |plan| plan.vblank_ns else null;
        bar_animating = bar.tick(frame_started, target);
    }
    if (observing) stats.global_stats.taskbar_cpu.record(stats.nowNs() -% taskbar_started);
    const chrome_started = if (observing) stats.nowNs() else 0;
    const edge_panning = output.server.world.edge_pan.tick(output, now_ms);
    const chrome_animating = output.server.world.tickHover(now_ms);
    if (observing) stats.global_stats.chrome_cpu.record(stats.nowNs() -% chrome_started);
    const panels_started = if (observing) stats.nowNs() else 0;

    var sm_animating = false;
    if (output.start_menu) |start_menu| {
        sm_animating = start_menu.tick(now_ms);
        if (start_menu.finishedClosing(now_ms)) {
            start_menu.destroy();
            output.start_menu = null;
            if (output.server.ipc) |ipc| ipc.wait_mgr.checkAll();
        }
    }

    var pm_animating = false;
    if (output.power_menu) |power_menu| {
        pm_animating = power_menu.tick(now_ms);
        if (power_menu.finishedClosing(now_ms)) {
            power_menu.destroy();
            output.power_menu = null;
            if (output.server.ipc) |ipc| ipc.wait_mgr.checkAll();
        }
    }

    output.server.input.window_menu.paintHover(output);
    output.server.input.window_grid.paintHover(output);
    var taskbar_popup_animating = false;
    if (output.wifi_popup) |popup| taskbar_popup_animating = popup.tick(now_ms);
    if (output.volume_popup) |popup| taskbar_popup_animating = popup.tick(now_ms) or taskbar_popup_animating;
    if (output.battery_popup) |popup| taskbar_popup_animating = popup.tick(now_ms) or taskbar_popup_animating;
    // Retire notification lifetimes before painting the center's dependent
    // hit table. In particular, a quiet expiry must not leave the old action
    // painted for one more frame after the history record closes.
    var notif_animating = false;
    if (output.server.notifications) |mgr| {
        notif_animating = mgr.tick(output, now_ms);
    }
    if (output.transfers_popup) |popup| taskbar_popup_animating = popup.tick(now_ms) or taskbar_popup_animating;
    if (output.calendar) |calendar| taskbar_popup_animating = calendar.tick(now_ms) or taskbar_popup_animating;
    if (@import("../taskbar/preview.zig").tick(output, now_ms)) taskbar_popup_animating = true;
    if (@import("../effects/laser_scene.zig").tick(output, now_ms)) taskbar_popup_animating = true;

    // The candidate window follows the caret the panels above just painted.
    if (output.server.text_input) |relay| if (relay.active) |active| {
        if (active == .shell) relay.updatePopups();
    };

    const desktop_animating = if (output.server.desktop) |desktop| desktop.frame(output) else false;
    const tray_animating = if (output.server.tray) |tray| tray.tickMenu(output.wlr_output, now_ms) else false;

    if (observing) stats.global_stats.panels_cpu.record(stats.nowNs() -% panels_started);
    if (anim.observeLongestMs() > 0) {
        const longest: u64 = @intCast(anim.observeLongestMs());
        if (longest > stats.global_stats.anim_longest_ms) stats.global_stats.anim_longest_ms = longest;
    }
    const scene_output = output.server.scene_outputs.get(output.wlr_output) orelse {
        // Safer than `.?`: a missing scene output is a setup failure, not a
        // reason to abort the compositor on every refresh.
        log.err("handleFrame: no scene output for {s}", .{output.wlr_output.name});
        return;
    };
    const reveal_animating = output.server.reveal.tick(output, now_ms);
    const panorama = output.server.world.panorama.tick(output, now_ms);
    const cube_animating = @import("../effects/desktop_cube.zig").tick(output, now_ms);
    const ribbons_animating = if (output.server.window_ribbons) |ribbons| ribbons.tick(output, now_ms) else false;
    const minimize_animating = @import("../effects/window_minimize.zig").tick(output, now_ms);
    const projection_started = if (observing) stats.nowNs() else 0;
    output.server.world.keepWindowsReachable();
    const osd_animating = output.osd.tick(output, now_ms);
    const grid_animating = output.canvas_grid.tick(output, now_ms);
    const wallpaper = @import("wallpaper.zig");
    wallpaper.tickFog(output, scene_output, now_ms);
    const water_animating = wallpaper.tickWater(output, scene_output, now_ms);
    output.server.world.syncPresentation();
    if (panorama.refresh_pointer) output.server.input.refreshPointer();
    if (observing) stats.global_stats.projection_cpu.record(stats.nowNs() -% projection_started);
    output.server.world.flushCameraEvent();
    const mini_map_animating = output.server.world.mini_map.tick(output, now_ms);
    const indicator_animating = output.strip_indicator.tick(output, now_ms);
    // GPU timestamps enclose the scene submission, glass included (the output
    // pass blurs it). Polling happens later; no glFinish or synchronous reads.
    const gpu_active = if (output.server.gpu_timer) |timer| timer.begin() else false;
    const lock_animating = output.lock_view.sync(output);
    const polkit_animating = if (output.server.polkit_dialog) |dialog|
        dialog.output == output.wlr_output and dialog.frame(now_ms)
    else
        false;
    glass.Engine.hold(output.server.glass_engine, output.server.input.heldGlass());
    scene_output.holdGlass(output.server.world.holdingGlass(output));
    var captured = false;
    if (output.server.screenshot_mgr) |screenshot_mgr| {
        captured = screenshot_mgr.handleOutputFrame(output);
    }
    var timing = trace.Frame{ .start = frame_started, .active = trace.enabled or late.enabled(output), .plan = late_plan };
    defer timing.finish(output.wlr_output);
    const deferred = !captured and presentScene(output, scene_output, &timing);
    if (deferred) {
        deferFrameDone(output);
    } else if (late_plan == null) {
        var preview_time = timestamp();
        output.server.switcher.frameDone(output, &preview_time);
        @import("../taskbar/preview.zig").frameDone(output, &preview_time);
        if (output.start_menu) |menu| menu.previews.frameDone(&preview_time);
    }
    if (gpu_active) output.server.gpu_timer.?.end();
    wallpaper.armFog(output, scene_output, now_ms);
    output.frame_seq +%= 1;
    if (output.server.ipc) |ipc| {
        ipc.wait_mgr.onOutputFrame(output);
        ipc.wait_mgr.checkAll();
    }

    // Keep repainting every refresh interval until the last hover/press/FLIP
    // animation settles; otherwise chrome and the bar only redraw when a
    // client does.
    const keep_going = cube_animating or water_animating or grid_animating or edge_panning or minimize_animating or ribbons_animating or mini_map_animating or indicator_animating or switcher_animating or osd_animating or dock_animating or bar_animating or chrome_animating or sm_animating or pm_animating or taskbar_popup_animating or notif_animating or desktop_animating or tray_animating or lock_animating or polkit_animating or reveal_animating or panorama.active;
    output.late_animating = keep_going;
    // A pinned clock is advanced explicitly by IPC, which schedules its own
    // frame. Global window/taskbar springs must not spin between those steps.
    if (keep_going and !anim.clockOverridden()) {
        output.wlr_output.scheduleFrame();
        // Count the re-arm itself rather than `observeActive()`. Gating on the
        // latter meant a keep-awake that never reached `sampleChanged` — a
        // `settled()`-only check, or a caret blink — pumped this output at full
        // refresh while the counter read a reassuring zero.
        stats.global_stats.anim_frames_scheduled +%= 1;
        if (!anim.observeChanged()) stats.global_stats.anim_wasted_wakeups +%= 1;
    }
}

/// Returns true when the vblank timer must deliver callbacks for a skipped frame.
fn presentScene(output: *Output, scene_output: *SceneOutput, timing: *trace.Frame) bool {
    var deferred = false;
    const started = stats.nowNs();
    var state = wlr.Output.State.init();
    defer state.finish();
    const vrr_change = vrr.prepare(output);
    // Before the build: a switch of the HDR signal changes the render
    // format, and the frame is encoded for it.
    const hdr_change = hdr.prepare(output, &state);
    var should_commit = scene_output.needsFrame() or output.color.pending or vrr_change or hdr_change;
    if (should_commit and commitIsRedundant(output, scene_output)) {
        // `needs_frame` is a latch only a commit clears; while set,
        // later cursor moves or capture requests could not schedule.
        output.wlr_output.needs_frame = false;
        should_commit = false;
        deferred = true;
        stats.global_stats.output_skipped_commits +%= 1;
    }
    var committed = true;
    if (should_commit) {
        if (output.server.capture_mgr) |capture_mgr| capture_mgr.guardScreencopy(output.wlr_output);
        scene_output.setTearingBuffers(tearing.buffersWanted(output));
        const built_ok = output.server.buildOutputState(scene_output, &state);
        timing.markBuilt();
        if (built_ok) {
            const first = output.startup_commit_seq == null and @import("../startup.zig").marks.first_visible_ns == 0;
            if (first) {
                output.startup_commit_seq = output.wlr_output.commit_seq +% 1;
                output.startup_presented = false;
            }
            if (output.server.greeter_mode and output.lock_view.content_ready and output.greeter_unveiled)
                output.greeter_commit_seq = output.wlr_output.commit_seq +% 1;
            output.startup_committing = true;
            committed = output.commitFrameState(&state);
            output.startup_committing = false;
            timing.markCommitted(if (committed) output.wlr_output.commit_seq else null);
            if (!committed) {
                if (first) output.startup_commit_seq = null;
                output.greeter_commit_seq = null;
            }
        } else {
            if (hdr.signal(output) and !output.server.output_renderer.deferIfBusy(output.wlr_output)) hdr.buildFailed(output);
            committed = false;
        }
        if (committed) {
            output.committed_cursor = CursorState.of(output.wlr_output);
            output.flip_pending = true;
            if (timing.commit_seq) |seq| late.noteCommitted(output, seq, timing.start, timing.built, timing.done, timing.plan);
            if (output.lock_commit_pending) {
                output.lock_commit_pending = false;
                if (output.server.locker) |lock| lock.outputCovered();
            }
        }
    }
    @import("../session/greeter_leave.zig").framed(output, should_commit, committed);
    const commit_duration = stats.nowNs() -% started;
    stats.global_stats.scene_commit_cpu.record(commit_duration);
    if (!committed) {
        output.frame_retry.failed(output);
        stats.recordFailedCommit();
    } else if (should_commit) {
        if (output.frame_retry.delay_ms != 0) output.frame_retry.reset();
        stats.recordPresentedFrame(commit_duration, output.wlr_output.refresh);
        @import("../startup.zig").notePresented(@intCast(output.server.outputs.length()), output.server.maxOutputScale());
        if (!output.server.session_startup.presented and !output.server.usesVulkan())
            output.server.session_startup.onPresented();
        // Headless backends can acknowledge synchronously inside commit.
        if (output.startup_presented) output.startupVisible();
    }
    // A deferred frame's callbacks went out when it was deferred.
    if (!deferred and timing.plan == null) {
        var now = timestamp();
        output.server.sendFrameDone(scene_output, &now);
    }
    return deferred;
}

/// Apply a validated display mode, then update every output's placement and
/// shell geometry. This is a modeset, not a scene-built frame commit.
pub fn setDisplayMode(output: *Output, mode: @import("../output_modes.zig").Choice) bool {
    var state = wlr.Output.State.init();
    defer state.finish();
    output.server.prompt_capture.invalidateLease();
    mode.setState(&state);
    if (!output.wlr_output.testState(&state) or !output.server.prompt_capture.commitOrdinary(output.wlr_output, &state)) return false;
    output.frame_retry.reset();
    late.reset(output);
    syncLayout(output.server);
    @import("gamma.zig").refresh(output);
    if (output.server.idle) |idle| idle.recheckInhibitors();
    output.wlr_output.scheduleFrame();
    return true;
}

pub fn handleRequestState(
    listener: *wl.Listener(*wlr.Output.event.RequestState),
    event: *wlr.Output.event.RequestState,
) void {
    const output: *Output = @fieldParentPtr("request_state", listener);
    output.server.prompt_capture.invalidateLease();
    if (!output.server.prompt_capture.ordinaryAllowed()) return;

    var state = wlr.Output.State.init();
    defer state.finish();
    if (!state.copy(event.state)) {
        log.err("handleRequestState: could not copy state for {s}", .{output.wlr_output.name});
        return;
    }
    // Only the nested Wayland backend asks for a host-window logical size.
    // DRM modes are always device pixels and must never be multiplied.
    if (output.wlr_output.isWl() and state.committed.mode and state.mode_type == .custom) {
        state.setCustomMode(
            scaled(state.custom_mode.width, output.wlr_output.scale),
            scaled(state.custom_mode.height, output.wlr_output.scale),
            state.custom_mode.refresh,
        );
    }
    if (!output.server.prompt_capture.commitOrdinary(output.wlr_output, &state)) {
        log.err("handleRequestState: commitState failed for {s}", .{output.wlr_output.name});
        return;
    }
    output.frame_retry.reset();
    late.reset(output);
    output.applyConfig();
    syncLayout(output.server);
    @import("gamma.zig").refresh(output);
    if (output.server.idle) |idle| idle.recheckInhibitors();
}

// Walk the active Classic roster only while a verified submission is
// outstanding. IDs are stable for the lifetime of each live Output.
fn promptFeedback(output: *Output, seq: u32, event: @import("../capture/prompt_fence.zig").Presentation.Event) void {
    const fence = &output.server.prompt_capture;
    const batch = fence.outputBatch() orelse return fence.invalidateLease();
    if (batch.output_transaction and !isolatedOutput(output.wlr_output)) return fence.invalidateLease();
    var ids: [64]usize = undefined;
    var count: usize = 0;
    var it = output.server.outputs.iterator(.forward);
    while (it.next()) |item| {
        if (batch.output_transaction and (!item.isAvailable() or !isolatedOutput(item.wlr_output)))
            return fence.invalidateLease();
        if (!item.isAvailable()) continue;
        if (count == ids.len) return fence.invalidateLease();
        ids[count] = item.id;
        count += 1;
    }
    // Clean feedback stays on this real output callback path. It cannot
    // flow through the protected-receipt adapter used by the fixture.
    if (fence.replacement != null) {
        if (output.server.locker != null or output.server.greeter_mode or
            !batch.observe(ids[0..count], .{ .id = output.id, .commit = seq }, event))
            fence.invalidateLease();
        return;
    }
    fence.observePresentation(ids[0..count], .{ .id = output.id, .commit = seq }, event);
}

pub fn handlePromptCommit(listener: *wl.Listener(*wlr.Output.event.Commit), event: *wlr.Output.event.Commit) void {
    const output: *Output = @fieldParentPtr("prompt_commit", listener);
    // Backend state changes can bypass logical disable and idle blanking.
    // Lock identity exists independently of any pending prompt ledger.
    if (!event.output.enabled or event.state.committed.mode) output.invalidateLockRoster();
    const fence = &output.server.prompt_capture;
    if (fence.presentation == null and fence.replacement == null) return;
    const state = event.state;
    var fields = state.committed;
    if (event.output != output.wlr_output or !fields.buffer or state.tearing_page_flip)
        return fence.invalidateLease();
    // Only a dedicated GPU producer may claim the paired timeline fields.
    // The ledger checks both object identities and points. The headless
    // admission guard in promptFeedback remains unchanged.
    const synced = fields.wait_timeline and fields.signal_timeline;
    if (synced) {
        fields.wait_timeline = false;
        fields.signal_timeline = false;
    }
    fields.buffer = false;
    fields.damage = false;
    if (@as(u32, @bitCast(fields)) != 0) return fence.invalidateLease();
    const buffer = state.buffer orelse return fence.invalidateLease();
    if (buffer.width != event.output.width or buffer.height != event.output.height or
        state.buffer_src_box.width != 0 or state.buffer_src_box.height != 0 or
        state.buffer_dst_box.width != 0 or state.buffer_dst_box.height != 0)
        return fence.invalidateLease();
    if (synced) {
        promptFeedback(output, event.output.commit_seq, .{ .gpu_commit = .{ .output = event.output, .state = state } });
    } else {
        promptFeedback(output, event.output.commit_seq, .{ .commit = buffer });
    }
}

pub fn handlePresent(listener: *wl.Listener(*wlr.Output.event.Present), event: *wlr.Output.event.Present) void {
    const output: *Output = @fieldParentPtr("present", listener);
    const fence = &output.server.prompt_capture;
    if (fence.presentation != null or fence.replacement != null) {
        if (event.output != output.wlr_output or event.commit_seq != event.output.commit_seq) {
            fence.invalidateLease();
        } else {
            promptFeedback(output, event.commit_seq, .{ .present = event.presented });
        }
    }
    trace.presented(event);
    if (vrr.active(output)) output.commit_refresh = .{} else output.commit_refresh.presented(event);
    late.notePresent(output, event);
    if (event.presented) @import("../session/greeter_leave.zig").presented(output, event.commit_seq);
    if (event.presented and output.greeter_commit_seq == event.commit_seq) {
        output.greeter_presented = true;
        @import("../session/greeter_ready.zig").check(output.server);
    }
    if (@import("../startup.zig").marks.first_visible_ns != 0 or !event.presented) return;
    // Feedback may arrive several frames late. Ignore the initial empty
    // modeset, but accept any presented frame from the first scene onward.
    const first = output.startup_commit_seq orelse return;
    if (@as(i32, @bitCast(event.commit_seq -% first)) < 0) return;
    output.startup_presented = true;
    if (!output.startup_committing) output.startupVisible();
}

pub fn startupVisible(output: *Output) void {
    if (@import("../startup.zig").marks.first_visible_ns != 0) return;
    @import("../startup.zig").noteVisible();
    output.server.session_startup.onPresented();
    output.server.startup_tasks.onVisible();
    output.server.reveal.onVisible();
    @import("../session/dm_handoff.zig").ready();
}
