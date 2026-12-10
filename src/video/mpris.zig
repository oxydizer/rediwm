//! MPRIS property encoding. Snapshots borrow player state for one dispatch.
const std = @import("std");
const dbus = @import("dbus");
const wire = dbus.wire;
pub const path = "/org/mpris/MediaPlayer2";
pub const root = "org.mpris.MediaPlayer2";
pub const player = root ++ ".Player";
pub const properties = "org.freedesktop.DBus.Properties";
const eq = std.mem.eql;

pub const Snapshot = struct {
    loaded: bool = false,
    paused: bool = false,
    ended: bool = false,
    title: []const u8 = "",
    generation: u64 = 0,
    duration_ns: i64 = 0,
    position_ns: i64 = 0,
    volume: f64 = 1,

    pub fn status(self: Snapshot) []const u8 {
        return if (!self.loaded or self.ended) "Stopped" else if (self.paused) "Paused" else "Playing";
    }

    pub fn track(self: Snapshot, buf: []u8) ![]const u8 {
        if (!self.loaded) return "/org/mpris/MediaPlayer2/TrackList/NoTrack";
        return std.fmt.bufPrint(buf, "/org/mpris/MediaPlayer2/Track/t{d}", .{self.generation});
    }
};

pub fn micros(ns: i64) i64 {
    return @divTrunc(@max(0, ns), 1000);
}

const root_keys = [_][]const u8{ "CanQuit", "CanRaise", "HasTrackList", "Identity", "DesktopEntry", "SupportedUriSchemes", "SupportedMimeTypes" };
const player_keys = [_][]const u8{ "PlaybackStatus", "Rate", "MinimumRate", "MaximumRate", "Metadata", "Volume", "Position", "CanGoNext", "CanGoPrevious", "CanPlay", "CanPause", "CanSeek", "CanControl" };

fn stringValue(w: *wire.Writer, value: []const u8) !void {
    try w.variant("s");
    try w.string(value);
}
fn boolValue(w: *wire.Writer, value: bool) !void {
    try w.variant("b");
    try w.boolean(value);
}
fn doubleValue(w: *wire.Writer, value: f64) !void {
    try w.variant("d");
    try w.double(value);
}
fn entry(w: *wire.Writer, key: []const u8) !void {
    try w.alignTo(8);
    try w.string(key);
}
fn metadata(w: *wire.Writer, s: Snapshot) !void {
    try w.variant("a{sv}");
    const array = try w.beginArray(8);
    try entry(w, "mpris:trackid");
    try w.variant("o");
    var buf: [96]u8 = undefined;
    try w.objectPath(try s.track(&buf));
    if (s.loaded) {
        try entry(w, "xesam:title");
        try stringValue(w, if (std.unicode.utf8ValidateSlice(s.title)) s.title else "Video");
        if (s.duration_ns > 0) {
            try entry(w, "mpris:length");
            try w.variant("x");
            try w.int(i64, micros(s.duration_ns));
        }
    }
    try w.endArray(array);
}

pub fn value(w: *wire.Writer, s: Snapshot, iface: []const u8, key: []const u8) !void {
    if (eq(u8, iface, root)) {
        if (eq(u8, key, "Identity")) return stringValue(w, "Videos");
        if (eq(u8, key, "DesktopEntry")) return stringValue(w, "rediwm-video");
        if (eq(u8, key, "CanQuit") or eq(u8, key, "CanRaise") or eq(u8, key, "HasTrackList")) return boolValue(w, false);
        if (eq(u8, key, "SupportedUriSchemes") or eq(u8, key, "SupportedMimeTypes")) {
            try w.variant("as");
            const array = try w.beginArray(4);
            try w.endArray(array);
            return;
        }
    } else if (eq(u8, iface, player)) {
        if (eq(u8, key, "PlaybackStatus")) return stringValue(w, s.status());
        if (eq(u8, key, "Rate") or eq(u8, key, "MinimumRate") or eq(u8, key, "MaximumRate")) return doubleValue(w, 1);
        if (eq(u8, key, "Volume")) return doubleValue(w, s.volume);
        if (eq(u8, key, "Metadata")) return metadata(w, s);
        if (eq(u8, key, "Position")) {
            try w.variant("x");
            try w.int(i64, if (s.loaded) micros(s.position_ns) else 0);
            return;
        }
        if (eq(u8, key, "CanControl")) return boolValue(w, true);
        if (eq(u8, key, "CanGoNext") or eq(u8, key, "CanGoPrevious")) return boolValue(w, false);
        if (eq(u8, key, "CanPlay") or eq(u8, key, "CanPause")) return boolValue(w, s.loaded);
        if (eq(u8, key, "CanSeek")) return boolValue(w, s.loaded and s.duration_ns > 0);
    } else return error.UnknownInterface;
    return error.UnknownProperty;
}

pub fn all(w: *wire.Writer, s: Snapshot, iface: []const u8) !void {
    const keys: []const []const u8 = if (eq(u8, iface, root)) &root_keys else if (eq(u8, iface, player)) &player_keys else return error.UnknownInterface;
    const array = try w.beginArray(8);
    for (keys) |key| {
        try entry(w, key);
        try value(w, s, iface, key);
    }
    try w.endArray(array);
}

test "snapshot status and track identity" {
    var s: Snapshot = .{};
    try std.testing.expectEqualStrings("Stopped", s.status());
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("/org/mpris/MediaPlayer2/TrackList/NoTrack", try s.track(&buf));
    s.loaded = true;
    s.generation = 42;
    try std.testing.expectEqualStrings("Playing", s.status());
    try std.testing.expectEqualStrings("/org/mpris/MediaPlayer2/Track/t42", try s.track(&buf));
    s.paused = true;
    try std.testing.expectEqualStrings("Paused", s.status());
    s.ended = true;
    try std.testing.expectEqualStrings("Stopped", s.status());
    try std.testing.expectEqual(@as(i64, 1234), micros(1234567));
    try std.testing.expectEqual(@as(i64, 0), micros(-1));
}
