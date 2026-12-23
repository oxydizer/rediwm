//! Event-driven MPRIS announcements for the native audio player. Each
//! successful send advances only its own watermark, so an outbound queue
//! failure can be retried without repeating messages already submitted.
const std = @import("std");
const dbus = @import("dbus");
const wire = dbus.wire;
const codec = @import("mpris_codec.zig");
const queue = @import("queue_model.zig");
const policy = @import("playback_policy.zig");

const properties = "org.freedesktop.DBus.Properties";

const State = struct {
    id: ?queue.TrackId,
    status: policy.Status,
    repeat: policy.Loop,
    volume: f64,
    duration: i64,
    can_next: bool,
    can_previous: bool,
    has_track: bool,

    fn capture(s: codec.Snapshot) State {
        const id = s.queue.current;
        const has_track = id != null and s.playback.status != .stopped;
        const wrap = s.playback.repeat == .playlist;
        return .{
            .id = id,
            .status = s.playback.status,
            .repeat = s.playback.repeat,
            .volume = s.playback.volume,
            .duration = if (id != null) @max(0, s.length_us) else 0,
            .can_next = has_track and s.queue.neighbor(id.?, true, wrap) != null,
            .can_previous = has_track and s.queue.neighbor(id.?, false, wrap) != null,
            .has_track = has_track,
        };
    }
};

const Change = struct { key: []const u8, changed: bool };

fn changes(old: ?State, now: State) [9]Change {
    if (old) |last| return .{
        .{ .key = "PlaybackStatus", .changed = last.status != now.status },
        .{ .key = "LoopStatus", .changed = last.repeat != now.repeat },
        .{ .key = "Metadata", .changed = last.id != now.id or last.duration != now.duration },
        .{ .key = "Volume", .changed = last.volume != now.volume },
        .{ .key = "CanGoNext", .changed = last.can_next != now.can_next },
        .{ .key = "CanGoPrevious", .changed = last.can_previous != now.can_previous },
        .{ .key = "CanPlay", .changed = last.has_track != now.has_track },
        .{ .key = "CanPause", .changed = last.has_track != now.has_track },
        .{ .key = "CanSeek", .changed = last.has_track != now.has_track },
    };
    return .{
        .{ .key = "PlaybackStatus", .changed = true },
        .{ .key = "LoopStatus", .changed = true },
        .{ .key = "Metadata", .changed = true },
        .{ .key = "Volume", .changed = true },
        .{ .key = "CanGoNext", .changed = true },
        .{ .key = "CanGoPrevious", .changed = true },
        .{ .key = "CanPlay", .changed = true },
        .{ .key = "CanPause", .changed = true },
        .{ .key = "CanSeek", .changed = true },
    };
}

fn encodeChanges(w: *wire.Writer, old: ?State, snapshot: codec.Snapshot) !bool {
    const changed = changes(old, State.capture(snapshot));
    var any = false;
    for (changed) |entry| any = any or entry.changed;
    if (!any) return false;
    try w.string(codec.player);
    const dict = try w.beginArray(8);
    for (changed) |entry| {
        if (!entry.changed) continue;
        try w.alignTo(8);
        try w.string(entry.key);
        try codec.get(w, codec.player, entry.key, snapshot);
    }
    try w.endArray(dict);
    const invalidated = try w.beginArray(4);
    try w.endArray(invalidated);
    return true;
}

fn encodeTracksInvalidated(w: *wire.Writer) !void {
    try w.string(codec.tracklist);
    const dict = try w.beginArray(8);
    try w.endArray(dict);
    const invalidated = try w.beginArray(4);
    try w.string("Tracks");
    try w.endArray(invalidated);
}

const Seek = struct { id: ?queue.TrackId, serial: u64 };

fn shouldSeek(old: ?Seek, next: Seek) bool {
    const last = old orelse return false;
    return next.id != null and last.id == next.id and last.serial != next.serial;
}

