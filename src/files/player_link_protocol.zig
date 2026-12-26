//! Native MPRIS reply model for the Files player link. No bus or process
//! ownership here. Callers publish only a fully decoded reply.
const std = @import("std");
const wire = @import("dbus").wire;
const model = @import("player_link_state.zig");
const exec = @import("../start_menu/exec.zig");

pub const State = model.State;
pub const max_tracks = 16384;
pub const metadata_batch = 256;
const max_fields = 128;
const max_reply_bytes = 8 * 1024 * 1024;

pub const Track = struct {
    path: [1024]u8 = @splat(0),
    id: [128]u8 = @splat(0),

    pub fn file(self: *const Track) []const u8 {
        return std.mem.sliceTo(&self.path, 0);
    }
    pub fn trackId(self: *const Track) []const u8 {
        return std.mem.sliceTo(&self.id, 0);
    }
};

const Metadata = struct {
    track: Track = .{},
    length_us: i64 = 0,
};

fn bounded(reader: wire.Reader) !void {
    if (reader.offset > reader.bytes.len) return error.Truncated;
    if (reader.bytes.len - reader.offset > max_reply_bytes) return error.TooLarge;
}

fn copyText(destination: []u8, value: []const u8) void {
    @memset(destination, 0);
    if (value.len < destination.len) @memcpy(destination[0..value.len], value);
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// Consume a string/variant dictionary. Unknown properties are skipped using
/// the shared wire reader; correctly typed known properties are interpreted.
fn metadata(a: std.mem.Allocator, reader: *wire.Reader) !Metadata {
    var result: Metadata = .{};
    var dict = try reader.array(8);
    var fields: usize = 0;
    while (dict.offset < dict.bytes.len) {
        fields += 1;
        if (fields > max_fields) return error.TooLarge;
        try dict.alignTo(8);
        const key = try dict.string();
        const sig = try dict.variant();
        if (eq(key, "xesam:url") and eq(sig, "s")) {
            const uri = try dict.string();
            @memset(&result.track.path, 0);
            if (uri.len > result.track.path.len * 3 + 32) continue;
            const path = exec.fileUriPath(a, uri) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            defer a.free(path);
            copyText(&result.track.path, path);
        } else if (eq(key, "mpris:trackid") and eq(sig, "o")) {
            copyText(&result.track.id, try dict.objectPath());
        } else if (eq(key, "mpris:length") and eq(sig, "x")) {
            result.length_us = try dict.int(i64);
        } else {
            try dict.skip(sig);
        }
    }
    try dict.done();
    return result;
}

/// Decode the body of Properties.GetAll(Player), signature a{sv}.
/// The caller verifies the reply sender, message kind, and signature first.
pub fn decodeState(a: std.mem.Allocator, body: wire.Reader, stamp_ms: i64) !State {
    try bounded(body);
    var reader = body;
    var dict = try reader.array(8);
    var result: State = .{ .stamp_ms = stamp_ms };
    var fields: usize = 0;
    while (dict.offset < dict.bytes.len) {
        fields += 1;
        if (fields > max_fields) return error.TooLarge;
        try dict.alignTo(8);
        const key = try dict.string();
        const sig = try dict.variant();
        if (eq(key, "PlaybackStatus") and eq(sig, "s")) {
            const value = try dict.string();
            result.status = if (eq(value, "Playing")) .playing else if (eq(value, "Paused")) .paused else .none;
        } else if (eq(key, "LoopStatus") and eq(sig, "s")) {
            const value = try dict.string();
            result.loop = if (eq(value, "Track")) .track else if (eq(value, "Playlist")) .playlist else .none;
        } else if (eq(key, "CanGoNext") and eq(sig, "b")) {
            result.can_next = try dict.boolean();
        } else if (eq(key, "CanGoPrevious") and eq(sig, "b")) {
            result.can_previous = try dict.boolean();
        } else if (eq(key, "Position") and eq(sig, "x")) {
            result.position_us = try dict.int(i64);
        } else if (eq(key, "Metadata") and eq(sig, "a{sv}")) {
            const value = try metadata(a, &dict);
            result.path = value.track.path;
            result.track_id = value.track.id;
            result.length_us = value.length_us;
        } else {
            try dict.skip(sig);
        }
    }
    try dict.done();
    try reader.done();
    return result;
}

/// Decode GetTracksMetadata's aa{sv} body. Return a fully owned queue in
/// source order; non-local or overlong paths and missing IDs are omitted.
pub fn decodePlaylist(a: std.mem.Allocator, body: wire.Reader) ![]Track {
    try bounded(body);
    var reader = body;
    var list = try reader.array(4);
    var tracks: std.ArrayList(Track) = .empty;
    errdefer tracks.deinit(a);
    var count: usize = 0;
    while (list.offset < list.bytes.len) {
        count += 1;
        if (count > max_tracks) return error.TooLarge;
        const value = try metadata(a, &list);
        if (value.track.file().len != 0 and value.track.trackId().len != 0)
            try tracks.append(a, value.track);
    }
    try list.done();
    try reader.done();
    return tracks.toOwnedSlice(a);
}

/// The queue has at most 16,384 entries. Bound each metadata request
/// separately; a long URI must not turn the full queue into one huge reply.
pub const TrackId = struct {
    bytes: [128]u8 = @splat(0),

    pub fn text(self: *const TrackId) []const u8 {
        return std.mem.sliceTo(&self.bytes, 0);
    }
};

pub fn decodeTrackIds(a: std.mem.Allocator, body: wire.Reader) ![]TrackId {
    try bounded(body);
    var reader = body;
    if (!eq(try reader.variant(), "ao")) return error.InvalidMessage;
    var paths = try reader.array(4);
    var ids: std.ArrayList(TrackId) = .empty;
    errdefer ids.deinit(a);
    var count: usize = 0;
    while (paths.offset < paths.bytes.len) {
        count += 1;
        if (count > max_tracks) return error.TooLarge;
        const value = try paths.objectPath();
        if (value.len >= 128) continue; // cannot be represented in the Files UI
        var id: TrackId = .{};
        copyText(&id.bytes, value);
        try ids.append(a, id);
    }
    try paths.done();
    try reader.done();
    return ids.toOwnedSlice(a);
}

pub fn batchRequest(a: std.mem.Allocator, ids: []const TrackId) !wire.Writer {
    if (ids.len > metadata_batch) return error.TooLarge;
    var request: wire.Writer = .{ .allocator = a };
    errdefer request.deinit();
    const array = try request.beginArray(4);
    for (ids) |*id| try request.objectPath(id.text());
    try request.endArray(array);
    return request;
}

// Retain the focused small-array test and helper.
pub fn metadataRequest(a: std.mem.Allocator, body: wire.Reader) !wire.Writer {
    const ids = try decodeTrackIds(a, body);
    defer a.free(ids);
    return batchRequest(a, ids);
}

fn entry(w: *wire.Writer, key: []const u8, sig: []const u8) !void {
    try w.alignTo(8);
    try w.string(key);
    try w.variant(sig);
}

fn trackMetadata(w: *wire.Writer, path_uri: []const u8, track_id: []const u8, length: i64) !void {
    const dict = try w.beginArray(8);
    try entry(w, "xesam:url", "s");
    try w.string(path_uri);
    try entry(w, "mpris:trackid", "o");
    try w.objectPath(track_id);
    try entry(w, "mpris:length", "x");
    try w.int(i64, length);
    try w.endArray(dict);
}

test "Files MPRIS native player state decodes typed metadata" {
    const a = std.testing.allocator;
    var w: wire.Writer = .{ .allocator = a };
    defer w.deinit();
    const dict = try w.beginArray(8);
    try entry(&w, "PlaybackStatus", "s");
    try w.string("Playing");
    try entry(&w, "LoopStatus", "s");
    try w.string("Playlist");
    try entry(&w, "CanGoNext", "b");
    try w.boolean(true);
    try entry(&w, "CanGoPrevious", "b");
    try w.boolean(false);
    try entry(&w, "Position", "x");
    try w.int(i64, 250_000);
    try entry(&w, "Metadata", "a{sv}");
    try trackMetadata(&w, "file:///tmp/music%20sample.ogg", "/track/1", 1_000_000);
    try entry(&w, "Volume", "d");
    try w.double(0.8);
    try w.endArray(dict);
    const state = try decodeState(a, .{ .bytes = w.bytes.items }, 100);
    try std.testing.expect(state.status == .playing);
    try std.testing.expect(state.loop == .playlist and state.can_next and !state.can_previous);
    try std.testing.expectEqualStrings("/tmp/music sample.ogg", state.file());
    try std.testing.expectEqualStrings("/track/1", state.trackId());
    try std.testing.expectEqual(@as(i64, 250_000), state.position_us);
    try std.testing.expectEqual(@as(i64, 1_000_000), state.length_us);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), state.fraction(350), 0.00001);
    try std.testing.expectError(error.Truncated, decodeState(a, .{ .bytes = w.bytes.items[0 .. w.bytes.items.len - 1] }, 100));
}

