//! Synchronous item transactions for the daemon's future vault worker.
//! Inputs and borrowed outputs stay on that worker until lock or mutation.
const std = @import("std");
const codec = @import("vault_records.zig");
const persistence = @import("vault_store.zig");

pub const Item = struct {
    label: []const u8,
    content_type: []const u8,
    value: []const u8,
    attributes: []const codec.Attribute,

    fn record(self: Item, id: u64, created: u64, modified: u64) codec.Record {
        return .{ .id = id, .created = created, .modified = modified, .label = self.label, .content_type = self.content_type, .value = self.value, .attributes = self.attributes };
    }
};

pub const ItemStore = struct {
    vault: persistence.LockedVault,
    allocator: std.mem.Allocator,
    io: std.Io,

    pub fn init(dir: std.Io.Dir, io: std.Io, allocator: std.mem.Allocator) !ItemStore {
        return .{ .vault = try persistence.LockedVault.init(dir, io, allocator), .allocator = allocator, .io = io };
    }

    pub fn deinit(self: *ItemStore) void {
        self.vault.deinit();
        self.* = undefined;
    }

    pub fn initialize(self: *ItemStore, password: []const u8) !void {
        const now = self.timestamp();
        const payload = try codec.encodeCollection(1, &.{}, now, now);
        defer codec.free(payload);
        try self.vault.initializePayload(password, payload);
    }

    pub fn unlock(self: *ItemStore, password: []const u8) !void {
        try self.vault.unlock(password);
        errdefer self.vault.lock();
        _ = try self.snapshot();
    }

    /// Rotation must authenticate the old password even when a vault was
    /// previously unlocked. The UI starts from a locked state; validate the
    /// existing record structure before any encrypted publication.
    pub fn rotatePassword(self: *ItemStore, old_password: []const u8, new_password: []const u8) !void {
        if (!self.vault.isLocked()) return error.AlreadyUnlocked;
        try self.unlock(old_password);
        errdefer self.lock();
        try self.vault.rotateUnlocked(new_password);
    }

    pub fn lock(self: *ItemStore) void {
        self.vault.lock();
    }

    fn snapshot(self: *const ItemStore) !codec.Snapshot {
        return codec.decode(try self.vault.snapshot());
    }

    pub fn collectionDates(self: *const ItemStore) !struct { created: u64, modified: u64 } {
        const data = try self.snapshot();
        return .{ .created = data.collection_created, .modified = data.collection_modified };
    }

    /// The returned views expire on the next mutation, lock or deinit.
    pub fn get(self: *const ItemStore, id: u64) !codec.RecordView {
        var iter = (try self.snapshot()).iterator();
        while (try iter.next()) |r| {
            if (r.id == id) return r;
            if (r.id > id) break;
        }
        return error.NoSuchItem;
    }

    /// Matches all requested key/value pairs exactly, independent of order.
    /// An empty query lists every item. A short output buffer returns an error;
    /// callers must discard its contents on error.
    pub fn find(self: *const ItemStore, query: []const codec.Attribute, out: []u64) ![]const u64 {
        var iter = (try self.snapshot()).iterator();
        try codec.validateAttributes(query);
        var count: usize = 0;
        while (try iter.next()) |r| {
            if (!matches(r.attributes(), query)) continue;
            if (count == out.len) return error.OutputTooSmall;
            out[count] = r.id;
            count += 1;
        }
        return out[0..count];
    }

    /// The single worker can prepare a reply before making a durable write.
    /// It must not call any other mutation between this and create.
    pub fn prospectiveId(self: *const ItemStore) !u64 {
        const before = try self.snapshot();
        if (before.count >= codec.max_records) return error.LimitExceeded;
        _ = std.math.add(u64, before.next_id, 1) catch return error.ItemIdExhausted;
        return before.next_id;
    }

    /// Replacement matches the complete attribute dictionary, not a subset.
    /// Refuse ambiguous duplicates instead of picking an arbitrary item.
    pub fn exactReplacement(self: *const ItemStore, query: []const codec.Attribute) !?u64 {
        try codec.validateAttributes(query);
        var iter = (try self.snapshot()).iterator();
        var found: ?u64 = null;
        while (try iter.next()) |record| {
            if (record.count != query.len or !matches(record.attributes(), query)) continue;
            if (found != null) return error.AmbiguousItem;
            found = record.id;
        }
        return found;
    }

    pub fn create(self: *ItemStore, item: Item) !u64 {
        const before = try self.snapshot();
        const next_id = std.math.add(u64, before.next_id, 1) catch return error.ItemIdExhausted;
        try self.apply(before, .{ .create = item }, next_id, self.timestamp());
        return before.next_id;
    }

    pub fn replace(self: *ItemStore, id: u64, item: Item) !void {
        const before = try self.snapshot();
        try self.apply(before, .{ .replace = .{ .id = id, .item = item } }, before.next_id, self.timestamp());
    }

    pub fn delete(self: *ItemStore, id: u64) !void {
        const before = try self.snapshot();
        try self.apply(before, .{ .delete = id }, before.next_id, self.timestamp());
    }

    fn timestamp(self: *const ItemStore) u64 {
        const ns = std.Io.Clock.real.now(self.io).nanoseconds;
        return std.math.cast(u64, @divFloor(ns, std.time.ns_per_s)) orelse 0;
    }

    const Change = union(enum) { create: Item, replace: struct { id: u64, item: Item }, delete: u64 };

    fn apply(self: *ItemStore, before: codec.Snapshot, change: Change, next_id: u64, now: u64) !void {
        const target: ?u64 = switch (change) {
            .create => null,
            .replace => |r| r.id,
            .delete => |id| id,
        };
        const append: usize = if (target == null) 1 else 0;
        if (before.count + append > codec.max_records) return error.LimitExceeded;
        var found = target == null;
        var attr_count: usize = 0;
        var count = before.count + append;
        var first = before.iterator();
        while (try first.next()) |r| {
            if (target == r.id) {
                found = true;
                if (change == .delete) count -= 1;
            } else {
                attr_count += r.count;
            }
        }
        if (!found) return error.NoSuchItem;

        const descriptors = try self.allocator.alloc(codec.Record, count);
        defer self.allocator.free(descriptors);
        const attrs = try self.allocator.alloc(codec.Attribute, attr_count);
        defer self.allocator.free(attrs);

        // These temporary arrays hold slices and lengths, not secret bytes.
        // Encode into locked memory before the vault swaps its old snapshot.
        var n: usize = 0;
        var used: usize = 0;
        var iter = before.iterator();
        while (try iter.next()) |r| {
            if (target == r.id) {
                switch (change) {
                    .delete => continue,
                    .replace => |next| descriptors[n] = next.item.record(r.id, r.created, @max(r.modified, now)),
                    .create => unreachable,
                }
            } else {
                const copied = attrs[used..][0..r.count];
                @memcpy(copied, r.attributes());
                descriptors[n] = .{ .id = r.id, .created = r.created, .modified = r.modified, .label = r.label, .content_type = r.content_type, .value = r.value, .attributes = copied };
                used += r.count;
            }
            n += 1;
        }
        if (change == .create) {
            descriptors[n] = change.create.record(before.next_id, now, now);
            n += 1;
        }
        std.debug.assert(n == count and used == attr_count);
        const encoded = try codec.encodeCollection(next_id, descriptors, before.collection_created, @max(now, before.collection_modified));
        defer codec.free(encoded);
        try self.vault.save(encoded);
    }
};

