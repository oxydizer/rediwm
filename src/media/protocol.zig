//! MPRIS signal and PropertiesChanged decoding. This layer is deliberately
//! independent of the event loop; the D-Bus adapter owns subscriptions and
//! schedules GetAll when a property is invalidated.
const std = @import("std");
const wire = @import("dbus").wire;
const selection = @import("selection.zig");

const snapshots = @import("snapshot.zig");

pub const Player = selection.Player;
pub const OwnerChange = struct {
    name: []const u8,
    old_owner: []const u8,
    new_owner: []const u8,
};

pub const PropertyUpdate = struct {
    player: Player,
    snapshot: snapshots.Snapshot = .{},
    needs_refresh: bool = false,
    observed: bool = false,
    position_observed: bool = false,
};

/// Decode org.freedesktop.DBus.NameOwnerChanged (sss).
pub fn nameOwnerChanged(message: wire.Message) !OwnerChange {
    if (message.kind != .signal or
        !std.mem.eql(u8, message.headers.interface orelse "", "org.freedesktop.DBus") or
        !std.mem.eql(u8, message.headers.member orelse "", "NameOwnerChanged") or
        !std.mem.eql(u8, message.headers.signature, "sss")) return error.UnexpectedMessage;
    var body = message.body;
    const result = OwnerChange{
        .name = try body.string(),
        .old_owner = try body.string(),
        .new_owner = try body.string(),
    };
    try body.done();
    return result;
}

/// Decode org.freedesktop.DBus.Properties.PropertiesChanged (sa{sv}as).
/// Unknown properties are skipped according to their variant signature.
/// Invalidated known properties are reported so the caller can issue GetAll.
pub fn propertiesChanged(message: wire.Message, current: Player) !PropertyUpdate {
    return propertiesChangedSnapshot(message, current, .{});
}

pub fn propertiesChangedSnapshot(message: wire.Message, current: Player, snapshot: snapshots.Snapshot) !PropertyUpdate {
    if (message.kind != .signal or
        !std.mem.eql(u8, message.headers.interface orelse "", "org.freedesktop.DBus.Properties") or
        !std.mem.eql(u8, message.headers.member orelse "", "PropertiesChanged") or
        !std.mem.eql(u8, message.headers.signature, "sa{sv}as")) return error.UnexpectedMessage;

    var body = message.body;
    const iface = try body.string();
    if (!std.mem.eql(u8, iface, "org.mpris.MediaPlayer2.Player")) return error.UnexpectedInterface;

    var decoded = try decodeProperties(&body, current, snapshot);
    const next = &decoded.player;

    var invalidated = try body.array(4);
    var needs_refresh = decoded.needs_refresh;
    while (invalidated.offset < invalidated.bytes.len) {
        const key = try invalidated.string();
        if (std.mem.eql(u8, key, "PlaybackStatus")) next.playback = .unknown else if (std.mem.eql(u8, key, "CanControl")) next.can_control = false else if (std.mem.eql(u8, key, "CanPlay")) next.can_play = false else if (std.mem.eql(u8, key, "CanPause")) next.can_pause = false else if (std.mem.eql(u8, key, "CanGoNext")) next.can_next = false else if (std.mem.eql(u8, key, "CanGoPrevious")) next.can_previous = false else if (std.mem.eql(u8, key, "Metadata")) {
            decoded.snapshot.metadata = .{};
            decoded.snapshot.position_us = null;
        } else if (std.mem.eql(u8, key, "Position")) decoded.snapshot.position_us = null else if (std.mem.eql(u8, key, "Rate")) decoded.snapshot.rate = null else if (std.mem.eql(u8, key, "CanSeek")) decoded.snapshot.can_seek = false else continue;
        needs_refresh = true;
    }
    try invalidated.done();
    try body.done();
    decoded.needs_refresh = needs_refresh;
    decoded.observed = decoded.observed or needs_refresh;
    return decoded;
}

/// A complete snapshot starts from defaults: omitted capabilities are false.
pub fn getAll(message: wire.Message, token: u64) !Player {
    return (try getAllSnapshot(message, token)).player;
}

pub fn getAllSnapshot(message: wire.Message, token: u64) !PropertyUpdate {
    if (message.kind != .method_return or !std.mem.eql(u8, message.headers.signature, "a{sv}")) return error.UnexpectedMessage;
    var body = message.body;
    const next = try decodeProperties(&body, .{ .token = token }, .{});
    try body.done();
    return next;
}

