const std = @import("std");
const mock = @import("file_transfer_admission_mock.zig");

const epoch = 17;
const deadline = 50;
const budget = mock.channel_capacity;
const good_time = deadline - 1;

const Fixture = struct {
    audit: mock.Audit,
    service: mock.Service,
    channel: mock.Channel,
    origin: mock.Origin,

    fn init(self: *Fixture) !void {
        self.audit = .{};
        self.service = mock.Service.init(epoch, &self.audit);
        self.service.ready_limit = mock.queue_capacity;
        self.channel = .{};
        self.origin = try self.service.openOrigin(0);
    }

    fn binding(self: *const Fixture) mock.Binding {
        return .{ .origin = self.origin, .surface = 11, .device = 12, .offer = 13 };
    }

    fn prepare(self: *Fixture, sequence: u64) !mock.Decision {
        try self.service.stage(source(sequence));
        const claim = key(sequence);
        try self.service.prepare(claim, self.binding(), source(sequence), destination(sequence));
        return .{ .key = claim, .deadline = deadline };
    }

    fn drain(self: *Fixture) void {
        self.channel.drain(&self.service, budget);
    }
};

fn key(sequence: u64) mock.Key {
    return .{ .epoch = epoch, .sequence = sequence };
}

fn source(sequence: u64) u64 {
    return 100 + sequence;
}

fn destination(sequence: u64) u64 {
    return 200 + sequence;
}

fn expectPublications(fixture: *const Fixture, expected: usize) !void {
    try std.testing.expectEqual(expected, fixture.audit.publications);
}

test "ready reserves distinct evidence and a slot before the irrevocable decision" {
    var fixture: Fixture = undefined;
    try fixture.init();
    var decision = try fixture.prepare(1);
    try expectPublications(&fixture, 0);
    try std.testing.expectEqual(mock.Receipt.pending, fixture.service.receipt(key(1), fixture.binding()));
    try std.testing.expect(!fixture.service.retireReceipt(key(1)));
    try std.testing.expect(!fixture.service.retireStaged(source(1)));
    try std.testing.expect(!fixture.service.retireJob(key(1)));

    try std.testing.expect(decision.commit(&fixture.channel, good_time, .normal));
    try std.testing.expectEqual(.committed, decision.state);
    try std.testing.expect(!decision.commit(&fixture.channel, deadline + 1, .normal));
    try expectPublications(&fixture, 0);
    try std.testing.expectEqual(mock.Receipt.pending, fixture.service.receipt(key(1), fixture.binding()));

    // Publication can run later. It uses the reserved slot and has no clock input.
    fixture.drain();
    try expectPublications(&fixture, 1);
    try std.testing.expectEqual(mock.Publication{
        .key = key(1),
        .job = 1,
        .source = source(1),
        .destination = destination(1),
    }, fixture.audit.last.?);
    try std.testing.expectEqual(mock.Receipt{ .admitted = 1 }, fixture.service.receipt(key(1), fixture.binding()));
    try std.testing.expect(fixture.service.retireJob(key(1)));
    try std.testing.expect(!fixture.service.retireJob(key(1)));
    try std.testing.expectEqual(@as(usize, 1), fixture.audit.job_releases);
    try std.testing.expectEqual(@as(usize, 0), fixture.audit.unpublished_releases);
}

test "queue pressure rejects preparation and abort releases the reserved capacity once" {
    var fixture: Fixture = undefined;
    try fixture.init();
    var first = try fixture.prepare(1);
    var second = try fixture.prepare(2);
    try fixture.service.stage(source(3));
    try std.testing.expectError(error.QueueCapacity, fixture.service.prepare(key(3), fixture.binding(), source(3), destination(3)));
    try std.testing.expectEqual(mock.Receipt.unknown, fixture.service.receipt(key(3), fixture.binding()));
    try std.testing.expect(fixture.service.retireStaged(source(3)));
    try std.testing.expect(!fixture.service.retireStaged(source(3)));

    second.reject(&fixture.channel);
    try std.testing.expectEqual(mock.Send.accepted, fixture.channel.send(.{ .abort = key(2) }, .normal));
    fixture.drain();
    try std.testing.expectEqual(mock.Receipt.rejected, fixture.service.receipt(key(2), fixture.binding()));
    try std.testing.expect(fixture.service.retireReceipt(key(2)));
    try std.testing.expectEqual(@as(usize, 2), fixture.audit.unpublished_releases);
    try std.testing.expectError(error.Replay, fixture.service.prepare(key(3), fixture.binding(), source(3), destination(3)));

    var replacement = try fixture.prepare(4);
    try std.testing.expect(first.commit(&fixture.channel, good_time, .normal));
    try std.testing.expect(replacement.commit(&fixture.channel, good_time, .normal));
    fixture.drain();
    try expectPublications(&fixture, 2);
    try std.testing.expectEqual(source(4), fixture.audit.last.?.source);
}

