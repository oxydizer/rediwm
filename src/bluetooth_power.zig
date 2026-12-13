//! What airplane mode has to put back after it switched the radios off: which
//! Bluetooth adapters were powered, and the operation lifecycle that keeps a
//! late answer or a stale completion from touching the radios after the user
//! changed their mind. Kept apart from the BlueZ client so both can be tested
//! without a bus or a radio.

const std = @import("std");
const types = @import("network/types.zig");

pub const Path = types.Path;
/// Same bound as the client's adapter table: BlueZ never reports more.
pub const max_adapters = 16;

pub const Power = struct { path: Path = .{}, powered: bool = false };

pub const Snapshot = struct {
    adapters: [max_adapters]Power = @splat(.{}),
    count: usize = 0,
    next_index: usize = 0,

    /// Records the adapters BlueZ reports now, replacing an older snapshot.
    pub fn record(self: *Snapshot, adapters: anytype) void {
        self.count = 0;
        self.next_index = 0;
        for (adapters) |adapter| {
            if (self.count == self.adapters.len) break;
            self.adapters[self.count] = .{ .path = adapter.path, .powered = adapter.powered };
            self.count += 1;
        }
    }

    /// The next adapter that was on and is still there but off now. An adapter
    /// removed since the snapshot is skipped, one that is on again needs
    /// nothing, and one that appeared after the snapshot is never touched.
    pub fn next(self: *Snapshot, adapters: anytype) ?Path {
        while (self.next_index < self.count) {
            const wanted = self.adapters[self.next_index];
            self.next_index += 1;
            if (!wanted.powered) continue;
            for (adapters) |adapter| {
                if (!std.mem.eql(u8, adapter.path.slice(), wanted.path.slice())) continue;
                if (!adapter.powered) return wanted.path;
                break;
            }
        }
        return null;
    }
};

/// One airplane-mode operation at a time, identified by `op`. A newer operation
/// invalidates the capture and the restore of the older one: its answers and
/// completions may no longer switch radios off or on.
pub const Airplane = struct {
    op: u64 = 0,
    capture: ?u64 = null,
    restore: ?u64 = null,
    waiting_list: bool = false,
    in_flight: bool = false,
    failures: usize = 0,
    fetch_wanted: u64 = 0,

    pub const Started = enum { waiting, settle_now };

    /// Starts the operation that records which adapters are on. A restore left
    /// over from an earlier operation is abandoned: it must not unblock a radio
    /// behind this one's back. `can_wait` false (no timer to bound the wait)
    /// settles the capture straight away.
    pub fn beginCapture(self: *Airplane, can_wait: bool) Started {
        self.begin();
        if (!can_wait) return .settle_now;
        self.capture = self.op;
        return .waiting;
    }

    /// Drops every pending operation; the next one gets a fresh id, so answers
    /// to the old one cannot match it.
    pub fn clear(self: *Airplane) void {
        self.begin();
    }

    fn begin(self: *Airplane) void {
        self.op +%= 1;
        self.capture = null;
        self.restore = null;
        self.waiting_list = false;
        self.in_flight = false;
        self.failures = 0;
        self.fetch_wanted = 0;
    }

    pub fn current(self: *const Airplane) u64 {
        return self.op;
    }

    pub fn capturing(self: *const Airplane) bool {
        return self.capture != null;
    }

    /// Accepts the adapter list for `op`. `usable` false means it is not the
    /// list this operation asked for (a fetch already in flight when it began):
    /// keep waiting instead of recording someone else's answer.
    pub fn answered(self: *Airplane, op: u64, usable: bool) bool {
        if (self.capture != op or !usable) return false;
        self.capture = null;
        return true;
    }

    /// The service never answered: the operation still switches the radios off,
    /// with an empty snapshot.
    pub fn abandoned(self: *Airplane, op: u64) bool {
        if (self.capture != op) return false;
        self.capture = null;
        return true;
    }

    pub fn dropCapture(self: *Airplane) void {
        self.capture = null;
    }

    /// Starts the operation that powers back on what the capture recorded. An
    /// operation without a usable service fails at once, and never dispatches.
    pub fn beginRestore(self: *Airplane, can_restore: bool) bool {
        self.begin();
        if (!can_restore) {
            self.failures = 1;
            return false;
        }
        self.restore = self.op;
        self.waiting_list = true;
        return true;
    }

    pub fn restoring(self: *const Airplane) bool {
        return self.restore != null;
    }

    /// The adapter list this operation must wait for: a fetch already in
    /// flight carries an older stamp and may not settle it.
    pub fn wantFetch(self: *Airplane, seq: u64) void {
        self.fetch_wanted = seq;
    }

    pub fn acceptsFetch(self: *const Airplane, seq: u64) bool {
        return seq != 0 and seq == self.fetch_wanted;
    }

    /// The fresh adapter list this restore asked for arrived.
    pub fn listArrived(self: *Airplane, op: u64) bool {
        if (self.restore != op or !self.waiting_list) return false;
        self.waiting_list = false;
        return true;
    }

    /// The list could not be read: the restore fails once instead of retrying.
    pub fn listFailed(self: *Airplane, op: u64) bool {
        if (self.restore != op) return false;
        self.failures += 1;
        self.restore = null;
        self.waiting_list = false;
        return true;
    }

    /// A restore request may be sent: the list is here, nothing is in flight.
    pub fn canStart(self: *const Airplane, op: u64) bool {
        return self.restore == op and !self.waiting_list and !self.in_flight;
    }

    pub fn started(self: *Airplane, op: u64) void {
        if (self.restore == op) self.in_flight = true;
    }

    /// A restore request finished; true when the queue may continue. A stale
    /// completion after a newer operation began returns false and changes
    /// nothing.
    pub fn finished(self: *Airplane, op: u64, ok: bool) bool {
        if (self.restore != op) return false;
        self.in_flight = false;
        if (!ok) self.failures += 1;
        return true;
    }

    /// Ends the restore; true when anything failed and the panel should say so.
    pub fn end(self: *Airplane, op: u64) bool {
        const failed = self.failures > 0;
        self.failures = 0;
        if (self.restore != op) return failed;
        self.restore = null;
        self.waiting_list = false;
        self.in_flight = false;
        return failed;
    }
};