fn decodeProperties(body: *wire.Reader, current: Player, snapshot: snapshots.Snapshot) !PropertyUpdate {
    var decoded: PropertyUpdate = .{ .player = current, .snapshot = snapshot };
    var position_observed = false;
    var metadata_observed = false;
    const next = &decoded.player;
    var values = try body.array(8);
    while (values.offset < values.bytes.len) {
        try values.alignTo(8);
        const key = try values.string();
        const sig = try values.variant();
        if (std.mem.eql(u8, key, "PlaybackStatus")) {
            decoded.observed = true;
            if (!std.mem.eql(u8, sig, "s")) return error.InvalidProperty;
            const status = try values.string();
            next.playback = if (std.mem.eql(u8, status, "Playing")) .playing else if (std.mem.eql(u8, status, "Paused")) .paused else if (std.mem.eql(u8, status, "Stopped")) .stopped else .unknown;
        } else if (std.mem.eql(u8, key, "CanControl") or
            std.mem.eql(u8, key, "CanPlay") or
            std.mem.eql(u8, key, "CanPause") or
            std.mem.eql(u8, key, "CanGoNext") or
            std.mem.eql(u8, key, "CanGoPrevious")) {
            decoded.observed = true;
            if (!std.mem.eql(u8, sig, "b")) return error.InvalidProperty;
            const value = try values.boolean();
            if (std.mem.eql(u8, key, "CanControl")) next.can_control = value else if (std.mem.eql(u8, key, "CanPlay")) next.can_play = value else if (std.mem.eql(u8, key, "CanPause")) next.can_pause = value else if (std.mem.eql(u8, key, "CanGoNext")) next.can_next = value else next.can_previous = value;
        } else if (std.mem.eql(u8, key, "Metadata")) {
            decoded.observed = true;
            metadata_observed = true;
            if (!std.mem.eql(u8, sig, "a{sv}")) return error.InvalidProperty;
            decoded.snapshot.metadata = try decodeMetadata(&values);
        } else if (std.mem.eql(u8, key, "Position")) {
            decoded.observed = true;
            position_observed = true;
            decoded.position_observed = true;
            if (!std.mem.eql(u8, sig, "x")) return error.InvalidProperty;
            const position = try values.int(i64);
            decoded.snapshot.position_us = if (position >= 0) position else null;
        } else if (std.mem.eql(u8, key, "Rate")) {
            decoded.observed = true;
            if (!std.mem.eql(u8, sig, "d")) return error.InvalidProperty;
            const rate = try values.double();
            decoded.snapshot.rate = if (std.math.isFinite(rate) and rate != 0) rate else null;
        } else if (std.mem.eql(u8, key, "CanSeek")) {
            decoded.observed = true;
            if (!std.mem.eql(u8, sig, "b")) return error.InvalidProperty;
            decoded.snapshot.can_seek = try values.boolean();
        } else {
            try values.skip(sig);
        }
    }
    try values.done();
    if (!position_observed and metadata_observed and
        (decoded.snapshot.metadata.track_id.len == 0 or !std.meta.eql(snapshot.metadata.track_id, decoded.snapshot.metadata.track_id))) {
        decoded.snapshot.position_us = null;
        decoded.needs_refresh = true;
    }
    return decoded;
}