fn matches(attributes: []const codec.Attribute, query: []const codec.Attribute) bool {
    for (query) |needle| {
        for (attributes) |attr| {
            if (std.mem.eql(u8, attr.name, needle.name) and std.mem.eql(u8, attr.value, needle.value)) break;
        } else return false;
    }
    return true;
}

fn testDir(parent: std.Io.Dir) !std.Io.Dir {
    const io = std.testing.io;
    try parent.createDir(io, "vault", .fromMode(0o700));
    return parent.openDir(io, "vault", .{ .follow_symlinks = false });
}

const test_password = "synthetic item store password";
const input: Item = .{
    .label = "Original",
    .content_type = "application/octet-stream",
    .value = "synthetic\x00\xffitem",
    .attributes = &.{ .{ .name = "service", .value = "fixture" }, .{ .name = "account", .value = "demo" } },
};

test "create, attribute search, replace and delete persist across authenticated reopen" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try testDir(tmp.dir);
    defer dir.close(io);
    var items = try ItemStore.init(dir, io, std.testing.allocator);
    defer items.deinit();
    try items.initialize(test_password);
    const id = try items.create(input);
    try std.testing.expectEqual(@as(u64, 1), id);
    const second = try items.create(.{ .label = "Unrelated", .content_type = input.content_type, .value = "preserve me", .attributes = input.attributes });
    items.lock();
    try std.testing.expectError(error.VaultLocked, items.get(id));
    try items.unlock(test_password);
    var out: [2]u64 = undefined;
    try std.testing.expectEqualSlices(u64, &.{ id, second }, try items.find(&.{ input.attributes[1], input.attributes[0] }, &out));
    try std.testing.expectError(error.OutputTooSmall, items.find(&.{}, out[0..1]));
    const borrowed = try items.get(id);
    try std.testing.expectEqualSlices(u8, input.value, borrowed.value);
    try items.replace(id, .{ .label = "Renamed", .content_type = borrowed.content_type, .value = borrowed.value, .attributes = borrowed.attributes() });
    try std.testing.expectEqualSlices(u8, input.value, (try items.get(id)).value);

    var updated = input;
    updated.value = "updated\x00";
    updated.attributes = &.{.{ .name = "account", .value = "changed" }};
    try items.replace(id, updated);
    items.lock();
    try items.unlock(test_password);
    try std.testing.expectEqualSlices(u64, &.{id}, try items.find(updated.attributes, &out));
    try std.testing.expectEqualSlices(u8, updated.value, (try items.get(id)).value);
    try items.delete(id);
    try std.testing.expectError(error.NoSuchItem, items.delete(id));
    items.lock();
    try items.unlock(test_password);
    try std.testing.expectError(error.NoSuchItem, items.get(id));
    try std.testing.expectEqualSlices(u64, &.{second}, try items.find(&.{}, &out));
    try std.testing.expectEqualStrings("preserve me", (try items.get(second)).value);
    try std.testing.expectEqual(@as(u64, 3), try items.create(input));
}

