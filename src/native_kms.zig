// Scanout on an inherited descriptor or a libseat device.
// Only an enabled libseat session with DRM master may replace an active CRTC.
const std = @import("std");
const Origin = @import("native_repaint_origin.zig");
const c = @import("native_scene");
const outputs = @import("native_kms_output.zig");
const Refusals = @import("native_kms_refusals.zig");
const Controller = outputs.Controller;
const Server = c.struct_server;
const Paths = [c.MAX_HEADS]c.struct_kms_path;
const settle_ms = 100;
/// How long the news of a lost card may take.
const seat_ms = 3000;
const Late = @import("native_kms_late.zig");
const Timing = @import("native_kms_timing.zig");
const monotonicNs = @import("platform").clock.monotonicNs;

fn from(data: ?*anyopaque) *Kms {
    return @ptrCast(@alignCast(data.?));
}

fn backend(server: [*c]Server) *Kms {
    return from(server.*.backend.*.data);
}

pub const Kms = struct {
    server: *Server = undefined,
    host: *const c.struct_desktop_host,
    events: ?*c.struct_wl_event_source = null,
    seat_events: ?*c.struct_wl_event_source = null,
    hotplug: ?*c.struct_wl_event_source = null,
    reprobe: ?*c.struct_wl_event_source = null,
    // Another session has the card, but nobody has said so yet. No frame can
    // be shown, and that is no fault.
    away: bool = false,
    seat_late: ?*c.struct_wl_event_source = null,
    monitor: ?*c.struct_udev_monitor = null,
    session: ?*c.struct_libseat = null,
    input: ?*c.struct_direct_input = null,
    path: ?[*:0]const u8,
    device_id: c_int = -1,
    requested: bool = false,
    started: bool = false,
    cpu_stale: bool = false,
    repair_enabled: bool = false,
    timing_enabled: bool = false,
    idle_probe_enabled: bool = false,
    move_probe_enabled: bool = false,
    cursor_probe: bool = false,
    cursor_immediate: bool = false,
    overlay_probe: bool = false,
    tiled_probe: bool = false,
    primary_modifier: bool = false,
    overlay_pointer: bool = false,
    overlay_window_probe: bool = false,
    overlay_window_gpu: bool = false,
    overlay_live: bool = false,
    overlay_resize: bool = false,
    overlay_background_reuse: bool = false,
    overlay_window_reuse: bool = false,
    overlay_validation_probe: bool = false,
    overlay_background_damage: bool = false,
    overlay_background_proof: bool = false,
    overlay_resize_commit_only: bool = false,
    overlay_resize_capacity: bool = false,
    overlay_resize_padded: bool = false,
    overlay_reuse: bool = false,
    overlay_edge_cursor: bool = false,
    overlay_window_clip: bool = false,
    overlay_pointer_active: bool = false,
    overlay_disable_deferred: bool = false,
    late_enabled: bool = false,
    late_budget: Late.Budget = .{},
    late_adaptive: bool = false,
    late_overlay_uncertainty: bool = false,
    adaptive: Late.Adaptive = .{},
    late_timer: ?*c.struct_wl_event_source = null,
    // One shot: a display wants a frame then, to end its variable rate.
    rate_timer: ?*c.struct_wl_event_source = null,
    late_due_ns: u64 = 0,
    causal_enabled: bool = false,
    availability_enabled: bool = false,
    origin_enabled: bool = false,
    causal_origin: Origin.Batch = .{},
    writer_floor_enabled: bool = false,
    writer_floor_decisions: u64 = 0,
    writer_floor_raised: u64 = 0,
    writer_floor_cold: u64 = 0,
    writer_floor_uncertain: u64 = 0,
    writer_floor_learned: u64 = 0,
    writer_floor_max_ns: u64 = 0,
    writer_floor_ambiguous: u64 = 0,
    causal: Timing.Schedule = .{},
    late_move_ns: u64 = 0,
    late_arms: u64 = 0,
    late_fires: u64 = 0,
    late_cancelled: u64 = 0,
    late_errors: u64 = 0,
    late_max_delay_ms: u32 = 0,
    target_timing_enabled: bool = false,
    fence_timing_enabled: bool = false,
    scene_started_ns: u64 = 0,
    causal_first_repaint_ns: u64 = 0,
    causal_latest_repaint_ns: u64 = 0,
    causal_first_transaction_ns: u64 = 0,
    causal_latest_transaction_ns: u64 = 0,
    causal_move_request_ns: u64 = 0,
    causal_move_received_ns: u64 = 0,
    scene_offscreen: bool = false,
    fd: c_int,
    outputs: [c.MAX_HEADS]Controller = undefined,
    count: usize = 0,
    // Connected displays, off or on, as of the last probe.
    known: [c.MAX_HEADS]c.struct_desktop_output_info = undefined,
    inventory: c.struct_kms_inventory = .{},
    // A change from Settings or the config file, which may be refused.
    trial: bool = false,
    // While the first frame is shown: a refused mode is not a lost session.
    arming: bool = false,
    refusals: Refusals.List = .{},
    // The card can show a new buffer without waiting for the next refresh.
    async_flips: bool = false,

    pub fn active(self: *Kms) []Controller {
        return self.outputs[0..self.count];
    }

    // A busy controller keeps its two buffers untouched. Coalesce its missed
    // updates into the latest scene while the other controllers keep running.
    fn submit(self: *Kms) bool {
        return self.submitReady(true);
    }

    fn lateEligible(self: *Kms, output: *Controller, at: u64) bool {
        return self.late_timer != null and self.started and self.session != null and self.count == 1 and
            self.late_move_ns != 0 and at >= self.late_move_ns and at - self.late_move_ns <= 100 * std.time.ns_per_ms and
            !self.server.capture_suspended and self.server.locker == null and output.enabled and output.usesGpu() and
            output.hdr == null and output.path.mode.transform == 0 and !output.bypass and
            !c.capture_needs_cpu(self.server, output.index) and
            // At a variable rate the next refresh is not at a known time.
            output.vrr.steady();
    }

    fn captureGuard(self: *Kms, output: *Controller, at: u64, eligible: bool) void {
        if (!self.availability_enabled) return;
        const state: Timing.GuardState = .{
            .timer = self.late_timer != null, .started = self.started, .session = self.session != null,
            .single_head = self.count == 1, .move_ns = self.late_move_ns, .at_ns = at,
            .capture_suspended = self.server.capture_suspended, .locked = self.server.locker != null,
            .enabled = output.enabled, .gpu = output.usesGpu(), .hdr = output.hdr != null,
            .transform = output.path.mode.transform != 0, .bypass = output.bypass,
            .cpu_capture = c.capture_needs_cpu(self.server, output.index),
        };
        self.causal.guard_mask = state.mask();
        self.causal.guard_sampled = true;
        self.causal.guard_eligible = eligible;
        self.causal.guard_ns = at;
        self.causal.latest_move_request_ns = self.causal_move_request_ns;
        self.causal.latest_move_received_ns = self.causal_move_received_ns;
        self.causal.unpublished_repaint_ns = self.causal_first_repaint_ns;
        self.causal.unpublished_origin = self.causal_origin;
    }

    fn cancelLate(self: *Kms) void {
        if (self.late_due_ns == 0) return;
        self.late_due_ns = 0;
        self.late_cancelled += 1;
        if (self.late_timer) |timer| {
            if (c.wl_event_source_timer_update(timer, 0) != 0) {
                self.late_errors += 1;
                _ = c.wl_event_source_remove(timer);
                self.late_timer = null;
            }
        }
    }

    fn holdLate(self: *Kms, output: *Controller, at: u64) bool {
        const timer = self.late_timer orelse return false;
        if (self.causal_enabled and self.causal.arm_ns == 0) {
            self.causal.decision_ns = at;
            self.causal.move_ns = self.late_move_ns;
            self.causal.last_vblank_ns = output.move_latency.last_vblank_ns;
            self.causal.requested_margin_ns = if (self.late_adaptive) self.adaptive.margin_ns else self.late_budget.marginNs();
        }
        if (self.late_budget.requested_ms != 0 or self.late_adaptive) {
            const timing = &output.timing;
            // Unknown or risky fence/deadline observations must increase the
            // reserve, never make it more aggressive.
            const risks = timing.target_later +| timing.target_earlier +| timing.target_guard_rejected +|
                timing.target_query_failed +| timing.fence_near +| timing.fence_after +|
                timing.fence_active +| timing.fence_errors +| timing.fence_stale +|
                timing.fence_untimed +| timing.fence_export_failures +| timing.fence_query_failures;
            if (self.late_adaptive) {
                if (self.late_overlay_uncertainty and self.overlay_live) {
                    // Unclassified target/fence samples force immediate
                    // submission, but are not confirmed misses. Long queues,
                    // genuine early-queue gaps and unsafe fences remain risks.
                    const confirmed = timing.target_later +| timing.target_earlier +|
                        timing.fence_near +| timing.fence_after +| timing.fence_active +| timing.fence_errors +|
                        timing.failed +| timing.target_abandoned +| timing.fence_abandoned +|
                        timing.long_queue_waits +| timing.early_queue_gaps +| timing.kernel_before_queue;
                    const uncertain = timing.target_guard_rejected +| timing.target_query_failed +|
                        timing.fence_stale +| timing.fence_untimed +| timing.fence_export_failures +| timing.fence_query_failures;
                    if (self.adaptive.observeOverlay(timing.started_ns, timing.period_ns, timing.completed,
                        confirmed, uncertain, timing.adaptive_ready_ns)) {
                        if (self.causal_enabled) self.causal.reason = .risk;
                        return false;
                    }
                } else if (self.adaptive.observe(timing.started_ns, timing.period_ns, timing.completed,
                    risks +| timing.failed +| timing.target_abandoned +| timing.fence_abandoned, timing.adaptive_ready_ns)) {
                        if (self.causal_enabled) self.causal.reason = .risk;
                        return false;
                    }
            } else if (self.late_budget.observe(risks)) {
                if (self.causal_enabled) self.causal.reason = .risk;
                return false;
            }
        }
        // A newer publication can replace the dirty scene, but never extend
        // an existing deadline or modify either scanout buffer.
        if (self.late_due_ns != 0) {
            if (self.causal_enabled and at >= self.late_due_ns) self.causal.reason = .elapsed;
            return at < self.late_due_ns;
        }
        const global = if (self.late_adaptive) self.adaptive.margin_ns else self.late_budget.marginNs();
        var reserve = global;
        if (self.writer_floor_enabled) {
            // The independent position trainer is diagnostic only: even an
            // eligible position update can encounter a failed atomic commit
            // and fall back to a writer in this very submission.
            const chosen = output.timing.writerFloor(output.move_latency.period_ns, global);
            self.writer_floor_decisions += 1;
            self.writer_floor_ambiguous += 1;
            const effective = if (global == 0) output.move_latency.period_ns / 2 else global;
            if (chosen.margin_ns > effective) {
                self.writer_floor_raised += 1;
                switch (chosen.reason) {
                    .cold => self.writer_floor_cold += 1,
                    .uncertain => self.writer_floor_uncertain += 1,
                    .writer => self.writer_floor_learned += 1,
                    .existing => unreachable,
                }
            }
            reserve = chosen.margin_ns;
            self.writer_floor_max_ns = @max(self.writer_floor_max_ns, reserve);
        }
        const delay = Late.delayMs(at, output.move_latency.last_vblank_ns, output.move_latency.period_ns, self.late_move_ns, reserve);
        if (self.causal_enabled) self.causal.requested_margin_ns = reserve;
        if (delay == 0) {
            if (self.causal_enabled and self.causal.fire_ns == 0) {
                const period = output.move_latency.period_ns;
                const vblank = output.move_latency.last_vblank_ns;
                const effective = if (reserve == 0) period / 2 else reserve;
                self.causal.reason = if (vblank != 0 and period >= 2 * std.time.ns_per_ms and period <= 50 * std.time.ns_per_ms and
                    vblank <= at +| std.time.ns_per_ms and effective < period and
                    vblank +| (period - effective) <= at) .late_arrival else .no_window;
            }
            return false;
        }
        if (self.causal_enabled) {
            self.causal = .{ .decision_ns = at, .move_ns = self.late_move_ns, .last_vblank_ns = output.move_latency.last_vblank_ns,
                .arm_ns = monotonicNs(), .due_ns = at +| (@as(u64, delay) * std.time.ns_per_ms),
                .requested_margin_ns = reserve, .reason = .no_hold,
                .deferred_ns = self.causal.deferred_ns, .prior_due_ns = self.causal.due_ns, .prior_fire_ns = self.causal.fire_ns,
                .guard_sampled = self.causal.guard_sampled, .guard_eligible = self.causal.guard_eligible,
                .guard_mask = self.causal.guard_mask, .guard_ns = self.causal.guard_ns,
                .latest_move_request_ns = self.causal.latest_move_request_ns, .latest_move_received_ns = self.causal.latest_move_received_ns,
                .unpublished_repaint_ns = self.causal.unpublished_repaint_ns, .unpublished_origin = self.causal.unpublished_origin };
        }
        if (c.wl_event_source_timer_update(timer, @intCast(delay)) != 0) {
            self.late_errors += 1;
            if (self.causal_enabled) self.causal.reason = .error_timer;
            _ = c.wl_event_source_remove(timer);
            self.late_timer = null;
            return false;
        }
        self.late_due_ns = at +| (@as(u64, delay) * std.time.ns_per_ms);
        if (self.causal_enabled) self.causal.position_candidate = output.positionCandidate();
        self.late_arms += 1;
        self.late_max_delay_ms = @max(self.late_max_delay_ms, delay);
        return true;
    }

    // The login manager takes the card away first and tells us afterwards.
    pub fn lost(self: *Kms) bool {
        return self.session != null and self.fd >= 0 and c.drmIsMaster(self.fd) != 1;
    }

    // The card refused something. Fatal, unless it is not ours any more.
    pub fn cardRefused(self: *Kms) void {
        if (!self.lost()) self.server.failed = 1;
    }

    // Wait for the seat to say what happened to the card, but not for ever.
    pub fn awaitSeat(self: *Kms) bool {
        if (!self.started or self.server.failed != 0 or !self.lost()) return false;
        if (c.wl_event_source_timer_update(self.seat_late, seat_ms) < 0) return false;
        self.away = true;
        if (outputs.has_gpu) c.dma_scanout_clear(self.server);
        return true;
    }

    fn submitReady(self: *Kms, may_hold: bool) bool {
        if (self.fd < 0 or self.away) return true;
        for (self.active()) |*output| {
            if (output.pending or !output.dirty) continue;
            if (self.late_timer != null) {
                const at = monotonicNs();
                const eligible = self.lateEligible(output, at);
                if (self.availability_enabled) self.captureGuard(output, at, eligible);
                if (eligible) {
                    // A newer layout awaits publication. Let that render
                    // finish; submitting now could tag a stale scene.
                    if (self.server.render_idle != null) {
                        if (self.causal_enabled) self.causal.deferred_ns = at;
                        return true;
                    }
                    if (may_hold and self.holdLate(output, at)) return true;
                }
                self.cancelLate();
            } else if (self.availability_enabled) self.captureGuard(output, monotonicNs(), false);
            output.dirty = false;
            if (self.causal_enabled) self.causal.dispatch_ns = monotonicNs();
            const ok = output.submit();
            if (self.causal_enabled) self.causal = .{};
            if (!ok and !(self.arming and output.refused)) return self.awaitSeat();
        }
        return true;
    }

    fn fail(self: *Kms) void {
        self.server.failed = 1;
        c.wl_display_terminate(self.server.display);
    }

    fn enableOutput(self: *Kms) bool {
        const server = self.server;
        if (c.fcntl(self.fd, c.F_SETFD, c.FD_CLOEXEC) < 0) return false;
        var paths: Paths = undefined;
        const managed = self.session != null;
        self.inventory.outputs = &self.known;
        self.inventory.refusals = &self.refusals;
        if (managed and !self.requested) return false;
        const found = if (managed)
            c.kms_discover_managed(self.fd, self.host, &paths, &self.inventory)
        else
            c.kms_discover(self.fd, true, self.host, &paths, &self.inventory);
        if (found == 0 and self.started and self.session != null) {
            _ = c.output_layout(server, null, 0);
            c.lock_presented(server, c.lock_ticket(server));
            @import("native_repaint_origin.zig").emit(server, .kms_enable_output);
            return true;
        }
        if (found <= 0) {
            if (managed)
                std.debug.print("KMS managed seat needs compatible outputs covering every active CRTC\n", .{})
            else
                std.debug.print("KMS needs connected outputs with compatible inactive CRTCs\n", .{});
            return false;
        }
        var monotonic: u64 = 0;
        if (c.drmGetCap(self.fd, c.DRM_CAP_TIMESTAMP_MONOTONIC, &monotonic) != 0 or monotonic == 0 or
            (!server.presentation_available and !c.init_presentation(server, c.CLOCK_MONOTONIC))) return false;
        var async_flips: u64 = 0;
        self.async_flips = c.drmGetCap(self.fd, c.DRM_CAP_ASYNC_PAGE_FLIP, &async_flips) == 0 and async_flips != 0;
        self.count = @intCast(found);
        var modes: [c.MAX_HEADS]c.struct_output_mode = undefined;
        for (self.active(), modes[0..self.count], paths[0..self.count], 0..) |*output, *mode, path, i| {
            output.* = .{ .kms = self, .index = @intCast(i), .path = path, .wanted_white = path.hdr_white };
            c.wl_list_init(&output.feedback);
            mode.* = path.mode;
        }
        if (!c.output_layout(server, &modes, @intCast(self.count))) return false;
        if (outputs.has_gpu) server.render_direct = renderDirect;
        if (@hasDecl(c, "vulkan_start")) server.move_ready = moveReady;
        if (self.idle_probe_enabled and self.timing_enabled) server.idle_probe = idleSnapshot;
        if (self.move_probe_enabled and self.timing_enabled) server.move_probe = measureMove;
        if (self.late_enabled and self.move_probe_enabled and self.timing_enabled) {
            self.late_timer = c.wl_event_loop_add_timer(c.wl_display_get_event_loop(server.display), lateWake, self);
            if (self.late_timer == null) self.late_errors += 1;
        }
        for (self.active()) |*output| if (!output.prepare()) return false;
        if (self.trial) for (self.active()) |*output| if (!output.tryMode()) return false;
        if (@hasDecl(c, "gles_capture_copy")) {
            if (std.c.getenv("REDIWM_NATIVE_GPU_CAPTURE")) |value| {
                if (std.mem.eql(u8, std.mem.span(value), "1")) {
                    server.capture_gpu_offer = captureOffer;
                    server.capture_gpu_valid = captureValid;
                    server.capture_gpu_copy = captureCopy;
                }
            }
        }
        self.events = c.wl_event_loop_add_fd(c.wl_display_get_event_loop(server.display), self.fd, c.WL_EVENT_READABLE, dispatch, self);
        if (self.events == null or (server.seat == null and !c.seat_init(server))) return false;
        if (!self.started and !c.text_init_direct(server.seat orelse return false)) return false;
        if (!self.started and !@import("native_output_manager.zig").init(server, self.host)) return false;
        server.publish = publish;
        server.test_fixture_card = if (fixtureCard(self)) fixtureCardLive else null;
        server.test_sample_presented = if (sampleFixture(self)) samplePresented else null;
        if (self.availability_enabled) {
            server.causal_repaint = causalRepaint;
            server.causal_transaction = causalTransaction;
            if (self.origin_enabled) server.causal_origin = causalOrigin;
        }
        server.request_frame = requestFrame;
        if (!c.desktop_configure(server, self.host)) return false;
        if (self.started) c.output_resized(server);
        if (self.session != null) {
            if (self.cursor_probe and self.count == 1) server.cursor_motion_probe = cursorMotionProbe;
            self.input = c.direct_input_start(server, self.session) orelse return false;
        }
        return self.showFirstFrame();
    }

    fn showFirstFrame(self: *Kms) bool {
        const server = self.server;
        if (server.render_idle) |idle| {
            _ = c.wl_event_source_remove(idle);
            server.render_idle = null;
        }
        server.capture_suspended = false;
        if (server.clipboard_access_changed) |notify| notify(server.seat);
        server.batch_frames = false;
        self.arming = true;
        @import("native_repaint_origin.zig").emit(server, .kms_show_first_frame);
        self.arming = false;
        for (self.active()) |*output| if (output.refused) return false;
        if (server.failed != 0 or !self.outputs[0].enabled) return false;
        // The opt-in sibling must not publish a successful Vulkan launch
        // after a Pixman fallback. Initial modesets are synchronous here.
        if (!self.started) if (self.host.gpu_started) |confirm| {
            for (self.active()) |*output| {
                if (!output.enabled or !output.gpu_front or output.bypass) {
                    std.debug.print("native GPU startup refused on head {d}\n", .{output.index});
                    return false;
                }
            }
            confirm(self.host.context, true);
        };
        for (self.active()) |*output| output.startExtras();
        // The first frame used synchronous modesets on all heads. Subsequent
        // coverage is confirmed by the last pending page flip instead.
        c.lock_presented(server, c.lock_ticket(server));
        server.batch_frames = true;
        if (!self.started) {
            if (self.primary_modifier) {
                if (self.session == null or self.count != 1 or self.tiled_probe or self.overlay_live or self.overlay_probe or self.overlay_pointer or !self.outputs[0].startPrimaryModifier()) {
                    std.debug.print("clint-primary-modifier FAIL private startup\n", .{});
                    return false;
                }
            }
            if (self.tiled_probe) {
                if (self.session == null or self.count != 1 or !self.outputs[0].probeModifiers()) {
                    std.debug.print("clint-tile-probe FAIL\n", .{});
                    return false;
                }
            }
            if (self.overlay_probe or self.overlay_pointer) {
                // Only the isolated managed seat, with no queued primary
                // frame. Hide the legacy cursor until the overlay is detached.
                if (self.session == null or self.count != 1) return false;
                self.overlay_pointer_active = self.overlay_pointer;
                const overlay_ok = self.outputs[0].probeOverlay(self.overlay_pointer);
                self.overlay_pointer_active = false;
                if (self.overlay_disable_deferred) {
                    // The paired probe has unwound before the seat releases
                    // its input and output resources. Acknowledge afterwards.
                    self.overlay_disable_deferred = false;
                    self.disableOutput();
                    if (c.libseat_disable_seat(self.session) < 0) server.failed = 1;
                    return false;
                }
                if (!overlay_ok) {
                    std.debug.print("clint-overlay FAIL (private KMS session aborted)\n", .{});
                    return false;
                }
                @import("native_repaint_origin.zig").emit(server, .kms_show_first_frame_2);
            }
            self.started = true;
            self.reached(c.STARTUP_FIRST_FRAME);
            c.ready(server);
            return true;
        }
        // The synchronous modeset may already have armed callback flips.
        for (self.active()) |*output| {
            if (!output.pending) output.dirty = true;
        }
        return self.submit();
    }

    fn disableOutput(self: *Kms) void {
        if (self.fd < 0) return;
        const server = self.server;
        server.capture_suspended = true;
        server.move_ready = null;
        if (comptime @hasDecl(c, "vulkan_start") and @hasDecl(@import("root"), "Host"))
            @import("native_shell.zig").retireMove(server);
        @import("native_workspace_drift.zig").notify(server, .retire);
        if (server.desktop_input != null) if (server.desktop_input.*.polkit_cancel) |cancel| cancel(server.desktop_input.*.context);
        if (outputs.has_gpu) c.dma_scanout_clear(server);
        server.test_fixture_card = null;
        server.test_sample_presented = null;
        if (server.clipboard_access_changed) |notify| notify(server.seat);
        server.idle_probe = null;
        server.move_probe = null;
        server.cursor_motion_probe = null;
        self.cancelLate();
        if (self.late_timer) |timer| _ = c.wl_event_source_remove(timer);
        self.late_timer = null;
        if (self.rate_timer) |timer| _ = c.wl_event_source_remove(timer);
        self.rate_timer = null;
        self.late_move_ns = 0;
        if (self.late_enabled) std.debug.print("clint-late-schedule arms={d} fires={d} cancelled={d} errors={d} max_delay_ms={d} margin_ms={d} backed_off={d}\n",
            .{ self.late_arms, self.late_fires, self.late_cancelled, self.late_errors, self.late_max_delay_ms, self.late_budget.requested_ms, @intFromBool(self.late_budget.backed_off) });
        if (self.late_adaptive) std.debug.print("clint-adaptive-reserve samples={d} healthy={d} risk_events={d} widened={d} tightened={d} epochs={d} min_us={d} max_us={d} final_us={d}\n",
            .{ self.adaptive.samples, self.adaptive.healthy, self.adaptive.risk_events, self.adaptive.widened, self.adaptive.tightened, self.adaptive.epochs,
                self.adaptive.min_ns / 1000, self.adaptive.max_ns / 1000, self.adaptive.margin_ns / 1000 });
        if (self.late_adaptive and self.late_overlay_uncertainty and self.overlay_live)
            std.debug.print("clint-adaptive-uncertainty observations={d} escalated={d} max_streak={d} max_window={d}\n", .{
                self.adaptive.uncertainty_events, self.adaptive.uncertainty_escalated, self.adaptive.uncertainty_max_streak, self.adaptive.uncertainty_max_window,
            });
        if (self.late_adaptive and self.late_overlay_uncertainty and self.overlay_live)
            std.debug.print("clint-adaptive-guard guard_us={d}\n", .{self.adaptive.readiness_slack_ns / 1000});
        if (self.writer_floor_enabled)
            std.debug.print("clint-writer-floor decisions={d} ambiguous={d} raised={d} cold={d} uncertain={d} learned={d} max_us={d}\n", .{
                self.writer_floor_decisions, self.writer_floor_ambiguous, self.writer_floor_raised, self.writer_floor_cold,
                self.writer_floor_uncertain, self.writer_floor_learned, self.writer_floor_max_ns / 1000,
            });
        c.desktop_stop_capture(server);
        c.direct_input_stop(self.input);
        self.input = null;
        if (self.events) |events| _ = c.wl_event_source_remove(events);
        self.events = null;
        for (self.active()) |*output| output.stop();
        while (self.count != 0) {
            self.count -= 1;
            self.outputs[self.count].release();
        }
        server.frame_pending = 0;
        if (self.session != null and self.device_id >= 0) {
            const lost_card = self.lost();
            if (c.libseat_close_device(self.session, self.device_id) < 0 and !lost_card) server.failed = 1;
            self.device_id = -1;
        }
        _ = c.close(self.fd);
        self.fd = -1;
        self.away = false;
    }

    fn reached(self: *const Kms, step: c.enum_startup_step) void {
        if (self.host.startup) |tell| tell(self.host.context, step);
    }

    // Also true if the card was lost again while it was being set up, by a
    // quick change of sessions. Then there is no card (`fd`), and the seat
    // will say more.
    fn openCard(self: *Kms) bool {
        if (self.openNow()) return true;
        if (!self.awaitSeat()) return false;
        self.disableOutput();
        return self.server.failed == 0;
    }

    // Resolve the actual borrowed seat fd, including at VT reacquisition.
    // GBM later uses this very fd. Never open the primary path again.
    fn bindVulkan(self: *Kms, nodes: *c.struct_native_vulkan_nodes) bool {
        if (comptime !@hasDecl(c, "vulkan_start") or @import("builtin").os.tag != .linux) return false;
        if (c.drmGetNodeTypeFromFd(self.fd) != c.DRM_NODE_PRIMARY) return false;
        const path = c.drmGetRenderDeviceNameFromFd(self.fd) orelse return false;
        defer c.free(path);
        var card: c.struct_stat = undefined;
        var render: c.struct_stat = undefined;
        if (c.fstat(self.fd, &card) != 0 or card.st_mode & c.S_IFMT != c.S_IFCHR or
            c.stat(path, &render) != 0 or render.st_mode & c.S_IFMT != c.S_IFCHR or
            card.st_rdev == render.st_rdev) return false;
        const actual: c.struct_native_vulkan_nodes = .{
            .primary_major = c.major(card.st_rdev),
            .primary_minor = c.minor(card.st_rdev),
            .render_major = c.major(render.st_rdev),
            .render_minor = c.minor(render.st_rdev),
            .render_dev = render.st_rdev,
        };
        if (self.server.graphics != null) return std.meta.eql(nodes.*, actual);
        nodes.* = actual;
        self.server.graphics = c.vulkan_start(self.server) orelse return false;
        return c.gpu_formats(self.server.graphics) != null;
    }

    fn openNow(self: *Kms) bool {
        if (!self.requested or self.fd >= 0) return true;
        while (true) {
            self.device_id = c.libseat_open_device(self.session, self.path.?, &self.fd);
            if (self.device_id < 0) {
                self.fd = -1;
                return false;
            }
            if (self.host.gpu_started) |report| {
                const nodes = self.server.backend.*.vulkan_nodes orelse return false;
                if (!self.bindVulkan(nodes)) {
                    std.debug.print("native Vulkan: selected seat card has no unique compatible renderer\n", .{});
                    report(self.host.context, false);
                    self.fail();
                    return false;
                }
            }
            if (self.enableOutput()) {
                self.forgetSolved();
                return true;
            }
            // Someone is there to be told about a change of their own.
            if (self.trial or self.server.failed != 0 or !self.stepDown()) return false;
            self.disableOutput();
            if (self.server.failed != 0) return false;
        }
    }

    // Remember which modes were refused, for the next attempt. False when that
    // was not the reason, or no display would be left.
    fn stepDown(self: *Kms) bool {
        var refused = false;
        var left = false;
        for (self.active()) |*output| {
            if (!output.refused) {
                left = true;
                continue;
            }
            refused = true;
            const mode = &output.path.mode;
            var settings: c.struct_monitor_settings = undefined;
            self.host.monitor_settings.?(self.host.context, &mode.name, &settings);
            const offered = for (self.known[0..self.inventory.count]) |*info| {
                if (c.strcmp(&info.name, &mode.name) == 0) break info.modes[0..info.mode_count];
            } else &.{};
            const next = self.refusals.add(output.path.connector, &settings, .{ .width = mode.width, .height = mode.height, .refresh_mhz = mode.refresh_mhz }, offered);
            std.debug.print("native KMS: {s} refused {d}x{d} at {d} mHz; {s}\n", .{
                std.mem.sliceTo(&mode.name, 0), mode.width, mode.height, mode.refresh_mhz,
                switch (next) {
                    .another_mode => "trying another mode",
                    .stays_off => "it stays off",
                    .no_room => "too many displays refuse their modes",
                },
            });
            switch (next) {
                .another_mode => left = true,
                .stays_off => self.leaveScanout(output),
                // Every retry has to exclude one more mode, or it never ends.
                .no_room => return false,
            }
        }
        return refused and left;
    }

    // A display that stays off must not keep the picture of a previous session.
    fn leaveScanout(self: *Kms, output: *Controller) void {
        const crtc: *c.drmModeCrtc = c.drmModeGetCrtc(self.fd, output.path.crtc) orelse return;
        defer c.drmModeFreeCrtc(crtc);
        if (crtc.mode_valid != 0 or crtc.buffer_id != 0) output.tried = true;
    }

    // Other settings work now: what was refused before may be tried again.
    fn forgetSolved(self: *Kms) void {
        for (self.active()) |*output| {
            var settings: c.struct_monitor_settings = undefined;
            self.host.monitor_settings.?(self.host.context, &output.path.mode.name, &settings);
            if (self.refusals.find(output.path.connector, &settings) == null) self.refusals.forget(output.path.connector);
        }
    }

    fn unchanged(self: *Kms, paths: []const c.struct_kms_path) bool {
        if (paths.len != self.count) return false;
        for (self.active(), paths) |*output, *path| {
            const before = &output.path;
            if (before.connector != path.connector or before.crtc != path.crtc or output.wanted_white != path.hdr_white) return false;
            inline for (.{ "width", "height", "refresh_mhz", "scale", "transform", "positioned", "x", "y" }) |field| {
                if (@field(before.mode, field) != @field(path.mode, field)) return false;
            }
            if (c.strcmp(&before.mode.name, &path.mode.name) != 0) return false;
        }
        return true;
    }

    // Only logical placement or density differs: every scanout buffer keeps
    // its size and contents, so no display has to go dark.
    fn sameScanout(self: *Kms, paths: []const c.struct_kms_path) bool {
        if (paths.len != self.count or self.count == 0) return false;
        for (self.active(), paths) |*output, *path| {
            const before = &output.path;
            if (!output.enabled or before.connector != path.connector or before.crtc != path.crtc or
                output.wanted_white != path.hdr_white or c.strcmp(&before.mode.name, &path.mode.name) != 0) return false;
            inline for (.{ "width", "height", "refresh_mhz", "transform" }) |field| {
                if (@field(before.mode, field) != @field(path.mode, field)) return false;
            }
        }
        return true;
    }

    /// For the soonest of the displays; a frame before that decides again.
    pub fn wakeAt(self: *Kms, at_ns: u64) void {
        if (self.rate_timer == null)
            self.rate_timer = c.wl_event_loop_add_timer(c.wl_display_get_event_loop(self.server.display), rateWake, self);
        const timer = self.rate_timer orelse return;
        var soonest = at_ns;
        for (self.active()) |*output| if (output.vrr.wake_ns) |other| {
            soonest = @min(soonest, other);
        };
        const delay = (soonest -| monotonicNs()) / std.time.ns_per_ms + 1;
        _ = c.wl_event_source_timer_update(timer, @intCast(@min(delay, 1000)));
    }

    /// The samples start again, and what was learned from them with them.
    pub fn timingRestarted(self: *Kms) void {
        self.cancelLate();
        self.late_budget.baseline = null;
    }

    // Needs no other mode, and goes with the next frame.
    fn setVrr(self: *Kms, paths: []const c.struct_kms_path) void {
        for (self.active()) |*output| for (paths) |*path| {
            if (output.path.connector != path.connector) continue;
            output.path.vrr = path.vrr;
            if (output.vrr.setMode(@fromBackingInt(@intCast(path.vrr)))) output.dirty = true;
        };
        if (self.server.render_idle == null and !self.submit()) self.fail();
    }

    fn relayout(self: *Kms, paths: []const c.struct_kms_path) bool {
        const server = self.server;
        var modes: [c.MAX_HEADS]c.struct_output_mode = undefined;
        for (paths, modes[0..paths.len]) |*path, *mode| mode.* = path.mode;
        if (!c.output_layout(server, &modes, @intCast(paths.len))) return false;
        for (self.active(), paths) |*output, *path| output.path.mode = path.mode;
        if (!c.desktop_configure(server, self.host)) {
            self.fail();
            return false;
        }
        c.output_resized(server);
        c.direct_input_relocated(self.input);
        @import("native_repaint_origin.zig").emit(server, .kms_enable_output);
        return true;
    }

    // `restoring`: the settings from before a refused change. They worked, so
    // rather another mode than no session.
    fn reconfigure(self: *Kms, restoring: bool) c.enum_desktop_outputs_result {
        const result = self.change(restoring);
        if (result == c.OUTPUTS_UNCHANGED or result == c.OUTPUTS_APPLIED) self.forgetSolved();
        return result;
    }

    fn change(self: *Kms, restoring: bool) c.enum_desktop_outputs_result {
        // Another session has the seat: its return probes with the settings of
        // that moment.
        if (!self.requested or !self.started or self.server.failed != 0) return c.OUTPUTS_UNAVAILABLE;
        if (self.away or self.lost()) return c.OUTPUTS_UNAVAILABLE;
        self.trial = !restoring;
        defer self.trial = false;
        if (self.fd >= 0) {
            var paths: Paths = undefined;
            const count = c.kms_discover(self.fd, false, self.host, &paths, &self.inventory);
            if (count < 0) return c.OUTPUTS_REFUSED;
            const wanted = paths[0..@intCast(count)];
            self.setVrr(wanted);
            if (self.unchanged(wanted)) return c.OUTPUTS_UNCHANGED;
            if (self.sameScanout(wanted)) return if (!self.relayout(wanted)) c.OUTPUTS_REFUSED else if (self.away) c.OUTPUTS_UNAVAILABLE else c.OUTPUTS_APPLIED;
            self.disableOutput();
        }
        if (self.server.failed == 0 and self.openCard()) return if (self.fd >= 0 and !self.away) c.OUTPUTS_APPLIED else c.OUTPUTS_UNAVAILABLE;
        if (self.server.failed != 0) {
            self.fail();
        } else self.disableOutput();
        return c.OUTPUTS_REFUSED;
    }

    fn watchConnectors(self: *Kms) bool {
        const udev = c.udev_new() orelse return false;
        self.monitor = c.udev_monitor_new_from_netlink(udev, "udev");
        _ = c.udev_unref(udev);
        if (self.monitor == null or c.udev_monitor_filter_add_match_subsystem_devtype(self.monitor, "drm", null) < 0 or
            c.udev_monitor_enable_receiving(self.monitor) < 0) return false;
        const loop = c.wl_display_get_event_loop(self.server.display);
        self.reprobe = c.wl_event_loop_add_timer(loop, probe, self);
        self.seat_late = c.wl_event_loop_add_timer(loop, seatLate, self);
        self.hotplug = c.wl_event_loop_add_fd(loop, c.udev_monitor_get_fd(self.monitor), c.WL_EVENT_READABLE, changed, self);
        return self.hotplug != null and self.reprobe != null and self.seat_late != null;
    }

    // True when the pending device event announces a change on this card.
    fn announced(self: *Kms) bool {
        const device = c.udev_monitor_receive_device(self.monitor) orelse return false;
        defer _ = c.udev_device_unref(device);
        const node = c.udev_device_get_devnode(device);
        const value = c.udev_device_get_property_value(device, "HOTPLUG");
        return node != null and c.strcmp(node, self.path.?) == 0 and value != null and c.strcmp(value, "1") == 0;
    }
};

