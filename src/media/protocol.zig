//! MPRIS signal and PropertiesChanged decoding. This layer is deliberately
//! independent of the event loop; the D-Bus adapter owns subscriptions and
//! schedules GetAll when a property is invalidated.
const std = @import("std");
const wire = @import("dbus").wire;
const selection = @import("selection.zig");

pub const Player = selection.Player;
pub const OwnerChange = struct {
    name: []const u8,
    old_owner: []const u8,
    new_owner: []const u8,
};

pub const PropertyUpdate = struct {
    player: Player,
    needs_refresh: bool = false,
    observed: bool = false,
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
    if (message.kind != .signal or
        !std.mem.eql(u8, message.headers.interface orelse "", "org.freedesktop.DBus.Properties") or
        !std.mem.eql(u8, message.headers.member orelse "", "PropertiesChanged") or
        !std.mem.eql(u8, message.headers.signature, "sa{sv}as")) return error.UnexpectedMessage;

    var body = message.body;
    const iface = try body.string();
    if (!std.mem.eql(u8, iface, "org.mpris.MediaPlayer2.Player")) return error.UnexpectedInterface;

    var decoded = try decodeProperties(&body, current);
    const next = &decoded.player;

    var invalidated = try body.array(4);
    var needs_refresh = false;
    while (invalidated.offset < invalidated.bytes.len) {
        const key = try invalidated.string();
        if (std.mem.eql(u8, key, "PlaybackStatus")) next.playback = .unknown else if (std.mem.eql(u8, key, "CanControl")) next.can_control = false else if (std.mem.eql(u8, key, "CanPlay")) next.can_play = false else if (std.mem.eql(u8, key, "CanPause")) next.can_pause = false else if (std.mem.eql(u8, key, "CanGoNext")) next.can_next = false else if (std.mem.eql(u8, key, "CanGoPrevious")) next.can_previous = false else continue;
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
    if (message.kind != .method_return or !std.mem.eql(u8, message.headers.signature, "a{sv}")) return error.UnexpectedMessage;
    var body = message.body;
    const next = try decodeProperties(&body, .{ .token = token });
    try body.done();
    return next.player;
}

fn decodeProperties(body: *wire.Reader, current: Player) !PropertyUpdate {
    var decoded: PropertyUpdate = .{ .player = current };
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
        } else {
            try values.skip(sig);
        }
    }
    try values.done();

    return decoded;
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
