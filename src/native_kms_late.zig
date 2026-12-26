//! Opt-in fixed-refresh scheduling experiment with bounded safety margin.
//! The timer never extends an existing deadline and is armed only for dirty
//! work. Integer millisecond rounding is deliberately toward an earlier wake.
const std = @import("std");
const ms = std.time.ns_per_ms;

pub fn delayMs(now: u64, last_vblank: u64, period: u64, last_move: u64, margin_ns: u64) u32 {
    if (now == 0 or last_vblank == 0 or last_move == 0 or last_move > now or
        now - last_move > 100 * ms or period < 2 * ms or period > 50 * ms or
        last_vblank > now +| ms) return 0;
    // Do not extrapolate after idle or a missed flip. Render immediately when
    // the deadline has already passed. Zero selects the qualified half-
    // refresh margin. A fixed margin larger than the period means no hold.
    const reserve = if (margin_ns == 0) period / 2 else margin_ns;
    if (reserve >= period) return 0;
    const deadline = last_vblank +| (period - reserve);
    if (deadline <= now) return 0;
    return @intCast((deadline - now) / ms);
}

// A pre-submit snapshot may suggest a position-only commit, but a newer
// publication or rejected atomic request can still require a fresh writer.
// Never spend the cheaper class's budget on an unproven next submission.
pub const WriterFloorReason = enum { existing, writer, cold, uncertain };
pub const WriterFloor = struct {
    margin_ns: u64,
    reason: WriterFloorReason,
};

pub fn writerFloor(period: u64, global: u64, writer: *const Adaptive) WriterFloor {
    const current = if (global == 0) period / 2 else global;
    const current_epoch = writer.epoch != 0 and writer.period == period;
    const cold = !current_epoch or writer.healthy == 0;
    const uncertain = current_epoch and writer.uncertainty_streak != 0;
    const learned = if (current_epoch) writer.margin_ns else period / 2;
    const floor_margin = if (cold or uncertain) @max(learned, period / 2) else learned;
    if (floor_margin <= current) return .{ .margin_ns = current, .reason = .existing };
    return .{ .margin_ns = @min(period, floor_margin), .reason = if (cold) .cold else if (uncertain) .uncertain else .writer };
}

test "ambiguous work uses an independent writer floor, never a smaller global reserve" {
    const period = 16 * ms;
    var writer: Adaptive = .{};
    try std.testing.expectEqualDeep(WriterFloor{ .margin_ns = 8 * ms, .reason = .cold }, writerFloor(period, 3 * ms, &writer));
    try std.testing.expectEqualDeep(WriterFloor{ .margin_ns = 9 * ms, .reason = .existing }, writerFloor(period, 9 * ms, &writer));
    _ = writer.observeOverlay(1, period, 0, 0, 0, 0);
    writer.margin_ns = 12 * ms;
    try std.testing.expectEqualDeep(WriterFloor{ .margin_ns = 12 * ms, .reason = .cold }, writerFloor(period, 3 * ms, &writer));
    writer.healthy = 120;
    writer.margin_ns = 6 * ms;
    try std.testing.expectEqualDeep(WriterFloor{ .margin_ns = 6 * ms, .reason = .writer }, writerFloor(period, 3 * ms, &writer));
    writer.uncertainty_streak = 1;
    try std.testing.expectEqualDeep(WriterFloor{ .margin_ns = 8 * ms, .reason = .uncertain }, writerFloor(period, 3 * ms, &writer));
    writer.margin_ns = period;
    const chosen = writerFloor(period, 4 * ms, &writer);
    try std.testing.expectEqual(period, chosen.margin_ns);
    try std.testing.expectEqual(@as(u32, 0), delayMs(100 * ms, 100 * ms, period, 100 * ms, chosen.margin_ns));
    // No earlier observed writer margin from a different refresh epoch.
    try std.testing.expectEqualDeep(WriterFloor{ .margin_ns = 5 * ms, .reason = .cold }, writerFloor(10 * ms, 3 * ms, &writer));
}

