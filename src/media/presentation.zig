//! Small owned projection of an MPRIS player for popup presentation.
//! Never retain pointers into Registry: they become invalid on owner churn.
const std = @import("std");
const registry = @import("registry.zig");
const selection = @import("selection.zig");
const snapshot = @import("snapshot.zig");

pub const Player = struct {
    token: u64,
    bus_name: snapshot.Text(255) = .{},
    identity: snapshot.Text(512) = .{},
    title: snapshot.Text(512) = .{},
    artist: snapshot.Text(512) = .{},
    album: snapshot.Text(512) = .{},
    track_id: snapshot.Text(1024) = .{},
    artwork_uri: snapshot.Text(2048) = .{},
    duration_us: ?i64 = null,
    position_us: ?i64 = null,
    position_sample_ms: ?i64 = null,
    rate: ?f64 = null,
    playback: selection.Playback = .unknown,
    can_control: bool = false,
    can_play: bool = false,
    can_pause: bool = false,
    can_next: bool = false,
    can_previous: bool = false,
    can_seek: bool = false,

    pub fn fromEntry(entry: *const registry.Entry) Player {
        return .{
            .token = entry.state.token,
            .bus_name = copyText(255, entry.busName()),
            .identity = entry.identity,
            .title = entry.snapshot.metadata.title,
            .artist = entry.snapshot.metadata.artist,
            .album = entry.snapshot.metadata.album,
            .track_id = entry.snapshot.metadata.track_id,
            .artwork_uri = entry.snapshot.metadata.artwork_uri,
            .duration_us = entry.snapshot.metadata.duration_us,
            .position_us = entry.snapshot.position_us,
            .position_sample_ms = entry.position_sample_ms,
            .rate = entry.snapshot.rate,
            .playback = entry.state.playback,
            .can_control = entry.state.can_control,
            .can_play = entry.state.can_play,
            .can_pause = entry.state.can_pause,
            .can_next = entry.state.can_next,
            .can_previous = entry.state.can_previous,
            .can_seek = entry.snapshot.can_seek,
        };
    }

    /// Estimate only from an accepted sample and a known playback rate.
    /// Clamp before converting to integer, including extreme remote rates.
    pub fn estimatedPosition(self: *const Player, now_ms: i64) ?i64 {
        const position = self.position_us orelse return null;
        const duration = self.duration_us orelse std.math.maxInt(i64);
        if (duration <= 0) return null;
        const base = std.math.clamp(position, 0, duration);
        if (self.playback != .playing) return base;
        const sampled = self.position_sample_ms orelse return base;
        const rate = self.rate orelse return base;
        if (!std.math.isFinite(rate) or rate == 0 or now_ms <= sampled) return base;
        const elapsed: f64 = @floatFromInt(@as(i128, now_ms) - @as(i128, sampled));
        const value = @as(f64, @floatFromInt(base)) + elapsed * 1000 * rate;
        if (value <= 0) return 0;
        if (value >= @as(f64, @floatFromInt(duration))) return duration;
        return @intFromFloat(value);
    }

    /// Progress is presentation evidence, independent of seek capability.
    pub fn advancing(self: *const Player, now_ms: i64) bool {
        if (self.playback != .playing or self.position_sample_ms == null) return false;
        const rate = self.rate orelse return false;
        if (!std.math.isFinite(rate)) return false;
        const position = self.estimatedPosition(now_ms) orelse return false;
        return (rate > 0 and position < (self.duration_us orelse std.math.maxInt(i64))) or
            (rate < 0 and position > 0);
    }

    pub fn progress(self: *const Player, now_ms: i64) ?f32 {
        const duration = self.duration_us orelse return null;
        if (duration <= 0) return null;
        const position = self.estimatedPosition(now_ms) orelse return null;
        return @floatCast(@as(f64, @floatFromInt(position)) / @as(f64, @floatFromInt(duration)));
    }

    pub fn eligible(self: *const Player, action: selection.Action) bool {
        const player: selection.Player = .{
            .token = self.token,
            .playback = self.playback,
            .can_control = self.can_control,
            .can_play = self.can_play,
            .can_pause = self.can_pause,
            .can_next = self.can_next,
            .can_previous = self.can_previous,
        };
        return player.eligible(action);
    }

    /// Only the track captured for this presentation can authorize a seek.
    pub fn canSetPosition(self: *const Player) bool {
        return self.can_control and self.can_seek and self.playback != .unknown and
            self.track_id.len != 0 and
            !std.mem.eql(u8, self.track_id.slice(), "/org/mpris/MediaPlayer2/TrackList/NoTrack");
    }
};