test "receipt capacity is independent of job and retired evidence capacity" {
    var fixture: Fixture = undefined;
    try fixture.init();
    fixture.service.ready_limit = mock.ready_capacity;
    var aborted = try fixture.prepare(1);
    aborted.reject(&fixture.channel);
    fixture.drain();
    try std.testing.expectEqual(mock.Receipt.rejected, fixture.service.receipt(key(1), fixture.binding()));

    for (2..mock.receipt_capacity + 1) |sequence| {
        var decision = try fixture.prepare(sequence);
        try std.testing.expect(decision.commit(&fixture.channel, good_time, .normal));
        fixture.drain();
        try std.testing.expect(fixture.service.retireJob(key(sequence)));
    }
    const blocked = mock.receipt_capacity + 1;
    try fixture.service.stage(source(blocked));
    try std.testing.expectError(error.ReceiptCapacity, fixture.service.prepare(key(blocked), fixture.binding(), source(blocked), destination(blocked)));
    try std.testing.expect(fixture.service.retireReceipt(key(1)));
    try std.testing.expectError(error.Replay, fixture.service.prepare(key(blocked), fixture.binding(), source(blocked), destination(blocked)));
    try std.testing.expect(fixture.service.retireStaged(source(blocked)));
    try std.testing.expectEqual(mock.Receipt.unknown, fixture.service.receipt(key(1), fixture.binding()));

    var replacement = try fixture.prepare(blocked + 1);
    replacement.reject(&fixture.channel);
    fixture.drain();
    try std.testing.expectEqual(mock.Receipt.rejected, fixture.service.receipt(key(blocked + 1), fixture.binding()));
    try expectPublications(&fixture, mock.receipt_capacity - 1);
}

test "ready capacity recovers while terminal receipts and a published job remain" {
    var fixture: Fixture = undefined;
    try fixture.init();
    fixture.service.ready_limit = mock.ready_capacity;
    var first = try fixture.prepare(1);
    try fixture.service.stage(source(2));
    try std.testing.expectError(error.ReadyCapacity, fixture.service.prepare(key(2), fixture.binding(), source(2), destination(2)));
    try std.testing.expectEqual(mock.Receipt.unknown, fixture.service.receipt(key(2), fixture.binding()));

    first.reject(&fixture.channel);
    fixture.drain();
    try std.testing.expectEqual(mock.Receipt.rejected, fixture.service.receipt(key(1), fixture.binding()));
    try std.testing.expectError(error.Replay, fixture.service.prepare(key(2), fixture.binding(), source(2), destination(2)));
    try std.testing.expect(fixture.service.retireStaged(source(2)));
    var published = try fixture.prepare(3);
    try std.testing.expect(published.commit(&fixture.channel, good_time, .normal));
    fixture.drain();

    var next = try fixture.prepare(4);
    try std.testing.expectEqual(mock.Receipt.pending, fixture.service.receipt(key(4), fixture.binding()));
    try std.testing.expectEqual(mock.Receipt.rejected, fixture.service.receipt(key(1), fixture.binding()));
    try std.testing.expectEqual(mock.Receipt{ .admitted = 2 }, fixture.service.receipt(key(3), fixture.binding()));
    next.reject(&fixture.channel);
    fixture.drain();
    try expectPublications(&fixture, 1);
    try std.testing.expect(fixture.service.retireJob(key(3)));
}