test "writer floor can only move a valid existing scheduling window earlier" {
    const period = 16 * ms;
    var writer: Adaptive = .{ .epoch = 1, .period = period, .healthy = 120, .margin_ns = 9 * ms };
    const base = 100 * ms;
    for (0..16) |offset| {
        const now = base + offset * ms;
        const chosen = writerFloor(period, 4 * ms, &writer);
        try std.testing.expect(delayMs(now, base, period, now, chosen.margin_ns) <= delayMs(now, base, period, now, 4 * ms));
    }
    writer.margin_ns = 2 * ms;
    try std.testing.expectEqual(@as(u64, 4 * ms), writerFloor(period, 4 * ms, &writer).margin_ns);
}

// On the first new risky observation during the fixed-margin experiment,
// return to half-refresh for the rest of the session. Do not quietly recover
// a smaller margin or mask the regression in qualification.
pub const Budget = struct {
    requested_ms: u32 = 0,
    baseline: ?u64 = null,
    backed_off: bool = false,

    pub fn observe(self: *Budget, risks: u64) bool {
        if (self.requested_ms == 0 or self.backed_off) return false;
        if (self.baseline) |before| {
            if (before != risks) {
                self.backed_off = true;
                return true;
            }
        } else self.baseline = risks;
        return false;
    }

    pub fn marginNs(self: *const Budget) u64 {
        return if (self.backed_off) 0 else @as(u64, self.requested_ms) * ms;
    }
};

test "hold at most half a refresh, rounding toward an earlier wake" {
    const period = 16_666_667;
    const vblank = 100 * ms;
    try std.testing.expectEqual(@as(u32, 8), delayMs(vblank, vblank, period, vblank, 0));
    try std.testing.expectEqual(@as(u32, 4), delayMs(vblank + 4 * ms, vblank, period, vblank, 0));
    try std.testing.expectEqual(@as(u32, 0), delayMs(vblank + 8 * ms, vblank, period, vblank, 0));
    // The small signed discrepancy in observed AMD callback timestamps is
    // allowed, but a future timestamp greater than one millisecond is not.
    try std.testing.expectEqual(@as(u32, 8), delayMs(vblank - 164_000, vblank, period, vblank - 164_000, 0));
    try std.testing.expectEqual(@as(u32, 0), delayMs(vblank - 2 * ms, vblank, period, vblank - 2 * ms, 0));
}

test "do not schedule before a recent measured movement or after idle" {
    const now = 200 * ms;
    try std.testing.expectEqual(@as(u32, 0), delayMs(now, now, 16 * ms, 0, 0));
    try std.testing.expectEqual(@as(u32, 0), delayMs(now, now, 16 * ms, 99 * ms, 0));
    try std.testing.expectEqual(@as(u32, 0), delayMs(now, now - 16 * ms, 16 * ms, now, 0));
    try std.testing.expectEqual(@as(u32, 0), delayMs(now, now, 1 * ms, now, 0));
    try std.testing.expectEqual(@as(u32, 0), delayMs(now, now, 51 * ms, now, 0));
}


test "five millisecond reserve never extends past the safe wake" {
    const at = 100 * ms;
    try std.testing.expectEqual(@as(u32, 11), delayMs(at, at, 16_666_667, at, 5 * ms));
    try std.testing.expectEqual(@as(u32, 7), delayMs(at + 4 * ms, at, 16_666_667, at, 5 * ms));
    try std.testing.expectEqual(@as(u32, 0), delayMs(at + 11 * ms, at, 16_666_667, at, 5 * ms));
    try std.testing.expectEqual(@as(u32, 0), delayMs(at, at, 4 * ms, at, 5 * ms));
}

test "a new risk reverts the budget for the rest of the experiment" {
    var budget: Budget = .{ .requested_ms = 5 };
    try std.testing.expect(!budget.observe(3)); // ignore startup history
    try std.testing.expectEqual(@as(u64, 5 * ms), budget.marginNs());
    try std.testing.expect(!budget.observe(3));
    try std.testing.expect(budget.observe(4));
    try std.testing.expectEqual(@as(u64, 0), budget.marginNs());
    try std.testing.expect(!budget.observe(4));
    try std.testing.expectEqual(@as(u64, 0), budget.marginNs());
}

