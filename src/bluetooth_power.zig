//! What airplane mode has to put back after it switched the radios off: which
//! Bluetooth adapters were powered. Kept apart from the BlueZ client so the
//! decision is testable without a bus or a radio.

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