fn decodeMetadata(body: *wire.Reader) !snapshots.Metadata {
    var metadata: snapshots.Metadata = .{};
    var values = try body.array(8);
    while (values.offset < values.bytes.len) {
        try values.alignTo(8);
        const key = try values.string();
        const sig = try values.variant();
        if (std.mem.eql(u8, key, "mpris:trackid") and std.mem.eql(u8, sig, "o")) {
            _ = metadata.track_id.set(try values.objectPath());
        } else if (std.mem.eql(u8, key, "mpris:length") and std.mem.eql(u8, sig, "x")) {
            const duration = try values.int(i64);
            metadata.duration_us = if (duration >= 0) duration else null;
        } else if (std.mem.eql(u8, sig, "s") and std.mem.eql(u8, key, "xesam:title")) {
            _ = metadata.title.set(try values.string());
        } else if (std.mem.eql(u8, sig, "s") and std.mem.eql(u8, key, "xesam:album")) {
            _ = metadata.album.set(try values.string());
        } else if (std.mem.eql(u8, sig, "s") and std.mem.eql(u8, key, "mpris:artUrl")) {
            _ = metadata.artwork_uri.set(try values.string());
        } else if (std.mem.eql(u8, key, "xesam:artist") and std.mem.eql(u8, sig, "as")) {
            var artists = try values.array(4);
            var display: [512]u8 = undefined;
            var len: usize = 0;
            var overflow = false;
            while (artists.offset < artists.bytes.len) {
                const artist = try artists.string();
                if (artist.len == 0 or overflow) continue;
                const separator: []const u8 = if (len == 0) "" else ", ";
                if (separator.len + artist.len > display.len - len) {
                    overflow = true;
                    continue;
                }
                @memcpy(display[len..][0..separator.len], separator);
                len += separator.len;
                @memcpy(display[len..][0..artist.len], artist);
                len += artist.len;
            }
            try artists.done();
            _ = metadata.artist.set(if (overflow) "" else display[0..len]);
        } else {
            try values.skip(sig);
        }
    }
    try values.done();
    return metadata;
}

test "NameOwnerChanged validates envelope and decodes all three names" {
    const allocator = std.testing.allocator;
    var body: wire.Writer = .{ .allocator = allocator };
    defer body.deinit();
    try body.string("org.mpris.MediaPlayer2.demo");
    try body.string(":1.2");
    try body.string(":1.3");
    var encoded = try wire.encode(allocator, .signal, 0, 1, .{
        .path = "/org/freedesktop/DBus",
        .interface = "org.freedesktop.DBus",
        .member = "NameOwnerChanged",
        .signature = "sss",
    }, &body);
    defer encoded.deinit();
    const change = try nameOwnerChanged(try wire.decode(encoded.bytes.items));
    try std.testing.expectEqualStrings("org.mpris.MediaPlayer2.demo", change.name);
    try std.testing.expectEqualStrings(":1.2", change.old_owner);
    try std.testing.expectEqualStrings(":1.3", change.new_owner);
}

test "PropertiesChanged updates playback and capabilities and requests refresh for invalidation" {
    const allocator = std.testing.allocator;
    var body: wire.Writer = .{ .allocator = allocator };
    defer body.deinit();
    try body.string("org.mpris.MediaPlayer2.Player");

    const props = try body.beginArray(8);
    try body.alignTo(8);
    try body.string("PlaybackStatus");
    try body.variant("s");
    try body.string("Playing");
    try body.alignTo(8);
    try body.string("CanControl");
    try body.variant("b");
    try body.boolean(true);
    try body.alignTo(8);
    try body.string("CanGoNext");
    try body.variant("b");
    try body.boolean(true);
    try body.endArray(props);

    const invalidated = try body.beginArray(4);
    try body.string("CanPause");
    try body.endArray(invalidated);

    var encoded = try wire.encode(allocator, .signal, 0, 2, .{
        .path = "/org/mpris/MediaPlayer2",
        .interface = "org.freedesktop.DBus.Properties",
        .member = "PropertiesChanged",
        .signature = "sa{sv}as",
    }, &body);
    defer encoded.deinit();
    const initial: Player = .{ .token = 9, .can_pause = true };
    const update = try propertiesChanged(try wire.decode(encoded.bytes.items), initial);
    try std.testing.expectEqual(selection.Playback.playing, update.player.playback);
    try std.testing.expect(update.player.can_control);
    try std.testing.expect(update.player.can_next);
    try std.testing.expect(update.needs_refresh);
    try std.testing.expect(!update.player.can_pause);
    try std.testing.expectEqual(@as(u64, 9), update.player.token);
}

test "PropertiesChanged rejects wrong property types and unexpected interfaces" {
    const allocator = std.testing.allocator;
    var body: wire.Writer = .{ .allocator = allocator };
    defer body.deinit();
    try body.string("org.mpris.MediaPlayer2.Player");
    const props = try body.beginArray(8);
    try body.alignTo(8);
    try body.string("CanPlay");
    try body.variant("s");
    try body.string("not a boolean");
    try body.endArray(props);
    const invalidated = try body.beginArray(4);
    try body.endArray(invalidated);
    var encoded = try wire.encode(allocator, .signal, 0, 3, .{
        .path = "/org/mpris/MediaPlayer2",
        .interface = "org.freedesktop.DBus.Properties",
        .member = "PropertiesChanged",
        .signature = "sa{sv}as",
    }, &body);
    defer encoded.deinit();
    try std.testing.expectError(error.InvalidProperty, propertiesChanged(try wire.decode(encoded.bytes.items), .{ .token = 1 }));
}