// Experimental adaptive reserve. A measured writer fence is the evidence,
// not just the CPU submission time. Risk widens immediately; a reduction
// requires an entire new window of consecutive healthy completions.
pub const Adaptive = struct {
    const window = 120;
    const risk_step = 2 * ms;
    const floor = 3 * ms;
    const step = ms / 2;
    const uncertainty_limit = 3;
    const uncertainty_window_limit = 12;

    epoch: u64 = 0,
    period: u64 = 0,
    completed: u64 = 0,
    risks: u64 = 0,
    uncertainties: u64 = 0,
    uncertainty_streak: u32 = 0,
    uncertainty_events: u64 = 0,
    uncertainty_escalated: u64 = 0,
    uncertainty_max_streak: u32 = 0,
    uncertainty_window: u32 = 0,
    uncertainty_max_window: u32 = 0,
    readiness_slack_ns: u64 = 2 * ms,
    margin_ns: u64 = 0,
    streak: u32 = 0,
    worst_ns: u64 = 0,
    samples: u64 = 0,
    healthy: u64 = 0,
    risk_events: u64 = 0,
    widened: u64 = 0,
    tightened: u64 = 0,
    epochs: u64 = 0,
    min_ns: u64 = 0,
    max_ns: u64 = 0,

    fn initial(self: *const Adaptive, period: u64) u64 {
        return @min(period, @max(period / 2, @max(floor, self.readiness_slack_ns)));
    }

    fn remember(self: *Adaptive) void {
        self.min_ns = if (self.min_ns == 0) self.margin_ns else @min(self.min_ns, self.margin_ns);
        self.max_ns = @max(self.max_ns, self.margin_ns);
    }

    fn resetWindow(self: *Adaptive) void {
        self.streak = 0;
        self.worst_ns = 0;
        self.uncertainty_window = 0;
    }

    // true means the reserve became more conservative: submit immediately
    // rather than permit an already armed, now-too-late deadline to stand.
    pub fn observe(self: *Adaptive, epoch: u64, period: u64, completed: u64, risks: u64, cost_ns: u64) bool {
        return self.observePolicy(epoch, period, completed, risks, 0, cost_ns, false);
    }

    // Inconclusive guard/fence evidence is not a confirmed missed refresh.
    // Never postpone the next dirty submission on an unknown sample. Only
    // isolated unknowns preserve the verified window; repeated unknowns
    // reset training and widen just like a confirmed risk.
    pub fn observeOverlay(self: *Adaptive, epoch: u64, period: u64, completed: u64, risks: u64, uncertainties: u64, cost_ns: u64) bool {
        return self.observePolicy(epoch, period, completed, risks, uncertainties, cost_ns, true);
    }

    fn observePolicy(self: *Adaptive, epoch: u64, period: u64, completed: u64, risks: u64, uncertainties: u64, cost_ns: u64, separate_unknown: bool) bool {
        if (epoch == 0 or period < 2 * ms or period > 50 * ms) return true;
        if (self.epoch != epoch or self.period != period or completed < self.completed or risks < self.risks or uncertainties < self.uncertainties) {
            self.epoch = epoch;
            self.period = period;
            self.completed = completed;
            self.risks = risks;
            self.uncertainties = uncertainties;
            self.uncertainty_streak = 0;
            self.margin_ns = self.initial(period);
            self.resetWindow();
            self.epochs += 1;
            self.remember();
            return true;
        }
        const fresh = completed != self.completed;
        const gap = completed - self.completed;
        if (!fresh and risks == self.risks and uncertainties == self.uncertainties) return separate_unknown and self.uncertainty_streak != 0;
        const unknown = uncertainties != self.uncertainties or (fresh and (gap != 1 or cost_ns == 0));
        var risk = risks != self.risks or (fresh and cost_ns != 0 and cost_ns +| self.readiness_slack_ns > self.margin_ns) or (!separate_unknown and unknown);
        self.completed = completed;
        self.risks = risks;
        self.uncertainties = uncertainties;
        if (fresh) self.samples += 1;
        if (separate_unknown and unknown and !risk) {
            self.uncertainty_events += 1;
            self.uncertainty_streak = @min(uncertainty_limit, self.uncertainty_streak + @as(u32, @intCast(@min(uncertainty_limit, @max(1, gap)))));
            self.uncertainty_max_streak = @max(self.uncertainty_max_streak, self.uncertainty_streak);
            self.uncertainty_window += 1;
            self.uncertainty_max_window = @max(self.uncertainty_max_window, self.uncertainty_window);
            if (self.uncertainty_streak < uncertainty_limit and self.uncertainty_window < uncertainty_window_limit) return true;
            self.uncertainty_escalated += 1;
            risk = true;
        }
        self.uncertainty_streak = 0;
        if (risk) {
            self.risk_events += 1;
            self.resetWindow();
            const safe = @min(period, @max(self.initial(period), @max(self.margin_ns +| risk_step, cost_ns +| self.readiness_slack_ns)));
            if (safe > self.margin_ns) self.widened += 1;
            self.margin_ns = safe;
            self.remember();
            return true;
        }
        self.healthy += 1;
        self.streak += 1;
        self.worst_ns = @max(self.worst_ns, cost_ns);
        if (self.streak >= window) {
            const next = @min(period, @max(floor, @max(self.worst_ns +| self.readiness_slack_ns, self.margin_ns -| step)));
            if (next < self.margin_ns) {
                self.margin_ns = next;
                self.tightened += 1;
                self.remember();
            }
            self.resetWindow();
        }
        return false;
    }
};

