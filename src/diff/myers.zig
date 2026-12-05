//! Myers' O(ND) difference algorithm in linear space (Myers 1986, section 4b),
//! over sequences of interned ids. Marks the elements of each side that are
//! not part of the common subsequence it finds.
//!
//! The middle snake is found from both ends at once; each half is then solved
//! the same way, from an explicit stack rather than recursion, so a large
//! difference cannot overflow the thread's stack. Past `max_cost` edit steps
//! in one split the search stops looking for the optimum and cuts at the
//! diagonal that got furthest (the cost heuristic of libxdiff, which Git
//! uses), so the worst case stays near O(N * max_cost). The result is always
//! a valid difference; it is minimal when the limit was never reached.

const std = @import("std");

pub const Options = struct {
    /// Edit steps one split may take before settling for a good cut instead
    /// of the best. Null derives it from the input size (at least 256), as
    /// libxdiff does. `std.math.maxInt(usize)` always finds a minimal result.
    max_cost: ?usize = null,
    /// Set from another thread to stop: `compare` returns `error.Canceled`.
    cancel: ?*const std.atomic.Value(bool) = null,
};

pub const Error = error{ OutOfMemory, Canceled };

/// Marks in `changed_a` / `changed_b` (one bool per element, all false on
/// entry) the elements of `a` and `b` outside the common subsequence found.
/// Returns whether that subsequence is known to be a longest one.
pub fn compare(
    gpa: std.mem.Allocator,
    old_ids: []const u32,
    new_ids: []const u32,
    changed_a: []bool,
    changed_b: []bool,
    options: Options,
) Error!bool {
    std.debug.assert(changed_a.len == old_ids.len and changed_b.len == new_ids.len);
    const diagonals = old_ids.len + new_ids.len + 3;
    const forward = try gpa.alloc(isize, diagonals);
    defer gpa.free(forward);
    const backward = try gpa.alloc(isize, diagonals);
    defer gpa.free(backward);

    var state: State = .{
        .a = old_ids,
        .b = new_ids,
        .forward = forward,
        .backward = backward,
        // Diagonal k = x - y runs from -len(b) - 1 to len(a) + 1.
        .origin = @as(isize, @intCast(new_ids.len)) + 1,
        .max_cost = options.max_cost orelse defaultCost(diagonals),
        .cancel = options.cancel,
    };

    if (options.cancel) |flag| {
        if (flag.load(.monotonic)) return error.Canceled;
    }
    var stack: std.ArrayList(Range) = .empty;
    defer stack.deinit(gpa);
    try stack.append(gpa, .{ .a_lo = 0, .a_hi = old_ids.len, .b_lo = 0, .b_hi = new_ids.len, .need_min = false });
    var minimal = true;
    while (stack.pop()) |range_value| {
        var range = range_value;
        // Common head and tail cost nothing and shrink the search.
        while (range.a_lo < range.a_hi and range.b_lo < range.b_hi and old_ids[range.a_lo] == new_ids[range.b_lo]) {
            range.a_lo += 1;
            range.b_lo += 1;
        }
        while (range.a_lo < range.a_hi and range.b_lo < range.b_hi and old_ids[range.a_hi - 1] == new_ids[range.b_hi - 1]) {
            range.a_hi -= 1;
            range.b_hi -= 1;
        }
        if (range.a_lo == range.a_hi) {
            @memset(changed_b[range.b_lo..range.b_hi], true);
            continue;
        }
        if (range.b_lo == range.b_hi) {
            @memset(changed_a[range.a_lo..range.a_hi], true);
            continue;
        }
        const cut = try state.split(range);
        if (!cut.exact) minimal = false;
        // Pushed second, taken first: the result does not depend on the
        // order, but keeping it top-down makes the stack shallow for
        // differences that are mostly at the end.
        try stack.append(gpa, .{ .a_lo = cut.x, .a_hi = range.a_hi, .b_lo = cut.y, .b_hi = range.b_hi, .need_min = cut.min_high });
        try stack.append(gpa, .{ .a_lo = range.a_lo, .a_hi = cut.x, .b_lo = range.b_lo, .b_hi = cut.y, .need_min = cut.min_low });
    }
    return minimal;
}

/// libxdiff's limit: about the square root of the input size, at least 256.
fn defaultCost(diagonals: usize) usize {
    return @max(256, std.math.sqrt(diagonals));
}

const Range = struct {
    a_lo: usize,
    a_hi: usize,
    b_lo: usize,
    b_hi: usize,
    /// The half must be solved exactly: it came from a cut the heuristic
    /// chose, and giving up on it too could loop without progress.
    need_min: bool,
};

const Cut = struct {
    x: usize,
    y: usize,
    min_low: bool,
    min_high: bool,
    exact: bool,
};