test "origin capacity stays charged across UI close until ordered retirement" {
    var fixture: Fixture = undefined;
    try fixture.init();
    fixture.service.ready_limit = mock.ready_capacity;
    const original = fixture.binding();
    for (1..mock.origin_capacity) |slot| {
        const sibling = try fixture.service.openOrigin(slot);
        try std.testing.expectEqual(slot, sibling.slot);
        try std.testing.expectError(error.OriginBusy, fixture.service.openOrigin(slot));
    }
    try std.testing.expectError(error.InvalidOrigin, fixture.service.openOrigin(mock.origin_capacity));
    _ = try fixture.prepare(1);
    fixture.service.closeUi(original.origin);
    try std.testing.expectError(error.OriginBusy, fixture.service.openOrigin(original.origin.slot));
    try std.testing.expectEqual(mock.Send.accepted, fixture.channel.send(.{ .retire_origin = .{
        .epoch = epoch,
        .origin = original.origin,
    } }, .normal));
    try std.testing.expectError(error.OriginBusy, fixture.service.openOrigin(original.origin.slot));
    fixture.drain();
    try std.testing.expectEqual(@as(usize, 1), fixture.audit.unpublished_releases);

    fixture.origin = try fixture.service.openOrigin(original.origin.slot);
    try std.testing.expect(fixture.origin.generation > original.origin.generation);
    try std.testing.expectEqual(mock.Receipt.unknown, fixture.service.receipt(key(1), original));
    try std.testing.expectEqual(mock.Receipt.unknown, fixture.service.receipt(key(1), fixture.binding()));
    try fixture.service.stage(source(2));
    try std.testing.expectError(error.InvalidOrigin, fixture.service.prepare(key(2), original, source(2), destination(2)));
    try std.testing.expect(fixture.service.retireStaged(source(2)));
    var replacement = try fixture.prepare(3);
    try std.testing.expect(replacement.commit(&fixture.channel, good_time, .normal));
    fixture.drain();
    try expectPublications(&fixture, 1);
    try std.testing.expect(fixture.service.retireJob(key(3)));
}

test "soft watchdog boundary preserves queued commit regardless of callback order" {
    for ([_]bool{ false, true }) |timer_first| {
        var fixture: Fixture = undefined;
        try fixture.init();
        var committed = try fixture.prepare(1);
        _ = try fixture.prepare(2);
        const timer = try fixture.channel.armWatchdog(epoch, deadline, deadline + 10);
        try std.testing.expect(committed.commit(&fixture.channel, good_time, .normal));

        if (timer_first) {
            fixture.channel.watchdogExpired(&fixture.service, timer, deadline);
            try expectPublications(&fixture, 0);
            try std.testing.expectEqual(mock.Receipt.pending, fixture.service.receipt(key(1), fixture.binding()));
            try std.testing.expectError(error.DeadEpoch, fixture.service.stage(source(3)));
        }
        fixture.channel.drainAt(&fixture.service, 1, deadline);
        fixture.channel.watchdogExpired(&fixture.service, timer, deadline + 10);
        try expectPublications(&fixture, 1);
        try std.testing.expectEqual(@as(usize, 1), fixture.audit.unpublished_releases);
        try std.testing.expect(fixture.service.retireJob(key(1)));
        try std.testing.expect(!fixture.service.retireJob(key(2)));
    }
}

test "hard watchdog boundary retires unread leases and preserves a published job" {
    var fixture: Fixture = undefined;
    try fixture.init();
    var first = try fixture.prepare(1);
    var unread = try fixture.prepare(2);
    try fixture.service.stage(source(3));
    const hard = deadline + 10;
    const timer = try fixture.channel.armWatchdog(epoch, deadline, hard);
    try std.testing.expect(first.commit(&fixture.channel, good_time, .normal));
    try std.testing.expect(unread.commit(&fixture.channel, good_time, .normal));

    fixture.channel.drainAt(&fixture.service, 1, hard - 1);
    try std.testing.expectEqual(mock.Receipt{ .admitted = 1 }, fixture.service.receipt(key(1), fixture.binding()));
    try std.testing.expectEqual(mock.Receipt.pending, fixture.service.receipt(key(2), fixture.binding()));
    fixture.channel.drainAt(&fixture.service, budget, hard);
    fixture.channel.watchdogExpired(&fixture.service, timer, hard + 1);
    fixture.drain();

    try expectPublications(&fixture, 1);
    try std.testing.expectEqual(mock.Receipt.unknown, fixture.service.receipt(key(2), fixture.binding()));
    try std.testing.expectEqual(@as(usize, 2), fixture.audit.unpublished_releases);
    try std.testing.expectEqual(@as(usize, 0), fixture.audit.job_releases);
    try std.testing.expect(fixture.service.retireJob(key(1)));
    try std.testing.expect(!fixture.service.retireJob(key(2)));
    try std.testing.expect(!unread.commit(&fixture.channel, good_time, .normal));
}