// Real DRM devices are character devices, never AF_UNIX SEQPACKET
// sockets. Verify the actual managed backend FD, not just a test variable.
// The ipc-suite interposer duplicates its private socketpair as the card.
fn fixtureCard(kms: *const Kms) bool {
    if (kms.session == null or kms.fd < 0) return false;
    const backend_name = std.c.getenv("LIBSEAT_BACKEND") orelse return false;
    if (!std.mem.eql(u8, std.mem.span(backend_name), "fixture")) return false;
    var kind: c_int = 0;
    var len: c.socklen_t = @sizeOf(c_int);
    if (c.getsockopt(kms.fd, c.SOL_SOCKET, c.SO_TYPE, &kind, &len) != 0 or len != @sizeOf(c_int) or kind != c.SOCK_SEQPACKET) return false;
    var address: c.struct_sockaddr_storage = std.mem.zeroes(c.struct_sockaddr_storage);
    len = @sizeOf(c.struct_sockaddr_storage);
    if (c.getsockname(kms.fd, @ptrCast(&address), &len) != 0 or address.ss_family != c.AF_UNIX) return false;
    len = @sizeOf(c.struct_sockaddr_storage);
    return c.getpeername(kms.fd, @ptrCast(&address), &len) == 0 and address.ss_family == c.AF_UNIX;
}