pub const Publisher = struct {
    replaced_revision: ?u64 = null,
    invalidated_revision: ?u64 = null,
    previous: ?State = null,
    last_seek: ?Seek = null,

    /// Call only after acquiring the MPRIS name, on the same loop as the
    /// provider. Caller retries on transport capacity, not on an idle timer.
    /// A seek serial changes only on an actual discontinuous seek.
    pub fn notify(self: *Publisher, conn: *dbus.Connection, snapshot: codec.Snapshot, seek_serial: u64) !void {
        const revision = snapshot.queue.revision;
        if (self.replaced_revision == null or self.replaced_revision.? != revision) {
            var w = wire.Writer{ .allocator = conn.allocator };
            defer w.deinit();
            try codec.trackListReplaced(&w, snapshot);
            try conn.signal(codec.path, codec.tracklist, "TrackListReplaced", "aoo", &w);
            self.replaced_revision = revision;
        }
        if (self.invalidated_revision == null or self.invalidated_revision.? != revision) {
            var w = wire.Writer{ .allocator = conn.allocator };
            defer w.deinit();
            try encodeTracksInvalidated(&w);
            try conn.signal(codec.path, properties, "PropertiesChanged", "sa{sv}as", &w);
            self.invalidated_revision = revision;
        }
        {
            var w = wire.Writer{ .allocator = conn.allocator };
            defer w.deinit();
            if (try encodeChanges(&w, self.previous, snapshot)) {
                try conn.signal(codec.path, properties, "PropertiesChanged", "sa{sv}as", &w);
            }
            self.previous = State.capture(snapshot);
        }
        const seek = Seek{ .id = snapshot.queue.current, .serial = seek_serial };
        if (shouldSeek(self.last_seek, seek)) {
            var w = wire.Writer{ .allocator = conn.allocator };
            defer w.deinit();
            try w.int(i64, @max(0, snapshot.position_us));
            try conn.signal(codec.path, codec.player, "Seeked", "x", &w);
        }
        self.last_seek = seek;
    }
};

test "provider changes omit position-only updates and emit exact changed keys" {
    const a = std.testing.allocator;
    var q = queue.Queue{ .allocator = a };
    defer q.deinit();
    _ = try q.enter("/music/one.mp3");
    var p: policy.Playback = .{};
    _ = p.opened(true);
    var snapshot = codec.Snapshot{ .queue = &q, .playback = p, .position_us = 1, .length_us = 100 };
    const old = State.capture(snapshot);
    snapshot.position_us = 20;
    var w = wire.Writer{ .allocator = a };
    defer w.deinit();
    try std.testing.expect(!try encodeChanges(&w, old, snapshot));
    try std.testing.expectEqual(@as(usize, 0), w.bytes.items.len);
    snapshot.playback.paused();
    try std.testing.expect(try encodeChanges(&w, old, snapshot));
    var reader = wire.Reader{ .bytes = w.bytes.items };
    try std.testing.expectEqualStrings(codec.player, try reader.string());
    var dict = try reader.array(8);
    try dict.alignTo(8);
    try std.testing.expectEqualStrings("PlaybackStatus", try dict.string());
    try std.testing.expectEqualStrings("s", try dict.variant());
    try std.testing.expectEqualStrings("Paused", try dict.string());
    try dict.done();
    const invalidated = try reader.array(4);
    try invalidated.done();
    try reader.done();
    std.testing.refAllDecls(Publisher);
}

test "provider TrackList invalidation is separate from player properties" {
    var w = wire.Writer{ .allocator = std.testing.allocator };
    defer w.deinit();
    try encodeTracksInvalidated(&w);
    var reader = wire.Reader{ .bytes = w.bytes.items };
    try std.testing.expectEqualStrings(codec.tracklist, try reader.string());
    const dict = try reader.array(8);
    try dict.done();
    var invalidated = try reader.array(4);
    try std.testing.expectEqualStrings("Tracks", try invalidated.string());
    try invalidated.done();
    try reader.done();
}

test "provider seek announcements never cross a replaced track" {
    try std.testing.expect(!shouldSeek(null, .{ .id = 1, .serial = 1 }));
    try std.testing.expect(shouldSeek(.{ .id = 1, .serial = 1 }, .{ .id = 1, .serial = 2 }));
    try std.testing.expect(!shouldSeek(.{ .id = 1, .serial = 1 }, .{ .id = 2, .serial = 2 }));
    try std.testing.expect(!shouldSeek(.{ .id = 1, .serial = 1 }, .{ .id = 1, .serial = 1 }));
}

test "queue revision changes only on publication, not on an unchanged listing" {
    var q = queue.Queue{ .allocator = std.testing.allocator };
    defer q.deinit();
    _ = try q.enter("/music/a.mp3");
    const first = q.revision;
    try std.testing.expect(first != 0);
    try std.testing.expect(!try q.reconcile(q.beginListing(), &.{"/music/a.mp3"}));
    try std.testing.expectEqual(first, q.revision);
    try std.testing.expect(try q.reconcile(q.beginListing(), &.{ "/music/a.mp3", "/music/b.mp3" }));
    try std.testing.expect(q.revision != first);
}
