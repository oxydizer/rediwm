//! Engine-owned completed validation observations (MOD-0041 domain split).
//!
//! A worker completion is an observation, not publication authority. Once the
//! engine has retired a completion from worker accounting it moves the result
//! here; the store owns its path copies and session lease until exactly one of:
//! consumption (`takeFair` transfers ownership to the caller), session
//! cancellation, generation replacement or shutdown (each destroys it).
//!
//! The store never allocates. Admission charges every attempt against the
//! same budget whether it is pending, worker-owned or retained here, so a
//! completion always has a slot. Destroying an observation never resolves a
//! reconciliation obligation: obligations are owned by the window and only a
//! consumed, accepted observation may resolve one.
const std = @import("std");
const validation = @import("search_validation.zig");

pub fn Store(comptime slot_count: usize) type {
    return struct {
        const Self = @This();
        pub const capacity = slot_count;

        const Retained = struct {
            result: validation.Result,
            sequence: u64,
        };

        slots: [slot_count]?Retained = @splat(null),
        count: usize = 0,
        next_sequence: u64 = 1,
        /// Session served by the most recent `takeFair`; 0 before any.
        last_session: u64 = 0,

        pub fn isFull(self: *const Self) bool {
            return self.count == slot_count;
        }

        /// On error the caller keeps ownership of `result`.
        pub fn retain(self: *Self, result: validation.Result) error{ValidationObservationCapacity}!void {
            if (result.attempt_id == 0) unreachable; // only admitted attempts complete
            for (&self.slots) |*slot| {
                if (slot.* != null) continue;
                slot.* = .{ .result = result, .sequence = self.next_sequence };
                self.next_sequence += 1;
                self.count += 1;
                return;
            }
            return error.ValidationObservationCapacity;
        }

        pub fn countForSession(self: *const Self, session_id: u64) usize {
            var total: usize = 0;
            for (self.slots) |slot| {
                if (slot) |retained| {
                    if (retained.result.lease.id == session_id) total += 1;
                }
            }
            return total;
        }

        pub fn hasSession(self: *const Self, session_id: u64) bool {
            for (self.slots) |slot| {
                if (slot) |retained| {
                    if (retained.result.lease.id == session_id) return true;
                }
            }
            return false;
        }

        pub fn containsAttempt(self: *const Self, attempt_id: u64) bool {
            for (self.slots) |slot| {
                if (slot) |retained| {
                    if (retained.result.attempt_id == attempt_id) return true;
                }
            }
            return false;
        }

        /// Transfers the oldest observation of the next session after the
        /// previously served one, so one busy window cannot starve another.
        /// The slot is cleared before returning: each observation leaves once.
        pub fn takeFair(self: *Self) ?validation.Result {
            if (self.count == 0) return null;
            var next_session: ?u64 = null;
            var lowest_session: u64 = std.math.maxInt(u64);
            for (self.slots) |slot| {
                const retained = slot orelse continue;
                const id = retained.result.lease.id;
                lowest_session = @min(lowest_session, id);
                if (id > self.last_session and (next_session == null or id < next_session.?))
                    next_session = id;
            }
            const session_id = next_session orelse lowest_session;
            var chosen: ?usize = null;
            for (self.slots, 0..) |slot, index| {
                const retained = slot orelse continue;
                if (retained.result.lease.id != session_id) continue;
                if (chosen == null or retained.sequence < self.slots[chosen.?].?.sequence) chosen = index;
            }
            const index = chosen.?;
            const result = self.slots[index].?.result;
            self.slots[index] = null;
            self.count -= 1;
            self.last_session = session_id;
            return result;
        }

        /// Destroys every observation of a cancelled or closed session.
        pub fn retireSession(self: *Self, session_id: u64) usize {
            return self.retireMatching(session_id, std.math.maxInt(u64));
        }

        /// Destroys observations from generations before `generation`; the
        /// replacing generation's own observations are untouched.
        pub fn retireBeforeGeneration(self: *Self, session_id: u64, generation: u64) usize {
            return self.retireMatching(session_id, generation);
        }

        pub fn deinit(self: *Self) void {
            for (&self.slots) |*slot| {
                if (slot.*) |*retained| retained.result.deinit();
                slot.* = null;
            }
            self.count = 0;
        }

        fn retireMatching(self: *Self, session_id: u64, below_generation: u64) usize {
            var retired: usize = 0;
            for (&self.slots) |*slot| {
                const retained = &(slot.* orelse continue);
                if (retained.result.lease.id != session_id) continue;
                if (below_generation != std.math.maxInt(u64) and
                    retained.result.lease.generation >= below_generation) continue;
                retained.result.deinit();
                slot.* = null;
                self.count -= 1;
                retired += 1;
            }
            return retired;
        }
    };
}

const sessions = @import("search_sessions.zig");

fn testResult(lease: sessions.SessionLease, attempt_id: u64) !validation.Result {
    const identity: validation.Identity = .{ .device = 1, .inode = 2, .ctime_sec = 3, .ctime_nsec = 4 };
    var task = try validation.Task.init(lease, "/root/item", identity, identity, false, 3, 4, 1, null);
    task.attempt_id = attempt_id;
    return validation.retirePending(task, .superseded);
}

test "observation store transfers each observation exactly once and fairly across sessions" {
    var service = sessions.Service.init(std.testing.allocator);
    defer service.deinit();
    const first_id = try service.createSession();
    const second_id = try service.createSession();
    var first = try service.begin(first_id);
    defer first.release();
    var second = try service.begin(second_id);
    defer second.release();

    var store: Store(4) = .{};
    defer store.deinit();
    try store.retain(try testResult(first, 1));
    try store.retain(try testResult(first, 2));
    try store.retain(try testResult(first, 3));
    try store.retain(try testResult(second, 4));
    var overflow = try testResult(second, 5);
    try std.testing.expectError(error.ValidationObservationCapacity, store.retain(overflow));
    overflow.deinit(); // refusal left ownership with the caller

    var order: [4]u64 = undefined;
    for (&order) |*attempt| {
        var taken = store.takeFair().?;
        attempt.* = taken.attempt_id;
        try std.testing.expect(!store.containsAttempt(taken.attempt_id));
        taken.deinit();
    }
    try std.testing.expectEqualSlices(u64, &.{ 1, 4, 2, 3 }, &order);
    try std.testing.expect(store.takeFair() == null);
    try std.testing.expectEqual(@as(usize, 0), store.count);
}

test "observation retirement by session and generation leaves other owners intact" {
    var service = sessions.Service.init(std.testing.allocator);
    defer service.deinit();
    const session_id = try service.createSession();
    const other_id = try service.createSession();
    var old = try service.begin(session_id);
    defer old.release();
    var other = try service.begin(other_id);
    defer other.release();

    var store: Store(8) = .{};
    defer store.deinit();
    try store.retain(try testResult(old, 1));
    try store.retain(try testResult(other, 2));
    var current = try service.begin(session_id);
    defer current.release();
    try store.retain(try testResult(current, 3));

    try std.testing.expectEqual(@as(usize, 1), store.retireBeforeGeneration(session_id, current.generation));
    try std.testing.expect(!store.containsAttempt(1));
    try std.testing.expect(store.containsAttempt(3));
    try std.testing.expectEqual(@as(usize, 1), store.retireSession(session_id));
    try std.testing.expectEqual(@as(usize, 1), store.count);
    try std.testing.expect(store.hasSession(other_id));
    // The remaining observation is released by deinit (shutdown).
}
