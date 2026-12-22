//! Native MPRIS provider wire values for rediwm-player. The service
//! registers methods and publishes signals on the shared D-Bus connection;
//! this module only serializes snapshots and parses track identities.
const std = @import("std");
const wire = @import("dbus").wire;
const queue = @import("queue_model.zig");
const playback = @import("playback_policy.zig");

pub const root = "org.mpris.MediaPlayer2";
pub const player = root ++ ".Player";
pub const tracklist = root ++ ".TrackList";
pub const path = "/org/mpris/MediaPlayer2";
pub const service = root ++ ".rediwm";
pub const no_track = path ++ "/TrackList/NoTrack";

pub const Snapshot = struct {
    queue: *const queue.Queue,
    playback: playback.Playback = .{},
    position_us: i64 = 0,
    length_us: i64 = 0,

    fn hasTrack(self: Snapshot) bool {
        return self.queue.current != null and self.playback.status != .stopped;
    }

    fn canStep(self: Snapshot, forward: bool) bool {
        return self.hasTrack() and self.queue.neighbor(self.queue.current.?, forward, self.playback.repeat == .playlist) != null;
    }
};

const Property = struct {
    name: []const u8,
    signature: []const u8,
};
const root_properties = [_]Property{
    .{ .name = "CanQuit", .signature = "b" },
    .{ .name = "CanRaise", .signature = "b" },
    .{ .name = "HasTrackList", .signature = "b" },
    .{ .name = "Identity", .signature = "s" },
    .{ .name = "DesktopEntry", .signature = "s" },
    .{ .name = "SupportedUriSchemes", .signature = "as" },
    .{ .name = "SupportedMimeTypes", .signature = "as" },
};
const player_properties = [_]Property{
    .{ .name = "PlaybackStatus", .signature = "s" },
    .{ .name = "LoopStatus", .signature = "s" },
    .{ .name = "Rate", .signature = "d" },
    .{ .name = "MinimumRate", .signature = "d" },
    .{ .name = "MaximumRate", .signature = "d" },
    .{ .name = "Volume", .signature = "d" },
    .{ .name = "Position", .signature = "x" },
    .{ .name = "Metadata", .signature = "a{sv}" },
    .{ .name = "CanGoNext", .signature = "b" },
    .{ .name = "CanGoPrevious", .signature = "b" },
    .{ .name = "CanPlay", .signature = "b" },
    .{ .name = "CanPause", .signature = "b" },
    .{ .name = "CanSeek", .signature = "b" },
    .{ .name = "CanControl", .signature = "b" },
};
const tracklist_properties = [_]Property{
    .{ .name = "Tracks", .signature = "ao" },
    .{ .name = "CanEditTracks", .signature = "b" },
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn properties(iface: []const u8) ![]const Property {
    if (eq(iface, root)) return &root_properties;
    if (eq(iface, player)) return &player_properties;
    if (eq(iface, tracklist)) return &tracklist_properties;
    return error.UnknownInterface;
}

pub fn propertySignature(iface: []const u8, name: []const u8) ![]const u8 {
    for (try properties(iface)) |property| if (eq(property.name, name)) return property.signature;
    return error.UnknownProperty;
}

fn field(w: *wire.Writer, name: []const u8, signature: []const u8) !void {
    try w.alignTo(8);
    try w.string(name);
    try w.variant(signature);
}

fn trackPath(w: *wire.Writer, entry: ?queue.Entry) !void {
    if (entry) |value| {
        var buf: [64]u8 = undefined;
        try w.objectPath(try value.objectPath(&buf));
    } else try w.objectPath(no_track);
}

pub fn parseTrackId(value: []const u8) ?queue.TrackId {
    if (!std.mem.startsWith(u8, value, queue.track_prefix)) return null;
    const digits = value[queue.track_prefix.len..];
    if (digits.len == 0 or digits[0] == '0') return null;
    for (digits) |byte| if (!std.ascii.isDigit(byte)) return null;
    return std.fmt.parseInt(queue.TrackId, digits, 10) catch null;
}

pub fn fileUri(a: std.mem.Allocator, filename: []const u8) ![]u8 {
    if (!std.fs.path.isAbsolute(filename)) return error.InvalidPath;
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(a);
    try result.appendSlice(a, "file://");
    const hex = "0123456789ABCDEF";
    for (filename) |byte| {
        if (std.ascii.isAlphanumeric(byte) or std.mem.indexOfScalar(u8, "/-._~", byte) != null) {
            try result.append(a, byte);
        } else {
            try result.appendSlice(a, &.{ '%', hex[byte >> 4], hex[byte & 15] });
        }
        if (result.items.len > 64 * 1024) return error.TooLarge;
    }
    return result.toOwnedSlice(a);
}

fn metadata(w: *wire.Writer, snapshot: Snapshot, entry: ?queue.Entry) !void {
    const dict = try w.beginArray(8);
    try field(w, "mpris:trackid", "o");
    try trackPath(w, entry);
    if (entry) |value| {
        if (snapshot.queue.current != null and snapshot.queue.current.? == value.id and snapshot.length_us > 0) {
            try field(w, "mpris:length", "x");
            try w.int(i64, snapshot.length_us);
        }
        const uri = try fileUri(w.allocator, value.path);
        defer w.allocator.free(uri);
        try field(w, "xesam:title", "s");
        const title = value.title();
        // D-Bus text must be UTF-8, while POSIX filenames may contain any
        // non-NUL byte. The encoded local URI is always printable ASCII.
        try w.string(if (std.unicode.utf8ValidateSlice(title)) title else uri);
        try field(w, "xesam:url", "s");
        try w.string(uri);
    }
    try w.endArray(dict);
}

fn stringList(w: *wire.Writer, values: []const []const u8) !void {
    const list = try w.beginArray(4);
    for (values) |value| try w.string(value);
    try w.endArray(list);
}

fn trackPaths(w: *wire.Writer, snapshot: Snapshot) !void {
    const list = try w.beginArray(4);
    for (snapshot.queue.entries.items) |entry| try trackPath(w, entry);
    try w.endArray(list);
}

fn writeValue(w: *wire.Writer, name: []const u8, snapshot: Snapshot) !void {
    if (eq(name, "CanQuit") or eq(name, "HasTrackList") or eq(name, "CanControl")) return w.boolean(true);
    if (eq(name, "CanRaise") or eq(name, "CanEditTracks")) return w.boolean(false);
    if (eq(name, "Identity")) return w.string("Audio Player");
    if (eq(name, "DesktopEntry")) return w.string("rediwm-player");
    if (eq(name, "SupportedUriSchemes")) return stringList(w, &.{"file"});
    if (eq(name, "SupportedMimeTypes")) return stringList(w, &.{ "audio/mpeg", "audio/flac", "audio/x-flac", "audio/wav", "audio/x-wav", "audio/vnd.wave" });
    if (eq(name, "PlaybackStatus")) return w.string(snapshot.playback.status.mprisName());
    if (eq(name, "LoopStatus")) return w.string(snapshot.playback.repeat.mprisName());
    if (eq(name, "Rate") or eq(name, "MinimumRate") or eq(name, "MaximumRate")) return w.double(1);
    if (eq(name, "Volume")) return w.double(snapshot.playback.volume);
    if (eq(name, "Position")) return w.int(i64, if (snapshot.queue.current != null) snapshot.position_us else 0);
    if (eq(name, "Metadata")) return metadata(w, snapshot, snapshot.queue.currentEntry());
    if (eq(name, "CanGoNext")) return w.boolean(snapshot.canStep(true));
    if (eq(name, "CanGoPrevious")) return w.boolean(snapshot.canStep(false));
    if (eq(name, "CanPlay") or eq(name, "CanPause") or eq(name, "CanSeek")) return w.boolean(snapshot.hasTrack());
    if (eq(name, "Tracks")) return trackPaths(w, snapshot);
    return error.UnknownProperty;
}

/// Properties.Get response: one boxed property, signature v.
pub fn get(w: *wire.Writer, iface: []const u8, name: []const u8, snapshot: Snapshot) !void {
    for (try properties(iface)) |property| {
        if (!eq(property.name, name)) continue;
        try w.variant(property.signature);
        return writeValue(w, property.name, snapshot);
    }
    return error.UnknownProperty;
}

/// Properties.GetAll response: signature a{sv}.
pub fn getAll(w: *wire.Writer, iface: []const u8, snapshot: Snapshot) !void {
    const list = try properties(iface);
    const dict = try w.beginArray(8);
    for (list) |property| {
        try field(w, property.name, property.signature);
        try writeValue(w, property.name, snapshot);
    }
    try w.endArray(dict);
}

/// GetTracksMetadata response: aa{sv}; omit unknown IDs, preserve request
/// order, and bound the number of lookups independently of reply size.
pub fn getTracksMetadata(w: *wire.Writer, body: wire.Reader, snapshot: Snapshot) !void {
    var reader = body;
    var ids = try reader.array(4);
    var by_id = std.AutoHashMap(queue.TrackId, queue.Entry).init(w.allocator);
    defer by_id.deinit();
    try by_id.ensureTotalCapacity(@intCast(snapshot.queue.entries.items.len));
    for (snapshot.queue.entries.items) |entry| by_id.putAssumeCapacity(entry.id, entry);
    const list = try w.beginArray(4);
    var count: usize = 0;
    while (ids.offset < ids.bytes.len) {
        count += 1;
        if (count > queue.queue_limit + 1) return error.TooLarge;
        const id = parseTrackId(try ids.objectPath()) orelse continue;
        const entry = by_id.get(id) orelse continue;
        try metadata(w, snapshot, entry);
    }
    try ids.done();
    try reader.done();
    try w.endArray(list);
}

/// TrackListReplaced signal: aoo.
pub fn trackListReplaced(w: *wire.Writer, snapshot: Snapshot) !void {
    try trackPaths(w, snapshot);
    try trackPath(w, snapshot.queue.currentEntry());
}

const TestMetadata = struct {
    track_id: []const u8 = "",
    uri: []const u8 = "",
    length: i64 = 0,
};

fn testMetadata(reader: *wire.Reader) !TestMetadata {
    var dict = try reader.array(8);
    var result: TestMetadata = .{};
    while (dict.offset < dict.bytes.len) {
        try dict.alignTo(8);
        const key = try dict.string();
        const sig = try dict.variant();
        if (eq(key, "mpris:trackid") and eq(sig, "o")) result.track_id = try dict.objectPath() else if (eq(key, "xesam:url") and eq(sig, "s")) result.uri = try dict.string() else if (eq(key, "mpris:length") and eq(sig, "x")) result.length = try dict.int(i64) else try dict.skip(sig);
    }
    try dict.done();
    return result;
}

test "provider GetAll encodes typed player metadata and Unicode URI" {
    const a = std.testing.allocator;
    var q = queue.Queue{ .allocator = a };
    defer q.deinit();
    _ = try q.enter("/music/你好 #?.mp3");
    var p: playback.Playback = .{};
    _ = p.opened(true);
    p.repeat = .playlist;
    var w = wire.Writer{ .allocator = a };
    defer w.deinit();
    try getAll(&w, player, .{ .queue = &q, .playback = p, .position_us = 15, .length_us = 100 });
    var reader = wire.Reader{ .bytes = w.bytes.items };
    var dict = try reader.array(8);
    var count: usize = 0;
    var found_metadata = false;
    while (dict.offset < dict.bytes.len) {
        try dict.alignTo(8);
        const key = try dict.string();
        const sig = try dict.variant();
        count += 1;
        if (eq(key, "Metadata")) {
            try std.testing.expectEqualStrings("a{sv}", sig);
            const entry = try testMetadata(&dict);
            try std.testing.expectEqualStrings(queue.track_prefix ++ "1", entry.track_id);
            try std.testing.expectEqualStrings("file:///music/%E4%BD%A0%E5%A5%BD%20%23%3F.mp3", entry.uri);
            try std.testing.expectEqual(@as(i64, 100), entry.length);
            found_metadata = true;
        } else if (eq(key, "PlaybackStatus")) {
            try std.testing.expectEqualStrings("s", sig);
            try std.testing.expectEqualStrings("Playing", try dict.string());
        } else if (eq(key, "Position")) {
            try std.testing.expectEqualStrings("x", sig);
            try std.testing.expectEqual(@as(i64, 15), try dict.int(i64));
        } else try dict.skip(sig);
    }
    try dict.done();
    try reader.done();
    try std.testing.expect(found_metadata);
    try std.testing.expectEqual(@as(usize, player_properties.len), count);
}

test "provider TrackList metadata preserves request order and ignores retired IDs" {
    const a = std.testing.allocator;
    var q = queue.Queue{ .allocator = a };
    defer q.deinit();
    _ = try q.enter("/music/a.mp3");
    _ = try q.reconcile(q.beginListing(), &.{ "/music/a.mp3", "/music/b.mp3" });
    var request = wire.Writer{ .allocator = a };
    defer request.deinit();
    const ids = try request.beginArray(4);
    try trackPath(&request, q.entries.items[1]);
    try request.objectPath(queue.track_prefix ++ "999");
    try trackPath(&request, q.entries.items[0]);
    try request.endArray(ids);
    var reply = wire.Writer{ .allocator = a };
    defer reply.deinit();
    try getTracksMetadata(&reply, .{ .bytes = request.bytes.items }, .{ .queue = &q, .length_us = 100 });
    var body = wire.Reader{ .bytes = reply.bytes.items };
    var list = try body.array(4);
    try std.testing.expectEqualStrings("file:///music/b.mp3", (try testMetadata(&list)).uri);
    const current = try testMetadata(&list);
    try std.testing.expectEqualStrings("file:///music/a.mp3", current.uri);
    try std.testing.expectEqual(@as(i64, 100), current.length);
    try list.done();
    try body.done();
}

test "provider boxed properties and track IDs preserve MPRIS types" {
    const a = std.testing.allocator;
    var q = queue.Queue{ .allocator = a };
    defer q.deinit();
    var w = wire.Writer{ .allocator = a };
    defer w.deinit();
    try get(&w, root, "Identity", .{ .queue = &q });
    var reader = wire.Reader{ .bytes = w.bytes.items };
    try std.testing.expectEqualStrings("s", try reader.variant());
    try std.testing.expectEqualStrings("Audio Player", try reader.string());
    try reader.done();
    try std.testing.expectError(error.UnknownProperty, get(&w, root, "Position", .{ .queue = &q }));
    try std.testing.expectEqual(@as(?queue.TrackId, 12), parseTrackId(queue.track_prefix ++ "12"));
    try std.testing.expect(parseTrackId(queue.track_prefix ++ "012") == null);
    try std.testing.expect(parseTrackId(no_track) == null);
}
