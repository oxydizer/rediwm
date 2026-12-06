const std = @import("std");
const mutation = @import("mutation_hub.zig");
const Hub = mutation.Hub;
const coverage = mutation.coverage;

const Capture = struct {
    calls: usize = 0,
    retry_epoch: ?u64 = null,
    received: [Hub.capacity + 1]u64 = undefined,
    dirty: usize = 0,
    saw_move: bool = false,
    probe_hub: ?*Hub = null,
    reentry_rejected: bool = false,

    fn sink(self: *Capture) Hub.Sink {
        return .{ .context = self, .retain = retain };
    }

    fn retain(context: *anyopaque, report: Hub.Report) bool {
        const self: *Capture = @ptrCast(@alignCast(context));
        self.received[self.calls] = report.end_epoch;
        self.calls += 1;
        if (self.probe_hub) |hub| {
            if (hub.dispatch()) |_| {} else |err| {
                self.reentry_rejected = err == error.Busy;
            }
        }
        if (self.retry_epoch == report.end_epoch) return false;
        switch (report.coverage) {
            .global_dirty => self.dirty += 1,
            .precise => |scopes| self.saw_move = self.saw_move or
                (scopes.len == 2 and
                    std.mem.eql(u8, scopes[0].path, "/left/source") and
                    std.mem.eql(u8, scopes[1].path, "/right/target") and
                    scopes[0].effect == .entry_changed and scopes[1].effect == .subtree_changed),
        }
        return true;
    }
};

const left = [_]coverage.Dependency{.{ .path = "/left", .kind = .subtree, .namespace_verified = true }};

test "registered delivery keeps individual frontiers across out-of-order acknowledgements" {
    var hub: Hub = undefined;
    try hub.init();
    defer hub.deinit();
    defer hub.close();
    var first: Capture = .{};
    var second: Capture = .{};
    const a = (try hub.registerConsumer(first.sink())).consumer;
    const b = (try hub.registerConsumer(second.sink())).consumer;
    const older = try hub.beginCoverage(&.{.{ .path = "/left/source", .effect = .entry_changed, .namespace_verified = true }});
    const later = try hub.beginCoverage(&.{.{ .path = "/right/target", .effect = .entry_changed, .namespace_verified = true }});
    try std.testing.expectEqual(Hub.DispatchResult.drained_snapshot, try hub.dispatch());
    try std.testing.expectEqual(@as(usize, 0), first.calls + second.calls);
    try hub.end(older);
    second.retry_epoch = hub.currentEpoch();
    try hub.end(later);
    const latest = hub.currentEpoch();
    try std.testing.expectError(error.RegisteredConsumers, hub.completeDelivery(older));
    try std.testing.expectEqual(Hub.Authorization.pending, hub.beginCoveredPublication(latest, 0, &left));
    try std.testing.expectEqual(@as(?u64, null), hub.synchronizedEpoch());
    try std.testing.expectEqual(Hub.DispatchResult.retry_needed, try hub.dispatch());
    try std.testing.expectEqualSlices(u64, &.{ 3, 4 }, first.received[0..first.calls]);
    try std.testing.expectEqualSlices(u64, &.{ 3, 4 }, second.received[0..second.calls]);
    try std.testing.expectEqual(latest, try hub.deliveredThrough(a));
    try std.testing.expectEqual(@as(u64, 0), try hub.deliveredThrough(b));
    try std.testing.expectEqual(Hub.Authorization.granted, hub.beginRegisteredPublication(a, latest, &left));
    hub.endPublication();
    try std.testing.expectEqual(Hub.Authorization.conflict, hub.beginRegisteredPublication(b, latest, &left));
    const unrelated = [_]coverage.Dependency{.{ .path = "/unrelated", .kind = .subtree, .namespace_verified = true }};
    try std.testing.expectEqual(Hub.Authorization.granted, hub.beginRegisteredPublication(b, 0, &unrelated));
    hub.endPublication();
    try std.testing.expectError(error.Busy, hub.deregisterConsumer(b));

    second.retry_epoch = null;
    try std.testing.expectEqual(Hub.DispatchResult.drained_snapshot, try hub.dispatch());
    try std.testing.expectEqual(@as(usize, 2), first.calls);
    try std.testing.expectEqualSlices(u64, &.{ 3, 4, 3 }, second.received[0..second.calls]);
    try std.testing.expectEqual(latest, try hub.deliveredThrough(b));
    try std.testing.expectEqual(Hub.Authorization.conflict, hub.beginRegisteredPublication(b, 0, &left));
    try hub.deregisterConsumer(a);
    try hub.deregisterConsumer(b);
}

