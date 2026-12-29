//! Opt-in, allocation-free physical KMS measurements. Only the kernel's
//! presentation timestamp and sequence describe scanout. Idle sequence gaps
//! are not missed frames; nominal-refresh deadline estimates are diagnostic.
const std = @import("std");
const Origin = @import("native_repaint_origin.zig");
const presentation = @import("native_kms_presentation.zig");
const reporting = @import("native_kms_report.zig");
const ms = std.time.ns_per_ms;
pub const tolerance = ms;

pub const Metric = struct {
    count: u64 = 0,
    total_ns: u64 = 0,
    max_ns: u64 = 0,
    // Whole millisecond bins; the last bin includes all samples >= 64 ms.
    bins: [65]u64 = @splat(0),

    pub fn add(self: *Metric, elapsed: u64) void {
        self.count +|= 1;
        self.total_ns +|= elapsed;
        self.max_ns = @max(self.max_ns, elapsed);
        const index: usize = @intCast(@min(elapsed / ms, self.bins.len - 1));
        self.bins[index] +|= 1;
    }

    pub fn meanUs(self: Metric) u64 {
        return if (self.count == 0) 0 else self.total_ns / self.count / 1000;
    }

    pub fn p95UpperUs(self: Metric) u64 {
        if (self.count == 0) return 0;
        const rank = self.count - self.count / 20;
        var cumulative: u64 = 0;
        for (self.bins, 0..) |count, index| {
            cumulative +|= count;
            if (cumulative >= rank) return if (index == self.bins.len - 1)
                self.max_ns / 1000 + @as(u64, @intFromBool(self.max_ns % 1000 != 0))
            else
                (@as(u64, @intCast(index)) + 1) * 1000;
        }
        unreachable;
    }
};

pub const FenceObservation = union(enum) {
    not_requested,
    export_failed,
    pending,
    query_failed,
    active,
    failed,
    untimed,
    signaled: u64,
};

pub const AtomicKind = enum { legacy, position, rendered, demote };

// Require fresh evidence for every newly written plane. An old signal on
// one reservation must not be hidden by a newer signal on the other.
pub fn mergeWriterEvidence(a: FenceObservation, b: FenceObservation, begin_ns: u64) FenceObservation {
    const validate = struct {
        fn sample(value: FenceObservation, start: u64) FenceObservation {
            return switch (value) {
                .signaled => |t| if (start != 0 and t >= start) value else .untimed,
                else => value,
            };
        }
    }.sample;
    const first = validate(a, begin_ns);
    const second = validate(b, begin_ns);
    if (first == .not_requested) return second;
    if (second == .not_requested) return first;
    if (first != .signaled) return first;
    if (second != .signaled) return second;
    return .{ .signaled = @max(first.signaled, second.signaled) };
}

pub const Outcome = enum { failed, kept, modeset, gpu, bypass, software };
const Publication = struct { at_ns: u64, render_ns: u64, offscreen: bool };
// Diagnostic data only: this is not a second scheduler and cannot retarget
// an atomic request. Preserve the actual arm/fire and dispatch decisions.
pub const ScheduleReason = enum { inactive, no_hold, risk, late_arrival, no_window, timer, elapsed, error_timer };
pub const Schedule = struct {
    reason: ScheduleReason = .inactive,
    decision_ns: u64 = 0,
    move_ns: u64 = 0,
    last_vblank_ns: u64 = 0,
    arm_ns: u64 = 0,
    due_ns: u64 = 0,
    fire_ns: u64 = 0,
    deferred_ns: u64 = 0,
    prior_due_ns: u64 = 0,
    prior_fire_ns: u64 = 0,
    dispatch_ns: u64 = 0,
    requested_margin_ns: u64 = 0,
    position_candidate: bool = false,
    guard_mask: u16 = 0,
    guard_sampled: bool = false,
    guard_eligible: bool = false,
    guard_ns: u64 = 0,
    latest_move_request_ns: u64 = 0,
    latest_move_received_ns: u64 = 0,
    unpublished_repaint_ns: u64 = 0,
    unpublished_origin: Origin.Batch = .{},
    previous_completion_ns: u64 = 0,
    previous_release_ns: u64 = 0,
    previous_callback_done_ns: u64 = 0,
    previous_vblank_ns: u64 = 0,
    availability: Availability = .{},
};
// Exact independent guard failures. More than one guard can be false.
pub const Guard = enum(u4) {
    timer, started, session, single_head, no_move, future_move, stale_move,
    capture_suspended, locked, disabled, software, hdr, transform, bypass, cpu_capture,
};
pub const GuardState = struct {
    timer: bool, started: bool, session: bool, single_head: bool,
    move_ns: u64, at_ns: u64, capture_suspended: bool, locked: bool,
    enabled: bool, gpu: bool, hdr: bool, transform: bool, bypass: bool, cpu_capture: bool,

    pub fn mask(self: GuardState) u16 {
        const failed = [_]bool{ !self.timer, !self.started, !self.session, !self.single_head,
            self.move_ns == 0, self.move_ns != 0 and self.at_ns < self.move_ns,
            self.move_ns != 0 and self.at_ns -| self.move_ns > 100 * ms,
            self.capture_suspended, self.locked, !self.enabled, !self.gpu,
            self.hdr, self.transform, self.bypass, self.cpu_capture };
        var result: u16 = 0;
        for (failed, 0..) |value, index| if (value) {
            result |= @as(u16, 1) << @as(u4, @intCast(index));
        };
        return result;
    }
};

