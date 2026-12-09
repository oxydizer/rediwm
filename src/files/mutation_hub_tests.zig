const std = @import("std");
const c = @import("c_gfx");
const Hub = @import("mutation_hub.zig").Hub;
const coverage = @import("mutation_coverage.zig");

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
        _ = c.pthread_mutex_lock(&hub.mutex);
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
        _ = c.pthread_mutex_lock(&hub.mutex);
        const waiting = hub.waiting_consumers != 0;
        hub.unlock();
        if (waiting) break;
        std.atomic.spinLoopHint();
    }
    hub.close();
    _ = c.pthread_mutex_lock(&hub.mutex);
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
