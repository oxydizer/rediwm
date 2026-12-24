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
    const guard = 2 * ms;
    const floor = 3 * ms;
    const step = ms / 2;

    epoch: u64 = 0,
    period: u64 = 0,
    completed: u64 = 0,
    risks: u64 = 0,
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

    fn initial(period: u64) u64 {
        return @min(period, @max(period / 2, floor));
    }

    fn remember(self: *Adaptive) void {
        self.min_ns = if (self.min_ns == 0) self.margin_ns else @min(self.min_ns, self.margin_ns);
        self.max_ns = @max(self.max_ns, self.margin_ns);
    }

    fn resetWindow(self: *Adaptive) void {
        self.streak = 0;
        self.worst_ns = 0;
    }

    // true means the reserve became more conservative: submit immediately
    // rather than permit an already armed, now-too-late deadline to stand.
    pub fn observe(self: *Adaptive, epoch: u64, period: u64, completed: u64, risks: u64, cost_ns: u64) bool {
        if (epoch == 0 or period < 2 * ms or period > 50 * ms) return true;
        if (self.epoch != epoch or self.period != period or completed < self.completed or risks < self.risks) {
            self.epoch = epoch;
            self.period = period;
            self.completed = completed;
            self.risks = risks;
            self.margin_ns = initial(period);
            self.resetWindow();
            self.epochs += 1;
            self.remember();
            return true;
        }
        const fresh = completed != self.completed;
        const gap = completed - self.completed;
        if (!fresh and risks == self.risks) return false;
        const risk = risks != self.risks or (fresh and (gap != 1 or cost_ns == 0 or cost_ns +| guard > self.margin_ns));
        self.completed = completed;
        self.risks = risks;
        if (fresh) self.samples += 1;
        if (risk) {
            self.risk_events += 1;
            self.resetWindow();
            const safe = @min(period, @max(initial(period), @max(self.margin_ns +| guard, cost_ns +| guard)));
            if (safe > self.margin_ns) self.widened += 1;
            self.margin_ns = safe;
            self.remember();
            return true;
        }
        self.healthy += 1;
        self.streak += 1;
        self.worst_ns = @max(self.worst_ns, cost_ns);
        if (self.streak >= window) {
            const next = @min(period, @max(floor, @max(self.worst_ns +| guard, self.margin_ns -| step)));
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