test "dispatch owns multi-path reports, rejects reentry and drains after close" {
    var hub: Hub = undefined;
    try hub.init();
    defer hub.deinit();
    var capture: Capture = .{ .probe_hub = &hub };
    const registration = try hub.registerConsumer(capture.sink());
    var source = "/left/source".*;
    const move = try hub.beginCoverage(&.{
        .{ .path = &source, .effect = .entry_changed, .namespace_verified = true },
        .{ .path = "/right/target", .effect = .subtree_changed, .namespace_verified = true },
    });
    source[1] = 'x';
    const overflow = try hub.beginCoverage(&.{.{ .path = &(@as([Hub.path_capacity + 1]u8, @splat('/'))), .effect = .entry_changed, .namespace_verified = true }});
    try hub.end(overflow);
    try hub.end(move);
    hub.close();
    try std.testing.expectError(error.Closed, hub.registerConsumer(capture.sink()));
    try std.testing.expectEqual(Hub.DispatchResult.drained_snapshot, try hub.dispatch());
    try std.testing.expect(capture.reentry_rejected);
    try std.testing.expect(capture.saw_move);
    try std.testing.expectEqual(@as(usize, 1), capture.dirty);
    try std.testing.expectEqualSlices(u64, &.{ 3, 4 }, capture.received[0..capture.calls]);
    try hub.deregisterConsumer(registration.consumer);
}

test "consumer registration is bounded, quiescent and rejects stale handles" {
    var hub: Hub = undefined;
    try hub.init();
    defer hub.deinit();
    defer hub.close();
    var capture: Capture = .{};
    const legacy = try hub.begin("/left");
    try std.testing.expectError(error.Busy, hub.registerConsumer(capture.sink()));
    try hub.end(legacy);
    _ = try hub.completeDelivery(legacy);

    var handles: [Hub.consumer_capacity]Hub.Consumer = undefined;
    for (&handles) |*handle| {
        const registration = try hub.registerConsumer(capture.sink());
        try std.testing.expectEqual(@as(u64, 2), registration.baseline);
        handle.* = registration.consumer;
    }
    try std.testing.expectError(error.ConsumerCapacity, hub.registerConsumer(capture.sink()));
    const stale = handles[0];
    try hub.deregisterConsumer(stale);
    handles[0] = (try hub.registerConsumer(capture.sink())).consumer;
    try std.testing.expectEqual(stale.slot, handles[0].slot);
    try std.testing.expectError(error.InvalidConsumer, hub.deliveredThrough(stale));
    try std.testing.expectError(error.InvalidConsumer, hub.deregisterConsumer(stale));
    try std.testing.expectEqual(Hub.Authorization.unknown, hub.beginRegisteredPublication(stale, 2, &left));
    try std.testing.expectEqual(Hub.Authorization.unknown, hub.beginRegisteredPublication(handles[0], 1, &left));
    for (handles) |handle| try hub.deregisterConsumer(handle);
}

test "registered publication validates dependencies at a fresh baseline" {
    var hub: Hub = undefined;
    try hub.init();
    defer hub.deinit();
    defer hub.close();
    var capture: Capture = .{};
    const registration = try hub.registerConsumer(capture.sink());
    const invalid = [_]coverage.Dependency{.{ .path = "/left/../right", .kind = .entry }};
    try std.testing.expectEqual(Hub.Authorization.unknown, hub.beginRegisteredPublication(registration.consumer, registration.baseline, &invalid));
    var long: [Hub.path_capacity / 2 + 1]u8 = @splat('x');
    long[0] = '/';
    const too_large = [_]coverage.Dependency{
        .{ .path = &long, .kind = .entry },
        .{ .path = &long, .kind = .entry },
    };
    try std.testing.expectEqual(Hub.Authorization.unknown, hub.beginRegisteredPublication(registration.consumer, registration.baseline, &too_large));
    try hub.deregisterConsumer(registration.consumer);
}