test "watchdog callbacks require the current epoch and timer generation" {
    var fixture: Fixture = undefined;
    try fixture.init();
    const old = try fixture.channel.armWatchdog(epoch - 1, deadline, deadline + 10);
    fixture.channel = .{};
    const first = try fixture.channel.armWatchdog(epoch, deadline, deadline + 10);
    try std.testing.expectEqual(old.generation, first.generation);
    fixture.channel.watchdogExpired(&fixture.service, old, deadline + 10);
    try std.testing.expect(!fixture.channel.closed);

    const active = try fixture.channel.armWatchdog(epoch, deadline, deadline + 10);
    fixture.channel.watchdogExpired(&fixture.service, first, deadline + 10);
    fixture.channel.watchdogExpired(&fixture.service, active, deadline - 1);
    try std.testing.expect(!fixture.channel.closed);

    _ = try fixture.prepare(1);
    fixture.channel.watchdogExpired(&fixture.service, active, deadline + 10);
    try std.testing.expect(fixture.channel.closed);
    try std.testing.expectEqual(@as(usize, 1), fixture.audit.unpublished_releases);
}

test "staged evidence is bounded and one-shot even after retirement" {
    var fixture: Fixture = undefined;
    try fixture.init();
    for (1..mock.evidence_capacity + 1) |sequence| try fixture.service.stage(source(sequence));
    const overflow = source(mock.evidence_capacity + 1);
    try std.testing.expectError(error.EvidenceCapacity, fixture.service.stage(overflow));
    try std.testing.expect(fixture.service.retireStaged(source(1)));
    try std.testing.expectError(error.StaleEvidence, fixture.service.stage(source(1)));
    try fixture.service.stage(overflow);
    try std.testing.expectError(error.InvalidDestination, fixture.service.prepare(key(1), fixture.binding(), overflow, 0));
    try std.testing.expectEqual(mock.Receipt.unknown, fixture.service.receipt(key(1), fixture.binding()));
    fixture.channel.close();
    fixture.drain();
    fixture.drain();
    try std.testing.expectEqual(@as(usize, mock.evidence_capacity + 1), fixture.audit.unpublished_releases);
    try expectPublications(&fixture, 0);
}

test "nonblocking backpressure closes when abort cannot fit and drains before retirement" {
    var fixture: Fixture = undefined;
    try fixture.init();
    var decision = try fixture.prepare(1);
    for (0..mock.channel_capacity) |_| {
        const stale = mock.Key{ .epoch = epoch - 1, .sequence = 1 };
        try std.testing.expectEqual(mock.Send.accepted, fixture.channel.send(.{ .abort = stale }, .normal));
    }

    try std.testing.expect(!decision.commit(&fixture.channel, good_time, .normal));
    try std.testing.expectEqual(.rejected, decision.state);
    try std.testing.expect(fixture.channel.closed);
    try std.testing.expectEqual(mock.Receipt.pending, fixture.service.receipt(key(1), fixture.binding()));
    fixture.channel.drain(&fixture.service, 1);
    try std.testing.expectEqual(mock.Receipt.pending, fixture.service.receipt(key(1), fixture.binding()));
    fixture.drain();
    try std.testing.expectEqual(mock.Receipt.unknown, fixture.service.receipt(key(1), fixture.binding()));
    try std.testing.expectEqual(@as(usize, 1), fixture.audit.unpublished_releases);
    try expectPublications(&fixture, 0);
}

test "hangup drains its complete queued commit before releasing unresolved reservations" {
    var fixture: Fixture = undefined;
    try fixture.init();
    var decision = try fixture.prepare(1);
    _ = try fixture.prepare(2);
    try std.testing.expect(decision.commit(&fixture.channel, good_time, .normal));
    fixture.channel.close();
    fixture.channel.drain(&fixture.service, 0);
    try expectPublications(&fixture, 0);
    try std.testing.expectEqual(mock.Receipt.pending, fixture.service.receipt(key(1), fixture.binding()));
    fixture.channel.drain(&fixture.service, 1);
    try expectPublications(&fixture, 1);
    try std.testing.expectEqual(key(1), fixture.audit.last.?.key);
    try std.testing.expectEqual(@as(usize, 1), fixture.audit.unpublished_releases);
    try std.testing.expectEqual(mock.Receipt.unknown, fixture.service.receipt(key(1), fixture.binding()));
    try std.testing.expect(fixture.service.retireJob(key(1)));
    try std.testing.expect(!fixture.service.retireJob(key(2)));
}