test "Files MPRIS native playlist retains local order and discards remote paths" {
    const a = std.testing.allocator;
    var w: wire.Writer = .{ .allocator = a };
    defer w.deinit();
    const list = try w.beginArray(4);
    try trackMetadata(&w, "file:///tmp/first.ogg", "/track/1", 10);
    try trackMetadata(&w, "https://example.invalid/remote.ogg", "/track/2", 20);
    try trackMetadata(&w, "file:///tmp/second%20track.ogg", "/track/3", 30);
    try w.endArray(list);
    const result = try decodePlaylist(a, .{ .bytes = w.bytes.items });
    defer a.free(result);
    try std.testing.expectEqual(@as(usize, 2), result.len);
    try std.testing.expectEqualStrings("/tmp/first.ogg", result[0].file());
    try std.testing.expectEqualStrings("/track/3", result[1].trackId());
    try std.testing.expectEqualStrings("/tmp/second track.ogg", result[1].file());
}

test "Files MPRIS native track metadata request preserves object path order" {
    const a = std.testing.allocator;
    var w: wire.Writer = .{ .allocator = a };
    defer w.deinit();
    try w.variant("ao");
    const paths = try w.beginArray(4);
    try w.objectPath("/track/8");
    try w.objectPath("/track/2");
    try w.endArray(paths);
    var request = try metadataRequest(a, .{ .bytes = w.bytes.items });
    defer request.deinit();
    var reader: wire.Reader = .{ .bytes = request.bytes.items };
    var array = try reader.array(4);
    try std.testing.expectEqualStrings("/track/8", try array.objectPath());
    try std.testing.expectEqualStrings("/track/2", try array.objectPath());
    try array.done();
    try reader.done();
}

test "Files accepts the full native queue and bounds each metadata request" {
    const a = std.testing.allocator;
    var w: wire.Writer = .{ .allocator = a };
    defer w.deinit();
    try w.variant("ao");
    const paths = try w.beginArray(4);
    for (0..max_tracks) |i| {
        var buf: [64]u8 = undefined;
        try w.objectPath(try std.fmt.bufPrint(&buf, "/track/{d}", .{i}));
    }
    try w.endArray(paths);
    const ids = try decodeTrackIds(a, .{ .bytes = w.bytes.items });
    defer a.free(ids);
    try std.testing.expectEqual(@as(usize, max_tracks), ids.len);
    try std.testing.expectError(error.TooLarge, batchRequest(a, ids));
    var request = try batchRequest(a, ids[metadata_batch..][0..metadata_batch]);
    defer request.deinit();
    var reader: wire.Reader = .{ .bytes = request.bytes.items };
    var array = try reader.array(4);
    try std.testing.expectEqualStrings("/track/256", try array.objectPath());
}
