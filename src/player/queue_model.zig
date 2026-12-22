//! Pure, owned playlist model for the native audio player. Filesystem
//! enumeration and audio decoding occur outside this model. Entries are
//! addressed by monotonically allocated IDs, never by borrowed pointers.
const std = @import("std");
const formats = @import("formats.zig");
const Allocator = std.mem.Allocator;

pub const queue_limit = 16384;
pub const track_prefix = "/org/rediwm/Player/Track/";
pub const TrackId = u64;

pub const Entry = struct {
    id: TrackId,
    path: []const u8,
    missing: bool = false,

    pub fn title(self: Entry) []const u8 {
        const leaf = std.fs.path.basename(self.path);
        const ext = std.fs.path.extension(leaf);
        return if (ext.len == leaf.len) leaf else leaf[0 .. leaf.len - ext.len];
    }

    pub fn objectPath(self: Entry, buf: []u8) ![]const u8 {
        return std.fmt.bufPrint(buf, track_prefix ++ "{d}", .{self.id});
    }
};

fn less(_: void, left: Entry, right: Entry) bool {
    return std.mem.lessThan(u8, left.path, right.path);
}

fn lowerBound(entries: []const Entry, path: []const u8) usize {
    var lo: usize = 0;
    var hi = entries.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (std.mem.lessThan(u8, entries[mid].path, path)) lo = mid + 1 else hi = mid;
    }
    return lo;
}

fn pathIndex(entries: []const Entry, path: []const u8) ?usize {
    const at = lowerBound(entries, path);
    return if (at < entries.len and std.mem.eql(u8, entries[at].path, path)) at else null;
}

fn nextId(next: *TrackId) !TrackId {
    if (next.* == std.math.maxInt(TrackId)) return error.TrackIdsExhausted;
    const id = next.*;
    next.* += 1;
    return id;
}

// The listing worker presents ascending, distinct regular playable paths.
fn window(paths: []const []const u8, anchor: []const u8, limit: usize) []const []const u8 {
    if (paths.len <= limit) return paths;
    var lo: usize = 0;
    var hi = paths.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (std.mem.lessThan(u8, paths[mid], anchor)) lo = mid + 1 else hi = mid;
    }
    const first = @min(lo -| limit / 2, paths.len - limit);
    return paths[first..][0..limit];
}

fn freeEntries(a: Allocator, list: *std.ArrayList(Entry)) void {
    for (list.items) |entry| a.free(entry.path);
    list.deinit(a);
}

fn append(a: Allocator, list: *std.ArrayList(Entry), path: []const u8, id: TrackId, missing: bool) !void {
    const owned = try a.dupe(u8, path);
    errdefer a.free(owned);
    try list.append(a, .{ .path = owned, .id = id, .missing = missing });
}

fn equalEntries(a: []const Entry, b: []const Entry) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        if (left.id != right.id or left.missing != right.missing or !std.mem.eql(u8, left.path, right.path)) return false;
    }
    return true;
}