pub const Availability = struct {
    origin: Origin.Batch = .{},
    first_dirty_ns: u64 = 0,
    latest_dirty_ns: u64 = 0,
    first_publication_ns: u64 = 0,
    latest_publication_ns: u64 = 0,
    first_repaint_ns: u64 = 0,
    latest_repaint_ns: u64 = 0,
    first_transaction_ns: u64 = 0,
    latest_transaction_ns: u64 = 0,
    first_request_ns: u64 = 0,
    latest_request_ns: u64 = 0,
    blocked_queue_ns: u64 = 0,

    pub fn dirty(self: *Availability, at: u64, pending_queue: u64) void {
        if (self.first_dirty_ns == 0) self.first_dirty_ns = at;
        self.latest_dirty_ns = at;
        if (pending_queue != 0 and self.blocked_queue_ns == 0) self.blocked_queue_ns = pending_queue;
    }

    pub fn publication(self: *Availability, at: u64, first: u64, latest: u64) void {
        if (self.first_publication_ns == 0) self.first_publication_ns = at;
        self.latest_publication_ns = at;
        if (self.first_repaint_ns == 0) self.first_repaint_ns = first;
        if (latest != 0) self.latest_repaint_ns = latest;
    }

    pub fn transaction(self: *Availability, first: u64, latest: u64) void {
        if (self.first_transaction_ns == 0) self.first_transaction_ns = first;
        if (latest != 0) self.latest_transaction_ns = latest;
    }

    pub fn request(self: *Availability, at: u64) void {
        if (self.first_request_ns == 0) self.first_request_ns = at;
        self.latest_request_ns = at;
    }
};

pub const Shadow = struct {
    completed: u64 = 0,
    classified: u64 = 0,
    matched: u64 = 0,
    later: u64 = 0,
    earlier: u64 = 0,
    risks: u64 = 0,
    unknown: u64 = 0,
    policy: @import("native_kms_late.zig").Adaptive = .{},
    ready: Metric = .{},
    margin_min_ns: u64 = std.math.maxInt(u64),
    margin_under_guard: u64 = 0,
    signal_near: u64 = 0,
    signal_near_late: u64 = 0,

    pub fn observe(self: *Shadow, epoch: u64, period: u64, classified: bool, late: i32, cost: u64, risky: bool) void {
        self.completed += 1;
        if (classified) {
            self.classified += 1;
            if (late == 0) self.matched += 1 else if (late > 0) self.later += 1 else self.earlier += 1;
        }
        if (risky or (classified and late != 0)) self.risks += 1;
        if (!classified or cost == 0) self.unknown += 1;
        if (cost != 0) self.ready.add(cost);
        _ = self.policy.observeOverlay(epoch, period, self.completed, self.risks, self.unknown, cost);
    }
};
const Stages = struct {
    publication: ?Publication = null,
    gpu_render_ns: u64 = 0,
    capture_requested: bool = false,
    capture_staged: bool = false,
    capture_submit_ns: u64 = 0,
    ioctl_return_ns: u64 = 0,
    vblank_ns: u64 = 0,
    fence: FenceObservation = .not_requested,
    atomic: AtomicKind = .legacy,
    schedule: Schedule = .{},
};
pub const Pending = struct { begin_ns: u64, queue_ns: u64, target: ?u32, finish_ns: u64, stages: Stages };
const Outlier = struct {
    pending: Pending,
    sequence: u64,
    kernel_ns: u64,
    callback_ns: u64,
    late: i32,
    long_wait: bool,
};
pub const outlier_limit = 16;

