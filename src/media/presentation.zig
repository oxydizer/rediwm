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
            .playback = entry.state.playback,
            .can_control = entry.state.can_control,
            .can_play = entry.state.can_play,
            .can_pause = entry.state.can_pause,
            .can_next = entry.state.can_next,
            .can_previous = entry.state.can_previous,
            .can_seek = entry.snapshot.can_seek,
        };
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
};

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