fn fixtureCardLive(server: [*c]Server) callconv(.c) bool {
    return fixtureCard(backend(server));
}

fn sampleFixture(kms: *const Kms) bool {
    const scenario = std.c.getenv("REDIWM_TEST_KMS_CASE") orelse return false;
    return std.mem.eql(u8, std.mem.span(scenario), "ipc-suite") and fixtureCard(kms);
}

fn samplePresented(raw: [*c]Server, head: c_uint, x: c_int, y: c_int, width: u32, height: u32, pixels: [*c]u32, capacity: usize, epoch: u64, layout: u64) callconv(.c) bool {
    const server: *Server = raw;
    const kms = backend(raw);
    if (!sampleFixture(kms) or !kms.started or kms.away or kms.lost() or server.failed != 0 or server.locker != null or
        server.guard_view != null or server.capture_suspended or !server.presentation_available or c.desktop_capturing(server) or
        server.desktop_capture_pending != null or epoch != server.capture_epoch or layout != server.capture_layout_revision or
        head >= server.head_count or head >= kms.count or pixels == null or capacity != @as(usize, width) * height or capacity > 32768) return false;
    return kms.outputs[head].samplePresented(x, y, width, height, pixels[0..capacity], epoch, layout);
}

fn cursorMotionProbe(server: [*c]Server, event_ns: u64, dispatch_ns: u64) callconv(.c) void {
    const kms = backend(server);
    if (!kms.started or kms.input == null or kms.count != 1 or kms.fd < 0) return;
    kms.outputs[0].pointerMotion(event_ns, dispatch_ns, monotonicNs());
}

