//! Consumer-neutral mutation lifetime and publication ordering.
//! No allocation or filesystem I/O while the hub is locked.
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
    const Stored = struct { start: usize, len: usize, effect: coverage.Effect, verified: bool };
    const Slot = struct {
        generation: u64 = 0,
        active: bool = false,
        pending_delivery: bool = false,
        len: usize = 0,
        count: usize = 0,
        entries: [max_scopes]Stored = undefined,
        path: [path_capacity]u8 = undefined,
    };
    mutex: c.pthread_mutex_t = undefined,
    cond: c.pthread_cond_t = undefined,
    slots: [capacity]Slot = @splat(.{}),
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
        if (self.closed) return error.Closed;
        // Reserve epoch space for every outstanding end and this begin/end.
        if (self.epoch >= std.math.maxInt(u64) - capacity - 2) return error.EpochExhausted;
        for (&self.slots, 0..) |*slot, i| {
            if (slot.active or slot.pending_delivery or slot.generation == std.math.maxInt(u64)) continue;
            slot.generation += 1;
            slot.active = true;
            slot.pending_delivery = true;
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
            self.recordSlot(slot);
            return .{ .slot = i, .generation = slot.generation };
        }
        return error.ScopeCapacity;
    }
    /// The filesystem mutation has finished. Its slot remains reserved until
    /// the consumer acknowledges delivery with completeDelivery().
    pub fn end(self: *Hub, token: Token) !void {
        self.lock();
        defer self.unlock();
        if (token.slot >= capacity) return error.InvalidToken;
        const slot = &self.slots[token.slot];
        if (!slot.active or slot.generation != token.generation) return error.InvalidToken;
        slot.active = false;
        self.advance();
        self.recordSlot(slot);
        _ = c.pthread_cond_broadcast(&self.cond);
    }

    /// Acknowledge that this mutation's cache delivery has been applied.
    /// The returned epoch is publishable only when every outstanding delivery
    /// has completed; otherwise the caller's applied watermark must not move.
    pub fn completeDelivery(self: *Hub, token: Token) !?u64 {
        self.lock();
        defer self.unlock();
        if (token.slot >= capacity) return error.InvalidToken;
        const slot = &self.slots[token.slot];
        if (slot.active or !slot.pending_delivery or slot.generation != token.generation)
            return error.InvalidToken;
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

    /// Preliminary shared gate. The caller holds its state lock and supplies
    /// the dispatcher-acknowledged watermark it has actually retained.
    /// Pending lifetimes are conservatively checked even when they began
    /// before the observation baseline. One grant covers the entire union.
    pub fn beginCoveredPublication(self: *Hub, baseline: u64, delivered: u64, deps: []const coverage.Dependency) Authorization {
        self.lock();
        defer self.unlock();
        if (self.closed) return .closed;
        if (deps.len == 0 or deps.len > max_scopes) return .unknown;
        if (self.waiting_producers != 0 or delivered != self.applied_epoch) return .pending;
        switch (self.history.check(baseline, deps)) {
            .conflict => return .conflict,
            .unknown => return .unknown,
            .disjoint => {},
        }
        for (&self.slots) |*slot| {
            if (!slot.active and !slot.pending_delivery) continue;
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
        if (self.closed or self.pending_deliveries != 0) return null;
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
        while (!self.closed and !stop.load(.acquire) and
            (self.waiting_producers != 0 or self.applied_epoch != self.epoch or self.blocked(path)))
            _ = c.pthread_cond_wait(&self.cond, &self.mutex);
        return !self.closed and !stop.load(.acquire);
    }

    /// Reserve a publication interval without holding the hub mutex during
    /// the consumer's commit. Producers cannot begin a mutation lifetime
    /// until every active publication lease has been released.
    ///
    /// The consumer must hold its own state lock and validate its local
    /// revision. The commit may traverse consumer-owned cached state, but must
    /// not allocate, perform I/O, or invoke callbacks. The hub mutex is not
    /// held during the leased interval.
    pub fn beginPublication(self: *Hub, captured_epoch: u64, path: []const u8) bool {
        self.lock();
        defer self.unlock();
        if (self.closed or self.waiting_producers != 0 or captured_epoch != self.epoch or self.applied_epoch != self.epoch or self.blocked(path)) return false;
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
        if (self.closed or self.waiting_producers != 0 or applied_epoch != self.epoch or self.applied_epoch != self.epoch or self.blocked(path)) {
            self.unlock();
            return false;
        }
        return true;
    }
};

test "mutation scope lifetimes overlap and reject stale tokens" {
    var hub: Hub = undefined;
    try hub.init();
    defer hub.deinit();
    defer hub.close();
    const a = try hub.begin("/root/a");
    const b = try hub.begin("/root/a/sub");
    try std.testing.expect(!hub.authorize(hub.currentEpoch(), "/root/ab"));
    try hub.end(a);
    _ = try hub.completeDelivery(a);
    try std.testing.expect(hub.synchronizedEpoch() == null);
    const replacement = try hub.begin("/other");
    try std.testing.expectError(error.InvalidToken, hub.end(a));
    try hub.end(b);
    _ = try hub.completeDelivery(b);
    try std.testing.expect(!hub.authorize(hub.currentEpoch(), "/other"));
    try hub.end(replacement);
    const completed_epoch = (try hub.completeDelivery(replacement)).?;
    try std.testing.expectEqual(hub.currentEpoch(), completed_epoch);
    try std.testing.expectEqual(@as(?u64, completed_epoch), hub.synchronizedEpoch());
    try std.testing.expect(hub.authorize(hub.currentEpoch(), "/root/a"));
    hub.unlock();
    try std.testing.expect(hub.authorize(hub.currentEpoch(), "/other"));
    hub.unlock();
}

test "mutation epoch rejects delayed delivery even after scope ends" {
    var hub: Hub = undefined;
    try hub.init();
    defer hub.deinit();
    defer hub.close();
    const old = hub.currentEpoch();
    const token = try hub.begin("/a");
    try hub.end(token);
    try std.testing.expect(!hub.authorize(old, "/b"));
    try std.testing.expect(!hub.authorize(hub.currentEpoch(), "/b"));
    _ = try hub.completeDelivery(token);
    try std.testing.expect(hub.authorize(hub.currentEpoch(), "/b"));
    hub.unlock();
}

test "publication lease rejects stale epochs and overlapping mutations" {
    var hub: Hub = undefined;
    try hub.init();
    defer hub.deinit();
    defer hub.close();

    const captured = hub.currentEpoch();
    const token = try hub.begin("/tree");
    try std.testing.expect(!hub.beginPublication(captured, "/tree/child"));
    try hub.end(token);

    // Ending a mutation does not make a scan dispatched before it current.
    try std.testing.expect(!hub.beginPublication(captured, "/unrelated"));
    const fresh = hub.currentEpoch();
    try std.testing.expect(!hub.beginPublication(fresh, "/unrelated"));
    _ = try hub.completeDelivery(token);
    try std.testing.expect(hub.beginPublication(fresh, "/unrelated"));
    hub.endPublication();
}

const AppliedWait = struct {
    hub: *Hub,
    started: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(false),
    stop: std.atomic.Value(bool) = .init(false),

    fn wait(self: *AppliedWait) void {
        self.started.store(true, .release);
        _ = self.hub.waitForPublicationReady("/a", &self.stop);
        self.finished.store(true, .release);
    }
};

test "parked consumers resume only after mutation delivery acknowledgement" {
    var hub: Hub = undefined;
    try hub.init();
    defer hub.deinit();
    defer hub.close();

    const token = try hub.begin("/a");
    try hub.end(token);
    var waiter: AppliedWait = .{ .hub = &hub };
    const thread = try std.Thread.spawn(.{}, AppliedWait.wait, .{&waiter});
    while (!waiter.started.load(.acquire)) std.atomic.spinLoopHint();
    try std.testing.expect(!waiter.finished.load(.acquire));

    _ = try hub.completeDelivery(token);
    thread.join();
    try std.testing.expect(waiter.finished.load(.acquire));
}

test "mutation capacity degrades globally without losing token lifetimes" {
    var hub: Hub = undefined;
    try hub.init();
    defer hub.deinit();
    defer hub.close();
    var tokens: [Hub.capacity]Hub.Token = undefined;
    for (&tokens) |*token| token.* = try hub.begin("/a");
    try std.testing.expectError(error.ScopeCapacity, hub.begin("/b"));
    try std.testing.expect(!hub.authorize(hub.currentEpoch(), "/b"));
    for (tokens[Hub.precise_capacity..]) |token| {
        try hub.end(token);
        _ = try hub.completeDelivery(token);
    }
    try std.testing.expect(!hub.authorize(hub.currentEpoch(), "/b"));
    for (tokens[0..Hub.precise_capacity]) |token| {
        try hub.end(token);
        _ = try hub.completeDelivery(token);
    }
    try std.testing.expect(hub.authorize(hub.currentEpoch(), "/b"));
    hub.unlock();
    hub.close();
    try std.testing.expectError(error.Closed, hub.begin("/a"));
}

test "mutation multi-path fallback owns one independent lifetime" {
    var hub: Hub = undefined;
    try hub.init();
    defer hub.deinit();
    defer hub.close();
    const move = try hub.beginPaths(&.{ "/a/source", "/b/destination" });
    const other = try hub.begin("/c");
    try std.testing.expect(!hub.authorize(hub.currentEpoch(), "/unrelated"));
    try hub.end(move);
    _ = try hub.completeDelivery(move);
    try std.testing.expect(!hub.authorize(hub.currentEpoch(), "/c"));
    try std.testing.expect(!hub.authorize(hub.currentEpoch(), "/unrelated"));
    try hub.end(other);
    _ = try hub.completeDelivery(other);
    try std.testing.expect(hub.authorize(hub.currentEpoch(), "/unrelated"));
    hub.unlock();
}

test "mutation epoch exhaustion reserves completion after shutdown" {
    var hub: Hub = undefined;
    try hub.init();
    defer hub.deinit();
    defer hub.close();
    hub.epoch = std.math.maxInt(u64) - Hub.capacity - 3;
    const token = try hub.begin("/a");
    try std.testing.expectError(error.EpochExhausted, hub.begin("/b"));
    hub.close();
    try std.testing.expectError(error.Closed, hub.begin("/b"));
    try std.testing.expect(!hub.authorize(hub.currentEpoch(), "/b"));
    try hub.end(token);
    _ = try hub.completeDelivery(token);
    try std.testing.expectEqual(std.math.maxInt(u64) - Hub.capacity - 1, hub.currentEpoch());
}

const PublicationRace = struct {
    hub: *Hub,
    started: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(false),
    token: ?Hub.Token = null,

    fn producer(self: *PublicationRace) void {
        self.started.store(true, .release);
        self.token = self.hub.begin("/a") catch unreachable;
        self.finished.store(true, .release);
    }
};

test "mutation producer cannot pass an authorized publication" {
    var hub: Hub = undefined;
    try hub.init();
    defer hub.deinit();
    defer hub.close();
    const epoch = hub.currentEpoch();
    var race: PublicationRace = .{ .hub = &hub };
    try std.testing.expect(hub.authorize(epoch, "/a"));
    const thread = std.Thread.spawn(.{}, PublicationRace.producer, .{&race}) catch |err| {
        hub.unlock();
        return err;
    };
    while (!race.started.load(.acquire)) std.atomic.spinLoopHint();
    const premature = race.finished.load(.acquire);
    hub.unlock();
    thread.join();
    defer {
        hub.end(race.token.?) catch unreachable;
        _ = hub.completeDelivery(race.token.?) catch unreachable;
    }
    try std.testing.expect(!premature);
    try std.testing.expect(race.finished.load(.acquire));
    try std.testing.expect(!hub.authorize(epoch, "/a"));
    try std.testing.expect(!hub.authorize(hub.currentEpoch(), "/a"));
}


const LeaseRace = struct {
    hub: *Hub,
    started: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(false),
    token: ?Hub.Token = null,

    fn producer(self: *LeaseRace) void {
        self.started.store(true, .release);
        self.token = self.hub.begin("/a") catch unreachable;
        self.finished.store(true, .release);
    }
};

test "mutation producer waits for publication lease without holding hub mutex" {
    var hub: Hub = undefined;
    try hub.init();
    defer hub.deinit();
    defer hub.close();
    const epoch = hub.currentEpoch();
    try std.testing.expect(hub.beginPublication(epoch, "/a"));

    var race: LeaseRace = .{ .hub = &hub };
    const thread = try std.Thread.spawn(.{}, LeaseRace.producer, .{&race});
    while (!race.started.load(.acquire)) std.atomic.spinLoopHint();

    // The producer is waiting on the condition variable, not holding the
    // hub mutex: readers can still inspect the epoch while publication runs.
    try std.testing.expectEqual(epoch, hub.currentEpoch());
    try std.testing.expect(!race.finished.load(.acquire));

    hub.endPublication();
    thread.join();
    defer {
        hub.end(race.token.?) catch unreachable;
        _ = hub.completeDelivery(race.token.?) catch unreachable;
    }
    try std.testing.expect(race.finished.load(.acquire));
    try std.testing.expect(!hub.beginPublication(epoch, "/a"));
}

test "waiting mutation producer prevents publication lease barging" {
    var hub: Hub = undefined;
    try hub.init();
    defer hub.deinit();
    defer hub.close();
    const epoch = hub.currentEpoch();
    try std.testing.expect(hub.beginPublication(epoch, "/a"));
    var race: LeaseRace = .{ .hub = &hub };
    const thread = std.Thread.spawn(.{}, LeaseRace.producer, .{&race}) catch |err| {
        hub.endPublication();
        return err;
    };
    while (true) {
        hub.lock();
        const waiting = hub.waiting_producers != 0;
        hub.unlock();
        if (waiting) break;
        std.atomic.spinLoopHint();
    }
    const barged = hub.beginPublication(epoch, "/b");
    if (barged) hub.endPublication();
    hub.endPublication();
    thread.join();
    try hub.end(race.token.?);
    _ = try hub.completeDelivery(race.token.?);
    try std.testing.expect(!barged);
    try std.testing.expect(hub.beginPublication(hub.currentEpoch(), "/b"));
    hub.endPublication();
}

test "hub close drains a parked consumer with outstanding delivery" {
    var hub: Hub = undefined;
    try hub.init();
    defer hub.deinit();
    defer hub.close();
    const token = try hub.begin("/a");
    try hub.end(token);
    defer {
        _ = hub.completeDelivery(token) catch unreachable;
    }
    var waiter: AppliedWait = .{ .hub = &hub };
    const thread = try std.Thread.spawn(.{}, AppliedWait.wait, .{&waiter});
    while (true) {
        hub.lock();
        const waiting = hub.waiting_consumers != 0;
        hub.unlock();
        if (waiting) break;
        std.atomic.spinLoopHint();
    }
    hub.close();
    hub.lock();
    const remaining = hub.waiting_consumers;
    hub.unlock();
    thread.join();
    try std.testing.expectEqual(@as(usize, 0), remaining);
    try std.testing.expect(waiter.finished.load(.acquire));
    try std.testing.expect(!hub.waitForPublicationReady("/a", &waiter.stop));
}

test {
    _ = @import("mutation_coverage.zig");
    _ = @import("mutation_history.zig");
}

test "covered publication retains history after acknowledgement and checks union" {
    var hub: Hub = undefined;
    try hub.init();
    defer hub.deinit();
    defer hub.close();
    const deps = [_]coverage.Dependency{.{ .path = "/documents", .kind = .directory, .namespace_verified = true }};
    const token = try hub.beginCoverage(&.{.{ .path = "/downloads/a", .effect = .entry_changed, .namespace_verified = true }});
    try std.testing.expectEqual(Hub.Authorization.granted, hub.beginCoveredPublication(0, 0, &deps));
    hub.endPublication();
    try hub.end(token);
    const delivered = (try hub.completeDelivery(token)).?;
    try std.testing.expectEqual(Hub.Authorization.pending, hub.beginCoveredPublication(0, 0, &deps));
    try std.testing.expectEqual(Hub.Authorization.granted, hub.beginCoveredPublication(0, delivered, &deps));
    hub.endPublication();
    const next = try hub.beginCoverage(&.{
        .{ .path = "/downloads/a", .effect = .entry_changed, .namespace_verified = true },
        .{ .path = "/documents/a", .effect = .entry_changed, .namespace_verified = true },
    });
    try std.testing.expectEqual(Hub.Authorization.conflict, hub.beginCoveredPublication(hub.currentEpoch(), delivered, &deps));
    try hub.end(next);
    try std.testing.expectEqual(Hub.Authorization.conflict, hub.beginCoveredPublication(hub.currentEpoch(), delivered, &deps));
    const final_epoch = (try hub.completeDelivery(next)).?;
    try std.testing.expectEqual(Hub.Authorization.conflict, hub.beginCoveredPublication(delivered, final_epoch, &deps));
}

test "covered publication detects an operation that began before observation" {
    var hub: Hub = undefined;
    try hub.init();
    defer hub.deinit();
    defer hub.close();

    const deps = [_]coverage.Dependency{.{ .path = "/root", .kind = .directory, .namespace_verified = true }};
    const mutation = try hub.beginCoverage(&.{
        .{ .path = "/root/child", .effect = .entry_changed, .namespace_verified = true },
    });
    const observation_epoch = hub.currentEpoch();
    try std.testing.expectEqual(Hub.Authorization.conflict, hub.beginCoveredPublication(observation_epoch, 0, &deps));
    try hub.end(mutation);
    try std.testing.expectEqual(Hub.Authorization.conflict, hub.beginCoveredPublication(observation_epoch, 0, &deps));

    const delivered = (try hub.completeDelivery(mutation)).?;
    try std.testing.expectEqual(Hub.Authorization.conflict, hub.beginCoveredPublication(observation_epoch, delivered, &deps));
    try std.testing.expectEqual(Hub.Authorization.granted, hub.beginCoveredPublication(delivered, delivered, &deps));
    hub.endPublication();
}

test "covered publication permits verified siblings during active and pending delivery" {
    var hub: Hub = undefined;
    try hub.init();
    defer hub.deinit();
    defer hub.close();

    const deps = [_]coverage.Dependency{.{ .path = "/right", .kind = .subtree, .namespace_verified = true }};
    const alias_deps = [_]coverage.Dependency{.{ .path = "/right", .kind = .subtree }};
    const mutation = try hub.beginCoverage(&.{
        .{ .path = "/left/child", .effect = .entry_changed, .namespace_verified = true },
    });
    try std.testing.expectEqual(Hub.Authorization.granted, hub.beginCoveredPublication(0, 0, &deps));
    hub.endPublication();
    try std.testing.expectEqual(Hub.Authorization.unknown, hub.beginCoveredPublication(0, 0, &alias_deps));
    try hub.end(mutation);
    try std.testing.expectEqual(Hub.Authorization.granted, hub.beginCoveredPublication(0, 0, &deps));
    hub.endPublication();

    const delivered = (try hub.completeDelivery(mutation)).?;
    try std.testing.expectEqual(Hub.Authorization.pending, hub.beginCoveredPublication(0, 0, &deps));
    try std.testing.expectEqual(Hub.Authorization.granted, hub.beginCoveredPublication(0, delivered, &deps));
    hub.endPublication();
}

test "covered publication expires paused observation history without retaining cursors" {
    var hub: Hub = undefined;
    try hub.init();
    defer hub.deinit();
    defer hub.close();

    const deps = [_]coverage.Dependency{.{ .path = "/right", .kind = .subtree, .namespace_verified = true }};
    for (0..70) |_| {
        const mutation = try hub.beginCoverage(&.{
            .{ .path = "/left/child", .effect = .entry_changed, .namespace_verified = true },
        });
        try hub.end(mutation);
        _ = try hub.completeDelivery(mutation);
    }
    const latest = hub.currentEpoch();
    try std.testing.expectEqual(Hub.Authorization.unknown, hub.beginCoveredPublication(0, latest, &deps));
    try std.testing.expectEqual(Hub.Authorization.granted, hub.beginCoveredPublication(latest, latest, &deps));
    hub.endPublication();
}

test "covered publication checks both relocation endpoints atomically" {
    var hub: Hub = undefined;
    try hub.init();
    defer hub.deinit();
    defer hub.close();

    const deps = [_]coverage.Dependency{
        .{ .path = "/elsewhere", .kind = .directory, .namespace_verified = true },
        .{ .path = "/destination", .kind = .directory, .namespace_verified = true },
    };
    const mutation = try hub.beginCoverage(&.{
        .{ .path = "/source/file", .effect = .entry_changed, .namespace_verified = true },
        .{ .path = "/destination/file", .effect = .entry_changed, .namespace_verified = true },
    });
    try std.testing.expectEqual(Hub.Authorization.conflict, hub.beginCoveredPublication(0, 0, &deps));
    try hub.end(mutation);
    const delivered = (try hub.completeDelivery(mutation)).?;
    try std.testing.expectEqual(Hub.Authorization.conflict, hub.beginCoveredPublication(0, delivered, &deps));
}
