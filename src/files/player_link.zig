//! Files' view of rediwm-player: what it is playing, over the GLib thread in
//! player_link.c (which only transports).
const std = @import("std");
const c = @import("c_player_link");

pub const Loop = @import("player_link_state.zig").Loop;
pub const State = @import("player_link_state.zig").State;

pub const Playlist = struct {
    handle: *c.pl_playlist,
    pub fn deinit(self: Playlist) void {
        c.pl_playlist_free(self.handle);
    }
    pub fn count(self: Playlist) usize {
        return c.pl_playlist_count(self.handle);
    }
    pub fn path(self: Playlist, index: usize) []const u8 {
        return std.mem.span(c.pl_playlist_path(self.handle, @intCast(index)));
    }
    /// The entry's MPRIS track ID, for `Link.goTo`.
    pub fn id(self: Playlist, index: usize) [:0]const u8 {
        return std.mem.span(c.pl_playlist_id(self.handle, @intCast(index)));
    }
};

pub const Link = struct {
    handle: *c.pl_link,

    pub fn start() ?Link {
        return .{ .handle = c.pl_start() orelse return null };
    }

    /// Ends the thread without waiting for it; the link is unusable after.
    pub fn stop(self: Link) void {
        c.pl_stop_link(self.handle);
    }

    pub fn wakeFd(self: Link) c_int {
        return c.pl_wake_fd(self.handle);
    }

    pub fn clearWake(self: Link) void {
        c.pl_clear_wake(self.handle);
    }

    /// Updates `state` if it changed since the last call; true if so.
    pub fn take(self: Link, state: *State) bool {
        var raw: c.pl_state = undefined;
        if (c.pl_take(self.handle, &raw) == 0) return false;
        state.* = .{
            .status = switch (raw.status) {
                1 => .playing,
                2 => .paused,
                else => .none,
            },
            .path = @bitCast(raw.path[0..1024].*),
            .track_id = @bitCast(raw.track_id[0..128].*),
            .can_next = raw.can_next != 0,
            .can_previous = raw.can_previous != 0,
            .loop = switch (raw.loop) {
                c.PL_LOOP_TRACK => .track,
                c.PL_LOOP_PLAYLIST => .playlist,
                else => .none,
            },
            .position_us = raw.position_us,
            .length_us = raw.length_us,
            .stamp_ms = raw.stamp_ms,
        };
        return true;
    }

    /// `executable` and `path` must be NUL-terminated.
    pub fn play(self: Link, path: [*:0]const u8, executable: [*:0]const u8, scope: bool) void {
        c.pl_play(self.handle, path, executable, @intFromBool(scope));
    }

    pub fn stopPlayback(self: Link) void {
        c.pl_stop_playback(self.handle);
    }

    pub fn seek(self: Link, offset: i64) void {
        c.pl_seek(self.handle, offset);
    }

    pub fn playlist(self: Link) ?Playlist {
        return .{ .handle = c.pl_get_playlist(self.handle) orelse return null };
    }

    pub fn playPause(self: Link) void {
        c.pl_play_pause(self.handle);
    }

    pub fn next(self: Link) void {
        c.pl_next(self.handle);
    }

    pub fn previous(self: Link) void {
        c.pl_previous(self.handle);
    }

    /// Plays the queue entry with this track ID.
    pub fn goTo(self: Link, track_id: [:0]const u8) void {
        c.pl_go_to(self.handle, track_id.ptr);
    }

    pub fn setLoop(self: Link, loop: Loop) void {
        c.pl_set_loop(self.handle, @intFromEnum(loop));
    }
};