fn paintCursor(server: [*c]Server, head: c_uint, window: [*c]c.struct_surface, target: ?*c.pixman_image_t) callconv(.c) bool {
    const cursor = c.direct_input_cursor(backend(server).input, &server.*.heads[head], window);
    return c.direct_cursor_paint(&cursor, target);
}

fn idleSnapshot(raw: [*c]Server, result: [*c]c.struct_desktop_idle_sample) callconv(.c) bool {
    const server: *Server = raw;
    const kms = backend(raw);
    if (kms.count != 1 or kms.fd < 0 or !kms.timing_enabled) return false;
    const output = &kms.outputs[0];
    if (!output.enabled or !output.usesGpu() or output.hdr != null or output.path.mode.transform != 0) return false;
    const trace = &output.timing;
    result.* = .{
        .repaints = server.idle_repaints,
        .renders = server.idle_renders,
        .damaged = server.idle_damaged,
        .shell_updates = server.idle_shell_updates,
        .shell_changes = server.idle_shell_changes,
        .shell_timers = server.idle_shell_timers,
        .shell_workers = server.idle_shell_workers,
        .shell_idles = server.idle_shell_idles,
        .short_arms = server.idle_short_arms,
        .publishes = trace.publishes,
        .requests = trace.requests,
        .attempts = trace.attempts,
        .kept = trace.kept,
        .modesets = trace.modesets,
        .failed = trace.failed,
        .queued = trace.queued,
        .completed = trace.completed,
        .layout_revision = server.capture_layout_revision,
        .pending = @intFromBool(output.pending or output.dirty or server.render_idle != null or server.frame_pending != 0 or kms.late_due_ns != 0),
    };
    return true;
}