/// Capture the authorization at gesture start, never at release.
pub const SeekTarget = struct {
    token: u64,
    track: snapshot.Text(1024),
    duration_us: i64,

    pub fn capture(player: *const Player) ?SeekTarget {
        if (!player.canSetPosition()) return null;
        const duration = player.duration_us orelse return null;
        if (duration <= 0) return null;
        return .{ .token = player.token, .track = player.track_id, .duration_us = duration };
    }

    pub fn position(self: *const SeekTarget, player: *const Player, fraction: f32) ?i64 {
        if (!player.canSetPosition() or player.token != self.token or
            player.duration_us != self.duration_us or
            !std.mem.eql(u8, self.track.slice(), player.track_id.slice()) or
            !std.math.isFinite(fraction)) return null;
        const scaled = @as(f64, @floatFromInt(self.duration_us)) * @as(f64, std.math.clamp(fraction, 0, 1));
        if (scaled >= @as(f64, @floatFromInt(self.duration_us))) return self.duration_us;
        return @intFromFloat(scaled);
    }
};

pub const View = struct {
    player: ?Player = null,

    /// The pointer is borrowed only for this call. The result owns its data.
    pub fn refresh(self: *View, source: ?*const registry.Registry, token: ?u64) void {
        self.player = null;
        const live = source orelse return;
        const target = token orelse return;
        for (live.entries[0..live.count]) |*entry| {
            if (entry.state.token != target) continue;
            self.player = Player.fromEntry(entry);
            return;
        }
    }

    /// Present explicit selection when it is still valid; otherwise use the
    /// highest-ranked playable session. Called only on registry notifications.
    pub fn refreshBest(self: *View, source: ?*const registry.Registry) void {
        self.player = null;
        const live = source orelse return;
        if (live.selected) |selected| {
            for (live.entries[0..live.count]) |*entry| {
                if (entry.state.token != selected or !presentable(entry)) continue;
                self.player = Player.fromEntry(entry);
                return;
            }
        }
        var best: ?*const registry.Entry = null;
        for (live.entries[0..live.count]) |*entry| {
            if (!presentable(entry)) continue;
            if (best) |current| {
                const candidate_rank = rank(entry.state.playback);
                const current_rank = rank(current.state.playback);
                if (candidate_rank < current_rank or
                    (candidate_rank == current_rank and entry.state.activity <= current.state.activity)) continue;
            }
            best = entry;
        }
        if (best) |entry| self.player = Player.fromEntry(entry);
    }
};

fn presentable(entry: *const registry.Entry) bool {
    return entry.state.can_control and entry.state.playback != .unknown;
}

fn rank(playback: selection.Playback) u8 {
    return switch (playback) {
        .playing => 3,
        .paused => 2,
        .stopped => 1,
        .unknown => 0,
    };
}

fn copyText(comptime capacity: usize, value: []const u8) snapshot.Text(capacity) {
    var result: snapshot.Text(capacity) = .{};
    _ = result.set(value);
    return result;
}

test "visible view retains owned metadata across replacement" {
    var live: registry.Registry = .{};
    const token = (try live.observe("org.mpris.MediaPlayer2.sample", ":1.31")).?;
    const entry = live.find(token).?;
    try std.testing.expect(entry.identity.set("First player"));
    try std.testing.expect(entry.snapshot.metadata.title.set("Old track"));
    var view: View = .{};
    view.refresh(&live, token);
    try std.testing.expectEqualStrings("Old track", view.player.?.title.slice());

    try std.testing.expect(entry.snapshot.metadata.title.set("New track"));
    try std.testing.expectEqualStrings("Old track", view.player.?.title.slice());

    const replacement = (try live.observe("org.mpris.MediaPlayer2.sample", ":1.32")).?;
    try std.testing.expect(replacement != token);
    view.refresh(&live, token);
    try std.testing.expect(view.player == null);
    view.refresh(&live, replacement);
    try std.testing.expectEqual(replacement, view.player.?.token);
}

test "missing capabilities and stale tracks cannot authorize controls" {
    var live: registry.Registry = .{};
    const token = (try live.observe("org.mpris.MediaPlayer2.sample", ":1.31")).?;
    const entry = live.find(token).?;
    entry.state.playback = .playing;
    entry.state.can_control = true;
    entry.state.can_pause = true;
    entry.snapshot.can_seek = true;
    var view: View = .{};
    view.refresh(&live, token);
    try std.testing.expect(view.player.?.eligible(.pause));
    try std.testing.expect(!view.player.?.eligible(.next));
    try std.testing.expect(!view.player.?.canSetPosition());

    try std.testing.expect(entry.snapshot.metadata.track_id.set("/org/mpris/MediaPlayer2/TrackList/NoTrack"));
    view.refresh(&live, token);
    try std.testing.expect(!view.player.?.canSetPosition());

    try std.testing.expect(entry.snapshot.metadata.track_id.set("/org/mpris/MediaPlayer2/Track/42"));
    view.refresh(&live, token);
    try std.testing.expect(view.player.?.canSetPosition());
    view.refresh(null, token);
    try std.testing.expect(view.player == null);
}

