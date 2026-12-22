//! Pure playback policy for the Zig audio player. No decoder, device,
//! D-Bus connection, or process ownership is introduced here.
const std = @import("std");
const queue = @import("queue_model.zig");

pub const Status = enum {
    stopped,
    playing,
    paused,

    pub fn mprisName(self: Status) []const u8 {
        return switch (self) {
            .stopped => "Stopped",
            .playing => "Playing",
            .paused => "Paused",
        };
    }
};

pub const Loop = enum {
    none,
    track,
    playlist,

    pub fn mprisName(self: Loop) []const u8 {
        return switch (self) {
            .none => "None",
            .track => "Track",
            .playlist => "Playlist",
        };
    }

    pub fn parse(name: []const u8) ?Loop {
        inline for (.{ Loop.none, Loop.track, Loop.playlist }) |value| {
            if (std.mem.eql(u8, value.mprisName(), name)) return value;
        }
        return null;
    }
};

pub const Action = union(enum) {
    ignore,
    seek: i64,
    advance,
    stop,
};

pub const Playback = struct {
    status: Status = .stopped,
    repeat: Loop = .none,
    volume: f64 = 1.0,
    // Stamp each successful engine open. The engine callback must carry the
    // generation captured at its own completion, not sample a later track.
    generation: u64 = 0,

    pub fn opened(self: *Playback, playing: bool) u64 {
        self.generation +%= 1;
        self.status = if (playing) .playing else .paused;
        return self.generation;
    }

    pub fn paused(self: *Playback) void {
        if (self.status == .playing) self.status = .paused;
    }

    /// Called only once the device has resumed successfully.
    pub fn resumed(self: *Playback) void {
        if (self.status == .paused) self.status = .playing;
    }

    pub fn stopped(self: *Playback) void {
        if (self.status == .stopped) return;
        self.generation +%= 1;
        self.status = .stopped;
    }

    pub fn setVolume(self: *Playback, requested: f64) bool {
        if (!std.math.isFinite(requested)) return false;
        const value = std.math.clamp(requested, 0, 1.5);
        if (value == self.volume) return false;
        self.volume = value;
        return true;
    }

    pub fn ended(self: Playback, event_generation: u64, can_next: bool) Action {
        if (self.status != .playing or event_generation != self.generation) return .ignore;
        if (self.repeat == .track) return .{ .seek = 0 };
        return if (can_next) .advance else .stop;
    }

    /// MPRIS Seek past the end acts as Next, or stops if no next track.
    /// Saturating addition handles even maximal signed offsets.
    pub fn seek(self: Playback, position: i64, length: i64, offset: i64, can_next: bool) Action {
        if (self.status == .stopped) return .ignore;
        const target = @max(0, position) +| offset;
        if (length > 0 and target >= length) return if (can_next) .advance else .stop;
        return .{ .seek = @max(0, target) };
    }

    /// MPRIS SetPosition names the currently playing track. Old IDs may
    /// never seek the replacement track, and out-of-range positions are ignored.
    pub fn setPosition(self: Playback, current: ?queue.TrackId, requested: queue.TrackId, position: i64, length: i64) Action {
        if (self.status == .stopped or current == null or current.? != requested or position < 0 or (length > 0 and position > length)) return .ignore;
        return .{ .seek = position };
    }
};

/// Synchronous step traversal, with at most one pass over the unchanged
/// queue. Only the caller opens a decoder; call next again on a failed open.
/// The current entry is never returned, including while wrapping.
pub const StepCursor = struct {
    start: queue.TrackId,
    last: queue.TrackId,
    remaining: usize,
    forward: bool,
    wrap: bool,

    pub fn init(q: *const queue.Queue, forward: bool, repeat: Loop) ?StepCursor {
        const id = q.current orelse return null;
        return .{ .start = id, .last = id, .remaining = q.entries.items.len, .forward = forward, .wrap = repeat == .playlist };
    }

    pub fn next(self: *StepCursor, q: *const queue.Queue) ?queue.Entry {
        while (self.remaining != 0) {
            self.remaining -= 1;
            const entry = q.neighbor(self.last, self.forward, self.wrap) orelse {
                self.remaining = 0;
                return null;
            };
            if (entry.id == self.start) {
                self.remaining = 0;
                return null;
            }
            self.last = entry.id;
            if (!entry.missing) return entry;
        }
        return null;
    }
};

