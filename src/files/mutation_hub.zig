//! Consumer-neutral mutation lifetime and publication ordering.
//! No allocation or filesystem I/O while the hub is locked.
//!
//! Shared publication lease contract (MOD-0041): legacy, covered and
//! registered consumers use the same active_publications exclusion. Before
//! acquiring any lease, reserve all projection resources and independent
//! recovery intents. While leased, the caller must hold its consumer state
//! lock, revalidate the exact observation and dependency union, and perform
//! only a bounded, infallible, allocation-free commit. No filesystem I/O,
//! callbacks, blocking waits, or traversal restart are permitted. Every grant
//! must be followed by exactly one endPublication, including failed local
//! checks. Producer progress depends on timely release.
const std = @import("std");
const c = @import("c_gfx");
pub const coverage = @import("mutation_coverage.zig");
const history_mod = @import("mutation_history.zig");

pub const Hub = struct {
    pub const capacity = 64;
    pub const precise_capacity = 32;
    pub const path_capacity = 4096;
    pub const Token = struct { slot: usize, generation: u64 };
    pub const max_scopes = 8;
    pub const Authorization = enum { granted, conflict, unknown, pending, closed };
    pub const consumer_capacity = 8;
    const ConsumerMask = u8;
    pub const Consumer = struct { slot: usize, generation: u64 };
    pub const Registration = struct { consumer: Consumer, baseline: u64 };
    pub const Report = struct {
        end_epoch: u64,
        /// Global dirty has no precise scopes. Treat it as a reconciliation request.
        coverage: union(enum) {
            global_dirty,
            precise: []const coverage.Mutation,
        },
    };
    pub const Sink = struct {
        context: *anyopaque,
        /// True only after retaining effects or a conservative dirty fallback.
        /// Borrowed report paths are valid only during this call.
        retain: *const fn (*anyopaque, Report) bool,
    };
    pub const DispatchResult = enum { drained_snapshot, retry_needed };
    const ConsumerSlot = struct {
        generation: u64 = 0,
        baseline: u64 = 0,
        sink: ?Sink = null,
    };
    const Ticket = struct {
        token: Token,
        end_epoch: u64,

        fn earlier(_: void, a: Ticket, b: Ticket) bool {
            return a.end_epoch < b.end_epoch;
        }
    };
    const Snapshot = struct {
        paths: [path_capacity]u8 = undefined,
        scopes: [max_scopes]coverage.Mutation = undefined,
        count: usize = 0,
        required: ConsumerMask,
    };
    const Stored = struct { start: usize, len: usize, effect: coverage.Effect, verified: bool };
    const Slot = struct {
        generation: u64 = 0,
        active: bool = false,
        pending_delivery: bool = false,
        required: ConsumerMask = 0,
        begin_epoch: u64 = 0,
        end_epoch: u64 = 0,
        len: usize = 0,
        count: usize = 0,
        entries: [max_scopes]Stored = undefined,
        path: [path_capacity]u8 = undefined,
    };
    mutex: c.pthread_mutex_t = undefined,
    cond: c.pthread_cond_t = undefined,
    slots: [capacity]Slot = @splat(.{}),
    consumers: [consumer_capacity]ConsumerSlot = @splat(.{}),
    registered: ConsumerMask = 0,
    dispatching: bool = false,
    history: history_mod.Default = .{},
    epoch: u64 = 0,
    applied_epoch: u64 = 0,
    pending_deliveries: usize = 0,
    active_publications: usize = 0,
    waiting_producers: usize = 0,
    waiting_consumers: usize = 0,
    closed: bool = false,

    // Initialize in final storage; never copy an initialized hub.
    pub fn init(self: *Hub) !void {
        self.* = .{};
        if (c.pthread_mutex_init(&self.mutex, null) != 0) return error.MutexInitFailed;
        errdefer _ = c.pthread_mutex_destroy(&self.mutex);
        if (c.pthread_cond_init(&self.cond, null) != 0) return error.CondInitFailed;
    }
    pub fn deinit(self: *Hub) void {
        std.debug.assert(self.closed);
        std.debug.assert(self.active_publications == 0);
        std.debug.assert(self.waiting_producers == 0);
        std.debug.assert(self.waiting_consumers == 0);
        std.debug.assert(self.pending_deliveries == 0);
        std.debug.assert(self.registered == 0);
        std.debug.assert(!self.dispatching);
        for (&self.slots) |*slot| {
            std.debug.assert(!slot.active);
            std.debug.assert(!slot.pending_delivery);
        }
        _ = c.pthread_cond_destroy(&self.cond);
        _ = c.pthread_mutex_destroy(&self.mutex);
    }
    fn lock(self: *Hub) void {
        _ = c.pthread_mutex_lock(&self.mutex);
    }
    pub fn unlock(self: *Hub) void {
        _ = c.pthread_mutex_unlock(&self.mutex);
    }
    /// Drain registered waiters and leases. The owner must separately stop
    /// and join all callers before deinit, and finish outstanding deliveries.
    pub fn close(self: *Hub) void {
        self.lock();
        self.closed = true;
        _ = c.pthread_cond_broadcast(&self.cond);
        while (self.active_publications != 0 or self.waiting_producers != 0 or self.waiting_consumers != 0)
            _ = c.pthread_cond_wait(&self.cond, &self.mutex);
        self.unlock();
    }
    fn advance(self: *Hub) void {
        // Never wrap an epoch and accidentally authorize an obsolete read.
        self.epoch += 1;
    }
    pub fn begin(self: *Hub, path: []const u8) !Token {
        return self.beginPaths(&.{path});
    }
    /// Multiple disjoint paths share one lifetime. Legacy callers do not
    /// establish namespace identity, so their coverage remains conservative.
    /// Use beginCoverage with verified scopes for conflict-aware authorization.
    pub fn beginPaths(self: *Hub, paths: []const []const u8) !Token {
        var mutations: [max_scopes]coverage.Mutation = undefined;
        if (paths.len > max_scopes) return self.beginCoverage(&.{});
        for (paths, 0..) |p, i| mutations[i] = .{ .path = p, .effect = .subtree_changed };
        return self.beginCoverage(mutations[0..paths.len]);
    }

    /// Caller proves namespace comparability; otherwise disjointness is unknown.
    pub fn beginCoverage(self: *Hub, mutations: []const coverage.Mutation) !Token {
        self.lock();
        defer self.unlock();
        self.waiting_producers += 1;
        defer {
            self.waiting_producers -= 1;
            if (self.waiting_producers == 0) _ = c.pthread_cond_broadcast(&self.cond);
        }
        while (self.active_publications != 0 and !self.closed)
            _ = c.pthread_cond_wait(&self.cond, &self.mutex);
        return self.reserveCoverageLocked(mutations);
    }

    /// Nonblocking with respect to publication leases. No mutation is admitted
    /// on refusal; the caller may retry admission, not the filesystem effect.
    pub fn tryBeginCoverage(self: *Hub, mutations: []const coverage.Mutation) !Token {
        self.lock();
        defer self.unlock();
        if (self.closed) return error.Closed;
        if (self.active_publications != 0 or self.waiting_producers != 0)
            return error.PublicationBusy;
        return self.reserveCoverageLocked(mutations);
    }

    fn reserveCoverageLocked(self: *Hub, mutations: []const coverage.Mutation) !Token {
        if (self.closed) return error.Closed;
        // Reserve epoch space for every outstanding end and this begin/end.
        if (self.epoch >= std.math.maxInt(u64) - capacity - 2) return error.EpochExhausted;
        for (&self.slots, 0..) |*slot, i| {
            if (slot.active or slot.pending_delivery or slot.generation == std.math.maxInt(u64)) continue;
            slot.generation += 1;
            slot.active = true;
            slot.pending_delivery = true;
            slot.required = self.registered;
            self.pending_deliveries += 1;
            slot.len = 0;
            slot.count = 0;
            var used: usize = 0;
            if (i < precise_capacity and mutations.len <= max_scopes) {
                for (mutations) |mutation| {
                    if (mutation.path.len > path_capacity - used) {
                        slot.count = 0;
                        break;
                    }
                    @memcpy(slot.path[used..][0..mutation.path.len], mutation.path);
                    slot.entries[slot.count] = .{ .start = used, .len = mutation.path.len, .effect = mutation.effect, .verified = mutation.namespace_verified };
                    used += mutation.path.len;
                    slot.count += 1;
                }
            }
            // Legacy gate remains conservative for multi-path reports.
            if (slot.count == 1) slot.len = std.mem.trimEnd(u8, slot.path[0..used], "/").len;
            self.advance();
            slot.begin_epoch = self.epoch;
            self.recordSlot(slot);
            return .{ .slot = i, .generation = slot.generation };
        }
        return error.ScopeCapacity;
    }
    /// The filesystem mutation has finished. Its slot remains reserved until
    /// all required consumers retain the report, or legacy delivery completes.
    pub fn end(self: *Hub, token: Token) !void {
        self.lock();
        defer self.unlock();
        if (token.slot >= capacity) return error.InvalidToken;
        const slot = &self.slots[token.slot];
        if (!slot.active or slot.generation != token.generation) return error.InvalidToken;
        slot.active = false;
        self.advance();
        slot.end_epoch = self.epoch;
        self.recordSlot(slot);
        _ = c.pthread_cond_broadcast(&self.cond);
    }

    /// Acknowledge that this mutation's cache delivery has been applied.
    /// The returned epoch is publishable only when every outstanding delivery
    /// has completed; otherwise the caller's applied watermark must not move.
    pub fn completeDelivery(self: *Hub, token: Token) !?u64 {
        self.lock();
        defer self.unlock();
        if (self.registered != 0) return error.RegisteredConsumers;
        return self.retire(try self.endedSlot(token));
    }

    fn endedSlot(self: *Hub, token: Token) error{InvalidToken}!*Slot {
        if (token.slot >= capacity) return error.InvalidToken;
        const slot = &self.slots[token.slot];
        if (slot.active or !slot.pending_delivery or slot.generation != token.generation)
            return error.InvalidToken;
        return slot;
    }

    fn retire(self: *Hub, slot: *Slot) ?u64 {
        std.debug.assert(slot.required == 0);
        slot.pending_delivery = false;
        std.debug.assert(self.pending_deliveries != 0);
        self.pending_deliveries -= 1;
        if (self.pending_deliveries == 0) {
            self.applied_epoch = self.epoch;
            _ = c.pthread_cond_broadcast(&self.cond);
            return self.epoch;
        }
        return null;
    }

    fn consumerBit(index: usize) ConsumerMask {
        return @as(ConsumerMask, 1) << @intCast(index);
    }

    fn consumerSlot(self: *Hub, consumer: Consumer) error{InvalidConsumer}!*ConsumerSlot {
        if (consumer.slot >= consumer_capacity) return error.InvalidConsumer;
        const slot = &self.consumers[consumer.slot];
        if (slot.sink == null or slot.generation != consumer.generation) return error.InvalidConsumer;
        return slot;
    }

    fn membershipQuiescent(self: *Hub) bool {
        return self.pending_deliveries == 0 and self.active_publications == 0 and
            self.waiting_producers == 0 and self.waiting_consumers == 0 and !self.dispatching;
    }

    pub fn registerConsumer(self: *Hub, sink: Sink) !Registration {
        self.lock();
        defer self.unlock();
        if (self.closed) return error.Closed;
        if (!self.membershipQuiescent()) return error.Busy;
        for (&self.consumers, 0..) |*slot, i| {
            if (slot.sink != null or slot.generation == std.math.maxInt(u64)) continue;
            slot.generation += 1;
            slot.baseline = self.epoch;
            slot.sink = sink;
            self.registered |= consumerBit(i);
            return .{ .consumer = .{ .slot = i, .generation = slot.generation }, .baseline = slot.baseline };
        }
        return error.ConsumerCapacity;
    }

    pub fn deregisterConsumer(self: *Hub, consumer: Consumer) !void {
        self.lock();
        defer self.unlock();
        const slot = try self.consumerSlot(consumer);
        if (!self.membershipQuiescent()) return error.Busy;
        slot.sink = null;
        self.registered &= ~consumerBit(consumer.slot);
    }

    /// An acknowledgement after an older gap cannot advance this frontier.
    /// Covered authorization can still prove disjointness across such a gap.
    pub fn deliveredThrough(self: *Hub, consumer: Consumer) !u64 {
        self.lock();
        defer self.unlock();
        _ = try self.consumerSlot(consumer);
        const bit = consumerBit(consumer.slot);
        var frontier = self.epoch;
        for (&self.slots) |*slot| {
            if (slot.required & bit != 0) frontier = @min(frontier, slot.begin_epoch - 1);
        }
        return frontier;
    }

    fn acknowledge(self: *Hub, token: Token, consumer: Consumer) !void {
        self.lock();
        defer self.unlock();
        _ = try self.consumerSlot(consumer);
        const slot = try self.endedSlot(token);
        const bit = consumerBit(consumer.slot);
        if (slot.required & bit == 0) return error.DuplicateAcknowledgement;
        slot.required &= ~bit;
        if (slot.required == 0) _ = self.retire(slot);
    }

    fn copyReport(self: *Hub, ticket: Ticket, out: *Snapshot) void {
        self.lock();
        defer self.unlock();
        const slot = self.endedSlot(ticket.token) catch unreachable;
        out.required = slot.required;
        var used: usize = 0;
        for (slot.entries[0..slot.count], 0..) |entry, i| {
            const path = slot.path[entry.start..][0..entry.len];
            if (!entry.verified or entry.effect == .unknown or !coverage.canonical(path)) return;
            const owned = out.paths[used..][0..entry.len];
            @memcpy(owned, path);
            out.scopes[i] = .{ .path = owned, .effect = entry.effect, .namespace_verified = true };
            used += entry.len;
        }
        out.count = slot.count;
    }

    /// The owner schedules bounded passes and retries. Membership is frozen
    /// for the duration of a pass, including while calling a sink.
    pub fn dispatch(self: *Hub) !DispatchResult {
        var tickets: [capacity]Ticket = undefined;
        var count: usize = 0;
        self.lock();
        if (self.dispatching or self.registered == 0) {
            const err = if (self.dispatching) error.Busy else error.NoConsumers;
            self.unlock();
            return err;
        }
        self.dispatching = true;
        const consumers = self.consumers;
        for (&self.slots, 0..) |*slot, i| {
            if (slot.active or slot.required == 0) continue;
            tickets[count] = .{ .token = .{ .slot = i, .generation = slot.generation }, .end_epoch = slot.end_epoch };
            count += 1;
        }
        self.unlock();
        defer {
            self.lock();
            self.dispatching = false;
            self.unlock();
        }

        std.mem.sort(Ticket, tickets[0..count], {}, Ticket.earlier);
        var result: DispatchResult = .drained_snapshot;
        for (tickets[0..count]) |ticket| {
            var snapshot: Snapshot = .{ .required = 0 };
            self.copyReport(ticket, &snapshot);
            const report: Report = .{
                .end_epoch = ticket.end_epoch,
                .coverage = if (snapshot.count == 0) .global_dirty else .{ .precise = snapshot.scopes[0..snapshot.count] },
            };
            for (consumers, 0..) |slot, i| {
                if (snapshot.required & consumerBit(i) == 0) continue;
                const sink = slot.sink.?;
                if (sink.retain(sink.context, report)) {
                    self.acknowledge(ticket.token, .{ .slot = i, .generation = slot.generation }) catch unreachable;
                } else {
                    result = .retry_needed;
                }
            }
        }
        return result;
    }
    fn slotCoverage(slot: *const Slot, out: *[max_scopes]coverage.Mutation) []const coverage.Mutation {
        for (slot.entries[0..slot.count], 0..) |entry, i| {
            out[i] = .{ .path = slot.path[entry.start..][0..entry.len], .effect = entry.effect, .namespace_verified = entry.verified };
        }
        return out[0..slot.count];
    }

    fn recordSlot(self: *Hub, slot: *const Slot) void {
        var mutations: [max_scopes]coverage.Mutation = undefined;
        self.history.append(self.epoch, slotCoverage(slot, &mutations)) catch unreachable;
    }

    /// Preliminary shared gate. Caller holds its consumer state lock and
    /// follows the shared allocation-free publication lease contract above.
    /// Supplies the dispatcher-acknowledged watermark actually retained.
    /// Pending lifetimes are conservatively checked even when they began
    /// before the observation baseline. One grant covers the entire union.
    pub fn beginCoveredPublication(self: *Hub, baseline: u64, delivered: u64, deps: []const coverage.Dependency) Authorization {
        self.lock();
        defer self.unlock();
        if (self.closed) return .closed;
        if (deps.len == 0 or deps.len > max_scopes) return .unknown;
        if (self.registered != 0 or self.waiting_producers != 0 or delivered != self.applied_epoch) return .pending;
        return self.authorizeCoverage(baseline, deps, 0);
    }

    /// Caller holds the consumer state lock and keeps its observation baseline
    /// unchanged through authorization and the resulting publication lease.
    /// This lease obeys the same bounded, allocation-free commit restriction
    /// as beginPublication; it does not authorize recovery work or callbacks.
    pub fn beginRegisteredPublication(self: *Hub, consumer: Consumer, baseline: u64, deps: []const coverage.Dependency) Authorization {
        if (deps.len == 0 or deps.len > max_scopes) return .unknown;
        var remaining: usize = path_capacity;
        for (deps) |dep| {
            if (dep.path.len > remaining or !coverage.canonical(dep.path)) return .unknown;
            remaining -= dep.path.len;
        }
        self.lock();
        defer self.unlock();
        if (self.closed) return .closed;
        const slot = self.consumerSlot(consumer) catch return .unknown;
        if (baseline < slot.baseline) return .unknown;
        if (self.waiting_producers != 0) return .pending;
        return self.authorizeCoverage(baseline, deps, consumerBit(consumer.slot));
    }

    fn authorizeCoverage(self: *Hub, baseline: u64, deps: []const coverage.Dependency, consumer: ConsumerMask) Authorization {
        switch (self.history.check(baseline, deps)) {
            .conflict => return .conflict,
            .unknown => return .unknown,
            .disjoint => {},
        }
        for (&self.slots) |*slot| {
            const owed = if (consumer == 0) slot.pending_delivery else slot.required & consumer != 0;
            if (!slot.active and !owed) continue;
            var mutations: [max_scopes]coverage.Mutation = undefined;
            switch (coverage.compareAll(deps, slotCoverage(slot, &mutations))) {
                .conflict => return .conflict,
                .unknown => return .unknown,
                .disjoint => {},
            }
        }
        self.active_publications += 1;
        return .granted;
    }

    pub fn waitingProducerCount(self: *Hub) usize {
        self.lock();
        defer self.unlock();
        return self.waiting_producers;
    }

    pub fn currentEpoch(self: *Hub) u64 {
        self.lock();
        defer self.unlock();
        return self.epoch;
    }
    fn covers(a: []const u8, b: []const u8) bool {
        return std.mem.eql(u8, a, b) or
            (b.len > a.len and std.mem.startsWith(u8, b, a) and b[a.len] == '/');
    }
    fn blocked(self: *Hub, path: []const u8) bool {
        const scope = std.mem.trimEnd(u8, path, "/");
        for (&self.slots) |*slot| {
            if (!slot.active) continue;
            if (slot.len == 0 or scope.len == 0 or scope[0] != '/') return true;
            const active = slot.path[0..slot.len];
            if (covers(active, scope) or covers(scope, active)) return true;
        }
        return false;
    }
    /// Current epoch is safe to publish only after every mutation delivery
    /// has been acknowledged.
    pub fn synchronizedEpoch(self: *Hub) ?u64 {
        self.lock();
        defer self.unlock();
        if (self.closed or self.registered != 0 or self.pending_deliveries != 0) return null;
        for (&self.slots) |*slot| if (slot.active or slot.pending_delivery) return null;
        return self.epoch;
    }

    /// Park until all mutation lifetimes have ended, their cache deliveries
    /// have been acknowledged, and the requested path is unblocked.
    pub fn wakeWaiters(self: *Hub) void {
        self.lock();
        _ = c.pthread_cond_broadcast(&self.cond);
        self.unlock();
    }

    pub fn waitForPublicationReady(self: *Hub, path: []const u8, stop: *const std.atomic.Value(bool)) bool {
        self.lock();
        self.waiting_consumers += 1;
        defer {
            self.waiting_consumers -= 1;
            if (self.closed and self.waiting_consumers == 0) _ = c.pthread_cond_broadcast(&self.cond);
            self.unlock();
        }
        while (!self.closed and self.registered == 0 and !stop.load(.acquire) and
            (self.waiting_producers != 0 or self.applied_epoch != self.epoch or self.blocked(path)))
            _ = c.pthread_cond_wait(&self.cond, &self.mutex);
        return !self.closed and self.registered == 0 and !stop.load(.acquire);
    }

    /// Legacy publication lease; see the shared contract at the top of this
    /// file. Reserve a publication interval without holding the hub mutex
    /// during the consumer's commit. Producers cannot begin a mutation lifetime
    /// until every active publication lease has been released.
    ///
    /// The consumer must hold its own state lock and validate its local
    /// revision. The commit may traverse consumer-owned cached state, but must
    /// not allocate, perform I/O, or invoke callbacks. The hub mutex is not
    /// held during the leased interval.
    pub fn beginPublication(self: *Hub, captured_epoch: u64, path: []const u8) bool {
        self.lock();
        defer self.unlock();
        if (self.closed or self.registered != 0 or self.waiting_producers != 0 or captured_epoch != self.epoch or self.applied_epoch != self.epoch or self.blocked(path)) return false;
        self.active_publications += 1;
        return true;
    }

    pub fn endPublication(self: *Hub) void {
        self.lock();
        std.debug.assert(self.active_publications != 0);
        self.active_publications -= 1;
        if (self.active_publications == 0) _ = c.pthread_cond_broadcast(&self.cond);
        self.unlock();
    }

    /// Legacy bounded publication gate. Prefer beginPublication for commits
    /// that cannot safely execute while holding the hub mutex.
    pub fn authorize(self: *Hub, applied_epoch: u64, path: []const u8) bool {
        self.lock();
        if (self.closed or self.registered != 0 or self.waiting_producers != 0 or applied_epoch != self.epoch or self.applied_epoch != self.epoch or self.blocked(path)) {
            self.unlock();
            return false;
        }
        return true;
    }
};

test {
    _ = @import("mutation_hub_tests.zig");
    _ = @import("mutation_dispatch_tests.zig");
}

test "nonblocking coverage admission refuses an active publication without changing epoch" {
    var hub: Hub = undefined;
    try hub.init();
    defer hub.deinit();
    defer hub.close();
    const baseline = hub.currentEpoch();
    try std.testing.expect(hub.beginPublication(baseline, "/root"));
    {
        defer hub.endPublication();
        try std.testing.expectError(error.PublicationBusy, hub.tryBeginCoverage(&.{}));
        try std.testing.expectEqual(baseline, hub.currentEpoch());
    }
    const token = try hub.tryBeginCoverage(&.{});
    try hub.end(token);
    _ = try hub.completeDelivery(token);
}