test "adaptive reserve shrinks slowly with measured healthy writer completions" {
    var adapt: Adaptive = .{};
    const period = 16 * ms;
    try std.testing.expect(adapt.observe(1, period, 1, 9, 0));
    try std.testing.expectEqual(@as(u64, 8 * ms), adapt.margin_ns);
    for (2..121) |i| try std.testing.expect(!adapt.observe(1, period, i, 9, ms));
    try std.testing.expectEqual(@as(u64, 8 * ms), adapt.margin_ns);
    try std.testing.expect(!adapt.observe(1, period, 120, 9, ms)); // duplicate cannot shrink
    try std.testing.expectEqual(@as(u64, 8 * ms), adapt.margin_ns);
    try std.testing.expect(!adapt.observe(1, period, 121, 9, ms));
    try std.testing.expectEqual(@as(u64, 7500 * std.time.ns_per_us), adapt.margin_ns);
    try std.testing.expectEqual(@as(u64, 1), adapt.tightened);
    try std.testing.expect(adapt.observe(1, period, 122, 10, 2 * ms));
    try std.testing.expectEqual(@as(u64, 9500 * std.time.ns_per_us), adapt.margin_ns);
    try std.testing.expectEqual(@as(u32, 0), adapt.streak);
}

test "missing evidence, expensive frames and a layout epoch fail conservative" {
    var adapt: Adaptive = .{};
    const period = 16 * ms;
    _ = adapt.observe(1, period, 0, 0, 0);
    try std.testing.expect(adapt.observe(1, period, 1, 0, 0));
    try std.testing.expectEqual(@as(u64, 10 * ms), adapt.margin_ns);
    try std.testing.expect(adapt.observe(1, period, 2, 0, 15 * ms));
    try std.testing.expectEqual(period, adapt.margin_ns);
    try std.testing.expectEqual(@as(u32, 0), delayMs(20 * ms, 20 * ms, period, 20 * ms, adapt.margin_ns));
    try std.testing.expect(adapt.observe(2, 6 * ms, 0, 0, 0));
    try std.testing.expectEqual(@as(u64, 3 * ms), adapt.margin_ns);
    try std.testing.expectEqual(@as(u64, 2), adapt.epochs);
    try std.testing.expect(adapt.observe(2, 6 * ms, 2, 0, ms)); // missed sample
    try std.testing.expectEqual(@as(u64, 5 * ms), adapt.margin_ns);
}


