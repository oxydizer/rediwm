//! At most one outstanding catalog launch per private IPC connection.
//! The worker acknowledges actual spawn/activation completion by its token;
//! neither the app ID nor a busy-cursor state proves a launch completed.
const std = @import("std");
const maximum = 32;
const max_id = 512;
const State = enum { pending, started, failed };
const Entry = struct {
    caller: u64,
    epoch: u64,
    token: u64,
    id: [max_id]u8 = undefined,
    len: usize,
    state: State = .pending,
};
pub const Book = struct {
    entries: [maximum]?Entry = @splat(null),

    pub fn admit(self: *const Book, caller: u64, epoch: u64, id: []const u8) !void {
        if (id.len == 0 or id.len > max_id) return error.InvalidRequest;
        var free = false;
        for (self.entries) |slot| {
            const entry = slot orelse {
                free = true;
                continue;
            };
            if (entry.epoch != epoch or entry.caller == caller) {
                if (entry.epoch == epoch and entry.state == .pending) return error.Busy;
                free = true;
            }
        }
        if (!free) return error.Busy;
    }

    pub fn begin(self: *Book, caller: u64, epoch: u64, id: []const u8, token: u64) !void {
        try self.admit(caller, epoch, id);
        self.prune(epoch);
        self.close(caller);
        for (&self.entries) |*slot| if (slot.* == null) {
            var entry: Entry = .{ .caller = caller, .epoch = epoch, .token = token, .len = id.len };
            @memcpy(entry.id[0..id.len], id);
            slot.* = entry;
            return;
        };
        unreachable;
    }

    pub fn close(self: *Book, caller: u64) void {
        for (&self.entries) |*slot| if (slot.*) |entry| {
            if (entry.caller == caller) slot.* = null;
        };
    }

    pub fn cancelCaller(self: *Book, worker: anytype, caller: u64) void {
        for (&self.entries) |*slot| if (slot.*) |entry| {
            if (entry.caller != caller) continue;
            if (entry.state == .pending) worker.cancelFixtureLaunch(entry.token);
            slot.* = null;
        };
    }

    pub fn cancelStale(self: *Book, worker: anytype, epoch: ?u64) void {
        for (&self.entries) |*slot| if (slot.*) |entry| {
            if (epoch != null and entry.epoch == epoch.?) continue;
            if (entry.state == .pending) worker.cancelFixtureLaunch(entry.token);
            slot.* = null;
        };
    }

    pub fn prune(self: *Book, epoch: u64) void {
        for (&self.entries) |*slot| if (slot.*) |entry| {
            if (entry.epoch != epoch) slot.* = null;
        };
    }

    pub fn complete(self: *Book, epoch: u64, token: u64, accepted: bool) bool {
        self.prune(epoch);
        for (&self.entries) |*slot| if (slot.*) |*entry| {
            if (entry.token != token or entry.state != .pending) continue;
            entry.state = if (accepted) .started else .failed;
            return true;
        };
        return false;
    }

    pub fn lookupToken(self: *const Book, caller: u64, epoch: u64, id: ?[]const u8) !u64 {
        for (self.entries) |slot| if (slot) |entry| {
            if (entry.caller != caller or entry.epoch != epoch) continue;
            if (id) |name| if (!std.mem.eql(u8, name, entry.id[0..entry.len])) continue;
            return entry.token;
        };
        return error.NoLaunch;
    }

    pub fn started(self: *const Book, caller: u64, epoch: u64, wanted: u64) !bool {
        for (self.entries) |slot| if (slot) |entry| {
            if (entry.caller != caller or entry.epoch != epoch or entry.token != wanted) continue;
            return switch (entry.state) {
                .pending => false,
                .started => true,
                .failed => error.LaunchFailed,
            };
        };
        return error.Unavailable;
    }
};

test "private launch receipt requires exact connection, epoch and token" {
    const t = std.testing;
    var book: Book = .{};
    try book.begin(3, 1, "a.desktop", 10);
    try book.begin(4, 1, "a.desktop", 11);
    try t.expectError(error.Busy, book.begin(3, 1, "b.desktop", 12));
    try t.expectError(error.NoLaunch, book.lookupToken(5, 1, null));
    try t.expectEqual(@as(u64, 10), try book.lookupToken(3, 1, "a.desktop"));
    try t.expect(!(try book.started(3, 1, 10)));
    try t.expect(book.complete(1, 11, true));
    try t.expect(!(try book.started(3, 1, 10)));
    try t.expect(try book.started(4, 1, 11));
    try t.expectError(error.Unavailable, book.started(3, 1, 11));
    try t.expect(book.complete(1, 10, false));
    try t.expectError(error.LaunchFailed, book.started(3, 1, 10));
    try book.begin(3, 1, "b.desktop", 12);
    try t.expect(!book.complete(1, 10, true));
    try t.expectError(error.Unavailable, book.started(3, 1, 10));
    book.close(3);
    try t.expect(!book.complete(1, 12, true));
    book.prune(2);
    try t.expectError(error.NoLaunch, book.lookupToken(4, 2, null));
    try t.expect(!book.complete(2, 11, true));
}