fn measureMove(server: [*c]Server, position_changed: bool, request_ns: u64) callconv(.c) bool {
    if (!captureAvailable(server, 0)) return false;
    const output = &backend(server).outputs[0];
    const at = @import("platform").clock.monotonicNs();
    if (request_ns == 0 or request_ns > at or at - request_ns > std.time.ns_per_s) return false;
    if (backend(server).late_enabled) backend(server).late_move_ns = at;
    if (backend(server).availability_enabled) {
        backend(server).causal_move_request_ns = request_ns;
        backend(server).causal_move_received_ns = at;
    }
    output.move_latency.move(at, request_ns, position_changed, c.desktop_capturing(server), output.pending);
    return true;
}

fn captureAvailable(server: [*c]Server, index: c_uint) bool {
    const kms = backend(server);
    if (index >= kms.count or kms.fd < 0 or kms.count != 1) return false;
    const output = &kms.outputs[index];
    return output.enabled and output.usesGpu() and output.hdr == null and output.path.mode.transform == 0;
}

fn captureOffer(server: [*c]Server, head: c_uint, resource: [*c]c.struct_wl_resource) callconv(.c) bool {
    if (!captureAvailable(server, head)) return false;
    var device: c.dev_t = 0;
    if (!c.dma_capture_device(server.*.graphics, &device)) return false;
    var modifier: u64 = c.NATIVE_MOD_LINEAR;
    var device_array: c.struct_wl_array = .{ .size = @sizeOf(c.dev_t), .data = &device };
    var modifiers: c.struct_wl_array = .{ .size = @sizeOf(u64), .data = &modifier };
    c.ext_image_copy_capture_session_v1_send_dmabuf_device(resource, &device_array);
    c.ext_image_copy_capture_session_v1_send_dmabuf_format(resource, c.DRM_FORMAT_XRGB8888, &modifiers);
    return true;
}