test "isolated unknown overlay evidence skips holding without training or widening" {
    var adapt: Adaptive = .{};
    const period = 16 * ms;
    try std.testing.expect(adapt.observeOverlay(1, period, 0, 0, 0, 0));
    var completed: u64 = 0;
    var unknowns: u64 = 0;
    for (0..120) |i| {
        if (i % 20 == 0) {
            completed += 1;
            unknowns += 1;
            try std.testing.expect(adapt.observeOverlay(1, period, completed, 0, unknowns, 0));
            try std.testing.expect(adapt.observeOverlay(1, period, completed, 0, unknowns, 0)); // immediate until fresh evidence, no extra sample
        }
        completed += 1;
        try std.testing.expect(!adapt.observeOverlay(1, period, completed, 0, unknowns, ms));
    }
    try std.testing.expectEqual(@as(u64, 126), adapt.samples);
    try std.testing.expectEqual(@as(u64, 120), adapt.healthy);
    try std.testing.expectEqual(@as(u64, 6), adapt.uncertainty_events);
    try std.testing.expectEqual(@as(u64, 0), adapt.widened);
    try std.testing.expectEqual(@as(u64, 7500 * std.time.ns_per_us), adapt.margin_ns);
}

test "repeated unknown overlay evidence and confirmed risk widen immediately" {
    var adapt: Adaptive = .{};
    const period = 16 * ms;
    _ = adapt.observeOverlay(1, period, 0, 0, 0, 0);
    for (1..3) |i| {
        try std.testing.expect(adapt.observeOverlay(1, period, i, 0, i, 0));
        try std.testing.expectEqual(@as(u64, 8 * ms), adapt.margin_ns);
    }
    try std.testing.expect(adapt.observeOverlay(1, period, 3, 0, 3, 0));
    try std.testing.expectEqual(@as(u64, 10 * ms), adapt.margin_ns);
    try std.testing.expectEqual(@as(u64, 1), adapt.uncertainty_escalated);
    try std.testing.expect(adapt.observeOverlay(1, period, 4, 1, 3, ms));
    try std.testing.expectEqual(@as(u64, 12 * ms), adapt.margin_ns);
    try std.testing.expect(adapt.observeOverlay(1, period, 5, 1, 3, 15 * ms));
    try std.testing.expectEqual(period, adapt.margin_ns);
    try std.testing.expect(adapt.observeOverlay(2, 8 * ms, 0, 0, 0, 0));
    try std.testing.expectEqual(@as(u64, 4 * ms), adapt.margin_ns);
    try std.testing.expectEqual(@as(u32, 0), adapt.uncertainty_streak);
}


test "dense alternating unknown overlay samples cannot train a smaller margin" {
    var adapt: Adaptive = .{};
    const period = 16 * ms;
    _ = adapt.observeOverlay(1, period, 0, 0, 0, 0);
    for (1..13) |i| {
        try std.testing.expect(adapt.observeOverlay(1, period, i * 2 - 1, 0, i, 0));
        try std.testing.expect(!adapt.observeOverlay(1, period, i * 2, 0, i, ms));
    }
    try std.testing.expectEqual(@as(u64, 1), adapt.uncertainty_escalated);
    try std.testing.expectEqual(@as(u32, 1), adapt.uncertainty_max_streak);
    try std.testing.expectEqual(@as(u32, 12), adapt.uncertainty_max_window);
    try std.testing.expectEqual(@as(u64, 10 * ms), adapt.margin_ns);
    try std.testing.expectEqual(@as(u32, 1), adapt.streak);
}


test "four millisecond readiness slack keeps tightening bounded and reacts to expensive work" {
    var adapt: Adaptive = .{ .readiness_slack_ns = 4 * ms };
    const period = 16 * ms;
    _ = adapt.observeOverlay(1, period, 0, 0, 0, 0);
    for (1..1201) |i| try std.testing.expect(!adapt.observeOverlay(1, period, i, 0, 0, ms));
    try std.testing.expectEqual(@as(u64, 5 * ms), adapt.margin_ns);
    try std.testing.expect(adapt.observeOverlay(1, period, 1201, 0, 0, 2 * ms));
    try std.testing.expectEqual(@as(u64, 8 * ms), adapt.margin_ns);
    try std.testing.expect(adapt.observeOverlay(2, 4 * ms, 0, 0, 0, 0));
    try std.testing.expectEqual(@as(u64, 4 * ms), adapt.margin_ns);
    try std.testing.expectEqual(@as(u32, 0), delayMs(30 * ms, 30 * ms, 4 * ms, 30 * ms, adapt.margin_ns));
}
