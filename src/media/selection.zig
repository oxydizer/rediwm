//! Pure MPRIS transport selection policy. The bus adapter owns names,
//! generations and activity timestamps; no I/O or allocation here.
const std = @import("std");

pub const Action = enum {
    play_pause,
    play,
    pause,
    stop,
    next,
    previous,

    pub fn method(self: Action) []const u8 {
        return switch (self) {
            .play_pause => "PlayPause",
            .play => "Play",
            .pause => "Pause",
            .stop => "Stop",
            .next => "Next",
            .previous => "Previous",
        };
    }
};

/// XF86 media keys are fallback commands, not configurable shortcut IDs.
pub fn hardwareAction(sym: u32) ?Action {
    return switch (sym) {
        0x1008ff14 => .play_pause,
        0x1008ff31 => .pause,
        0x1008ff15 => .stop,
        0x1008ff17 => .next,
        0x1008ff16 => .previous,
        else => null,
    };
}

pub const Playback = enum { unknown, playing, paused, stopped };

pub const Player = struct {
    // Registry-issued token, never reused across owner changes.
    token: u64,
    playback: Playback = .unknown,
    activity: u64 = 0,
    can_control: bool = false,
    can_play: bool = false,
    can_pause: bool = false,
    can_next: bool = false,
    can_previous: bool = false,

    pub fn eligible(self: Player, action: Action) bool {
        if (!self.can_control or self.playback == .unknown) return false;
        return switch (action) {
            .play_pause => if (self.playback == .playing) self.can_pause else self.can_play,
            .play => self.can_play,
            .pause => self.can_pause,
            .stop => true,
            .next => self.can_next,
            .previous => self.can_previous,
        };
    }
};

fn rank(state: Playback) u8 {
    return switch (state) {
        .playing => 3,
        .paused => 2,
        .stopped => 1,
        .unknown => 0,
    };
}

/// Explicit selection wins if eligible. Otherwise prefer playing, then
/// paused, then stopped players; activity and token break ties. The caller
/// must resolve the returned token against the current owner before sending.
pub fn select(players: []const Player, selected: ?u64, action: Action) ?u64 {
    var best: ?Player = null;
    for (players) |p| {
        if (!p.eligible(action)) continue;
        if (selected != null and p.token == selected.?) return p.token;
        if (best) |b| {
            if (rank(p.playback) < rank(b.playback)) continue;
            if (rank(p.playback) == rank(b.playback)) {
                if (p.activity < b.activity) continue;
                if (p.activity == b.activity and p.token >= b.token) continue;
            }
        }
        best = p;
    }
    return if (best) |p| p.token else null;
}

test "playing wins over more recent paused; explicit eligible selection wins" {
    const players = [_]Player{
        .{ .token = 1, .playback = .playing, .activity = 1, .can_control = true, .can_pause = true },
        .{ .token = 2, .playback = .paused, .activity = 2, .can_control = true, .can_play = true },
    };
    try std.testing.expectEqual(@as(?u64, 1), select(&players, null, .play_pause));
    try std.testing.expectEqual(@as(?u64, 2), select(&players, 2, .play_pause));
    try std.testing.expectEqual(@as(?u64, 1), select(&players, 2, .pause));
}

test "capabilities and unknown state fail closed" {
    const players = [_]Player{
        .{ .token = 1, .playback = .playing, .can_next = true },
        .{ .token = 2, .can_control = true, .can_next = true },
        .{ .token = 3, .playback = .paused, .can_control = true, .can_next = true },
    };
    try std.testing.expectEqual(@as(?u64, 3), select(&players, 1, .next));
    try std.testing.expectEqual(@as(?u64, null), select(&players, null, .previous));
    try std.testing.expectEqual(@as(?u64, null), select(&.{}, null, .play_pause));
}

test "activity and deterministic tie breaking; stale selection ignored" {
    const players = [_]Player{
        .{ .token = 3, .playback = .playing, .activity = 5, .can_control = true },
        .{ .token = 2, .playback = .playing, .activity = 5, .can_control = true },
        .{ .token = 1, .playback = .playing, .activity = 4, .can_control = true },
    };
    try std.testing.expectEqual(@as(?u64, 2), select(&players, 99, .stop));
    try std.testing.expectEqualStrings("PlayPause", Action.play_pause.method());
}