test "GetAll decodes a complete snapshot with fail-closed defaults" {
    const allocator = std.testing.allocator;
    var body: wire.Writer = .{ .allocator = allocator };
    defer body.deinit();
    const props = try body.beginArray(8);
    try body.alignTo(8);
    try body.string("PlaybackStatus");
    try body.variant("s");
    try body.string("Paused");
    try body.alignTo(8);
    try body.string("CanControl");
    try body.variant("b");
    try body.boolean(true);
    try body.alignTo(8);
    try body.string("CanPlay");
    try body.variant("b");
    try body.boolean(true);
    try body.endArray(props);
    var encoded = try wire.encode(allocator, .method_return, 0, 4, .{
        .reply_serial = 1,
        .signature = "a{sv}",
    }, &body);
    defer encoded.deinit();
    const snapshot = try getAll(try wire.decode(encoded.bytes.items), 42);
    try std.testing.expectEqual(@as(u64, 42), snapshot.token);
    try std.testing.expectEqual(selection.Playback.paused, snapshot.playback);
    try std.testing.expect(snapshot.eligible(.play));
    try std.testing.expect(!snapshot.eligible(.next));
    try std.testing.expect(!snapshot.can_pause);
}

test "metadata replacement resets position and preserves unrelated capability" {
    const allocator = std.testing.allocator;
    var body: wire.Writer = .{ .allocator = allocator };
    defer body.deinit();
    try body.string("org.mpris.MediaPlayer2.Player");
    const props = try body.beginArray(8);
    try body.alignTo(8);
    try body.string("Metadata");
    try body.variant("a{sv}");
    const metadata = try body.beginArray(8);
    try body.alignTo(8);
    try body.string("xesam:title");
    try body.variant("s");
    try body.string("new title");
    try body.alignTo(8);
    try body.string("xesam:artist");
    try body.variant("as");
    const artists = try body.beginArray(4);
    try body.string("one");
    try body.string("two");
    try body.endArray(artists);
    try body.endArray(metadata);
    try body.endArray(props);
    const invalidated = try body.beginArray(4);
    try body.endArray(invalidated);
    var encoded = try wire.encode(allocator, .signal, 0, 5, .{
        .path = "/org/mpris/MediaPlayer2",
        .interface = "org.freedesktop.DBus.Properties",
        .member = "PropertiesChanged",
        .signature = "sa{sv}as",
    }, &body);
    defer encoded.deinit();
    var current: snapshots.Snapshot = .{ .position_us = 100, .can_seek = true };
    try std.testing.expect(current.metadata.album.set("old album"));
    try std.testing.expect(current.metadata.track_id.set("/old"));
    const update = try propertiesChangedSnapshot(try wire.decode(encoded.bytes.items), .{ .token = 1 }, current);
    try std.testing.expect(update.observed);
    try std.testing.expect(update.snapshot.can_seek);
    try std.testing.expect(update.snapshot.position_us == null);
    try std.testing.expect(update.needs_refresh);
    try std.testing.expectEqualStrings("", update.snapshot.metadata.album.slice());
    try std.testing.expectEqualStrings("new title", update.snapshot.metadata.title.slice());
    try std.testing.expectEqualStrings("one, two", update.snapshot.metadata.artist.slice());
}

test "complete snapshot decodes position and seek capability" {
    const allocator = std.testing.allocator;
    var body: wire.Writer = .{ .allocator = allocator };
    defer body.deinit();
    const props = try body.beginArray(8);
    try body.alignTo(8);
    try body.string("Position");
    try body.variant("x");
    try body.int(i64, 1234);
    try body.alignTo(8);
    try body.string("CanSeek");
    try body.variant("b");
    try body.boolean(true);
    try body.endArray(props);
    var encoded = try wire.encode(allocator, .method_return, 0, 6, .{
        .reply_serial = 1,
        .signature = "a{sv}",
    }, &body);
    defer encoded.deinit();
    const update = try getAllSnapshot(try wire.decode(encoded.bytes.items), 1);
    try std.testing.expectEqual(@as(?i64, 1234), update.snapshot.position_us);
    try std.testing.expect(update.snapshot.can_seek);
}