const State = struct {
    a: []const u32,
    b: []const u32,
    /// Furthest x reached on each diagonal, indexed by `origin + k`.
    forward: []isize,
    backward: []isize,
    origin: isize,
    max_cost: usize,
    cancel: ?*const std.atomic.Value(bool),

    fn fv(self: *State, k: isize) *isize {
        return &self.forward[@intCast(self.origin + k)];
    }
    fn bv(self: *State, k: isize) *isize {
        return &self.backward[@intCast(self.origin + k)];
    }
    fn same(self: *const State, x: isize, y: isize) bool {
        return self.a[@intCast(x)] == self.b[@intCast(y)];
    }

    /// Finds where an optimal path crosses the middle of `r` (both sides
    /// non-empty, distinct first and last elements).
    fn split(self: *State, range: Range) Error!Cut {
        const off_a: isize = @intCast(range.a_lo);
        const lim_a: isize = @intCast(range.a_hi);
        const off_b: isize = @intCast(range.b_lo);
        const lim_b: isize = @intCast(range.b_hi);
        const k_min = off_a - lim_b;
        const k_max = lim_a - off_b;
        const f_mid = off_a - off_b;
        const b_mid = lim_a - lim_b;
        // The snakes meet on the forward pass when the diagonals' parity
        // differs, on the backward pass otherwise.
        const odd = @mod(f_mid - b_mid, 2) != 0;
        const none_forward: isize = -1;
        const none_backward: isize = std.math.maxInt(isize);

        var f_min = f_mid;
        var f_max = f_mid;
        var b_min = b_mid;
        var b_max = b_mid;
        self.fv(f_mid).* = off_a;
        self.bv(b_mid).* = lim_a;

        var cost: usize = 1;
        while (true) : (cost += 1) {
            if (cost % 64 == 0) {
                if (self.cancel) |flag| {
                    if (flag.load(.monotonic)) return error.Canceled;
                }
            }

            // Forward: extend each reachable diagonal by one edit, then along
            // its snake of equal elements.
            if (f_min > k_min) {
                f_min -= 1;
                self.fv(f_min - 1).* = none_forward;
            } else f_min += 1;
            if (f_max < k_max) {
                f_max += 1;
                self.fv(f_max + 1).* = none_forward;
            } else f_max -= 1;
            var k = f_max;
            while (k >= f_min) : (k -= 2) {
                var x = if (self.fv(k - 1).* >= self.fv(k + 1).*) self.fv(k - 1).* + 1 else self.fv(k + 1).*;
                var y = x - k;
                while (x < lim_a and y < lim_b and self.same(x, y)) {
                    x += 1;
                    y += 1;
                }
                self.fv(k).* = x;
                if (odd and b_min <= k and k <= b_max and self.bv(k).* <= x) {
                    return .{ .x = @intCast(x), .y = @intCast(y), .min_low = true, .min_high = true, .exact = true };
                }
            }

            // Backward, from the end of the range.
            if (b_min > k_min) {
                b_min -= 1;
                self.bv(b_min - 1).* = none_backward;
            } else b_min += 1;
            if (b_max < k_max) {
                b_max += 1;
                self.bv(b_max + 1).* = none_backward;
            } else b_max -= 1;
            k = b_max;
            while (k >= b_min) : (k -= 2) {
                var x = if (self.bv(k - 1).* < self.bv(k + 1).*) self.bv(k - 1).* else self.bv(k + 1).* - 1;
                var y = x - k;
                while (x > off_a and y > off_b and self.same(x - 1, y - 1)) {
                    x -= 1;
                    y -= 1;
                }
                self.bv(k).* = x;
                if (!odd and f_min <= k and k <= f_max and x <= self.fv(k).*) {
                    return .{ .x = @intCast(x), .y = @intCast(y), .min_low = true, .min_high = true, .exact = true };
                }
            }

            if (range.need_min or cost < self.max_cost) continue;

            // Too costly: cut at whichever end got further, measured as the
            // distance covered along x + y, and solve the half it leaves
            // exactly so the next round makes progress.
            var forward_best: isize = -1;
            var forward_x: isize = -1;
            k = f_max;
            while (k >= f_min) : (k -= 2) {
                var x = @min(self.fv(k).*, lim_a);
                var y = x - k;
                if (lim_b < y) {
                    x = lim_b + k;
                    y = lim_b;
                }
                if (forward_best < x + y) {
                    forward_best = x + y;
                    forward_x = x;
                }
            }
            var backward_best: isize = std.math.maxInt(isize);
            var backward_x: isize = std.math.maxInt(isize);
            k = b_max;
            while (k >= b_min) : (k -= 2) {
                var x = @max(off_a, self.bv(k).*);
                var y = x - k;
                if (y < off_b) {
                    x = off_b + k;
                    y = off_b;
                }
                if (x + y < backward_best) {
                    backward_best = x + y;
                    backward_x = x;
                }
            }
            if ((lim_a + lim_b) - backward_best < forward_best - (off_a + off_b)) {
                return .{ .x = @intCast(forward_x), .y = @intCast(forward_best - forward_x), .min_low = true, .min_high = false, .exact = false };
            }
            return .{ .x = @intCast(backward_x), .y = @intCast(backward_best - backward_x), .min_low = false, .min_high = true, .exact = false };
        }
    }
};