test "preferred view follows selection, activity, removal and disconnect" {
    var live: registry.Registry = .{};
    const playing = (try live.observe("org.mpris.MediaPlayer2.a", ":1.21")).?;
    const paused = (try live.observe("org.mpris.MediaPlayer2.b", ":1.22")).?;
    const first = live.find(playing).?;
    first.state.playback = .playing;
    first.state.can_control = true;
    first.state.activity = 4;
    const second = live.find(paused).?;
    second.state.playback = .paused;
    second.state.can_control = true;
    second.state.activity = 10;

    var view: View = .{};
    view.refreshBest(&live);
    try std.testing.expectEqual(playing, view.player.?.token);

    live.selected = paused;
    view.refreshBest(&live);
    try std.testing.expectEqual(paused, view.player.?.token);

    _ = try live.observe("org.mpris.MediaPlayer2.b", "");
    view.refreshBest(&live);
    try std.testing.expectEqual(playing, view.player.?.token);

    live.clear();
    view.refreshBest(&live);
    try std.testing.expect(view.player == null);
    view.refreshBest(null);
    try std.testing.expect(view.player == null);
}

test "replacement owner invalidates presented selection while same-owner refresh retains token" {
    var live: registry.Registry = .{};
    const old = (try live.observe("org.mpris.MediaPlayer2.test", ":1.41")).?;
    const original = live.find(old).?;
    original.state.playback = .playing;
    original.state.can_control = true;
    try std.testing.expect(original.snapshot.metadata.title.set("Original"));

    var view: View = .{};
    view.refreshBest(&live);
    try std.testing.expectEqual(old, view.player.?.token);
    const same = (try live.observe("org.mpris.MediaPlayer2.test", ":1.41")).?;
    try std.testing.expectEqual(old, same);
    try std.testing.expect(live.find(old).?.snapshot.metadata.title.set("Updated"));
    view.refreshBest(&live);
    try std.testing.expectEqual(old, view.player.?.token);
    try std.testing.expectEqualStrings("Updated", view.player.?.title.slice());

    const replacement = (try live.observe("org.mpris.MediaPlayer2.test", ":1.42")).?;
    try std.testing.expect(replacement != old);
    view.refreshBest(&live);
    try std.testing.expect(view.player == null);
    const next = live.find(replacement).?;
    next.state.playback = .playing;
    next.state.can_control = true;
    try std.testing.expect(next.snapshot.metadata.title.set("Replacement"));
    view.refreshBest(&live);
    try std.testing.expectEqual(replacement, view.player.?.token);
    try std.testing.expectEqualStrings("Replacement", view.player.?.title.slice());
    try std.testing.expect(live.find(old) == null);
}

test "seek gesture rejects replacement owner, track and duration" {
    var player: Player = .{ .token = 1, .can_control = true, .can_seek = true, .playback = .playing, .duration_us = 1000 };
    try std.testing.expect(player.track_id.set("/track/one"));
    const target = SeekTarget.capture(&player).?;
    try std.testing.expectEqual(@as(?i64, 500), target.position(&player, 0.5));
    player.token = 2;
    try std.testing.expect(target.position(&player, 0.5) == null);
    player.token = 1;
    try std.testing.expect(player.track_id.set("/track/two"));
    try std.testing.expect(target.position(&player, 0.5) == null);
    try std.testing.expect(player.track_id.set("/track/one"));
    player.duration_us = 2000;
    try std.testing.expect(target.position(&player, 0.5) == null);
}

test "position estimate respects sample time rate pause and bounds" {
    var player: Player = .{
        .token = 1,
        .position_us = 2_000_000,
        .position_sample_ms = 1000,
        .duration_us = 10_000_000,
        .rate = 1.5,
        .playback = .playing,
    };
    try std.testing.expectEqual(@as(?i64, 3_500_000), player.estimatedPosition(2000));
    try std.testing.expectEqual(@as(?i64, 2_000_000), player.estimatedPosition(900));
    try std.testing.expectEqual(@as(?i64, 10_000_000), player.estimatedPosition(100000));
    player.rate = -2;
    try std.testing.expectEqual(@as(?i64, 0), player.estimatedPosition(3000));
    player.playback = .paused;
    try std.testing.expectEqual(@as(?i64, 2_000_000), player.estimatedPosition(3000));
    player.playback = .playing;
    player.position_sample_ms = null;
    try std.testing.expectEqual(@as(?i64, 2_000_000), player.estimatedPosition(3000));
    player.position_us = null;
    try std.testing.expectEqual(@as(?i64, null), player.estimatedPosition(3000));
}

