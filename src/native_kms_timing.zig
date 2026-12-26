//! Opt-in, allocation-free physical KMS measurements. Only the kernel's
//! presentation timestamp and sequence describe scanout. Idle sequence gaps
//! are not missed frames; nominal-refresh deadline estimates are diagnostic.
const std = @import("std");
const Origin = @import("native_repaint_origin.zig");
const ms = std.time.ns_per_ms;
const tolerance = ms;

const Metric = struct {
    count: u64 = 0,
    total_ns: u64 = 0,
    max_ns: u64 = 0,
    // Whole millisecond bins; the last bin includes all samples >= 64 ms.
    bins: [65]u64 = @splat(0),

    fn add(self: *Metric, elapsed: u64) void {
        self.count +|= 1;
        self.total_ns +|= elapsed;
        self.max_ns = @max(self.max_ns, elapsed);
        const index: usize = @intCast(@min(elapsed / ms, self.bins.len - 1));
        self.bins[index] +|= 1;
    }

    fn meanUs(self: Metric) u64 {
        return if (self.count == 0) 0 else self.total_ns / self.count / 1000;
    }

    fn p95UpperUs(self: Metric) u64 {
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

const Shadow = struct {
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

    fn observe(self: *Shadow, epoch: u64, period: u64, classified: bool, late: i32, cost: u64, risky: bool) void {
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
const Pending = struct { begin_ns: u64, queue_ns: u64, target: ?u32, finish_ns: u64, stages: Stages };
const Outlier = struct {
    pending: Pending,
    sequence: u64,
    kernel_ns: u64,
    callback_ns: u64,
    late: i32,
    long_wait: bool,
};
const outlier_limit = 16;

// Snapshot returned by DRM_IOCTL_CRTC_GET_SEQUENCE. The normal legacy
// PageFlip request is unchanged; this only predicts its next sequence.
pub const SequenceSample = struct {
    sequence: u64,
    vblank_ns: u64,
    queried_ns: u64,
};

fn expectedNext(period_ns: u64, sample: SequenceSample, before_ns: u64, after_ns: u64) ?u32 {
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

    fn classifyFence(self: *Trace, submitted: Pending, kernel_ns: u64, callback_ns: u64, late: i32) void {
        switch (submitted.stages.fence) {
            .not_requested, .export_failed => {},
            .pending, .query_failed => self.fence_query_failures +|= 1,
            .active => self.fence_active +|= 1,
            .failed => self.fence_errors +|= 1,
            .untimed => self.fence_untimed +|= 1,
            .signaled => |timestamp| {
                // A reservation may contain an old or already-completed
                // fence after a synchronous render. Do not assign that old
                // timestamp to the current GPU submission.
                if (submitted.begin_ns == 0 or kernel_ns == 0 or callback_ns == 0 or
                    timestamp < submitted.begin_ns or timestamp > kernel_ns +| tolerance or timestamp > callback_ns +| tolerance) {
                    self.fence_stale +|= 1;
                    return;
                }
                self.fence_completion_wall.add(timestamp - submitted.begin_ns);
                if (submitted.queue_ns != 0 and timestamp <= submitted.queue_ns) self.fence_before_queue +|= 1;
                if (submitted.target == null or submitted.stages.vblank_ns == 0) return;
                const deadline = submitted.stages.vblank_ns +| self.period_ns;
                if (timestamp <= deadline -| tolerance) {
                    self.fence_early +|= 1;
                    if (late == 0 and submitted.finish_ns >= submitted.begin_ns)
                        self.adaptive_ready_ns = @max(timestamp - submitted.begin_ns, submitted.finish_ns - submitted.begin_ns);
                    if (late > 0) self.fence_early_late +|= 1;
                } else if (timestamp > deadline +| tolerance) {
                    self.fence_after +|= 1;
                    if (late > 0) self.fence_after_late +|= 1;
                } else {
                    self.fence_near +|= 1;
                    if (late > 0) self.fence_near_late +|= 1;
                }
            },
        }
    }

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

    pub fn presented(self: *Trace, sequence: u64, kernel_ns: u64, callback_ns: u64) void {
        const submitted = self.pending orelse return;
        self.pending = null;
        self.completed +|= 1;
        self.adaptive_ready_ns = 0;
        var late: i32 = 0;
        if (submitted.target) |target| {
            const capture = submitted.stages.capture_requested or submitted.stages.capture_staged;
            const offscreen = if (submitted.stages.publication) |pub_info| pub_info.offscreen else false;
            if (capture) self.capture_targets +|= 1;
            if (offscreen) self.offscreen_targets +|= 1;
            // Page flip events expose a 32-bit sequence. Compare modulo
            // that width, including wrap from 0xffffffff to zero.
            const delta: i32 = @bitCast(@as(u32, @truncate(sequence)) -% target);
            late = delta;
            if (delta == 0) {
                self.target_matched +|= 1;
            } else if (delta > 0) {
                self.target_later +|= 1;
                if (capture) self.capture_late_targets +|= 1;
                if (offscreen) self.offscreen_late_targets +|= 1;
                self.target_max_late = @max(self.target_max_late, @as(u64, @intCast(delta)));
            } else {
                self.target_earlier +|= 1;
            }
        }
        const old_near = self.fence_near;
        const old_near_late = self.fence_near_late;
        const old_risks = if (self.causal_enabled) self.fence_near +| self.fence_after +| self.fence_active +| self.fence_errors else 0;
        if (self.fence_enabled) self.classifyFence(submitted, kernel_ns, callback_ns, late);
        const queue_known = submitted.queue_ns != 0 and kernel_ns != 0;
        const callback_known = callback_ns != 0 and kernel_ns != 0;
        const queue_valid = queue_known and kernel_ns >= submitted.queue_ns;
        const callback_valid = callback_known and callback_ns >= kernel_ns;
        const valid = queue_valid and callback_valid;
        const long_wait = queue_valid and self.period_ns != 0 and kernel_ns - submitted.queue_ns > self.period_ns +| tolerance;
        if (self.target_enabled and (late != 0 or long_wait)) {
            self.outlier_count +|= 1;
            if (self.outlier_kept < self.outliers.len) {
                self.outliers[self.outlier_kept] = .{
                    .pending = submitted,
                    .sequence = sequence,
                    .kernel_ns = kernel_ns,
                    .callback_ns = callback_ns,
                    .late = late,
                    .long_wait = long_wait,
                };
                self.outlier_kept += 1;
            }
        }
        // A DRM vblank timestamp can slightly lead delivery of its event
        // (observed on physical Renoir). Preserve that signed discrepancy.
        // Accept only an explicitly bounded lead for guarded nominal-period
        // estimates, not for a nonnegative dispatch-latency measurement.
        const near_future = callback_known and callback_ns < kernel_ns and kernel_ns - callback_ns <= tolerance;
        const deadline_clock = queue_valid and (callback_valid or near_future) and
            submitted.begin_ns != 0 and submitted.queue_ns >= submitted.begin_ns and callback_ns >= submitted.queue_ns;
        if (submitted.stages.atomic != .legacy) {
            const kind = @intFromEnum(submitted.stages.atomic);
            self.atomic_completed[kind] += 1;
            // Position-only commits change no framebuffer contents. Their
            // whole CPU submission is the cost, but only a matched, guarded
            // target with a valid clock qualifies. Rendered/demotion frames
            // still require fresh writer-fence evidence.
            if (submitted.stages.atomic == .position and self.fence_enabled and
                submitted.target != null and late == 0 and deadline_clock and
                submitted.finish_ns >= submitted.begin_ns and submitted.finish_ns <= kernel_ns)
                self.adaptive_ready_ns = @max(1, submitted.finish_ns - submitted.begin_ns);
            if (!deadline_clock) self.adaptive_ready_ns = 0;
            if (self.adaptive_ready_ns != 0) self.atomic_evidence[kind] += 1;
        }
        if (self.causal_enabled) {
            const sched = submitted.stages.schedule;
            if (self.availability_enabled and sched.guard_sampled) {
                self.causal_guard_complete += 1;
                if (sched.guard_eligible != (sched.guard_mask == 0)) self.causal_guard_conflicts += 1;
                if (sched.guard_mask != 0) self.causal_guard_inactive += 1;
                for (&self.causal_guard_counts, 0..) |*count, index| if (sched.guard_mask & (@as(u16, 1) << @as(u4, @intCast(index))) != 0) {
                    count.* += 1;
                };
            }
            if (self.origin_enabled) {
                const avail = sched.availability;
                const batch = avail.origin;
                const no_move = sched.guard_sampled and sched.guard_mask == @as(u16, 1) << @as(u4, @intFromEnum(Guard.no_move));
                self.origin_frames += 1;
                if (no_move) self.origin_no_move += 1;
                if (no_move and batch.calls == 0) self.origin_no_move_none += 1;
                if (batch.calls == 0) self.origin_none += 1;
                if (@popCount(batch.mask) > 1) self.origin_mixed += 1;
                self.origin_calls +|= batch.calls;
                if ((batch.calls != 0) != (avail.first_repaint_ns != 0) or
                    (batch.calls == 0) != (batch.mask == 0) or
                    (batch.calls != 0 and (batch.mask & (@as(u64, 1) << @intFromEnum(batch.first)) == 0 or
                    batch.mask & (@as(u64, 1) << @intFromEnum(batch.latest)) == 0)))
                    self.origin_conflicts += 1;
                for (&self.origin_counts, 0..) |*value, index| {
                    if (batch.mask & (@as(u64, 1) << @as(u6, @intCast(index))) != 0) {
                        value.* += 1;
                        if (no_move) self.origin_no_move_counts[index] += 1;
                    }
                }
                for (&self.origin_details, 0..) |*value, index| {
                    if (batch.detail & (@as(u32, 1) << @as(u5, @intCast(index))) != 0) {
                        value.* += 1;
                        if (no_move) self.origin_no_move_details[index] += 1;
                    }
                }
            }
            if (self.availability_enabled) {
                if (sched.availability.blocked_queue_ns != 0) self.causal_guard_blocked += 1;
                self.last_completion_ns = callback_ns;
                self.last_vblank_ns = kernel_ns;
            }
            const class: usize = if (submitted.stages.atomic == .position) 0 else 1;
            self.causal_reasons[@intFromEnum(sched.reason)] += 1;
            if (sched.position_candidate) {
                self.causal_candidates += 1;
                if (class == 1) self.causal_candidate_writers += 1;
            }
            if (sched.due_ns != 0 and sched.fire_ns >= sched.due_ns)
                self.causal_timer_late.add(sched.fire_ns - sched.due_ns);
            const cost = if (deadline_clock) self.adaptive_ready_ns else 0;
            const shadow = &self.shadow[class];
            shadow.observe(self.started_ns, self.period_ns, submitted.target != null, late, cost,
                self.fence_near +| self.fence_after +| self.fence_active +| self.fence_errors != old_risks or long_wait);
            if (submitted.target != null and submitted.stages.vblank_ns != 0) {
                const nominal = submitted.stages.vblank_ns +| self.period_ns;
                const margin = nominal -| submitted.stages.ioctl_return_ns;
                shadow.margin_min_ns = @min(shadow.margin_min_ns, margin);
                if (margin < shadow.policy.readiness_slack_ns) shadow.margin_under_guard += 1;
                // Use the same freshness and deadline checks as the actual
                // fence classification, not a second interpretation.
                shadow.signal_near += self.fence_near - old_near;
                shadow.signal_near_late += self.fence_near_late - old_near_late;
            }
        }
        // Validate each interval separately. A kernel timestamp preceding
        // submission may still give a usable callback-lag measurement.
        if (queue_valid) {
            const wait = kernel_ns - submitted.queue_ns;
            self.queue_wait.add(wait);
            if (long_wait) self.long_queue_waits +|= 1;
        } else if (queue_known) {
            self.kernel_before_queue +|= 1;
            self.queue_ahead_max_ns = @max(self.queue_ahead_max_ns, submitted.queue_ns - kernel_ns);
        }
        if (callback_valid) {
            self.dispatch_lag.add(callback_ns - kernel_ns);
        } else if (callback_known) {
            self.kernel_after_callback +|= 1;
            const ahead = kernel_ns - callback_ns;
            self.kernel_ahead_max_ns = @max(self.kernel_ahead_max_ns, ahead);
            self.dispatch_ahead.add(ahead);
        }
        if (!queue_known or !callback_known) self.missing_clock +|= 1;
        if (!valid) self.invalid_clock +|= 1;
        var forward = true;
        if (self.previous) |prior| {
            if (sequence > prior.sequence) {
                self.sequence_pairs +|= 1;
                const gap = sequence - prior.sequence - 1;
                self.sequence_gaps +|= gap;
                // Kernel sequence gaps are independent of the clock. Only
                // classify deadlines if both timestamps are usable, and the
                // next attempt began after the previous flip event. A slightly
                // early event may precede the previous estimated vblank.
                if (deadline_clock and prior.deadline_clock and kernel_ns > prior.time_ns and
                    self.period_ns > tolerance and submitted.begin_ns >= prior.callback_ns)
                {
                    self.deadline_pairs +|= 1;
                    if (near_future or prior.near_future) self.near_future_pairs +|= 1;
                    // A full 1 ms margin remains between a request deemed
                    // early and the nominal deadline. Late/idle pairs do not
                    // count as missed refreshes.
                    const cutoff = prior.time_ns +| (self.period_ns - tolerance);
                    if (submitted.begin_ns <= cutoff) {
                        self.early_attempt_pairs +|= 1;
                        self.early_attempt_gaps +|= gap;
                    }
                    if (submitted.queue_ns <= cutoff) {
                        self.early_queue_pairs +|= 1;
                        self.early_queue_gaps +|= gap;
                    }
                } else {
                    self.unclassified_gaps +|= gap;
                }
            } else {
                self.nonincreasing_sequences +|= 1;
                forward = false;
            }
        }
        self.previous = .{
            .sequence = sequence,
            .time_ns = kernel_ns,
            .callback_ns = callback_ns,
            .deadline_clock = deadline_clock and forward,
            .near_future = near_future,
        };
    }

    pub fn stop(self: *Trace) void {
        self.abandon();
    }

    pub fn report(self: *const Trace, head: u32, connector: u32, end_ns: u64) void {
        std.debug.print("clint-kms head={d} connector={d} refresh_mhz={d} elapsed_ms={d} publishes={d} coalesced={d} requests={d} attempts={d} kept={d} modesets={d} failed={d} queued={d} completed={d} abandoned={d} gpu={d} bypass={d} software={d} sequence_gaps={d} early_attempt_gaps={d} early_queue_gaps={d} long_queue_waits={d} invalid_clock={d} invalid_submit={d} missing_clock={d} kernel_before_queue={d} queue_ahead_max_us={d} kernel_after_callback={d} kernel_ahead_max_us={d}\n", .{
            head, connector, self.refresh_mhz, (end_ns -| self.started_ns) / ms, self.publishes, self.coalesced, self.requests, self.attempts, self.kept, self.modesets, self.failed, self.queued, self.completed, self.abandoned, self.gpu, self.bypass, self.software, self.sequence_gaps, self.early_attempt_gaps, self.early_queue_gaps, self.long_queue_waits, self.invalid_clock, self.invalid_submit, self.missing_clock, self.kernel_before_queue, self.queue_ahead_max_ns / 1000, self.kernel_after_callback, self.kernel_ahead_max_ns / 1000,
        });
        std.debug.print("clint-kms-deadlines head={d} connector={d} sequence_pairs={d} nonincreasing_sequences={d} deadline_pairs={d} near_future_pairs={d} unclassified_pairs={d} unclassified_gaps={d} early_attempt_pairs={d} early_queue_pairs={d} dispatch_ahead_samples={d} dispatch_ahead_mean_us={d} dispatch_ahead_max_us={d}\n", .{
            head, connector, self.sequence_pairs, self.nonincreasing_sequences, self.deadline_pairs, self.near_future_pairs, self.sequence_pairs -| self.deadline_pairs, self.unclassified_gaps, self.early_attempt_pairs, self.early_queue_pairs, self.dispatch_ahead.count, self.dispatch_ahead.meanUs(), self.dispatch_ahead.max_ns / 1000,
        });
        if (self.target_enabled) std.debug.print("clint-kms-target head={d} connector={d} queries={d} query_failed={d} query_samples={d} query_mean_us={d} query_max_us={d} guard_rejected={d} eligible={d} unclassified={d} matched={d} later={d} earlier={d} abandoned={d} max_late_sequences={d}\n", .{
            head, connector, self.target_queries, self.target_query_failed, self.target_query_wall.count, self.target_query_wall.meanUs(), self.target_query_wall.max_ns / 1000, self.target_guard_rejected, self.target_eligible, self.queued -| self.target_eligible, self.target_matched, self.target_later, self.target_earlier, self.target_abandoned, self.target_max_late,
        });
        if (self.atomic_completed[1] + self.atomic_completed[2] + self.atomic_completed[3] != 0)
            std.debug.print("clint-kms-atomic head={d} connector={d} position={d} rendered={d} demote={d} position_evidence={d} rendered_evidence={d} demote_evidence={d}\n", .{
                head, connector, self.atomic_completed[1], self.atomic_completed[2], self.atomic_completed[3],
                self.atomic_evidence[1], self.atomic_evidence[2], self.atomic_evidence[3],
            });
        if (self.fence_enabled) std.debug.print("clint-kms-fence head={d} connector={d} attempts={d} export_failed={d} query_failed={d} active={d} errors={d} untimed={d} stale={d} abandoned={d} timed={d} before_queue={d} early={d} early_late={d} near={d} near_late={d} after={d} after_late={d} export_mean_us={d} export_max_us={d} query_mean_us={d} query_max_us={d} ready_mean_us={d} ready_p95_upper_us={d} ready_max_us={d}\n", .{
            head, connector, self.fence_attempts, self.fence_export_failures, self.fence_query_failures, self.fence_active, self.fence_errors, self.fence_untimed, self.fence_stale, self.fence_abandoned, self.fence_completion_wall.count, self.fence_before_queue, self.fence_early, self.fence_early_late, self.fence_near, self.fence_near_late, self.fence_after, self.fence_after_late, self.fence_export_wall.meanUs(), self.fence_export_wall.max_ns / 1000, self.fence_query_wall.meanUs(), self.fence_query_wall.max_ns / 1000, self.fence_completion_wall.meanUs(), self.fence_completion_wall.p95UpperUs(), self.fence_completion_wall.max_ns / 1000,
        });
        if (self.causal_enabled) {
            for (self.shadow, [_][]const u8{ "position", "writer" }) |state, name| {
                std.debug.print("clint-causal-shadow class={s} completed={d} classified={d} matched={d} later={d} earlier={d} unknown={d} risks={d} healthy={d} widened={d} tightened={d} min_us={d} max_us={d} final_us={d} ready_samples={d} ready_p95_upper_us={d} ready_max_us={d} margin_min_us={d} margin_under_guard={d} signal_near={d} signal_near_late={d}\n", .{
                    name, state.completed, state.classified, state.matched, state.later, state.earlier, state.unknown, state.risks, state.policy.healthy, state.policy.widened, state.policy.tightened, state.policy.min_ns / 1000, state.policy.max_ns / 1000, state.policy.margin_ns / 1000, state.ready.count, state.ready.p95UpperUs(), state.ready.max_ns / 1000, if (state.margin_min_ns == std.math.maxInt(u64)) 0 else state.margin_min_ns / 1000, state.margin_under_guard, state.signal_near, state.signal_near_late,
                });
            }
            for (self.causal_reasons, 0..) |count, i|
                std.debug.print("clint-causal-reason reason={s} completed={d}\n", .{ @tagName(@as(ScheduleReason, @enumFromInt(i))), count });
            if (self.availability_enabled) {
                std.debug.print("clint-guard-coverage sampled={d} inactive={d} blocked={d} conflicts={d}\n", .{ self.causal_guard_complete, self.causal_guard_inactive, self.causal_guard_blocked, self.causal_guard_conflicts });
                for (self.causal_guard_counts, 0..) |count, index|
                    std.debug.print("clint-guard-count guard={s} completed={d}\n", .{ @tagName(@as(Guard, @enumFromInt(index))), count });
            }
            if (self.origin_enabled) {
                std.debug.print("clint-origin-coverage sampled={d} none={d} mixed={d} calls={d} conflicts={d} no_move_only={d} no_move_none={d}\n", .{
                    self.origin_frames, self.origin_none, self.origin_mixed, self.origin_calls, self.origin_conflicts, self.origin_no_move, self.origin_no_move_none,
                });
                for (self.origin_counts, 0..) |value, index| std.debug.print("clint-origin-count id={d} site={s} completed={d} no_move_only={d}\n", .{ index, @tagName(@as(Origin.Site, @enumFromInt(index))), value, self.origin_no_move_counts[index] });
                for (self.origin_details, 0..) |value, index| std.debug.print("clint-origin-detail id={d} detail={s} completed={d} no_move_only={d}\n", .{ index, @tagName(@as(Origin.Detail, @enumFromInt(index))), value, self.origin_no_move_details[index] });
            }
            std.debug.print("clint-causal-coverage candidates={d} candidate_writers={d} timer_late_samples={d} timer_late_max_us={d}\n", .{
                self.causal_candidates, self.causal_candidate_writers, self.causal_timer_late.count, self.causal_timer_late.max_ns / 1000,
            });
        }
        if (self.target_enabled) {
            std.debug.print("clint-kms-outliers head={d} connector={d} capture_targets={d} capture_late={d} offscreen_targets={d} offscreen_late={d} outliers={d} retained={d} omitted={d} capture_stage_samples={d} capture_stage_mean_us={d} capture_stage_p95_upper_us={d} capture_stage_max_us={d}\n", .{
                head, connector, self.capture_targets, self.capture_late_targets, self.offscreen_targets, self.offscreen_late_targets, self.outlier_count, self.outlier_kept, self.outlier_count -| @as(u64, @intCast(self.outlier_kept)), self.capture_stage_wall.count, self.capture_stage_wall.meanUs(), self.capture_stage_wall.p95UpperUs(), self.capture_stage_wall.max_ns / 1000,
            });
            for (self.outliers[0..self.outlier_kept]) |event| {
                const frame = event.pending;
                const stage = frame.stages;
                const pub_info = stage.publication;
                const expected = frame.target orelse 0;
                std.debug.print("clint-kms-outlier head={d} connector={d} seq={d} target_known={d} expected={d} delta={d} long_wait={d} capture_requested={d} capture_staged={d} scene_known={d} offscreen={d} scene_us={d} publish_age_us={d} prequeue_us={d} gpu_render_us={d} ioctl_us={d} capture_submit_us={d} submit_us={d} margin_us={d} queue_us={d} callback_lag_us={d} callback_ahead_us={d}\n", .{
                    head, connector, event.sequence, @intFromBool(frame.target != null), expected, event.late, @intFromBool(event.long_wait), @intFromBool(stage.capture_requested), @intFromBool(stage.capture_staged), @intFromBool(pub_info != null), @intFromBool(if (pub_info) |p| p.offscreen else false), if (pub_info) |p| p.render_ns / 1000 else 0, if (pub_info) |p| elapsedUs(p.at_ns, frame.begin_ns) else 0, elapsedUs(frame.begin_ns, frame.queue_ns), stage.gpu_render_ns / 1000, elapsedUs(frame.queue_ns, stage.ioctl_return_ns), stage.capture_submit_ns / 1000, elapsedUs(frame.begin_ns, frame.finish_ns), if (frame.target != null) elapsedUs(stage.ioctl_return_ns, stage.vblank_ns +| self.period_ns) else 0, elapsedUs(frame.queue_ns, event.kernel_ns), elapsedUs(event.kernel_ns, event.callback_ns), elapsedUs(event.callback_ns, event.kernel_ns),
                });
                if (self.causal_enabled) {
                    const sched = stage.schedule;
                    std.debug.print("clint-causal-outlier seq={d} class={s} reason={s} candidate={d} decision_ns={d} move_ns={d} last_vblank_ns={d} arm_ns={d} due_ns={d} fire_ns={d} deferred_ns={d} prior_due_ns={d} prior_fire_ns={d} dispatch_ns={d} begin_ns={d} queue_ns={d} return_ns={d} pub_ns={d} margin_requested_ns={d} nominal_ns={d} signal_ns={d} kernel_ns={d}\n", .{
                        event.sequence, @tagName(stage.atomic), @tagName(sched.reason), @intFromBool(sched.position_candidate), sched.decision_ns, sched.move_ns, sched.last_vblank_ns, sched.arm_ns, sched.due_ns, sched.fire_ns, sched.deferred_ns, sched.prior_due_ns, sched.prior_fire_ns, sched.dispatch_ns, frame.begin_ns, frame.queue_ns, stage.ioctl_return_ns, if (pub_info) |p| p.at_ns else 0, sched.requested_margin_ns, if (frame.target != null) stage.vblank_ns +| self.period_ns else 0, if (stage.fence == .signaled) stage.fence.signaled else 0, event.kernel_ns,
                    });
                }
                if (self.availability_enabled) {
                    const sched = stage.schedule;
                    const avail = sched.availability;
                    std.debug.print("clint-guard-outlier seq={d} sampled={d} eligible={d} mask={d} guard_ns={d} move_request_ns={d} move_received_ns={d} first_dirty_ns={d} latest_dirty_ns={d} first_pub_ns={d} latest_pub_ns={d} first_repaint_ns={d} latest_repaint_ns={d} first_transaction_ns={d} latest_transaction_ns={d} first_request_ns={d} latest_request_ns={d} unpublished_repaint_ns={d} blocked_queue_ns={d} previous_completion_ns={d} previous_release_ns={d} previous_callback_done_ns={d} previous_vblank_ns={d}\n", .{
                        event.sequence, @intFromBool(sched.guard_sampled), @intFromBool(sched.guard_eligible), sched.guard_mask, sched.guard_ns, sched.latest_move_request_ns, sched.latest_move_received_ns,
                        avail.first_dirty_ns, avail.latest_dirty_ns, avail.first_publication_ns, avail.latest_publication_ns, avail.first_repaint_ns, avail.latest_repaint_ns,
                        avail.first_transaction_ns, avail.latest_transaction_ns, avail.first_request_ns, avail.latest_request_ns, sched.unpublished_repaint_ns, avail.blocked_queue_ns, sched.previous_completion_ns, sched.previous_release_ns, sched.previous_callback_done_ns, sched.previous_vblank_ns,
                    });
                }
                if (self.origin_enabled) {
                    const batch = stage.schedule.availability.origin;
                    const waiting = stage.schedule.unpublished_origin;
                    std.debug.print("clint-origin-outlier seq={d} calls={d} mask={d} first={s} latest={s} detail={d} unpublished_calls={d} unpublished_mask={d} unpublished_first={s} unpublished_latest={s} unpublished_detail={d}\n", .{
                        event.sequence, batch.calls, batch.mask, @tagName(batch.first), @tagName(batch.latest), batch.detail,
                        waiting.calls, waiting.mask, @tagName(waiting.first), @tagName(waiting.latest), waiting.detail,
                    });
                }
                if (self.fence_enabled) std.debug.print("clint-kms-fence-outlier head={d} connector={d} seq={d} status={s} signal_ns={d} begin_ns={d} nominal_deadline_ns={d} kernel_ns={d}\n", .{
                    head, connector, event.sequence, @tagName(stage.fence), if (stage.fence == .signaled) stage.fence.signaled else 0, frame.begin_ns, if (frame.target != null) stage.vblank_ns +| self.period_ns else 0, event.kernel_ns,
                });
            }
        }
        std.debug.print("clint-kms-latency head={d} connector={d} submit_samples={d} submit_mean_us={d} submit_p95_upper_us={d} submit_max_us={d} primary_samples={d} primary_mean_us={d} primary_p95_upper_us={d} primary_max_us={d} queue_samples={d} queue_mean_us={d} queue_p95_upper_us={d} queue_max_us={d} dispatch_samples={d} dispatch_mean_us={d} dispatch_p95_upper_us={d} dispatch_max_us={d}\n", .{
            head, connector, self.submit_wall.count, self.submit_wall.meanUs(), self.submit_wall.p95UpperUs(), self.submit_wall.max_ns / 1000, self.primary_wall.count, self.primary_wall.meanUs(), self.primary_wall.p95UpperUs(), self.primary_wall.max_ns / 1000, self.queue_wait.count, self.queue_wait.meanUs(), self.queue_wait.p95UpperUs(), self.queue_wait.max_ns / 1000, self.dispatch_lag.count, self.dispatch_lag.meanUs(), self.dispatch_lag.p95UpperUs(), self.dispatch_lag.max_ns / 1000,
        });
    }
};

fn elapsedUs(start_ns: u64, end_ns: u64) u64 {
    return if (start_ns != 0 and end_ns >= start_ns) (end_ns - start_ns) / 1000 else 0;
}

fn flip(trace: *Trace, begin_ms: u64, queue_ms: u64, done_ms: u64, sequence: u64, present_ms: u64, callback_ms: u64) void {
    trace.begin(begin_ms * ms);
    trace.accepted(queue_ms * ms);
    trace.finish(done_ms * ms, .gpu);
    trace.presented(sequence, present_ms * ms, callback_ms * ms);
}

test "native KMS timing excludes idle gaps and separates early render and queue gaps" {
    var trace = Trace.init(100 * ms, 60_000);
    flip(&trace, 200, 201, 202, 10, 210, 211);
    flip(&trace, 1206, 1207, 1208, 70, 1210, 1211); // idle sequence gap
    try std.testing.expectEqual(@as(u64, 59), trace.sequence_gaps);
    try std.testing.expectEqual(@as(u64, 0), trace.early_attempt_gaps);
    try std.testing.expectEqual(@as(u64, 0), trace.early_queue_gaps);
    flip(&trace, 1212, 1214, 1215, 72, 1243, 1244); // queued before the next nominal vblank
    flip(&trace, 1245, 1270, 1271, 74, 1277, 1278); // began early, queued late
    try std.testing.expectEqual(@as(u64, 61), trace.sequence_gaps);
    try std.testing.expectEqual(@as(u64, 3), trace.deadline_pairs);
    try std.testing.expectEqual(@as(u64, 2), trace.early_attempt_pairs);
    try std.testing.expectEqual(@as(u64, 1), trace.early_queue_pairs);
    try std.testing.expectEqual(@as(u64, 0), trace.unclassified_gaps);
    try std.testing.expectEqual(@as(u64, 2), trace.early_attempt_gaps);
    try std.testing.expectEqual(@as(u64, 1), trace.early_queue_gaps);
    try std.testing.expectEqual(@as(u64, 1), trace.long_queue_waits);
    try std.testing.expectEqual(@as(u64, 4), trace.completed);
    try std.testing.expectEqual(@as(u64, 29 * ms), trace.queue_wait.max_ns);
    try std.testing.expectEqual(@as(u64, 1 * ms), trace.dispatch_lag.max_ns);
}

test "native KMS timing counts kept frames, cancellation and invalid clocks without inventing flips" {
    var trace = Trace.init(ms, 60_000);
    trace.publish(false);
    trace.publish(true);
    trace.request();
    trace.begin(2 * ms);
    trace.finish(3 * ms, .kept);
    trace.begin(4 * ms);
    trace.accepted(5 * ms);
    trace.finish(6 * ms, .software);
    trace.presented(4, 3 * ms, 7 * ms);
    trace.begin(8 * ms);
    trace.accepted(9 * ms);
    trace.finish(10 * ms, .bypass);
    trace.stop();
    trace.stop();
    try std.testing.expectEqual(@as(u64, 2), trace.publishes);
    try std.testing.expectEqual(@as(u64, 1), trace.coalesced);
    try std.testing.expectEqual(@as(u64, 1), trace.kept);
    try std.testing.expectEqual(@as(u64, 2), trace.queued);
    try std.testing.expectEqual(@as(u64, 1), trace.completed);
    try std.testing.expectEqual(@as(u64, 1), trace.abandoned);
    try std.testing.expectEqual(@as(u64, 1), trace.invalid_clock);
    try std.testing.expectEqual(@as(u64, 0), trace.queue_wait.count);
    try std.testing.expectEqual(@as(u64, 1), trace.kernel_before_queue);
    try std.testing.expectEqual(@as(u64, 2 * ms), trace.queue_ahead_max_ns);
    try std.testing.expectEqual(@as(u64, 1), trace.dispatch_lag.count);
    try std.testing.expectEqual(@as(u64, 4 * ms), trace.dispatch_lag.max_ns);
}

test "native KMS timing histogram is bounded and retains long stalls" {
    var metric: Metric = .{};
    for (0..19) |_| metric.add(2 * ms);
    metric.add(2000 * ms);
    try std.testing.expectEqual(@as(u64, 3000), metric.p95UpperUs());
    try std.testing.expectEqual(@as(u64, 2000 * ms), metric.max_ns);
    metric.add(2100 * ms);
    try std.testing.expectEqual(@as(u64, 2_100_000), metric.p95UpperUs());
}

test "native KMS timing preserves valid queue samples when the kernel reports a future vblank" {
    var trace = Trace.init(ms, 60_000);
    flip(&trace, 2, 3, 4, 10, 7, 6);
    try std.testing.expectEqual(@as(u64, 1), trace.kernel_after_callback);
    try std.testing.expectEqual(@as(u64, ms), trace.kernel_ahead_max_ns);
    try std.testing.expectEqual(@as(u64, 1), trace.queue_wait.count);
    try std.testing.expectEqual(@as(u64, 0), trace.dispatch_lag.count);
    trace.begin(8 * ms);
    trace.finish(9 * ms, .gpu); // no accepted timestamp
    trace.presented(11, 10 * ms, 11 * ms);
    try std.testing.expectEqual(@as(u64, 1), trace.missing_clock);
    try std.testing.expectEqual(@as(u64, 2), trace.invalid_clock);
    try std.testing.expectEqual(@as(u64, 1), trace.dispatch_lag.count);
}

test "native KMS timing classifies bounded early events without inventing positive dispatch lag" {
    var trace = Trace.init(ms, 60_000);
    const us = std.time.ns_per_us;
    trace.begin(100 * ms);
    trace.accepted(101 * ms);
    trace.finish(102 * ms, .gpu);
    trace.presented(10, 110 * ms, 110 * ms - 150 * us);

    // The next attempt starts after the event, but 100 us before the
    // previous estimated vblank. It must not be excluded on that basis.
    trace.begin(110 * ms - 100 * us);
    trace.accepted(111 * ms);
    trace.finish(112 * ms, .gpu);
    trace.presented(12, 143 * ms, 143 * ms - 170 * us);
    try std.testing.expectEqual(@as(u64, 1), trace.deadline_pairs);
    try std.testing.expectEqual(@as(u64, 1), trace.near_future_pairs);
    try std.testing.expectEqual(@as(u64, 1), trace.early_attempt_gaps);
    try std.testing.expectEqual(@as(u64, 1), trace.early_queue_gaps);
    try std.testing.expectEqual(@as(u64, 2), trace.invalid_clock);
    try std.testing.expectEqual(@as(u64, 0), trace.dispatch_lag.count);
    try std.testing.expectEqual(@as(u64, 2), trace.dispatch_ahead.count);
    try std.testing.expectEqual(@as(u64, 160), trace.dispatch_ahead.meanUs());

    // A larger lead is not a trustworthy deadline sample. The sequence gap
    // remains visible even when its timing cannot be classified.
    flip(&trace, 144, 145, 146, 14, 176, 174);
    flip(&trace, 177, 178, 179, 16, 210, 211);
    try std.testing.expectEqual(@as(u64, 3), trace.sequence_pairs);
    try std.testing.expectEqual(@as(u64, 3), trace.sequence_gaps);
    try std.testing.expectEqual(@as(u64, 1), trace.deadline_pairs);
    try std.testing.expectEqual(@as(u64, 2), trace.unclassified_gaps);
    try std.testing.expectEqual(@as(u64, 1), trace.early_queue_pairs);
}

test "native KMS timing keeps raw sequence gaps when timestamps regress or are missing" {
    var trace = Trace.init(ms, 60_000);
    flip(&trace, 100, 101, 102, 10, 110, 111);
    trace.begin(112 * ms);
    trace.accepted(113 * ms);
    trace.finish(114 * ms, .gpu);
    trace.presented(12, 0, 115 * ms);
    flip(&trace, 116, 117, 118, 14, 120, 121);
    // This one has a usable queue interval but a non-increasing sequence.
    flip(&trace, 122, 123, 124, 14, 125, 126);
    try std.testing.expectEqual(@as(u64, 2), trace.sequence_pairs);
    try std.testing.expectEqual(@as(u64, 2), trace.sequence_gaps);
    try std.testing.expectEqual(@as(u64, 2), trace.unclassified_gaps);
    try std.testing.expectEqual(@as(u64, 0), trace.deadline_pairs);
    try std.testing.expectEqual(@as(u64, 1), trace.nonincreasing_sequences);
    flip(&trace, 127, 128, 129, 16, 143, 144);
    try std.testing.expectEqual(@as(u64, 3), trace.unclassified_gaps);
    try std.testing.expectEqual(@as(u64, 0), trace.deadline_pairs);
}

test "queried next sequence requires a fresh clock and a whole millisecond after ioctl" {
    const period = 16 * ms;
    const sample: SequenceSample = .{ .sequence = 0xffff_ffff, .vblank_ns = 100 * ms, .queried_ns = 102 * ms };
    try std.testing.expectEqual(@as(?u32, 0), expectedNext(period, sample, 102 * ms, 115 * ms));
    try std.testing.expectEqual(@as(?u32, null), expectedNext(period, sample, 102 * ms, 115 * ms + 1));
    try std.testing.expectEqual(@as(?u32, null), expectedNext(period, sample, 101 * ms, 104 * ms));
    try std.testing.expectEqual(@as(?u32, null), expectedNext(period, sample, 103 * ms, 102 * ms));
    try std.testing.expectEqual(@as(?u32, null), expectedNext(0, sample, 102 * ms, 103 * ms));
    var ahead = sample;
    ahead.vblank_ns = 103 * ms + 1;
    try std.testing.expectEqual(@as(?u32, null), expectedNext(period, ahead, 102 * ms, 103 * ms));
    ahead.vblank_ns = 103 * ms;
    try std.testing.expectEqual(@as(?u32, 0), expectedNext(period, ahead, 102 * ms, 103 * ms));
}

test "target probe distinguishes matched late early and abandoned flips across sequence wrap" {
    var trace = Trace.init(ms, 60_000);
    trace.target_enabled = true;
    for ([_]u64{ 0x1_0000_0000, 0x1_0000_0002, 0x1_0000_0000 }, 0..) |observed, i| {
        const start = (100 + @as(u64, @intCast(i)) * 20) * ms;
        trace.begin(start);
        trace.recordTargetQuery(start, start + ms, true);
        trace.acceptedTarget(.{ .sequence = if (i == 2) 0x1_0000_0000 else 0xffff_ffff, .vblank_ns = start, .queried_ns = start + ms }, start + ms, start + 2 * ms);
        // Third event is earlier than its target, not a wrapped late event.
        trace.finish(start + 3 * ms, .gpu);
        trace.presented(observed, start + 16 * ms, start + 17 * ms);
    }
    trace.begin(180 * ms);
    trace.recordTargetQuery(180 * ms, 181 * ms, true);
    trace.acceptedTarget(.{ .sequence = 4, .vblank_ns = 180 * ms, .queried_ns = 181 * ms }, 181 * ms, 182 * ms);
    trace.finish(183 * ms, .gpu);
    trace.stop();
    trace.stop();
    trace.begin(200 * ms);
    trace.recordTargetQuery(200 * ms, 201 * ms, false);
    trace.acceptedTarget(null, 201 * ms, 202 * ms);
    trace.finish(203 * ms, .software);
    trace.presented(8, 210 * ms, 211 * ms);
    trace.begin(220 * ms);
    trace.acceptedTarget(.{ .sequence = 8, .vblank_ns = 220 * ms, .queried_ns = 221 * ms }, 221 * ms, 240 * ms);
    trace.finish(241 * ms, .gpu);
    trace.presented(10, 250 * ms, 251 * ms);
    try std.testing.expectEqual(@as(u64, 6), trace.queued);
    try std.testing.expectEqual(@as(u64, 4), trace.target_eligible);
    try std.testing.expectEqual(@as(u64, 1), trace.target_matched);
    try std.testing.expectEqual(@as(u64, 1), trace.target_later);
    try std.testing.expectEqual(@as(u64, 1), trace.target_earlier);
    try std.testing.expectEqual(@as(u64, 1), trace.target_abandoned);
    try std.testing.expectEqual(@as(u64, 2), trace.target_max_late);
    try std.testing.expectEqual(@as(u64, 1), trace.target_query_failed);
    try std.testing.expectEqual(@as(u64, 1), trace.target_guard_rejected);
}

test "outlier samples retain bounded per-submission capture and publication context" {
    var trace = Trace.init(ms, 60_000);
    trace.target_enabled = true;
    for (0..outlier_limit + 2) |i| {
        const start = (100 + @as(u64, @intCast(i)) * 40) * ms;
        const seq: u64 = @intCast(10 + i * 2);
        trace.recordPublication(start, start - ms, true);
        trace.begin(start + ms);
        trace.stages.capture_requested = true;
        trace.stages.capture_staged = i == 0;
        trace.stages.capture_submit_ns = ms;
        trace.acceptedTarget(.{ .sequence = seq, .vblank_ns = start, .queried_ns = start + 2 * ms }, start + 2 * ms, start + 3 * ms);
        trace.finish(start + 4 * ms, .gpu);
        // A newer publication while pending must not rewrite the old sample.
        trace.recordPublication(start + 8 * ms, start + 6 * ms, false);
        trace.presented(seq + 2, start + 33 * ms, start + 34 * ms);
    }
    try std.testing.expectEqual(@as(u64, outlier_limit + 2), trace.outlier_count);
    try std.testing.expectEqual(@as(usize, outlier_limit), trace.outlier_kept);
    // Only the first request actually staged an image.\n    try std.testing.expectEqual(@as(u64, 1), trace.capture_stage_wall.count);
    try std.testing.expectEqual(@as(u64, 1000), trace.capture_stage_wall.meanUs());
    try std.testing.expectEqual(@as(u64, outlier_limit + 2), trace.capture_late_targets);
    try std.testing.expectEqual(@as(u64, outlier_limit + 2), trace.offscreen_late_targets);
    const first = trace.outliers[0];
    try std.testing.expect(first.pending.stages.capture_staged);
    try std.testing.expect(first.pending.stages.publication.?.offscreen);
    try std.testing.expectEqual(@as(u64, ms), first.pending.stages.publication.?.render_ns);
    try std.testing.expectEqual(@as(i32, 1), first.late);
    try std.testing.expect(first.long_wait);
}


test "render fence timestamps distinguish ready late targets from GPU readiness misses" {
    var trace = Trace.init(ms, 60_000);
    trace.target_enabled = true;
    trace.fence_enabled = true;
    const observations = [_]FenceObservation{ .{ .signaled = 110 * ms }, .{ .signaled = 156 * ms }, .{ .signaled = 200 * ms }, .{ .signaled = 210 * ms }, .untimed, .active, .query_failed, .failed };
    for (observations, 0..) |observation, i| {
        const start = (100 + @as(u64, @intCast(i)) * 40) * ms;
        const seq: u64 = @intCast(10 + i * 2);
        trace.begin(start + ms);
        trace.acceptedTarget(.{ .sequence = seq, .vblank_ns = start, .queried_ns = start + 2 * ms }, start + 2 * ms, start + 3 * ms);
        trace.fenceExport(start + 3 * ms, start + 3 * ms + 1000, true);
        trace.finish(start + 4 * ms, .gpu);
        trace.fenceObserved(observation, start + 34 * ms, start + 34 * ms + 1000);
        trace.presented(seq + 2, start + 33 * ms, start + 34 * ms);
    }
    try std.testing.expectEqual(@as(u64, 8), trace.fence_attempts);
    try std.testing.expectEqual(@as(u64, 3), trace.fence_completion_wall.count);
    try std.testing.expectEqual(@as(u64, 1), trace.fence_early_late);
    try std.testing.expectEqual(@as(u64, 1), trace.fence_near_late);
    try std.testing.expectEqual(@as(u64, 1), trace.fence_after_late);
    try std.testing.expectEqual(@as(u64, 1), trace.fence_stale);
    try std.testing.expectEqual(@as(u64, 1), trace.fence_untimed);
    try std.testing.expectEqual(@as(u64, 1), trace.fence_active);
    try std.testing.expectEqual(@as(u64, 1), trace.fence_query_failures);
    try std.testing.expectEqual(@as(u64, 1), trace.fence_errors);
}

test "adaptive evidence is fresh only on a matched early writer fence" {
    var trace = Trace.init(ms, 60_000);
    trace.target_enabled = true;
    trace.fence_enabled = true;
    trace.begin(101 * ms);
    trace.acceptedTarget(.{ .sequence = 10, .vblank_ns = 100 * ms, .queried_ns = 102 * ms }, 102 * ms, 103 * ms);
    trace.fenceExport(103 * ms, 103 * ms + 1000, true);
    trace.finish(105 * ms, .gpu);
    trace.fenceObserved(.{ .signaled = 104 * ms }, 117 * ms, 117 * ms + 1000);
    trace.presented(11, 116 * ms + 666_667, 117 * ms);
    // The submit/capture work ran longer than the fence.
    try std.testing.expectEqual(@as(u64, 4 * ms), trace.adaptive_ready_ns);
    trace.begin(141 * ms);
    trace.acceptedTarget(.{ .sequence = 12, .vblank_ns = 140 * ms, .queried_ns = 142 * ms }, 142 * ms, 143 * ms);
    trace.finish(144 * ms, .gpu);
    trace.presented(13, 156 * ms + 666_667, 157 * ms);
    try std.testing.expectEqual(@as(u64, 0), trace.adaptive_ready_ns);
}


test "paired writer evidence requires every new plane to signal freshly" {
    const a: FenceObservation = .{ .signaled = 10 * ms };
    const b: FenceObservation = .{ .signaled = 12 * ms };
    try std.testing.expectEqualDeep(b, mergeWriterEvidence(a, b, 9 * ms));
    try std.testing.expectEqualDeep(FenceObservation.untimed, mergeWriterEvidence(a, b, 11 * ms));
    try std.testing.expectEqualDeep(FenceObservation.active, mergeWriterEvidence(a, .active, 9 * ms));
    try std.testing.expectEqualDeep(a, mergeWriterEvidence(.not_requested, a, 9 * ms));
}

test "only matched guarded writerless atomic updates can train the reserve" {
    var trace = Trace.init(ms, 60_000);
    trace.target_enabled = true;
    trace.fence_enabled = true;
    trace.begin(101 * ms);
    trace.acceptedAtomic(.position, .{ .sequence = 10, .vblank_ns = 100 * ms, .queried_ns = 102 * ms }, 102 * ms, 103 * ms);
    trace.finish(104 * ms, .gpu);
    trace.presented(11, 116 * ms + 666_667, 117 * ms);
    try std.testing.expectEqual(@as(u64, 3 * ms), trace.adaptive_ready_ns);
    try std.testing.expectEqual(@as(u64, 1), trace.atomic_evidence[1]);
    trace.begin(141 * ms);
    trace.acceptedAtomic(.position, null, 142 * ms, 143 * ms);
    trace.finish(144 * ms, .gpu);
    trace.presented(13, 156 * ms + 666_667, 157 * ms);
    try std.testing.expectEqual(@as(u64, 0), trace.adaptive_ready_ns);
    trace.begin(181 * ms);
    trace.acceptedAtomic(.rendered, .{ .sequence = 14, .vblank_ns = 180 * ms, .queried_ns = 182 * ms }, 182 * ms, 183 * ms);
    trace.finish(184 * ms, .gpu);
    trace.presented(15, 196 * ms + 666_667, 197 * ms);
    try std.testing.expectEqual(@as(u64, 0), trace.adaptive_ready_ns);
    trace.begin(221 * ms);
    trace.acceptedAtomic(.rendered, .{ .sequence = 16, .vblank_ns = 220 * ms, .queried_ns = 222 * ms }, 222 * ms, 223 * ms);
    trace.fenceExport(223 * ms, 223 * ms + 100, true);
    trace.finish(224 * ms, .gpu);
    trace.fenceObserved(mergeWriterEvidence(.{ .signaled = 225 * ms }, .{ .signaled = 226 * ms }, 221 * ms), 237 * ms, 237 * ms + 100);
    trace.presented(17, 236 * ms + 666_667, 237 * ms);
    try std.testing.expectEqual(@as(u64, 5 * ms), trace.adaptive_ready_ns);
    try std.testing.expectEqual(@as(u64, 1), trace.atomic_evidence[2]);
    trace.begin(261 * ms);
    trace.acceptedAtomic(.position, .{ .sequence = 18, .vblank_ns = 260 * ms, .queried_ns = 262 * ms }, 262 * ms, 263 * ms);
    trace.finish(264 * ms, .gpu);
    trace.presented(20, 293 * ms, 294 * ms);
    try std.testing.expectEqual(@as(u64, 0), trace.adaptive_ready_ns);
}

test "causal shadow reserve observes only its actual class and retains confirmed late evidence" {
    const period = 16 * ms;
    var position: Shadow = .{};
    var writer: Shadow = .{};
    position.observe(1, period, true, 0, ms, false);
    writer.observe(1, period, true, 0, 4 * ms, false);
    for (0..120) |_| position.observe(1, period, true, 0, ms, false);
    try std.testing.expectEqual(@as(u64, 7_500_000), position.policy.margin_ns);
    try std.testing.expectEqual(@as(u64, 8_000_000), writer.policy.margin_ns);
    writer.observe(1, period, true, 1, 0, true);
    try std.testing.expectEqual(@as(u64, 1), writer.later);
    try std.testing.expectEqual(@as(u64, 1), writer.unknown);
    try std.testing.expectEqual(@as(u64, 10_000_000), writer.policy.margin_ns);
    try std.testing.expectEqual(@as(u64, 7_500_000), position.policy.margin_ns);
}

test "late guard mask distinguishes missing, future and stale movement and simultaneous failures" {
    var state: GuardState = .{
        .timer = true, .started = true, .session = true, .single_head = true,
        .move_ns = 100 * ms, .at_ns = 200 * ms, .capture_suspended = false,
        .locked = false, .enabled = true, .gpu = true, .hdr = false,
        .transform = false, .bypass = false, .cpu_capture = false,
    };
    try std.testing.expectEqual(@as(u16, 0), state.mask());
    state.at_ns += 1;
    try std.testing.expectEqual(@as(u16, 1) << @intFromEnum(Guard.stale_move), state.mask());
    state.move_ns = 0;
    try std.testing.expectEqual(@as(u16, 1) << @intFromEnum(Guard.no_move), state.mask());
    state.move_ns = state.at_ns + 1;
    state.timer = false;
    state.cpu_capture = true;
    try std.testing.expectEqual((@as(u16, 1) << @intFromEnum(Guard.future_move)) |
        (@as(u16, 1) << @intFromEnum(Guard.timer)) | (@as(u16, 1) << @intFromEnum(Guard.cpu_capture)), state.mask());
}

test "availability preserves earliest dirty and blocked queue across coalesced publications" {
    var a: Availability = .{};
    a.dirty(30, 10);
    a.publication(30, 20, 25);
    a.dirty(40, 10);
    a.request(40);
    a.dirty(50, 0);
    a.publication(50, 43, 45);
    try std.testing.expectEqual(@as(u64, 30), a.first_dirty_ns);
    try std.testing.expectEqual(@as(u64, 50), a.latest_dirty_ns);
    try std.testing.expectEqual(@as(u64, 20), a.first_repaint_ns);
    try std.testing.expectEqual(@as(u64, 45), a.latest_repaint_ns);
    try std.testing.expectEqual(@as(u64, 10), a.blocked_queue_ns);
    try std.testing.expectEqual(@as(u64, 40), a.first_request_ns);
    var t: Trace = .{ .causal_enabled = true, .availability_enabled = true, .availability = a, .last_completion_ns = 48 };
    t.begin(51);
    t.attachSchedule(.{ .guard_sampled = true, .guard_eligible = true });
    try std.testing.expectEqualDeep(a, t.stages.schedule.availability);
    try std.testing.expectEqual(@as(u64, 48), t.stages.schedule.previous_completion_ns);
    try std.testing.expectEqualDeep(Availability{}, t.availability);
}

test "completed provenance distinguishes published sources from a separate unpublished repaint" {
    var trace = Trace.init(100 * ms, 60_000);
    trace.causal_enabled = true;
    trace.availability_enabled = true;
    trace.origin_enabled = true;
    trace.availability.publication(103 * ms, 101 * ms, 102 * ms);
    trace.availability.origin.note(@intFromEnum(Origin.Site.shell_deadline), Origin.detailBit(.panel_clock));
    trace.availability.origin.note(@intFromEnum(Origin.Site.transaction_present), 0);
    var waiting: Origin.Batch = .{};
    waiting.note(@intFromEnum(Origin.Site.shell_worker), Origin.detailBit(.desktop));
    trace.begin(104 * ms);
    trace.attachSchedule(.{ .guard_sampled = true, .guard_mask = @as(u16, 1) << @intFromEnum(Guard.no_move), .unpublished_origin = waiting });
    try std.testing.expectEqual(@as(u64, 2), trace.stages.schedule.availability.origin.calls);
    try std.testing.expectEqualDeep(waiting, trace.stages.schedule.unpublished_origin);
    try std.testing.expectEqual(@as(u64, 0), trace.availability.origin.calls);
    trace.accepted(105 * ms);
    trace.finish(106 * ms, .gpu);
    trace.presented(1, 116 * ms, 116 * ms);
    try std.testing.expectEqual(@as(u64, 1), trace.origin_frames);
    try std.testing.expectEqual(@as(u64, 1), trace.origin_mixed);
    try std.testing.expectEqual(@as(u64, 1), trace.origin_no_move);
    try std.testing.expectEqual(@as(u64, 1), trace.origin_no_move_counts[@intFromEnum(Origin.Site.shell_deadline)]);
    try std.testing.expectEqual(@as(u64, 0), trace.origin_counts[@intFromEnum(Origin.Site.shell_worker)]);
    try std.testing.expectEqual(@as(u64, 1), trace.origin_no_move_details[@intFromEnum(Origin.Detail.panel_clock)]);
    try std.testing.expectEqual(@as(u64, 0), trace.origin_conflicts);
    trace.begin(120 * ms);
    trace.attachSchedule(.{ .guard_sampled = true, .guard_eligible = true });
    trace.accepted(121 * ms);
    trace.finish(122 * ms, .gpu);
    trace.presented(2, 133 * ms, 133 * ms);
    try std.testing.expectEqual(@as(u64, 2), trace.origin_frames);
    try std.testing.expectEqual(@as(u64, 1), trace.origin_none);
    try std.testing.expectEqual(@as(u64, 2), trace.origin_calls);
}