fn captureValid(server: [*c]Server, head: c_uint, resource: [*c]c.struct_wl_resource, width: c_int, height: c_int) callconv(.c) bool {
    if (!captureAvailable(server, head)) return false;
    return c.dma_capture_target(server.*.graphics, resource, width, height) != null;
}

fn captureCopy(server: [*c]Server, head: c_uint, resource: [*c]c.struct_wl_resource, source: ?*c.struct_gpu_image, cursor: ?*c.pixman_image_t, box: c.struct_rediwm_snap, width: c_int, height: c_int) callconv(.c) bool {
    if (!captureAvailable(server, head)) return false;
    const target = c.dma_capture_target(server.*.graphics, resource, width, height) orelse return false;
    return c.gles_capture_copy(server, source, target, cursor, box, width, height);
}

fn causalRepaint(server: [*c]Server) callconv(.c) void {
    const kms = backend(server);
    const at = monotonicNs();
    if (kms.causal_first_repaint_ns == 0) kms.causal_first_repaint_ns = at;
    kms.causal_latest_repaint_ns = at;
}

fn causalOrigin(server: [*c]Server, site: u32, detail: u32) callconv(.c) void {
    backend(server).causal_origin.note(site, detail);
}

fn causalTransaction(server: [*c]Server, ready_ns: u64) callconv(.c) void {
    const kms = backend(server);
    if (ready_ns == 0) return;
    if (kms.causal_first_transaction_ns == 0) kms.causal_first_transaction_ns = ready_ns;
    kms.causal_latest_transaction_ns = ready_ns;
}

// Only the ordinary single-head composed path. Never reuse a live
// overlay background, experiment slot or capture image for the halo.
fn moveReady(raw: [*c]Server) callconv(.c) bool {
    const kms = backend(raw);
    if (!kms.started or kms.away or kms.fd < 0 or kms.count != 1 or kms.overlay_live or kms.overlay_probe or
        kms.overlay_pointer or kms.overlay_window_probe or kms.overlay_window_gpu or
        kms.primary_modifier or kms.tiled_probe or raw.*.capture_suspended) return false;
    const output = &kms.outputs[0];
    return output.enabled and output.usesGpu() and output.hdr == null and
        output.path.mode.transform == 0 and !c.capture_requested(raw, 0) and !c.desktop_capturing(raw);
}

fn renderDirect(server: [*c]Server) callconv(.c) bool {
    const kms = backend(server);
    var direct = kms.count != 0 and kms.fd >= 0;
    for (kms.active()) |*output| {
        if (!output.usesGpu() or c.capture_needs_cpu(server, output.index)) direct = false;
    }
    if (kms.cpu_stale and !direct) server.*.damage = c.full_frame(server);
    kms.cpu_stale = direct;
    if (kms.target_timing_enabled) {
        kms.scene_started_ns = @import("platform").clock.monotonicNs();
        kms.scene_offscreen = !direct and server.*.damage.width != 0;
    }
    return direct;
}

fn publish(server: [*c]Server) callconv(.c) bool {
    const kms = backend(server);
    if (outputs.has_gpu) c.dma_scanout_refresh(server);
    const published_at = if (kms.target_timing_enabled) @import("platform").clock.monotonicNs() else 0;
    for (kms.active(), 0..) |*output, i| {
        if (kms.timing_enabled) output.timing.publish(output.pending);
        if (kms.move_probe_enabled and output.move_latency.latest != null)
            output.move_latency.publish(@import("platform").clock.monotonicNs(), server.*.damage.width != 0);
        if (published_at != 0) output.timing.recordPublication(published_at, kms.scene_started_ns, kms.scene_offscreen);
        if (kms.availability_enabled) {
            output.timing.noteDirty(published_at, output.pending);
            output.timing.availability.publication(published_at, kms.causal_first_repaint_ns, kms.causal_latest_repaint_ns);
            output.timing.availability.origin.merge(kms.causal_origin);
            output.timing.availability.transaction(kms.causal_first_transaction_ns, kms.causal_latest_transaction_ns);
        }
        c.damage_include(&output.pending_damage, c.damage_local(server.*.heads[i].pixels, server.*.damage));
        // Cursor and protocol obligations can still require a clean head.
        output.dirty = true;
    }
    kms.scene_started_ns = 0;
    kms.causal_origin = .{};
    kms.causal_first_repaint_ns = 0;
    kms.causal_latest_repaint_ns = 0;
    kms.causal_first_transaction_ns = 0;
    kms.causal_latest_transaction_ns = 0;
    return kms.submit();
}

fn requestFrame(server: [*c]Server) callconv(.c) bool {
    const kms = backend(server);
    for (kms.active(), 0..) |*output, i| {
        if (server.*.frame_pending & (@as(u32, 1) << @intCast(i)) != 0) {
            if (kms.timing_enabled) output.timing.request();
            if (kms.availability_enabled) {
                const at = monotonicNs();
                output.timing.noteDirty(at, output.pending);
                output.timing.availability.request(at);
            }
            output.dirty = true;
        }
    }
    return kms.submit();
}

fn lateWake(data: ?*anyopaque) callconv(.c) c_int {
    const kms = from(data);
    if (kms.late_due_ns == 0) return 0;
    kms.late_due_ns = 0;
    kms.late_fires += 1;
    if (kms.causal_enabled) {
        kms.causal.fire_ns = monotonicNs();
        kms.causal.reason = .timer;
    }
    if (kms.server.render_idle != null) {
        if (kms.causal_enabled) kms.causal.deferred_ns = monotonicNs();
        return 0;
    } // its publication owns the next submit
    if (!kms.submitReady(false)) kms.fail() else c.schedule_callbacks(kms.server);
    return 0;
}

fn rateWake(data: ?*anyopaque) callconv(.c) c_int {
    const kms = from(data);
    const now = monotonicNs();
    var later: ?u64 = null;
    for (kms.active()) |*output| if (output.vrr.wake_ns) |at| {
        if (at <= now) {
            output.dirty = true;
            output.vrr.wake_ns = null;
        } else later = at;
    };
    if (later) |at| kms.wakeAt(at);
    // With a drawing on its way, that frame decides.
    if (kms.server.render_idle != null) return 0;
    if (!kms.submit()) kms.fail() else c.schedule_callbacks(kms.server);
    return 0;
}