const Fixture = struct { path: Path, powered: bool };

fn fixture(path: []const u8, powered: bool) Fixture {
    return .{ .path = Path.init(path), .powered = powered };
}

test "only the adapters that were on are powered back on" {
    var snapshot: Snapshot = .{};
    const before = [_]Fixture{ fixture("/org/bluez/hci0", true), fixture("/org/bluez/hci1", false) };
    snapshot.record(&before);
    const now = [_]Fixture{ fixture("/org/bluez/hci0", false), fixture("/org/bluez/hci1", false) };
    try std.testing.expectEqualStrings("/org/bluez/hci0", snapshot.next(&now).?.slice());
    try std.testing.expectEqual(@as(?Path, null), snapshot.next(&now));
}

test "every adapter that was on is restored once, in order" {
    var snapshot: Snapshot = .{};
    const before = [_]Fixture{ fixture("/org/bluez/hci0", true), fixture("/org/bluez/hci2", true), fixture("/org/bluez/hci3", true) };
    snapshot.record(&before);
    const now = [_]Fixture{ fixture("/org/bluez/hci0", false), fixture("/org/bluez/hci2", false), fixture("/org/bluez/hci3", false) };
    try std.testing.expectEqualStrings("/org/bluez/hci0", snapshot.next(&now).?.slice());
    try std.testing.expectEqualStrings("/org/bluez/hci2", snapshot.next(&now).?.slice());
    try std.testing.expectEqualStrings("/org/bluez/hci3", snapshot.next(&now).?.slice());
    try std.testing.expectEqual(@as(?Path, null), snapshot.next(&now));
}

test "a removed adapter is skipped" {
    var snapshot: Snapshot = .{};
    const before = [_]Fixture{ fixture("/org/bluez/hci0", true), fixture("/org/bluez/hci9", true) };
    snapshot.record(&before);
    const now = [_]Fixture{fixture("/org/bluez/hci0", false)};
    try std.testing.expectEqualStrings("/org/bluez/hci0", snapshot.next(&now).?.slice());
    try std.testing.expectEqual(@as(?Path, null), snapshot.next(&now));
}

test "an adapter added after the snapshot stays off" {
    var snapshot: Snapshot = .{};
    const before = [_]Fixture{fixture("/org/bluez/hci0", true)};
    snapshot.record(&before);
    const now = [_]Fixture{ fixture("/org/bluez/hci0", false), fixture("/org/bluez/hci7", false) };
    try std.testing.expectEqualStrings("/org/bluez/hci0", snapshot.next(&now).?.slice());
    try std.testing.expectEqual(@as(?Path, null), snapshot.next(&now));
}

test "an adapter that is on again needs nothing" {
    var snapshot: Snapshot = .{};
    const before = [_]Fixture{fixture("/org/bluez/hci0", true)};
    snapshot.record(&before);
    const now = [_]Fixture{fixture("/org/bluez/hci0", true)};
    try std.testing.expectEqual(@as(?Path, null), snapshot.next(&now));
}

test "an empty snapshot restores nothing" {
    var snapshot: Snapshot = .{};
    snapshot.record(&[_]Fixture{});
    try std.testing.expectEqual(@as(?Path, null), snapshot.next(&[_]Fixture{fixture("/org/bluez/hci0", false)}));
}

test "a late capture answer cannot act for a newer operation" {
    var airplane: Airplane = .{};
    _ = airplane.beginCapture(true);
    const old = airplane.current();
    _ = airplane.beginCapture(true);
    const current = airplane.current();
    try std.testing.expect(old != current);
    try std.testing.expect(!airplane.answered(old, true));
    try std.testing.expect(!airplane.abandoned(old));
    try std.testing.expect(airplane.answered(current, true));
}