// Snapshot returned by DRM_IOCTL_CRTC_GET_SEQUENCE. The normal legacy
// PageFlip request is unchanged; this only predicts its next sequence.
pub const SequenceSample = struct {
    sequence: u64,
    vblank_ns: u64,
    queried_ns: u64,
};

pub fn expectedNext(period_ns: u64, sample: SequenceSample, before_ns: u64, after_ns: u64) ?u32 {
    if (period_ns <= tolerance or sample.vblank_ns == 0 or sample.queried_ns == 0 or
        before_ns < sample.queried_ns or after_ns < before_ns or
        sample.vblank_ns > sample.queried_ns +| tolerance) return null;
    // Only classify the request if the ioctl returned successfully with a
    // full guard before the nominal next vblank. Near-boundary requests and
    // stale sequence timestamps remain explicitly unclassified.
    const cutoff = sample.vblank_ns +| (period_ns - tolerance);
    if (after_ns > cutoff) return null;
    return @truncate(sample.sequence +% 1);
}
const Presentation = struct {
    sequence: u64,
    time_ns: u64,
    callback_ns: u64,
    deadline_clock: bool,
    near_future: bool,
};

pub const Trace = struct {
    started_ns: u64 = 0,
    refresh_mhz: u32 = 0,
    period_ns: u64 = 0,
    attempt_ns: u64 = 0,
    queue_ns: u64 = 0,
    target_enabled: bool = false,
    fence_enabled: bool = false,
    fence_attempts: u64 = 0,
    fence_export_failures: u64 = 0,
    fence_query_failures: u64 = 0,
    fence_active: u64 = 0,
    fence_errors: u64 = 0,
    fence_untimed: u64 = 0,
    fence_stale: u64 = 0,
    fence_abandoned: u64 = 0,
    fence_before_queue: u64 = 0,
    fence_early: u64 = 0,
    fence_early_late: u64 = 0,
    fence_near: u64 = 0,
    fence_near_late: u64 = 0,
    fence_after: u64 = 0,
    fence_after_late: u64 = 0,
    fence_export_wall: Metric = .{},
    fence_query_wall: Metric = .{},
    fence_completion_wall: Metric = .{},
    // Per-completion reserve input. Zero denotes missing/unsafe evidence.
    adaptive_ready_ns: u64 = 0,
    causal_enabled: bool = false,
    availability_enabled: bool = false,
    origin_enabled: bool = false,
    origin_frames: u64 = 0,
    origin_none: u64 = 0,
    origin_mixed: u64 = 0,
    origin_no_move: u64 = 0,
    origin_no_move_none: u64 = 0,
    origin_calls: u64 = 0,
    origin_conflicts: u64 = 0,
    origin_counts: [Origin.count]u64 = @splat(0),
    origin_details: [std.enums.values(Origin.Detail).len]u64 = @splat(0),
    origin_no_move_counts: [Origin.count]u64 = @splat(0),
    origin_no_move_details: [std.enums.values(Origin.Detail).len]u64 = @splat(0),
    availability: Availability = .{},
    last_completion_ns: u64 = 0,
    last_release_ns: u64 = 0,
    last_callback_done_ns: u64 = 0,
    last_vblank_ns: u64 = 0,
    causal_guard_counts: [std.enums.values(Guard).len]u64 = @splat(0),
    causal_guard_complete: u64 = 0,
    causal_guard_inactive: u64 = 0,
    causal_guard_blocked: u64 = 0,
    causal_guard_conflicts: u64 = 0,
    shadow: [2]Shadow = @splat(.{}),
    causal_reasons: [std.enums.values(ScheduleReason).len]u64 = @splat(0),
    causal_candidates: u64 = 0,
    causal_candidate_writers: u64 = 0,
    causal_timer_late: Metric = .{},
    atomic_completed: [4]u64 = @splat(0),
    atomic_evidence: [4]u64 = @splat(0),
    expected_sequence: ?u32 = null,
    target_queries: u64 = 0,
    target_query_failed: u64 = 0,
    target_guard_rejected: u64 = 0,
    target_eligible: u64 = 0,
    target_matched: u64 = 0,
    target_later: u64 = 0,
    target_earlier: u64 = 0,
    target_abandoned: u64 = 0,
    target_max_late: u64 = 0,
    target_query_wall: Metric = .{},
    latest_publication: ?Publication = null,
    stages: Stages = .{},
    capture_stage_wall: Metric = .{},
    capture_targets: u64 = 0,
    capture_late_targets: u64 = 0,
    offscreen_targets: u64 = 0,
    offscreen_late_targets: u64 = 0,
    outlier_count: u64 = 0,
    outlier_kept: usize = 0,
    outliers: [outlier_limit]Outlier = undefined,
    pending: ?Pending = null,
    previous: ?Presentation = null,
    publishes: u64 = 0,
    coalesced: u64 = 0,
    requests: u64 = 0,
    attempts: u64 = 0,
    kept: u64 = 0,
    modesets: u64 = 0,
    failed: u64 = 0,
    queued: u64 = 0,
    completed: u64 = 0,
    abandoned: u64 = 0,
    gpu: u64 = 0,
    bypass: u64 = 0,
    software: u64 = 0,
    sequence_gaps: u64 = 0,
    sequence_pairs: u64 = 0,
    nonincreasing_sequences: u64 = 0,
    deadline_pairs: u64 = 0,
    near_future_pairs: u64 = 0,
    unclassified_gaps: u64 = 0,
    early_attempt_pairs: u64 = 0,
    early_queue_pairs: u64 = 0,
    early_attempt_gaps: u64 = 0,
    early_queue_gaps: u64 = 0,
    long_queue_waits: u64 = 0,
    invalid_clock: u64 = 0,
    invalid_submit: u64 = 0,
    missing_clock: u64 = 0,
    kernel_before_queue: u64 = 0,
    queue_ahead_max_ns: u64 = 0,
    kernel_after_callback: u64 = 0,
    kernel_ahead_max_ns: u64 = 0,
    submit_wall: Metric = .{},
    primary_wall: Metric = .{},
    queue_wait: Metric = .{},
    dispatch_lag: Metric = .{},
    dispatch_ahead: Metric = .{},

    pub fn writerFloor(self: *const Trace, period: u64, global: u64) @import("native_kms_late.zig").WriterFloor {
        return @import("native_kms_late.zig").writerFloor(period, global, &self.shadow[1].policy);
    }

    pub fn init(started_ns: u64, refresh_mhz: u32) Trace {
        return .{
            .started_ns = started_ns,
            .refresh_mhz = refresh_mhz,
            .period_ns = if (refresh_mhz == 0) 0 else 1_000_000_000_000 / @as(u64, refresh_mhz),
        };
    }

    pub fn publish(self: *Trace, pending_flip: bool) void {
        self.publishes +|= 1;
        if (pending_flip) self.coalesced +|= 1;
    }

    // The KMS publish callback measures the latest scene's offscreen
    // preparation. It may be coalesced while the previous flip is pending.
    pub fn recordPublication(self: *Trace, at_ns: u64, started_ns: u64, offscreen: bool) void {
        if (!self.target_enabled or started_ns == 0 or at_ns < started_ns) return;
        self.latest_publication = .{ .at_ns = at_ns, .render_ns = at_ns - started_ns, .offscreen = offscreen };
    }

    pub fn request(self: *Trace) void {
        self.requests +|= 1;
    }

    pub fn noteDirty(self: *Trace, at: u64, pending: bool) void {
        if (!self.availability_enabled) return;
        const queue = if (pending) if (self.pending) |frame| frame.queue_ns else 0 else 0;
        self.availability.dirty(at, queue);
    }

    pub fn attachSchedule(self: *Trace, value: Schedule) void {
        if (!self.causal_enabled) return;
        self.stages.schedule = value;
        if (!self.availability_enabled) return;
        self.stages.schedule.availability = self.availability;
        self.stages.schedule.previous_completion_ns = self.last_completion_ns;
        self.stages.schedule.previous_release_ns = self.last_release_ns;
        self.stages.schedule.previous_callback_done_ns = self.last_callback_done_ns;
        self.stages.schedule.previous_vblank_ns = self.last_vblank_ns;
        self.availability = .{};
    }

    pub fn begin(self: *Trace, now_ns: u64) void {
        self.attempt_ns = now_ns;
        self.queue_ns = 0;
        self.expected_sequence = null;
        self.stages = .{ .publication = self.latest_publication };
        self.latest_publication = null;
    }

    // Called only after an accepted DRM submission, with the time immediately
    // before the ioctl. A failed GPU submission followed by software fallback
    // therefore records the accepted software request, not the failed one.
    pub fn accepted(self: *Trace, before_ns: u64) void {
        self.queue_ns = before_ns;
    }

    pub fn recordTargetQuery(self: *Trace, started_ns: u64, returned_ns: u64, ok: bool) void {
        self.target_queries +|= 1;
        if (!ok) self.target_query_failed +|= 1;
        if (started_ns != 0 and returned_ns >= started_ns) self.target_query_wall.add(returned_ns - started_ns);
    }

    // A failed ioctl must not carry a target into a later fallback.
    // Called only after the corresponding page flip or atomic commit succeeds.
    pub fn acceptedTarget(self: *Trace, sample: ?SequenceSample, before_ns: u64, after_ns: u64) void {
        self.accepted(before_ns);
        self.stages.ioctl_return_ns = after_ns;
        self.stages.vblank_ns = if (sample) |value| value.vblank_ns else 0;
        self.expected_sequence = if (sample) |value| expectedNext(self.period_ns, value, before_ns, after_ns) else null;
        if (sample != null and self.expected_sequence == null) self.target_guard_rejected +|= 1;
    }

    pub fn acceptedAtomic(self: *Trace, kind: AtomicKind, sample: ?SequenceSample, before_ns: u64, after_ns: u64) void {
        if (self.target_enabled) self.acceptedTarget(sample, before_ns, after_ns) else self.accepted(before_ns);
        self.stages.atomic = kind;
    }

    pub fn fenceExport(self: *Trace, start_ns: u64, end_ns: u64, ok: bool) void {
        self.fence_attempts +|= 1;
        if (!ok) self.fence_export_failures +|= 1;
        if (start_ns != 0 and end_ns >= start_ns) self.fence_export_wall.add(end_ns - start_ns);
        self.stages.fence = if (ok) .pending else .export_failed;
    }

    pub fn fenceObserved(self: *Trace, observation: FenceObservation, start_ns: u64, end_ns: u64) void {
        if (start_ns != 0 and end_ns >= start_ns) self.fence_query_wall.add(end_ns - start_ns);
        if (self.pending) |*pending| pending.stages.fence = observation;
    }

    pub const classifyFence = presentation.classifyFence;
    pub const presented = presentation.presented;

    fn abandon(self: *Trace) void {
        if (self.pending) |pending| {
            self.abandoned +|= 1;
            if (pending.target != null) self.target_abandoned +|= 1;
            if (pending.stages.fence == .pending) self.fence_abandoned +|= 1;
            self.pending = null;
        }
    }

    pub fn finish(self: *Trace, now_ns: u64, outcome: Outcome) void {
        self.attempts +|= 1;
        const valid_clock = self.attempt_ns != 0 and now_ns >= self.attempt_ns;
        if (valid_clock) {
            self.submit_wall.add(now_ns - self.attempt_ns);
        } else {
            self.invalid_clock +|= 1;
            self.invalid_submit +|= 1;
        }
        switch (outcome) {
            .failed => self.failed +|= 1,
            .kept => self.kept +|= 1,
            .modeset => self.modesets +|= 1,
            .gpu, .bypass, .software => {
                self.abandon();
                self.pending = .{ .begin_ns = self.attempt_ns, .queue_ns = self.queue_ns, .target = self.expected_sequence, .finish_ns = now_ns, .stages = self.stages };
                self.queued +|= 1;
                if (self.expected_sequence != null) self.target_eligible +|= 1;
                if (valid_clock) {
                    self.primary_wall.add(now_ns - self.attempt_ns);
                    if (self.stages.capture_staged) self.capture_stage_wall.add(self.stages.capture_submit_ns);
                }
                switch (outcome) {
                    .gpu => self.gpu +|= 1,
                    .bypass => self.bypass +|= 1,
                    .software => self.software +|= 1,
                    else => unreachable,
                }
            },
        }
    }

    /// The frame did not wait for a refresh. It says nothing about deadlines,
    /// and neither does the gap to the next frame that does.
    pub fn immediate(self: *Trace) void {
        if (self.pending != null) self.completed +|= 1;
        self.pending = null;
        self.previous = null;
        self.adaptive_ready_ns = 0;
    }

    pub fn stop(self: *Trace) void {
        self.abandon();
    }

    pub const report = reporting.report;
};

test {
    _ = @import("native_kms_timing_tests.zig");
}