fn listOutputs(server: [*c]Server, out: [*c]c.struct_desktop_output_info, capacity: usize) callconv(.c) usize {
    const kms = backend(server);
    const count = @min(kms.inventory.count, capacity);
    for (kms.known[0..count], out[0..count]) |*known, *result| {
        result.* = known.*;
        for (kms.active()) |*output| {
            if (c.strcmp(&output.path.mode.name, &known.name) != 0) continue;
            result.enabled = true;
            result.head = output.index;
            result.hdr_active = output.hdr != null;
            result.vrr_active = output.vrr.on;
            result.vrr_needs_modeset = output.vrr.waitsForMode();
            break;
        }
    }
    return count;
}

fn refreshGamma(server: [*c]Server) callconv(.c) void {
    const kms = backend(server);
    for (kms.active()) |*output| output.updateGamma();
    // A frame that is already being drawn takes the colors with it.
    if (kms.started and server.*.render_idle == null and !kms.submit()) kms.fail();
}

fn gammaState(server: [*c]Server, name: [*c]const u8, out: [*c]c.struct_desktop_gamma) callconv(.c) bool {
    for (backend(server).active()) |*output| {
        if (!output.enabled or c.strcmp(&output.path.mode.name, name) != 0) continue;
        out.* = output.gammaState() orelse return false;
        return true;
    }
    return false;
}

fn applyOutputs(server: [*c]Server, restoring: bool) callconv(.c) c_int {
    return @intCast(backend(server).reconfigure(restoring));
}

const broken = c.WL_EVENT_ERROR | c.WL_EVENT_HANGUP;

fn dispatch(fd: c_int, mask: u32, data: ?*anyopaque) callconv(.c) c_int {
    const kms = from(data);
    if (fd != kms.fd or kms.events == null) return 0;
    var context: c.drmEventContext = .{ .version = 2, .page_flip_handler = Controller.pageFlipped };
    if (mask & broken != 0 or c.drmHandleEvent(fd, &context) != 0 or (kms.server.render_idle == null and !kms.submit())) {
        kms.fail();
    } else c.schedule_callbacks(kms.server);
    return 0;
}

const listener: c.struct_libseat_seat_listener = .{ .enable_seat = enableSeat, .disable_seat = disableSeat };

fn enableSeat(_: ?*c.struct_libseat, data: ?*anyopaque) callconv(.c) void {
    const kms = from(data);
    kms.requested = true;
    kms.reached(c.STARTUP_SEAT_ACTIVE);
}

fn disableSeat(session: ?*c.struct_libseat, data: ?*anyopaque) callconv(.c) void {
    const kms = from(data);
    kms.requested = false;
    _ = c.wl_event_source_timer_update(kms.seat_late, 0);
    if (kms.overlay_pointer_active) {
        // Do not free the input context or KMS descriptor from within the
        // probe's poll dispatch. Let the probe detach and unwind first.
        kms.overlay_disable_deferred = true;
        kms.server.capture_suspended = true;
        kms.server.move_ready = null;
        if (comptime @hasDecl(c, "vulkan_start") and @hasDecl(@import("root"), "Host"))
            @import("native_shell.zig").retireMove(kms.server);
        @import("native_workspace_drift.zig").notify(kms.server, .retire);
        if (kms.server.desktop_input != null) if (kms.server.desktop_input.*.polkit_cancel) |cancel| cancel(kms.server.desktop_input.*.context);
        return;
    }
    kms.disableOutput();
    if (c.libseat_disable_seat(session) < 0) kms.server.failed = 1;
}

// The card was lost, and still nobody has said why. Take it back or give up.
fn seatLate(data: ?*anyopaque) callconv(.c) c_int {
    const kms = from(data);
    if (!kms.requested) return 0;
    // Also if the card is ours again: flips and damage of before are lost, so
    // nothing on it can be trusted.
    kms.disableOutput();
    if (kms.server.failed != 0 or !kms.openNow()) kms.fail();
    return 0;
}

fn seatEvent(fd: c_int, mask: u32, data: ?*anyopaque) callconv(.c) c_int {
    const kms = from(data);
    if (fd != c.libseat_get_fd(kms.session) or mask & broken != 0 or c.libseat_dispatch(kms.session, 0) < 0 or
        kms.server.failed != 0 or !kms.openCard()) kms.fail();
    return 0;
}

fn probe(data: ?*anyopaque) callconv(.c) c_int {
    const kms = from(data);
    if (!kms.requested or kms.fd < 0) return 0;
    // To come back looks at the displays anyway.
    if (kms.away or kms.lost()) return 0;
    // Probe without changing the active controllers. Reacquire a fresh
    // descriptor only when the layout actually changes, so outstanding
    // events from the previous configuration cannot target the new one.
    var paths: Paths = undefined;
    const count = c.kms_discover(kms.fd, false, kms.host, &paths, &kms.inventory);
    // Also when a display that is switched off came or went.
    if (count >= 0) if (kms.server.outputs_changed) |tell| tell(kms.server);
    if (count >= 0 and kms.unchanged(paths[0..@intCast(count)])) return 0;
    kms.disableOutput();
    if (kms.server.failed != 0 or !kms.openCard()) kms.fail();
    return 0;
}

fn changed(fd: c_int, mask: u32, data: ?*anyopaque) callconv(.c) c_int {
    const kms = from(data);
    if (fd != c.udev_monitor_get_fd(kms.monitor) or mask & broken != 0 or
        (kms.announced() and c.wl_event_source_timer_update(kms.reprobe, settle_ms) != 0)) kms.fail();
    return 0;
}

fn start(server: [*c]Server) callconv(.c) bool {
    const kms = backend(server);
    kms.server = server;
    if (kms.path == null) return kms.enableOutput();
    kms.session = c.libseat_open_seat(&listener, kms) orelse return false;
    const fd = c.libseat_get_fd(kms.session);
    if (fd < 0) return false;
    kms.seat_events = c.wl_event_loop_add_fd(c.wl_display_get_event_loop(server.*.display), fd, c.WL_EVENT_READABLE, seatEvent, kms);
    if (kms.seat_events == null or !kms.watchConnectors()) return false;
    // The VT is in graphics mode, and the event of the seat will be heard, so
    // the VT can come to the front. The seat may become active only after that.
    kms.reached(c.STARTUP_SEAT_OPEN);
    return c.libseat_dispatch(kms.session, 0) >= 0 and
        server.*.failed == 0 and kms.openCard();
}

fn finish(server: [*c]Server) callconv(.c) void {
    const kms = backend(server);
    for ([_]?*c.struct_wl_event_source{ kms.seat_events, kms.reprobe, kms.seat_late, kms.hotplug }) |source| {
        if (source != null) _ = c.wl_event_source_remove(source);
    }
    if (kms.monitor) |monitor| _ = c.udev_monitor_unref(monitor);
    kms.disableOutput();
    if (kms.session != null and c.libseat_close_seat(kms.session) < 0) server.*.failed = 1;
    c.seat_finish(server.*.seat);
}