test "native playback preserves status and retires stale completion" {
    var p: Playback = .{};
    try std.testing.expectEqualStrings("Stopped", p.status.mprisName());
    const first = p.opened(true);
    try std.testing.expect(p.ended(first, true) == .advance);
    p.paused();
    try std.testing.expect(p.ended(first, true) == .ignore);
    p.resumed();
    p.repeat = .track;
    try std.testing.expectEqual(@as(i64, 0), p.ended(first, true).seek);
    const second = p.opened(true);
    try std.testing.expect(p.ended(first, true) == .ignore);
    p.repeat = .none;
    try std.testing.expect(p.ended(second, false) == .stop);
    p.stopped();
    try std.testing.expect(p.ended(second, false) == .ignore);
}

test "native relative seek clamps and overflow does not trap" {
    var p: Playback = .{};
    _ = p.opened(false);
    try std.testing.expectEqual(@as(i64, 0), p.seek(10, 100, -20, true).seek);
    try std.testing.expectEqual(@as(i64, 30), p.seek(20, 100, 10, true).seek);
    try std.testing.expect(p.seek(20, 100, 80, true) == .advance);
    try std.testing.expect(p.seek(20, 100, 80, false) == .stop);
    try std.testing.expect(p.seek(20, 100, std.math.maxInt(i64), true) == .advance);
    try std.testing.expectEqual(@as(i64, 0), p.seek(20, 100, std.math.minInt(i64), true).seek);
    try std.testing.expect(p.setPosition(10, 11, 0, 100) == .ignore);
    try std.testing.expect(p.setPosition(10, 10, 101, 100) == .ignore);
    try std.testing.expectEqual(@as(i64, 100), p.setPosition(10, 10, 100, 100).seek);
    try std.testing.expect(p.setPosition(null, 10, 0, 100) == .ignore);
}

test "native playlist step cursor wraps once and never returns current" {
    var q = queue.Queue{ .allocator = std.testing.allocator };
    defer q.deinit();
    _ = try q.enter("/music/b.mp3");
    _ = try q.reconcile(q.beginListing(), &.{ "/music/a.mp3", "/music/b.mp3", "/music/c.mp3" });
    var normal = StepCursor.init(&q, true, .none).?;
    try std.testing.expectEqualStrings("/music/c.mp3", normal.next(&q).?.path);
    try std.testing.expect(normal.next(&q) == null);
    var wrap = StepCursor.init(&q, true, .playlist).?;
    try std.testing.expectEqualStrings("/music/c.mp3", wrap.next(&q).?.path);
    try std.testing.expectEqualStrings("/music/a.mp3", wrap.next(&q).?.path);
    try std.testing.expect(wrap.next(&q) == null);
    var previous = StepCursor.init(&q, false, .playlist).?;
    try std.testing.expectEqualStrings("/music/a.mp3", previous.next(&q).?.path);
    try std.testing.expectEqualStrings("/music/c.mp3", previous.next(&q).?.path);
    try std.testing.expect(previous.next(&q) == null);
}

test "native MPRIS loop strings and engine volume stay compatible" {
    try std.testing.expectEqual(Loop.none, Loop.parse("None").?);
    try std.testing.expectEqual(Loop.track, Loop.parse("Track").?);
    try std.testing.expectEqualStrings("Playlist", Loop.playlist.mprisName());
    try std.testing.expect(Loop.parse("playlist") == null);
    var p: Playback = .{};
    try std.testing.expect(p.setVolume(10));
    try std.testing.expectEqual(@as(f64, 1.5), p.volume);
    try std.testing.expect(p.setVolume(-1));
    try std.testing.expectEqual(@as(f64, 0), p.volume);
    try std.testing.expect(!p.setVolume(std.math.nan(f64)));
}