test "malformation preserves an already validated prefix and discards the suffix" {
    var fixture: Fixture = undefined;
    try fixture.init();
    var head = try fixture.prepare(1);
    var suffix = try fixture.prepare(2);
    try std.testing.expect(head.commit(&fixture.channel, good_time, .normal));
    try std.testing.expectEqual(mock.Send.accepted, fixture.channel.send(.malformed, .normal));
    try std.testing.expect(suffix.commit(&fixture.channel, good_time, .normal));
    fixture.channel.drain(&fixture.service, 1);
    try std.testing.expectEqual(mock.Receipt{ .admitted = 1 }, fixture.service.receipt(key(1), fixture.binding()));
    fixture.drain();
    try expectPublications(&fixture, 1);
    try std.testing.expectEqual(@as(usize, 1), fixture.audit.unpublished_releases);
    try std.testing.expectEqual(mock.Receipt.unknown, fixture.service.receipt(key(2), fixture.binding()));
    try std.testing.expect(!fixture.service.retireJob(key(2)));
}

test "ambiguous sends terminate without replay whether the complete record arrived" {
    for ([_]bool{ false, true }) |delivered| {
        var fixture: Fixture = undefined;
        try fixture.init();
        var decision = try fixture.prepare(1);
        try std.testing.expect(!decision.commit(&fixture.channel, good_time, if (delivered) .ambiguous_delivered else .ambiguous_lost));
        try std.testing.expectEqual(.unknown, decision.state);
        try std.testing.expect(!decision.commit(&fixture.channel, good_time, .normal));
        fixture.drain();
        fixture.drain();
        try std.testing.expectEqual(mock.Receipt.unknown, fixture.service.receipt(key(1), fixture.binding()));
        try expectPublications(&fixture, if (delivered) 1 else 0);
        try std.testing.expectEqual(@as(usize, if (delivered) 0 else 1), fixture.audit.unpublished_releases);
    }
}

test "service death before or after publication fences replays in a fresh epoch" {
    for ([_]bool{ false, true }) |already_published| {
        var fixture: Fixture = undefined;
        try fixture.init();
        var decision = try fixture.prepare(1);
        try std.testing.expect(decision.commit(&fixture.channel, good_time, .normal));
        if (already_published) fixture.drain();
        fixture.service.die();
        fixture.drain();
        try std.testing.expectEqual(mock.Receipt.unknown, fixture.service.receipt(key(1), fixture.binding()));
        try expectPublications(&fixture, if (already_published) 1 else 0);

        fixture.service = mock.Service.init(epoch + 1, &fixture.audit);
        fixture.origin = try fixture.service.openOrigin(0);
        fixture.channel = .{};
        try fixture.service.stage(source(1));
        try std.testing.expectError(error.DeadEpoch, fixture.service.prepare(key(1), fixture.binding(), source(1), destination(1)));
        try std.testing.expectEqual(mock.Send.accepted, fixture.channel.send(.{ .commit = key(1) }, .normal));
        fixture.drain();
        try expectPublications(&fixture, if (already_published) 1 else 0);

        const fresh = mock.Key{ .epoch = epoch + 1, .sequence = 1 };
        try fixture.service.prepare(fresh, fixture.binding(), source(1), destination(1));
        var replacement: mock.Decision = .{ .key = fresh, .deadline = deadline };
        try std.testing.expect(replacement.commit(&fixture.channel, good_time, .normal));
        fixture.drain();
        try expectPublications(&fixture, if (already_published) 2 else 1);
        try std.testing.expectEqual(fresh, fixture.audit.last.?.key);
    }
}

