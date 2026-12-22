//! Shared playback state; independent of the D-Bus transport.
const std = @import("std");

/// MPRIS LoopStatus: off, repeat one, repeat all.
/// Keep these values compatible with the legacy transport during migration.
pub const Loop = enum(u2) {
    none = 0,
    track = 1,
    playlist = 2,

    /// The toolbar's order: off, all, one, then off again.
    pub fn following(self: Loop) Loop {
        return switch (self) {
            .none => .playlist,
            .playlist => .track,
            .track => .none,
        };
    }
};

pub const State = struct {
    /// No player, playing or paused.
    status: enum { none, playing, paused } = .none,
    /// The current track's file name.
    path: [1024]u8 = @splat(0),
    /// Its MPRIS track ID.
    track_id: [128]u8 = @splat(0),
    can_next: bool = false,
    can_previous: bool = false,
    loop: Loop = .none,
    position_us: i64 = 0,
    length_us: i64 = 0,
    /// CLOCK_MONOTONIC milliseconds of the position reading (`app_draw.nowMs`'s clock).
    stamp_ms: i64 = 0,

    pub fn file(self: *const State) []const u8 {
        return std.mem.sliceTo(&self.path, 0);
    }

    pub fn trackId(self: *const State) []const u8 {
        return std.mem.sliceTo(&self.track_id, 0);
    }

    pub fn isTrack(self: *const State, path: []const u8) bool {
        return self.status != .none and std.mem.eql(u8, self.file(), path);
    }

    /// Where the track is at `now_ms` (the same clock as `stamp_ms`), as a
    /// fraction of its length; 0 when the length is unknown.
    pub fn fraction(self: *const State, now_ms: i64) f64 {
        if (self.length_us <= 0) return 0;
        var position: f64 = @floatFromInt(self.position_us);
        if (self.status == .playing) position += @as(f64, @floatFromInt(@max(0, now_ms - self.stamp_ms))) * 1000;
        return std.math.clamp(position / @as(f64, @floatFromInt(self.length_us)), 0, 1);
    }
};

