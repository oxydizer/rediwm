//! A display's frames: committing, frame scheduling and presentation. The
//! monitors it shows advance their own parts through `output/frame.zig`.

const std = @import("std");
const Output = @import("../Output.zig");
const Head = @import("../Head.zig");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const Taskbar = @import("../Taskbar.zig");
const anim = @import("ui").anim;
const glass = @import("../glass.zig");
const stats = @import("../ipc/stats.zig");
const trace = @import("frame_trace.zig");
const late = @import("late.zig");
const tearing = @import("tearing.zig");
const vrr = @import("vrr.zig");
const hdr = @import("hdr.zig");
const wlr_color_transform_unref = Head.wlr_color_transform_unref;
const log = std.log.scoped(.output);
const CursorState = Head.CursorState;
const syncLayout = Output.syncLayout;
const scaled = Output.scaled;
const timestamp = Output.timestamp;

pub fn commitFrameState(head: *Head, state: *wlr.Output.State) bool {
    if (head.color.pending) {
        var copy = state.*;
        // The test borrows the rest of the state and owns only its LUT reference.
        copy.color_transform = null;
        copy.setColorTransform(head.color.transform);
        if (head.wlr_output.testState(&copy)) {
            state.setColorTransform(head.color.transform);
        } else {
            head.color.status = .rejected;
            head.color.pending = false;
            head.color.consecutive_failures = 0;
            if (head.color.external) |control| control.fail();
            if (!head.color.logged_rejected) {
                head.color.logged_rejected = true;
                log.warn("output '{s}' rejected color transform", .{head.wlr_output.name});
            }
        }
        if (copy.color_transform) |tr| {
            wlr_color_transform_unref(tr);
        }
    }

    vrr.apply(head, state);
    const had_transform = state.committed.color_transform;
    state.tearing_page_flip = state.committed.buffer and head.tearingAllowed() and
        (head.timed_vsync_until == 0 or stats.nowNs() >= head.timed_vsync_until) and tearing.frameCanTear(head, state);
    if (state.tearing_page_flip and !head.wlr_output.testState(state)) {
        state.tearing_page_flip = false;
        tearing.refused(head);
    }
    if (state.committed.buffer) {
        if (head.server.capture_mgr) |cm| {
            cm.guardScreencopy(head.wlr_output);
            var views = head.outputs.iterator(.forward);
            while (views.next()) |output| if (output.isProxy()) cm.guardScreencopy(output.wlr_output);
        }
    }
    var success = head.wlr_output.commitState(state);
    if (!success and state.tearing_page_flip) {
        state.tearing_page_flip = false;
        tearing.refused(head);
        success = head.wlr_output.commitState(state);
    }
    hdr.committed(head, state, success);
    if (success) {
        tearing.committed(head, state);
        vrr.committed(head, state);
        // A torn flip is not a refresh boundary (fifo-v1 D3).
        if (state.committed.buffer and !state.tearing_page_flip) latched(head, true);
    }
    if (had_transform) {
        if (success) {
            head.color.status = if (head.color.transform != null) .applied else .neutral;
            head.color.pending = false;
            head.color.consecutive_failures = 0;
        } else {
            if (head.color.transform != null) {
                head.color.consecutive_failures +%= 1;
                if (head.color.consecutive_failures >= 3) {
                    head.color.status = .rejected;
                    head.color.pending = false;
                    if (head.color.external) |control| control.fail();
                    if (!head.color.logged_rejected) {
                        head.color.logged_rejected = true;
                        log.warn("output '{s}' rejected color transform after 3 failures", .{head.wlr_output.name});
                    }
                }
            }
        }
    }
    if (!success and state.committed.buffer) {
        head.scene_target.damageWhole();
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
pub fn commitIsRedundant(head: *Head) bool {
    if (head.vblank_timer == null or head.color.pending or head.vrr.pending != null or
        head.hdr.policy.pending != null) return false;
    const wlr_output = head.wlr_output;
    if (!wlr_output.enabled or wlr_output.attach_render_locks > 0) return false;
    // A capture of one monitor of a split display reads this frame too.
    var outputs = head.outputs.iterator(.forward);
    while (outputs.next()) |output| if (output.isProxy() and output.wlr_output.attach_render_locks > 0) return false;
    if (head.scene_target.hasPendingDamage()) return false;
    return std.meta.eql(CursorState.of(wlr_output), head.committed_cursor);
}

pub fn refreshPeriodNs(head: *Head) u64 {
    const mhz: u64 = if (head.wlr_output.refresh > 0) @intCast(head.wlr_output.refresh) else 60_000;
    return 1_000_000_000_000 / mhz;
}

/// Delivers frame callbacks at the next estimated vblank instead of now.
/// Sending them immediately would let a client's next empty commit schedule
/// another frame at once: with no page flip pending nothing would pace it.
pub fn deferFrameDone(head: *Head) void {
    const timer = head.vblank_timer.?;
    const period = refreshPeriodNs(head);
    const now = stats.nowNs();
    const last = head.last_vblank_ns;
    const target = if (last == 0 or last > now) now + period else last + ((now - last) / period + 1) * period;
    const delay_ms: c_int = @intCast(@max(1, std.math.divCeil(u64, target - now, std.time.ns_per_ms) catch 1));
    timer.timerUpdate(delay_ms) catch {
        sendFrameDone(head);
        return;
    };
    head.vblank_armed = true;
    head.vblank_target_ns = target;
    head.vblank_scene_serial = head.server.nodes.serial;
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
    const head = output.head;
    if (head.vblank_armed or head.callback_idle != null) return;
    head.callback_frame_seq = head.frame_seq;
    head.callback_idle = head.server.wl_server.getEventLoop().addIdle(*Head, callbacksIdle, head) catch {
        wlr_output.scheduleFrame();
        return;
    };
}

fn callbacksIdle(head: *Head) void {
    head.callback_idle = null;
    const wlr_output = head.wlr_output;
    // A frame since the request sent them; a scheduled one or the timer will.
    if (head.frame_seq != head.callback_frame_seq or head.vblank_armed or wlr_output.needs_frame) return;
    // A frame waiter (IPC) counts on client frames reaching the output.
    const waiting = if (head.server.ipc) |ipc| ipc.wait_mgr.waitsForFrame() else false;
    if (wlr_output.frame_pending or waiting or !commitIsRedundant(head)) return wlr_output.scheduleFrame();
    stats.global_stats.output_skipped_commits +%= 1;
    deferFrameDone(head);
}

/// The output has latched what it shows for the coming refresh.
fn latched(head: *Head, content_current: bool) void {
    head.latch_seq +%= 1;
    if (head.server.fifo) |fifo| fifo.latched(head.wlr_output, head.latch_seq, content_current);
}

pub fn handleVblank(head: *Head) c_int {
    head.vblank_armed = false;
    head.last_vblank_ns = head.vblank_target_ns;
    // A timed surface can acquire new pixels during a skipped frame's wait.
    // That synthetic refresh only repeated the old picture: the new FIFO
    // barrier must wait for a frame that can actually sample those pixels.
    latched(head, head.server.nodes.serial == head.vblank_scene_serial and !head.scene_target.hasPendingDamage());
    sendFrameDone(head);
    if (head.frame_wanted) {
        head.frame_wanted = false;
        head.wlr_output.scheduleFrame();
    }
    return 0;
}

pub fn sendFrameDone(head: *Head) void {
    sendViewsFrameDone(head);
    var preview_time = timestamp();
    var outputs = head.outputs.iterator(.forward);
    while (outputs.next()) |output| {
        head.server.switcher.frameDone(output, &preview_time);
        @import("../taskbar/preview.zig").frameDone(output, &preview_time);
    }
}

/// Frame callbacks for the surfaces each monitor of the display shows.
fn sendViewsFrameDone(head: *Head) void {
    var now = timestamp();
    var outputs = head.outputs.iterator(.forward);
    while (outputs.next()) |output| {
        if (head.server.scene_outputs.get(output.wlr_output)) |scene_output| head.server.sendFrameDone(scene_output, &now);
    }
}

pub fn handleFrame(listener: *wl.Listener(*wlr.Output), _: *wlr.Output) void {
    const head: *Head = @fieldParentPtr("frame", listener);
    // A deferred frame is on its way; this event is damage asking for it.
    // (Not traced: the frame's event is the one that deferred it.)
    if (head.late_armed) return;
    trace.frameEvent(head.wlr_output);
    // Only the vblank timer paces frames after a skipped commit.
    if (head.vblank_armed) {
        head.frame_wanted = true;
        return;
    }
    if (head.flip_pending) {
        head.flip_pending = false;
        head.last_vblank_ns = stats.nowNs();
    }
    if (late.tryDefer(head)) return;
    runFrame(head);
}

pub fn runFrame(head: *Head) void {
    const server = head.server;
    const frame_started = stats.nowNs();
    if (server.commit_timing) |timing| timing.beforeFrame(head, frame_started);
    const late_plan = late.takePlan(head);
    // Stage timing costs a clock read per boundary (and two per animation
    // sample); only pay it while someone is reading the stats.
    const observing = server.observingStats(frame_started);
    anim.beginFrame(head.animation_budget.coarse, if (observing) stats.nowNs else null, @intCast(frame_started / std.time.ns_per_ms));
    defer {
        const sampling_ns = anim.endFrame();
        if (observing) stats.global_stats.anim_cpu.record(sampling_ns);
        const elapsed = stats.nowNs() -% frame_started;
        stats.global_stats.cpu_frame.record(elapsed);
        head.animation_budget.record(elapsed, head.wlr_output.refresh);
    }
    server.expireGpuTimer();
    if (server.gpu_timer) |timer| timer.collect(&server.gpu_recent);

    var outputs = head.outputs.iterator(.forward);
    while (outputs.next()) |output| output.flushFrame();
    const now_ms = Taskbar.nowMs();
    anim.observeBegin();
    var animating = false;
    outputs = head.outputs.iterator(.forward);
    while (outputs.next()) |output| animating = output.tickBar(now_ms, observing) or animating;
    const chrome_started = if (observing) stats.nowNs() else 0;
    animating = server.world.tickHover(now_ms) or animating;
    if (observing) stats.global_stats.chrome_cpu.record(stats.nowNs() -% chrome_started);
    const panels_started = if (observing) stats.nowNs() else 0;
    outputs = head.outputs.iterator(.forward);
    while (outputs.next()) |output| animating = output.tickPanels(now_ms) or animating;

    if (observing) stats.global_stats.panels_cpu.record(stats.nowNs() -% panels_started);
    if (anim.observeLongestMs() > 0) {
        const longest: u64 = @intCast(anim.observeLongestMs());
        if (longest > stats.global_stats.anim_longest_ms) stats.global_stats.anim_longest_ms = longest;
    }
    outputs = head.outputs.iterator(.forward);
    var refresh_pointer = false;
    while (outputs.next()) |output| {
        const panorama = server.world.panorama.tick(output, now_ms);
        refresh_pointer = refresh_pointer or panorama.refresh_pointer;
        animating = output.tickEffects(now_ms) or panorama.active or animating;
    }
    const projection_started = if (observing) stats.nowNs() else 0;
    server.world.keepWindowsReachable();
    outputs = head.outputs.iterator(.forward);
    while (outputs.next()) |output| {
        animating = output.osd.tick(output, now_ms) or animating;
        animating = output.canvas_grid.tick(output, now_ms) or animating;
        if (server.scene_outputs.get(output.wlr_output)) |view| @import("../output/wallpaper.zig").tickFog(output, view, now_ms);
    }
    server.world.syncPresentation();
    if (refresh_pointer) server.input.refreshPointer();
    if (observing) stats.global_stats.projection_cpu.record(stats.nowNs() -% projection_started);
    server.world.flushCameraEvent();
    outputs = head.outputs.iterator(.forward);
    while (outputs.next()) |output| animating = output.tickOverlays(now_ms) or animating;
    // GPU timestamps enclose the scene submission, glass included (the output
    // pass blurs it). Polling happens later; no glFinish or synchronous reads.
    const gpu_active = if (server.gpu_timer) |timer| timer.begin() else false;
    outputs = head.outputs.iterator(.forward);
    while (outputs.next()) |output| animating = output.syncLock(now_ms) or animating;
    glass.Engine.hold(server.glass_engine, server.input.heldGlass());
    outputs = head.outputs.iterator(.forward);
    while (outputs.next()) |output| {
        if (server.scene_outputs.get(output.wlr_output)) |view| view.holdGlass(server.world.holdingGlass(output));
    }
    var captured = false;
    if (server.screenshot_mgr) |sm| {
        outputs = head.outputs.iterator(.forward);
        while (outputs.next()) |output| if (!captured) {
            captured = sm.handleOutputFrame(output);
        };
    }
    var deferred = false;
    var timing = trace.Frame{ .start = frame_started, .active = trace.enabled or late.enabled(head), .plan = late_plan };
    defer timing.finish(head.wlr_output);
    if (!captured) {
        const started = stats.nowNs();
        var state = wlr.Output.State.init();
        defer state.finish();
        const vrr_change = vrr.prepare(head);
        // Before the build: a switch of the HDR signal changes the render
        // format, and the frame is encoded for it.
        const hdr_change = hdr.prepare(head, &state);
        var should_commit = head.scene_target.needsFrame() or head.color.pending or vrr_change or hdr_change;
        if (should_commit and commitIsRedundant(head)) {
            // `needs_frame` is a latch only a commit clears; while set,
            // later cursor moves or capture requests could not schedule.
            head.wlr_output.needs_frame = false;
            should_commit = false;
            deferred = true;
            stats.global_stats.output_skipped_commits +%= 1;
        }
        var committed = true;
        if (should_commit) {
            outputs = head.outputs.iterator(.forward);
            while (outputs.next()) |output| if (output.isProxy()) @import("../virtual_output.zig").followCursorLock(output.wlr_output);
            head.scene_target.setTearingBuffers(tearing.buffersWanted(head));
            const built_ok = server.buildOutputState(head.scene_target, &state);
            timing.markBuilt();
            if (built_ok) {
                if (@import("../startup.zig").marks.first_visible_ns == 0) {
                    head.startup_commit_seq = head.wlr_output.commit_seq +% 1;
                    head.startup_presented = false;
                }
                if (server.greeter_mode and greeterContentReady(head) and head.greeter_unveiled)
                    head.greeter_commit_seq = head.wlr_output.commit_seq +% 1;
                head.startup_committing = true;
                committed = head.commitFrameState(&state);
                head.startup_committing = false;
                timing.markCommitted(if (committed) head.wlr_output.commit_seq else null);
                if (!committed) {
                    head.startup_commit_seq = null;
                    head.greeter_commit_seq = null;
                }
            } else {
                if (hdr.signal(head)) hdr.buildFailed(head);
                committed = false;
            }
            if (committed) {
                head.committed_cursor = CursorState.of(head.wlr_output);
                head.flip_pending = true;
                if (timing.commit_seq) |seq| late.noteCommitted(head, seq, frame_started, timing.built, timing.done, late_plan);
                if (head.lock_commit_pending) {
                    head.lock_commit_pending = false;
                    if (server.locker) |lock| lock.outputCovered();
                }
            }
        }
        const commit_duration = stats.nowNs() -% started;
        stats.global_stats.scene_commit_cpu.record(commit_duration);
        if (!committed) {
            log.err("handleFrame: scene commit failed for {s}", .{head.wlr_output.name});
            stats.recordFailedCommit();
        } else if (should_commit) {
            stats.recordPresentedFrame(commit_duration, head.wlr_output.refresh);
            @import("../startup.zig").notePresented(@intCast(server.outputs.length()), server.maxOutputScale());
            server.session_startup.onPresented();
            // Headless backends can acknowledge synchronously inside commit.
            if (head.startup_presented) head.startupVisible();
        }
        // A deferred frame's callbacks went out when it was deferred.
        if (!deferred and late_plan == null) sendViewsFrameDone(head);
    }
    if (deferred) {
        deferFrameDone(head);
    } else if (late_plan == null) {
        var preview_time = timestamp();
        outputs = head.outputs.iterator(.forward);
        while (outputs.next()) |output| {
            server.switcher.frameDone(output, &preview_time);
            @import("../taskbar/preview.zig").frameDone(output, &preview_time);
        }
    }
    if (gpu_active) server.gpu_timer.?.end();
    outputs = head.outputs.iterator(.forward);
    while (outputs.next()) |output| {
        if (server.scene_outputs.get(output.wlr_output)) |view| @import("../output/wallpaper.zig").armFog(output, view, now_ms);
    }
    head.frame_seq +%= 1;
    if (server.ipc) |ipc| {
        outputs = head.outputs.iterator(.forward);
        while (outputs.next()) |output| ipc.wait_mgr.onOutputFrame(output);
        ipc.wait_mgr.checkAll();
    }

    // Keep repainting every refresh interval until the last hover/press/FLIP
    // animation settles; otherwise chrome and the bar only redraw when a
    // client does.
    const keep_going = animating;
    head.late_animating = keep_going;
    // A pinned clock is advanced explicitly by IPC, which schedules its own
    // frame. Global window/taskbar springs must not spin between those steps.
    if (keep_going and !anim.clockOverridden()) {
        head.wlr_output.scheduleFrame();
        // Count the re-arm itself rather than `observeActive()`. Gating on the
        // latter meant a keep-awake that never reached `sampleChanged` — a
        // `settled()`-only check, or a caret blink — pumped this output at full
        // refresh while the counter read a reassuring zero.
        stats.global_stats.anim_frames_scheduled +%= 1;
        if (!anim.observeChanged()) stats.global_stats.anim_wasted_wakeups +%= 1;
    }
}

/// Every monitor of the greeter's display has its lock view ready to show.
fn greeterContentReady(head: *Head) bool {
    var outputs = head.outputs.iterator(.forward);
    while (outputs.next()) |output| if (!output.lock_view.content_ready) return false;
    return true;
}

/// Apply a validated display mode, then update every output's placement and
/// shell geometry. This is a modeset, not a scene-built frame commit.
pub fn setDisplayMode(head: *Head, mode: @import("../output_modes.zig").Choice) bool {
    var state = wlr.Output.State.init();
    defer state.finish();
    mode.setState(&state);
    if (!head.wlr_output.testState(&state) or !head.wlr_output.commitState(&state)) return false;
    late.reset(head);
    head.syncSplit();
    syncLayout(head.server);
    @import("gamma.zig").refresh(head);
    if (head.server.idle) |im| im.recheckInhibitors();
    head.wlr_output.scheduleFrame();
    return true;
}

pub fn handleRequestState(
    listener: *wl.Listener(*wlr.Output.event.RequestState),
    event: *wlr.Output.event.RequestState,
) void {
    const head: *Head = @fieldParentPtr("request_state", listener);

    var state = wlr.Output.State.init();
    defer state.finish();
    if (!state.copy(event.state)) {
        log.err("handleRequestState: could not copy state for {s}", .{head.wlr_output.name});
        return;
    }
    // Only the nested Wayland backend asks for a host-window logical size.
    // DRM modes are always device pixels and must never be multiplied.
    if (head.wlr_output.isWl() and state.committed.mode and state.mode_type == .custom) {
        state.setCustomMode(
            scaled(state.custom_mode.width, head.wlr_output.scale),
            scaled(state.custom_mode.height, head.wlr_output.scale),
            state.custom_mode.refresh,
        );
    }
    if (!head.acceptsSplitState(&state)) {
        log.warn("output '{s}': requested geometry is too small for its split monitors", .{head.wlr_output.name});
        return;
    }
    if (!head.wlr_output.commitState(&state)) {
        log.err("handleRequestState: commitState failed for {s}", .{head.wlr_output.name});
        return;
    }
    late.reset(head);
    if (state.committed.mode and !head.isSplit()) head.rebuildSplit();
    var outputs = head.outputs.iterator(.forward);
    while (outputs.next()) |output| output.applyConfig();
    syncLayout(head.server);
    @import("gamma.zig").refresh(head);
    if (head.server.idle) |im| im.recheckInhibitors();
}

pub fn handlePresent(listener: *wl.Listener(*wlr.Output.event.Present), event: *wlr.Output.event.Present) void {
    const head: *Head = @fieldParentPtr("present", listener);
    trace.presented(event);
    if (vrr.active(head)) head.commit_refresh = .{} else head.commit_refresh.presented(event);
    late.notePresent(head, event);
    if (event.presented and head.greeter_commit_seq == event.commit_seq) {
        head.greeter_presented = true;
        @import("../session/greeter_ready.zig").check(head.server);
    }
    if (@import("../startup.zig").marks.first_visible_ns != 0 or !event.presented) return;
    if (head.startup_commit_seq == null or event.commit_seq != head.startup_commit_seq.?) return;
    head.startup_presented = true;
    if (!head.startup_committing) head.startupVisible();
}

pub fn startupVisible(head: *Head) void {
    if (@import("../startup.zig").marks.first_visible_ns != 0) return;
    @import("../startup.zig").noteVisible();
    head.server.startup_tasks.onVisible();
    head.server.reveal.onVisible();
}