export fn run_kms(fd: c_int, path: ?[*:0]const u8, socket: [*c]const u8, host: *const c.struct_desktop_host) c_int {
    const valid = if (path) |device| fd == -1 and device[0] != 0 else fd >= 3;
    if (!valid or c.getenv("WAYLAND_SOCKET") != null) return 2;
    const timing_env = c.getenv("REDIWM_NATIVE_KMS_TIMING");
    const repair_env = c.getenv("REDIWM_NATIVE_KMS_DAMAGE_REPAIR");
    const idle_env = c.getenv("REDIWM_NATIVE_IDLE_PROBE");
    const move_env = c.getenv("REDIWM_NATIVE_MOVE_LATENCY");
    const late_env = c.getenv("REDIWM_NATIVE_LATE_SCHEDULE");
    const cursor_env = c.getenv("REDIWM_NATIVE_CURSOR_PROBE");
    const overlay_env = c.getenv("REDIWM_NATIVE_OVERLAY_PROBE");
    const overlay_pointer_env = c.getenv("REDIWM_NATIVE_OVERLAY_POINTER");
    const tiled_env = c.getenv("REDIWM_NATIVE_TILED_PROBE");
    const overlay_window_env = c.getenv("REDIWM_NATIVE_OVERLAY_WINDOW");
    const overlay_window_gpu_env = c.getenv("REDIWM_NATIVE_OVERLAY_WINDOW_GPU");
    const overlay_live_env = c.getenv("REDIWM_NATIVE_OVERLAY_LIVE");
    const overlay_background_env = c.getenv("REDIWM_NATIVE_OVERLAY_BACKGROUND_REUSE");
    const overlay_background_damage_env = c.getenv("REDIWM_NATIVE_OVERLAY_BACKGROUND_DAMAGE");
    const overlay_background_proof_env = c.getenv("REDIWM_NATIVE_OVERLAY_BACKGROUND_PROOF");
    const overlay_window_reuse_env = c.getenv("REDIWM_NATIVE_OVERLAY_WINDOW_REUSE");
    const overlay_validation_env = c.getenv("REDIWM_NATIVE_OVERLAY_VALIDATION");
    const overlay_resize_env = c.getenv("REDIWM_NATIVE_OVERLAY_RESIZE");
    const overlay_commit_env = c.getenv("REDIWM_NATIVE_OVERLAY_RESIZE_COMMIT_ONLY");
    const overlay_capacity_env = c.getenv("REDIWM_NATIVE_OVERLAY_RESIZE_CAPACITY");
    const overlay_padded_env = c.getenv("REDIWM_NATIVE_OVERLAY_RESIZE_PADDED");
    const overlay_reuse_env = c.getenv("REDIWM_NATIVE_OVERLAY_REUSE");
    const overlay_edge_env = c.getenv("REDIWM_NATIVE_OVERLAY_EDGE_CURSOR");
    const overlay_clip_env = c.getenv("REDIWM_NATIVE_OVERLAY_WINDOW_CLIP");
    const cursor_immediate_env = c.getenv("REDIWM_NATIVE_CURSOR_IMMEDIATE");
    const target_env = c.getenv("REDIWM_NATIVE_KMS_TARGET");
    const fence_env = c.getenv("REDIWM_NATIVE_KMS_FENCE");
    const fence_timing = fence_env != null and c.strcmp(fence_env, "1") == 0;
    const margin_env = c.getenv("REDIWM_NATIVE_LATE_MARGIN_MS");
    const causal_env = c.getenv("REDIWM_NATIVE_CAUSAL_SCHEDULE");
    const availability_env = c.getenv("REDIWM_NATIVE_AVAILABILITY_PROBE");
    const origin_env = c.getenv("REDIWM_NATIVE_ORIGIN_PROBE");
    const writer_floor_env = c.getenv("REDIWM_NATIVE_WRITER_FLOOR");
    const adaptive_env = c.getenv("REDIWM_NATIVE_ADAPTIVE_RESERVE");
    const uncertainty_env = c.getenv("REDIWM_NATIVE_OVERLAY_ADAPTIVE_UNCERTAINTY");
    const guard_env = c.getenv("REDIWM_NATIVE_OVERLAY_ADAPTIVE_GUARD4");
    const margin_ms: u32 = if (margin_env != null and fence_timing)
        std.fmt.parseInt(u32, std.mem.span(@as([*:0]const u8, @ptrCast(margin_env))), 10) catch 0
    else 0;
    const target_timing = fence_timing or (target_env != null and c.strcmp(target_env, "1") == 0);
    var kms: Kms = .{
        .fd = fd,
        .path = path,
        .host = host,
        .repair_enabled = @hasDecl(c, "gles_overlay_background") and repair_env != null and c.strcmp(repair_env, "1") == 0,
        .idle_probe_enabled = idle_env != null and c.strcmp(idle_env, "1") == 0,
        .move_probe_enabled = move_env != null and c.strcmp(move_env, "1") == 0,
        .overlay_live = overlay_live_env != null and c.strcmp(overlay_live_env, "1") == 0,
        .overlay_background_reuse = overlay_background_env != null and c.strcmp(overlay_background_env, "1") == 0,
        .overlay_background_damage = overlay_background_damage_env != null and c.strcmp(overlay_background_damage_env, "1") == 0,
        .overlay_background_proof = overlay_background_proof_env != null and c.strcmp(overlay_background_proof_env, "1") == 0,
        .overlay_window_reuse = overlay_window_reuse_env != null and c.strcmp(overlay_window_reuse_env, "1") == 0,
        .overlay_validation_probe = overlay_validation_env != null and c.strcmp(overlay_validation_env, "1") == 0,
        .overlay_resize = overlay_resize_env != null and c.strcmp(overlay_resize_env, "1") == 0,
        .overlay_resize_commit_only = overlay_commit_env != null and c.strcmp(overlay_commit_env, "1") == 0,
        .overlay_resize_capacity = overlay_capacity_env != null and c.strcmp(overlay_capacity_env, "1") == 0,
        .overlay_resize_padded = overlay_padded_env != null and c.strcmp(overlay_padded_env, "1") == 0,
        .overlay_reuse = overlay_reuse_env != null and c.strcmp(overlay_reuse_env, "1") == 0,
        .overlay_edge_cursor = overlay_edge_env != null and c.strcmp(overlay_edge_env, "1") == 0,
        .overlay_window_clip = overlay_clip_env != null and c.strcmp(overlay_clip_env, "1") == 0,
        .overlay_window_gpu = overlay_window_gpu_env != null and c.strcmp(overlay_window_gpu_env, "1") == 0,
        .overlay_window_probe = overlay_window_env != null and c.strcmp(overlay_window_env, "1") == 0,
        .overlay_pointer = overlay_pointer_env != null and c.strcmp(overlay_pointer_env, "1") == 0,
        .primary_modifier = c.getenv("REDIWM_NATIVE_PRIMARY_MODIFIER") != null,
        .tiled_probe = tiled_env != null and c.strcmp(tiled_env, "1") == 0,
        .overlay_probe = overlay_env != null and c.strcmp(overlay_env, "1") == 0,
        .cursor_probe = cursor_env != null and c.strcmp(cursor_env, "1") == 0,
        .cursor_immediate = cursor_immediate_env != null and c.strcmp(cursor_immediate_env, "1") == 0,
        .causal_enabled = causal_env != null and c.strcmp(causal_env, "1") == 0 and fence_timing,
        .availability_enabled = availability_env != null and c.strcmp(availability_env, "1") == 0 and causal_env != null and c.strcmp(causal_env, "1") == 0 and fence_timing,
        .origin_enabled = origin_env != null and c.strcmp(origin_env, "1") == 0 and availability_env != null and c.strcmp(availability_env, "1") == 0 and causal_env != null and c.strcmp(causal_env, "1") == 0 and fence_timing,
        .writer_floor_enabled = writer_floor_env != null and c.strcmp(writer_floor_env, "1") == 0 and
            causal_env != null and c.strcmp(causal_env, "1") == 0 and fence_timing and
            overlay_live_env != null and c.strcmp(overlay_live_env, "1") == 0 and
            late_env != null and c.strcmp(late_env, "1") == 0 and margin_ms == 0 and
            adaptive_env != null and c.strcmp(adaptive_env, "1") == 0 and
            uncertainty_env != null and c.strcmp(uncertainty_env, "1") == 0,
        .late_enabled = late_env != null and c.strcmp(late_env, "1") == 0,
        .late_budget = .{ .requested_ms = if (margin_ms >= 5 and margin_ms <= 25) margin_ms else 0 },
        .adaptive = .{ .readiness_slack_ns = if (overlay_live_env != null and c.strcmp(overlay_live_env, "1") == 0 and
            uncertainty_env != null and c.strcmp(uncertainty_env, "1") == 0 and guard_env != null and c.strcmp(guard_env, "1") == 0)
            4 * std.time.ns_per_ms else 2 * std.time.ns_per_ms },
        .late_overlay_uncertainty = uncertainty_env != null and c.strcmp(uncertainty_env, "1") == 0,
        .late_adaptive = margin_ms == 0 and adaptive_env != null and c.strcmp(adaptive_env, "1") == 0 and
            (fence_timing or (idle_env != null and c.strcmp(idle_env, "1") == 0)),
        .timing_enabled = target_timing or (timing_env != null and c.strcmp(timing_env, "1") == 0),
        .target_timing_enabled = target_timing,
        .fence_timing_enabled = fence_timing,
    };
    var nodes: c.struct_native_vulkan_nodes = .{};
    const native: c.struct_native_output = .{
        .vulkan_nodes = if (host.gpu_started != null) &nodes else null,
        .model = "KMS",
        .description = "RediWM KMS output",
        .data = &kms,
        .start = start,
        .finish = finish,
        .paint_cursor = paintCursor,
        .outputs = listOutputs,
        .apply_outputs = if (path != null) applyOutputs else null,
        .refresh_gamma = if (path != null) refreshGamma else null,
        .gamma_state = if (path != null) gammaState else null,
    };
    const result = c.run_server(socket, &native);
    if (kms.fd >= 0) _ = c.close(kms.fd);
    return result;
}