test "validation and stale write failures are not exposed as successful item edits" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try testDir(tmp.dir);
    defer dir.close(io);
    var first = try ItemStore.init(dir, io, std.testing.allocator);
    defer first.deinit();
    var stale = try ItemStore.init(dir, io, std.testing.allocator);
    defer stale.deinit();
    try first.initialize(test_password);
    const id = try first.create(input);
    try stale.unlock(test_password);

    var bad = input;
    bad.label = "\xff";
    try std.testing.expectError(error.InvalidSnapshot, first.replace(id, bad));
    try std.testing.expectEqualStrings(input.label, (try first.get(id)).label);
    var winner = input;
    winner.label = "Published";
    try first.replace(id, winner);
    try std.testing.expectError(error.VaultChanged, stale.delete(id));
    try std.testing.expectError(error.VaultLocked, stale.get(id));
    try stale.unlock(test_password);
    try std.testing.expectEqualStrings(winner.label, (try stale.get(id)).label);
}

test "authenticated but invalid record bytes fail unlock and leave the store locked" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try testDir(tmp.dir);
    defer dir.close(io);
    var raw = try persistence.LockedVault.init(dir, io, std.testing.allocator);
    defer raw.deinit();
    try raw.initialize(test_password);
    try raw.save("unsupported authenticated item data");
    raw.lock();
    var items = try ItemStore.init(dir, io, std.testing.allocator);
    defer items.deinit();
    try std.testing.expectError(error.UnsupportedSnapshot, items.unlock(test_password));
    try std.testing.expectError(error.VaultLocked, items.create(input));
}