test "origin retirement is ordered with the decision and blocks generation reuse until resolved" {
    for ([_]bool{ false, true }) |commit_first| {
        var fixture: Fixture = undefined;
        try fixture.init();
        const old_origin = fixture.origin;
        const old_binding = fixture.binding();
        var decision = try fixture.prepare(1);
        fixture.service.closeUi(old_origin);
        try std.testing.expectEqual(mock.Receipt.unknown, fixture.service.receipt(key(1), old_binding));
        try std.testing.expectError(error.OriginBusy, fixture.service.openOrigin(0));
        try fixture.service.stage(source(2));
        try std.testing.expectError(error.InvalidOrigin, fixture.service.prepare(key(2), old_binding, source(2), destination(2)));
        try std.testing.expect(fixture.service.retireStaged(source(2)));

        if (commit_first) try std.testing.expect(decision.commit(&fixture.channel, good_time, .normal));
        const retire: mock.Frame = .{ .retire_origin = .{ .epoch = epoch, .origin = old_origin } };
        try std.testing.expectEqual(mock.Send.accepted, fixture.channel.send(retire, .normal));
        if (!commit_first) {
            // A contradictory suffix cannot resurrect a retired origin.
            try std.testing.expectEqual(mock.Send.accepted, fixture.channel.send(.{ .commit = key(1) }, .normal));
        }
        try std.testing.expectError(error.OriginBusy, fixture.service.openOrigin(0));
        fixture.drain();
        try expectPublications(&fixture, if (commit_first) 1 else 0);
        try std.testing.expectEqual(commit_first, fixture.service.retireJob(key(1)));
        fixture.origin = try fixture.service.openOrigin(0);
        try std.testing.expect(old_origin.generation != fixture.origin.generation);
        try std.testing.expectEqual(mock.Receipt.unknown, fixture.service.receipt(key(1), old_binding));
        try std.testing.expectEqual(mock.Receipt.unknown, fixture.service.receipt(key(1), fixture.binding()));

        var fresh = try fixture.prepare(3);
        try std.testing.expectEqual(mock.Send.accepted, fixture.channel.send(retire, .normal));
        try std.testing.expect(fresh.commit(&fixture.channel, good_time, .normal));
        fixture.drain();
        try expectPublications(&fixture, if (commit_first) 2 else 1);
    }
}

test "lost receipt recovery and duplicate records never resubmit a job" {
    var fixture: Fixture = undefined;
    try fixture.init();
    var decision = try fixture.prepare(1);
    try std.testing.expect(decision.commit(&fixture.channel, good_time, .normal));
    fixture.drain();
    const expected: mock.Receipt = .{ .admitted = 1 };
    try std.testing.expectEqual(expected, fixture.service.receipt(key(1), fixture.binding()));
    var wrong = fixture.binding();
    wrong.offer += 1;
    try std.testing.expectEqual(mock.Receipt.unknown, fixture.service.receipt(key(1), wrong));
    try std.testing.expectEqual(mock.Send.accepted, fixture.channel.send(.{ .commit = key(1) }, .normal));
    try std.testing.expectEqual(mock.Send.accepted, fixture.channel.send(.{ .abort = key(1) }, .normal));
    fixture.drain();
    try std.testing.expectEqual(expected, fixture.service.receipt(key(1), fixture.binding()));
    try std.testing.expect(fixture.service.retireReceipt(key(1)));
    try std.testing.expectEqual(mock.Receipt.unknown, fixture.service.receipt(key(1), fixture.binding()));
    try std.testing.expectError(error.Replay, fixture.service.prepare(key(1), fixture.binding(), source(1), destination(1)));
    try std.testing.expectError(error.StaleEvidence, fixture.service.stage(source(1)));
    try std.testing.expectEqual(mock.Send.accepted, fixture.channel.send(.{ .commit = key(1) }, .normal));
    fixture.drain();
    try expectPublications(&fixture, 1);
    try std.testing.expect(fixture.service.retireJob(key(1)));
}

test "expiry at the final eligibility sample sends an abort and cannot commit later" {
    var fixture: Fixture = undefined;
    try fixture.init();
    var decision = try fixture.prepare(1);
    try std.testing.expect(!decision.commit(&fixture.channel, deadline, .normal));
    try std.testing.expect(!decision.commit(&fixture.channel, good_time, .normal));
    fixture.drain();
    try std.testing.expectEqual(.rejected, decision.state);
    try std.testing.expectEqual(mock.Receipt.rejected, fixture.service.receipt(key(1), fixture.binding()));
    try std.testing.expectEqual(@as(usize, 1), fixture.audit.unpublished_releases);
    try expectPublications(&fixture, 0);
}