test "an answer that is not this operation's keeps the capture waiting" {
    var airplane: Airplane = .{};
    _ = airplane.beginCapture(true);
    const op = airplane.current();
    try std.testing.expect(!airplane.answered(op, false));
    try std.testing.expect(airplane.capturing());
    try std.testing.expect(airplane.answered(op, true));
    try std.testing.expect(!airplane.capturing());
}

test "a capture that cannot wait settles at once" {
    var airplane: Airplane = .{};
    try std.testing.expectEqual(Airplane.Started.settle_now, airplane.beginCapture(false));
    try std.testing.expect(!airplane.capturing());
}

test "starting a restore abandons the capture" {
    var airplane: Airplane = .{};
    _ = airplane.beginCapture(true);
    const op = airplane.current();
    _ = airplane.beginRestore(true);
    try std.testing.expect(!airplane.capturing());
    try std.testing.expect(!airplane.answered(op, true));
}

test "a restore cannot dispatch after airplane mode is on again" {
    var airplane: Airplane = .{};
    _ = airplane.beginRestore(true);
    const restore_op = airplane.current();
    try std.testing.expect(airplane.listArrived(restore_op));
    try std.testing.expect(airplane.canStart(restore_op));
    airplane.started(restore_op);
    _ = airplane.beginCapture(true);
    const capture_op = airplane.current();
    try std.testing.expect(!airplane.canStart(restore_op));
    // The completion of the request issued before the switch must not resume it.
    try std.testing.expect(!airplane.finished(restore_op, true));
    try std.testing.expect(!airplane.restoring());
    // And its late capture answer still belongs to the current operation.
    try std.testing.expect(airplane.answered(capture_op, true));
}

test "the restore waits for its own adapter list" {
    var airplane: Airplane = .{};
    _ = airplane.beginRestore(true);
    const op = airplane.current();
    try std.testing.expect(!airplane.canStart(op));
    try std.testing.expect(airplane.listArrived(op));
    try std.testing.expect(airplane.canStart(op));
    airplane.started(op);
    try std.testing.expect(!airplane.canStart(op));
    try std.testing.expect(airplane.finished(op, true));
    try std.testing.expect(airplane.canStart(op));
}

test "a completion of an abandoned request does not release the current one" {
    var airplane: Airplane = .{};
    // Restore A is dispatched, then airplane mode changes twice and B runs.
    _ = airplane.beginRestore(true);
    const a = airplane.current();
    try std.testing.expect(airplane.listArrived(a));
    airplane.started(a);
    _ = airplane.beginCapture(true);
    _ = airplane.beginRestore(true);
    const b = airplane.current();
    try std.testing.expect(airplane.listArrived(b));
    airplane.started(b);
    // A's delayed completion must not believe it owns B's request.
    try std.testing.expect(!airplane.finished(a, true));
    try std.testing.expect(!airplane.canStart(b));
    // B's own completion releases it.
    try std.testing.expect(airplane.finished(b, true));
    try std.testing.expect(airplane.canStart(b));
}

test "only the fetch an operation asked for may answer it" {
    var airplane: Airplane = .{};
    _ = airplane.beginCapture(true);
    airplane.wantFetch(7);
    try std.testing.expect(!airplane.acceptsFetch(0));
    try std.testing.expect(!airplane.acceptsFetch(6));
    try std.testing.expect(airplane.acceptsFetch(7));
    // A new operation forgets the stamp.
    _ = airplane.beginCapture(true);
    try std.testing.expect(!airplane.acceptsFetch(7));
}

test "partial failures are reported once, at the end" {
    var airplane: Airplane = .{};
    _ = airplane.beginRestore(true);
    const op = airplane.current();
    try std.testing.expect(airplane.listArrived(op));
    airplane.started(op);
    try std.testing.expect(airplane.finished(op, false));
    airplane.started(op);
    try std.testing.expect(airplane.finished(op, true));
    try std.testing.expect(airplane.end(op));
    try std.testing.expect(!airplane.end(op));
}

test "a restore without a service fails explicitly" {
    var airplane: Airplane = .{};
    try std.testing.expect(!airplane.beginRestore(false));
    try std.testing.expect(!airplane.restoring());
    try std.testing.expect(!airplane.canStart(airplane.current()));
    try std.testing.expect(airplane.end(airplane.current()));
}

test "an unreadable adapter list fails the restore once" {
    var airplane: Airplane = .{};
    _ = airplane.beginRestore(true);
    const op = airplane.current();
    try std.testing.expect(!airplane.listFailed(airplane.current() + 1));
    try std.testing.expect(airplane.listFailed(op));
    try std.testing.expect(!airplane.restoring());
    try std.testing.expect(airplane.end(op));
}