pub const Queue = struct {
    allocator: Allocator,
    folder: ?[]const u8 = null,
    entries: std.ArrayList(Entry) = .empty,
    current: ?TrackId = null,
    next_id: TrackId = 1,
    listing_generation: u64 = 0,
    dirty: bool = false,
    revision: u64 = 0,

    pub fn deinit(self: *Queue) void {
        freeEntries(self.allocator, &self.entries);
        if (self.folder) |folder| self.allocator.free(folder);
        self.* = .{ .allocator = self.allocator };
    }

    pub fn find(self: *const Queue, id: TrackId) ?Entry {
        for (self.entries.items) |entry| if (entry.id == id) return entry;
        return null;
    }

    pub fn currentEntry(self: *const Queue) ?Entry {
        return self.find(self.current orelse return null);
    }

    /// Select only after the audio engine successfully opens the file.
    /// The ID remains unchanged even if a later scan moves its position.
    pub fn enter(self: *Queue, path: []const u8) !TrackId {
        if (!std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
        const dir = std.fs.path.dirname(path) orelse return error.InvalidPath;
        if (self.folder == null or !std.mem.eql(u8, self.folder.?, dir)) {
            const folder = try self.allocator.dupe(u8, dir);
            errdefer self.allocator.free(folder);
            var replacement: std.ArrayList(Entry) = .empty;
            errdefer freeEntries(self.allocator, &replacement);
            var next = self.next_id;
            const id = try nextId(&next);
            try append(self.allocator, &replacement, path, id, false);
            freeEntries(self.allocator, &self.entries);
            if (self.folder) |old| self.allocator.free(old);
            self.folder = folder;
            self.entries = replacement;
            self.current = id;
            self.next_id = next;
            self.listing_generation +%= 1;
            self.markChanged();
            return id;
        }
        const id = if (pathIndex(self.entries.items, path)) |at| self.entries.items[at].id else blk: {
            var next = self.next_id;
            const fresh = try nextId(&next);
            try append(self.allocator, &self.entries, path, fresh, false);
            std.mem.sort(Entry, self.entries.items, {}, less);
            self.next_id = next;
            self.listing_generation +%= 1;
            self.markChanged();
            break :blk fresh;
        };
        _ = self.select(id);
        return id;
    }

    /// Select an existing entry without changing its ID. Retire vanished
    /// tracks only when they are no longer current.
    pub fn select(self: *Queue, id: TrackId) bool {
        if (self.find(id) == null) return false;
        self.current = id;
        var i: usize = 0;
        while (i < self.entries.items.len) {
            const entry = self.entries.items[i];
            if (entry.missing and entry.id != id) {
                self.allocator.free(entry.path);
                _ = self.entries.orderedRemove(i);
                self.markChanged();
            } else i += 1;
        }
        return true;
    }

    /// Neighbor in queue order, optionally wrapping once. Like the C
    /// provider, the engine's step loop decides whether it can play an
    /// entry. Never return the same entry on a one-track queue.
    pub fn neighbor(self: *const Queue, id: TrackId, forward: bool, wrap: bool) ?Entry {
        const list = self.entries.items;
        if (list.len < 2) return null;
        for (list, 0..) |entry, i| {
            if (entry.id != id) continue;
            if (forward) {
                if (i + 1 < list.len) return list[i + 1];
                if (wrap) return list[0];
            } else {
                if (i > 0) return list[i - 1];
                if (wrap) return list[list.len - 1];
            }
            return null;
        }
        return null;
    }

    /// Each worker scan carries the ticket captured at submission. A later
    /// scan or a folder change retires it, including duplicate completions.
    pub fn beginListing(self: *Queue) u64 {
        self.listing_generation +%= 1;
        return self.listing_generation;
    }

    /// Apply an ascending, distinct list of regular file paths from the
    /// worker. Failure leaves the authoritative queue and IDs untouched.
    /// A failed enumeration must not be passed as an empty successful list.
    pub fn reconcile(self: *Queue, ticket: u64, paths: []const []const u8) !bool {
        if (ticket != self.listing_generation) return false;
        const folder = self.folder orelse return false;
        const current = self.currentEntry() orelse return false;
        var previous: ?[]const u8 = null;
        for (paths) |path| {
            if (!std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null or !formats.candidate(path)) return error.InvalidListing;
            if (!std.mem.eql(u8, std.fs.path.dirname(path) orelse return error.InvalidListing, folder)) return error.InvalidListing;
            if (previous) |old| if (!std.mem.lessThan(u8, old, path)) return error.InvalidListing;
            previous = path;
        }
        var replacement: std.ArrayList(Entry) = .empty;
        errdefer freeEntries(self.allocator, &replacement);
        var next = self.next_id;
        for (window(paths, current.path, queue_limit)) |path| {
            const id = if (pathIndex(self.entries.items, path)) |at| self.entries.items[at].id else try nextId(&next);
            try append(self.allocator, &replacement, path, id, false);
        }
        // The current track is retained even if deleted while playing.
        if (pathIndex(replacement.items, current.path) == null) {
            try append(self.allocator, &replacement, current.path, current.id, true);
            std.mem.sort(Entry, replacement.items, {}, less);
        }
        self.listing_generation +%= 1;
        if (equalEntries(self.entries.items, replacement.items)) {
            freeEntries(self.allocator, &replacement);
            return false;
        }
        freeEntries(self.allocator, &self.entries);
        self.entries = replacement;
        self.next_id = next;
        self.markChanged();
        return true;
    }

    fn markChanged(self: *Queue) void {
        self.revision +%= 1;
        self.dirty = true;
    }

    pub fn takeChanged(self: *Queue) bool {
        const changed = self.dirty;
        self.dirty = false;
        return changed;
    }
};

test "queue keeps stable IDs, sort order, and missing current track" {
    var q = Queue{ .allocator = std.testing.allocator };
    defer q.deinit();
    const b = try q.enter("/music/b.mp3");
    try std.testing.expect(q.takeChanged());
    try std.testing.expect(try q.reconcile(q.beginListing(), &.{ "/music/a.wav", "/music/b.mp3", "/music/c.flac" }));
    const a = q.entries.items[0].id;
    const c = q.entries.items[2].id;
    try std.testing.expectEqual(b, q.entries.items[1].id);
    try std.testing.expectEqual(c, q.neighbor(b, true, false).?.id);
    try std.testing.expectEqual(a, q.neighbor(c, true, true).?.id);
    try std.testing.expect(q.takeChanged());
    try std.testing.expect(!try q.reconcile(q.beginListing(), &.{ "/music/a.wav", "/music/b.mp3", "/music/c.flac" }));
    try std.testing.expect(!q.takeChanged());
    try std.testing.expect(try q.reconcile(q.beginListing(), &.{ "/music/a.wav", "/music/c.flac" }));
    try std.testing.expect(q.currentEntry().?.missing);
    try std.testing.expect(q.select(c));
    try std.testing.expect(q.find(b) == null);
    try std.testing.expect(try q.reconcile(q.beginListing(), &.{ "/music/a.wav", "/music/b.mp3", "/music/c.flac" }));
    try std.testing.expect(q.entries.items[1].id != b);
    try std.testing.expectEqual(a, q.entries.items[0].id);
    try std.testing.expectEqual(c, q.entries.items[2].id);
}

test "queue retires stale and duplicate listings across new folders" {
    var q = Queue{ .allocator = std.testing.allocator };
    defer q.deinit();
    const old = try q.enter("/music/a.mp3");
    const stale = q.beginListing();
    const fresh = try q.enter("/other/b.wav");
    try std.testing.expect(fresh != old);
    try std.testing.expect(q.find(old) == null);
    try std.testing.expect(!try q.reconcile(stale, &.{"/music/a.mp3"}));
    const current = q.beginListing();
    try std.testing.expect(try q.reconcile(current, &.{ "/other/b.wav", "/other/c.mp3" }));
    try std.testing.expect(!try q.reconcile(current, &.{"/other/b.wav"}));
    try std.testing.expectEqual(@as(usize, 2), q.entries.items.len);
    try std.testing.expectEqual(fresh, q.currentEntry().?.id);
}

test "queue rejects malformed worker results without modifying state" {
    var q = Queue{ .allocator = std.testing.allocator };
    defer q.deinit();
    const id = try q.enter("/music/a.mp3");
    const ticket = q.beginListing();
    try std.testing.expectError(error.InvalidListing, q.reconcile(ticket, &.{ "/music/b.mp3", "/music/a.mp3" }));
    try std.testing.expectError(error.InvalidListing, q.reconcile(ticket, &.{"/elsewhere/a.mp3"}));
    try std.testing.expectError(error.InvalidListing, q.reconcile(ticket, &.{"/music/a.txt"}));
    try std.testing.expectEqual(id, q.currentEntry().?.id);
    try std.testing.expectEqual(@as(usize, 1), q.entries.items.len);
    try std.testing.expect(q.neighbor(id, true, true) == null);
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(track_prefix ++ "1", try q.currentEntry().?.objectPath(&buf));
    try std.testing.expectEqualStrings("a", q.currentEntry().?.title());
}

test "queue caps its sorted window around the anchor" {
    const paths: []const []const u8 = &.{ "a", "b", "c", "d", "e", "f", "g" };
    try std.testing.expectEqualStrings("a", window(paths, "a", 3)[0]);
    try std.testing.expectEqualStrings("c", window(paths, "d", 3)[0]);
    try std.testing.expectEqualStrings("e", window(paths, "z", 3)[0]);
}