test "item dates are durable and do not regress when the clock moves backwards" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try testDir(tmp.dir);
    defer dir.close(io);
    var store = try ItemStore.init(dir, io, std.testing.allocator);
    defer store.deinit();
    try store.initialize(test_password);
    try store.apply(try store.snapshot(), .{ .create = input }, 2, 100);
    try store.apply(try store.snapshot(), .{ .create = input }, 3, 200);
    try store.apply(try store.snapshot(), .{ .replace = .{ .id = 1, .item = input } }, 3, 300);
    try store.apply(try store.snapshot(), .{ .replace = .{ .id = 1, .item = input } }, 3, 250);
    store.lock();
    try store.unlock(test_password);
    const a = try store.get(1);
    const b = try store.get(2);
    try std.testing.expectEqual(@as(u64, 100), a.created);
    try std.testing.expectEqual(@as(u64, 300), a.modified);
    try std.testing.expectEqual(@as(u64, 200), b.created);
    try std.testing.expectEqual(@as(u64, 200), b.modified);
    try store.delete(1);
    const c = try store.get(2);
    try std.testing.expectEqual(@as(u64, 200), c.created);
    try std.testing.expectEqual(@as(u64, 200), c.modified);
}

test "collection creation is atomic and durable; edits and deletion update only modified" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try testDir(tmp.dir);
    defer dir.close(io);
    var store = try ItemStore.init(dir, io, std.testing.allocator);
    defer store.deinit();
    const initial = try codec.encodeCollection(1, &.{}, 100, 100);
    defer codec.free(initial);
    try store.vault.initializePayload(test_password, initial);
    try std.testing.expectEqual(@as(u64, 100), (try store.collectionDates()).created);
    try store.apply(try store.snapshot(), .{ .create = input }, 2, 200);
    try store.apply(try store.snapshot(), .{ .replace = .{ .id = 1, .item = input } }, 2, 150);
    try std.testing.expectEqual(@as(u64, 200), (try store.collectionDates()).modified);
    try store.apply(try store.snapshot(), .{ .delete = 1 }, 2, 300);
    store.lock();
    try std.testing.expectError(error.VaultLocked, store.collectionDates());
    try store.unlock(test_password);
    const dates = try store.collectionDates();
    try std.testing.expectEqual(@as(u64, 100), dates.created);
    try std.testing.expectEqual(@as(u64, 300), dates.modified);
    try std.testing.expectEqual(@as(u64, 2), try store.prospectiveId());
}


test "password rotation authenticates the old password and retains item identity and attributes" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try testDir(tmp.dir);
    defer dir.close(io);
    var store = try ItemStore.init(dir, io, std.testing.allocator);
    defer store.deinit();
    try store.initialize("old test password");
    const id = try store.create(input);
    const original = try store.vault.snapshot();
    const expected = try std.testing.allocator.dupe(u8, original);
    defer std.testing.allocator.free(expected);
    try std.testing.expectError(error.AlreadyUnlocked, store.rotatePassword("old test password", "new test password"));
    store.lock();
    try std.testing.expectError(error.AuthenticationFailed, store.rotatePassword("wrong password", "new test password"));
    try std.testing.expect(store.vault.isLocked());
    try store.rotatePassword("old test password", "new test password");
    try std.testing.expectEqualSlices(u8, expected, try store.vault.snapshot());
    store.lock();
    try std.testing.expectError(error.AuthenticationFailed, store.unlock("old test password"));
    try store.unlock("new test password");
    try std.testing.expectEqualSlices(u8, expected, try store.vault.snapshot());
    try std.testing.expectEqualSlices(u8, input.value, (try store.get(id)).value);
}
