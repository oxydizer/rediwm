//! Bounded, allocation-free owner registry. Tokens identify an ownership
//! epoch, not a reusable bus name. All access is on the consumer event loop.
const std = @import("std");
const wire = @import("dbus").wire;
const selection = @import("selection.zig");

const snapshots = @import("snapshot.zig");

pub const max_players = 128;
const prefix = "org.mpris.MediaPlayer2.";
const Name = struct {
    bytes: [255]u8 = undefined,
    len: usize = 0,

    fn init(value: []const u8) !Name {
        if (value.len == 0 or value.len > 255) return error.InvalidName;
        var result: Name = .{};
        @memcpy(result.bytes[0..value.len], value);
        result.len = value.len;
        return result;
    }

    fn slice(self: *const Name) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const Entry = struct {
    name: Name,
    owner: Name,
    state: selection.Player,
    revision: u64 = 0,
    identity: snapshots.Text(512) = .{},
    identity_revision: u64 = 0,
    identity_needed: bool = false,
    identity_retry: @import("recovery.zig").Backoff = .{},
    snapshot_retry: @import("recovery.zig").Backoff = .{},
    snapshot: snapshots.Snapshot = .{},
    position_sample_ms: ?i64 = null,

    pub fn destination(self: *const Entry) []const u8 {
        return self.owner.slice();
    }

    pub fn busName(self: *const Entry) []const u8 {
        return self.name.slice();
    }
};

pub const Registry = struct {
    entries: [max_players]Entry = undefined,
    count: usize = 0,
    serial: u64 = 0,
    activity: u64 = 0,
    selected: ?u64 = null,

    pub fn find(self: *Registry, token: u64) ?*Entry {
        for (self.entries[0..self.count]) |*entry| {
            if (entry.state.token == token) return entry;
        }
        return null;
    }

    pub fn index(self: *const Registry, name: []const u8) ?usize {
        for (self.entries[0..self.count], 0..) |*entry, i| {
            if (std.mem.eql(u8, entry.name.slice(), name)) return i;
        }
        return null;
    }

    fn remove(self: *Registry, i: usize) void {
        if (self.selected == self.entries[i].state.token) self.selected = null;
        self.count -= 1;
        if (i != self.count) self.entries[i] = self.entries[self.count];
    }

    /// A unique D-Bus owner can hold many MPRIS well-known names. Losing
    /// the connection invalidates every alias in the same ownership epoch,
    /// without waiting for potentially hundreds of per-name signals.
    pub fn forgetOwner(self: *Registry, owner: []const u8) usize {
        if (!wire.validUniqueName(owner)) return 0;
        var removed: usize = 0;
        var i: usize = 0;
        while (i < self.count) {
            if (!std.mem.eql(u8, self.entries[i].owner.slice(), owner)) {
                i += 1;
                continue;
            }
            self.remove(i);
            removed += 1;
        }
        return removed;
    }

    /// Apply an authoritative owner observation. Empty owner means loss.
    /// A replacement invalidates all state and pending requests for the name.
    pub fn observe(self: *Registry, name: []const u8, owner: []const u8) !?u64 {
        if (!std.mem.startsWith(u8, name, prefix) or name.len == prefix.len or
            std.mem.eql(u8, name, prefix ++ "playerctld")) return null;
        if (name.len > 255 or (owner.len != 0 and !wire.validUniqueName(owner))) return error.InvalidName;
        const stored_name = try Name.init(name);
        const stored_owner = if (owner.len != 0) try Name.init(owner) else null;
        if (owner.len != 0 and self.serial == std.math.maxInt(u64)) return error.Overflow;
        if (self.index(name)) |i| {
            if (std.mem.eql(u8, self.entries[i].owner.slice(), owner)) return self.entries[i].state.token;
            self.remove(i);
        }
        if (owner.len == 0) return null;
        if (self.count == max_players) return error.RegistryFull;
        self.serial = try std.math.add(u64, self.serial, 1);
        self.entries[self.count] = .{
            .name = stored_name,
            .owner = stored_owner.?,
            .state = .{ .token = self.serial },
        };
        self.count += 1;
        return self.serial;
    }

    /// Replies must carry the token and revision captured when issued.
    /// A newer signal or replacement makes an older reply inapplicable.
    pub fn update(self: *Registry, token: u64, revision: u64, state: selection.Player) bool {
        const entry = self.find(token) orelse return false;
        return self.updateSnapshot(token, revision, state, entry.snapshot);
    }

    pub fn updateSnapshot(self: *Registry, token: u64, revision: u64, state: selection.Player, snapshot: snapshots.Snapshot) bool {
        const entry = self.find(token) orelse return false;
        if (entry.revision != revision) return false;
        entry.revision += 1;
        var next = state;
        next.token = token;
        next.activity = entry.state.activity;
        if (next.playback == .playing and entry.state.playback != .playing) {
            self.activity += 1;
            next.activity = self.activity;
        }
        entry.state = next;
        entry.snapshot = snapshot;
        return true;
    }

    pub fn clear(self: *Registry) void {
        self.count = 0;
        self.selected = null;
        // Keep serial monotonic across bus reconnects.
    }

    pub fn target(self: *Registry, action: selection.Action) ?*Entry {
        var states: [max_players]selection.Player = undefined;
        for (self.entries[0..self.count], 0..) |*entry, i| states[i] = entry.state;
        return self.find(selection.select(states[0..self.count], self.selected, action) orelse return null);
    }
};

test "owner replacement invalidates state, selection and old replies" {
    var registry: Registry = .{};
    const name = prefix ++ "rediwm";
    const old = (try registry.observe(name, ":1.2")).?;
    try std.testing.expect(registry.update(old, 0, .{ .token = old, .playback = .playing, .can_control = true }));
    registry.selected = old;
    const fresh = (try registry.observe(name, ":1.3")).?;
    try std.testing.expect(old != fresh);
    try std.testing.expect(registry.selected == null);
    try std.testing.expect(!registry.update(old, 1, .{ .token = old }));
    try std.testing.expect(registry.target(.stop) == null);
    try std.testing.expectEqualStrings(":1.3", registry.find(fresh).?.destination());
    registry.clear();
    try std.testing.expect((try registry.observe(name, ":1.3")).? > fresh);
}

test "revision rejects stale replies and repeated playing does not steal activity" {
    var registry: Registry = .{};
    const a = (try registry.observe(prefix ++ "a", ":1.2")).?;
    const b = (try registry.observe(prefix ++ "b", ":1.3")).?;
    const playing: selection.Player = .{ .token = 0, .playback = .playing, .can_control = true };
    try std.testing.expect(registry.update(a, 0, playing));
    try std.testing.expect(registry.update(b, 0, playing));
    try std.testing.expect(!registry.update(a, 0, playing));
    try std.testing.expect(registry.update(a, 1, playing));
    try std.testing.expectEqual(b, registry.target(.stop).?.state.token);
    _ = try registry.observe(prefix ++ "b", "");
    try std.testing.expectEqual(a, registry.target(.stop).?.state.token);
    try std.testing.expect((try registry.observe(prefix ++ "playerctld", ":1.4")) == null);
}

test "invalid replacement preserves current owner and selection" {
    var registry: Registry = .{};
    const name = prefix ++ "test";
    const token = (try registry.observe(name, ":1.2")).?;
    registry.selected = token;
    var oversized: [256]u8 = @splat('x');
    oversized[0] = ':';
    try std.testing.expectError(error.InvalidName, registry.observe(name, &oversized));
    try std.testing.expectEqual(token, registry.selected.?);
    try std.testing.expectEqualStrings(":1.2", registry.find(token).?.destination());
    try std.testing.expectEqual(@as(usize, 1), registry.count);
}

test "unique owner loss removes every alias and preserves unrelated ownership" {
    var registry: Registry = .{};
    const a = (try registry.observe(prefix ++ "alias_a", ":1.7")).?;
    const b = (try registry.observe(prefix ++ "alias_b", ":1.7")).?;
    const remaining = (try registry.observe(prefix ++ "other", ":1.8")).?;
    registry.selected = b;

    try std.testing.expectEqual(@as(usize, 0), registry.forgetOwner(":1.9"));
    try std.testing.expectEqual(@as(usize, 2), registry.forgetOwner(":1.7"));
    try std.testing.expectEqual(@as(usize, 1), registry.count);
    try std.testing.expect(registry.find(a) == null);
    try std.testing.expect(registry.find(b) == null);
    try std.testing.expect(registry.selected == null);
    try std.testing.expectEqualStrings(":1.8", registry.find(remaining).?.destination());
    const new_token = (try registry.observe(prefix ++ "alias_a", ":1.10")).?;
    try std.testing.expect(new_token > remaining);
    try std.testing.expect(!registry.update(a, 0, .{ .token = a }));
}

test "malformed unique owner cannot replace a live entry" {
    var registry: Registry = .{};
    const name = prefix ++ "owner_validation";
    const token = (try registry.observe(name, ":1.2")).?;
    try std.testing.expectError(error.InvalidName, registry.observe(name, ":1..3"));
    try std.testing.expectError(error.InvalidName, registry.observe(name, ":1.3?"));
    try std.testing.expectEqualStrings(":1.2", registry.find(token).?.destination());
}

test "snapshot publication shares owner and revision fences" {
    var registry: Registry = .{};
    const token = (try registry.observe(prefix ++ "snapshot", ":1.2")).?;
    var snapshot: snapshots.Snapshot = .{ .position_us = 42, .can_seek = true };
    try std.testing.expect(snapshot.metadata.title.set("track"));
    try std.testing.expect(registry.updateSnapshot(token, 0, .{ .token = token }, snapshot));
    try std.testing.expect(!registry.updateSnapshot(token, 0, .{ .token = token }, .{}));
    try std.testing.expectEqualStrings("track", registry.find(token).?.snapshot.metadata.title.slice());
    const replacement = (try registry.observe(prefix ++ "snapshot", ":1.3")).?;
    try std.testing.expect(!registry.updateSnapshot(token, 1, .{ .token = token }, snapshot));
    try std.testing.expect(registry.find(replacement).?.snapshot.position_us == null);
    try std.testing.expect(!registry.find(replacement).?.snapshot.can_seek);
}