/// Format nonnegative microseconds without allocation. Unknown or invalid
/// values are distinct from a confirmed zero position.
pub fn formatTime(buffer: []u8, value: ?i64) ![]const u8 {
    const us = value orelse return "—";
    if (us < 0) return "—";
    const seconds = @divTrunc(us, 1_000_000);
    const minutes = @divTrunc(seconds, 60);
    const remainder: u8 = @intCast(@mod(seconds, 60));
    const suffix: []const u8 = if (remainder < 10) "0" else "";
    if (minutes >= 60) {
        const minute_part: u8 = @intCast(@mod(minutes, 60));
        return std.fmt.bufPrint(buffer, "{d}:{s}{d}:{s}{d}", .{
            @divTrunc(minutes, 60),
            if (minute_part < 10) @as([]const u8, "0") else "",
            minute_part,
            suffix,
            remainder,
        });
    }
    return std.fmt.bufPrint(buffer, "{d}:{s}{d}", .{ minutes, suffix, remainder });
}

test "time formatting distinguishes unknown zero and long durations" {
    var buffer: [32]u8 = undefined;
    try std.testing.expectEqualStrings("—", try formatTime(&buffer, null));
    try std.testing.expectEqualStrings("—", try formatTime(&buffer, -1));
    try std.testing.expectEqualStrings("0:00", try formatTime(&buffer, 0));
    try std.testing.expectEqualStrings("1:05", try formatTime(&buffer, 65_999_999));
    try std.testing.expectEqualStrings("1:01:01", try formatTime(&buffer, 3_661_000_000));
    try std.testing.expectEqualStrings("2562047788:00:54", try formatTime(&buffer, std.math.maxInt(i64)));
}

test "progress remains available without seek authorization" {
    var player: Player = .{ .token = 1, .duration_us = 10_000_000, .position_us = 2_500_000 };
    try std.testing.expectEqual(@as(?f32, 0.25), player.progress(0));
    try std.testing.expect(SeekTarget.capture(&player) == null);
    player.position_us = null;
    try std.testing.expect(player.progress(0) == null);
    player.position_us = 20_000_000;
    try std.testing.expectEqual(@as(?f32, 1), player.progress(0));
    player.duration_us = 0;
    try std.testing.expect(player.progress(0) == null);
    player.duration_us = null;
    try std.testing.expect(player.progress(0) == null);
}

test "refresh eligibility follows playback and sample replacement" {
    var player: Player = .{
        .token = 1,
        .position_us = 2_000_000,
        .position_sample_ms = 1000,
        .duration_us = 10_000_000,
        .rate = 1,
        .playback = .playing,
    };
    try std.testing.expect(player.advancing(2000));
    try std.testing.expect(!player.advancing(9000));
    player.playback = .paused;
    try std.testing.expect(!player.advancing(2000));
    player.playback = .playing;
    player.position_us = 5_000_000;
    player.position_sample_ms = 3000;
    try std.testing.expectEqual(@as(?i64, 6_000_000), player.estimatedPosition(4000));
    player.rate = std.math.nan(f64);
    try std.testing.expect(!player.advancing(4000));
    player.rate = std.math.inf(f64);
    try std.testing.expect(!player.advancing(4000));
    player.rate = 0;
    try std.testing.expect(!player.advancing(4000));
    player.rate = -1;
    try std.testing.expect(player.advancing(4000));
    try std.testing.expect(!player.advancing(8000));
    player.position_sample_ms = null;
    try std.testing.expect(!player.advancing(4000));
}

test "seek authorization rejects revoked capability and nonfinite input" {
    var player: Player = .{ .token = 1, .can_control = true, .can_seek = true, .playback = .playing, .duration_us = 1000 };
    try std.testing.expect(player.track_id.set("/track/one"));
    const target = SeekTarget.capture(&player).?;
    try std.testing.expect(target.position(&player, std.math.nan(f32)) == null);
    try std.testing.expect(target.position(&player, std.math.inf(f32)) == null);
    player.can_seek = false;
    try std.testing.expect(target.position(&player, 0.5) == null);
    player.can_seek = true;
    player.can_control = false;
    try std.testing.expect(target.position(&player, 0.5) == null);
}
