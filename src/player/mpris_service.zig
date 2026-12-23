//! Native audio-player MPRIS object adapter. The session runtime owns the
//! connection and name, and the engine owns playback. The adapter validates
//! complete method bodies before invoking the host, including no-op methods.
const std = @import("std");
const dbus = @import("dbus");
const wire = dbus.wire;
const codec = @import("mpris_codec.zig");
const queue = @import("queue_model.zig");
const policy = @import("playback_policy.zig");

const properties = "org.freedesktop.DBus.Properties";
const introspectable = "org.freedesktop.DBus.Introspectable";

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub const Command = union(enum) {
    play,
    pause,
    toggle,
    stop,
    next,
    previous,
    seek: i64,
    set_position: struct { id: queue.TrackId, position_us: i64 },
    open_uri: []const u8,
    go_to: queue.TrackId,
    set_loop: policy.Loop,
    set_volume: f64,
};

const Request = union(enum) {
    introspect,
    get: struct { interface: []const u8, name: []const u8 },
    get_all: []const u8,
    tracks_metadata: wire.Reader,
    command: Command,
    ignore,
    unsupported,
};

fn signature(msg: wire.Message, expected: []const u8) !void {
    if (!eq(msg.headers.signature, expected)) return error.InvalidArgs;
}

/// Borrowed text arguments are valid only during the original dispatch.
/// No asynchronous command may retain them without taking an owned copy.
fn decode(msg: wire.Message) !Request {
    if (msg.kind != .method_call or !eq(msg.headers.path orelse "", codec.path)) return error.UnknownMethod;
    const iface = msg.headers.interface orelse return error.UnknownMethod;
    const member = msg.headers.member orelse return error.UnknownMethod;
    var body = msg.body;
    if (eq(iface, properties)) {
        if (eq(member, "Get")) {
            try signature(msg, "ss");
            const result: Request = .{ .get = .{ .interface = try body.string(), .name = try body.string() } };
            try body.done();
            return result;
        }
        if (eq(member, "GetAll")) {
            try signature(msg, "s");
            const result: Request = .{ .get_all = try body.string() };
            try body.done();
            return result;
        }
        if (eq(member, "Set")) {
            try signature(msg, "ssv");
            const target = try body.string();
            const name = try body.string();
            const sig = try body.variant();
            const expected = try codec.propertySignature(target, name);
            if (!eq(sig, expected)) return error.InvalidArgs;
            if (!eq(target, codec.player)) return error.PropertyReadOnly;
            if (eq(name, "LoopStatus")) {
                const loop_value = policy.Loop.parse(try body.string()) orelse return error.InvalidArgs;
                try body.done();
                return .{ .command = .{ .set_loop = loop_value } };
            }
            if (eq(name, "Volume") or eq(name, "Rate")) {
                const requested = try body.double();
                try body.done();
                if (!std.math.isFinite(requested)) return .ignore;
                if (eq(name, "Rate")) return if (requested == 0) .{ .command = .pause } else .ignore;
                return .{ .command = .{ .set_volume = std.math.clamp(requested, 0, 1.5) } };
            }
            return error.PropertyReadOnly;
        }
        return error.UnknownMethod;
    }
    if (eq(iface, introspectable) and eq(member, "Introspect")) {
        try signature(msg, "");
        try body.done();
        return .introspect;
    }
    if (eq(iface, codec.root)) {
        try signature(msg, "");
        try body.done();
        if (eq(member, "Raise")) return .ignore;
        if (eq(member, "Quit")) return .{ .command = .stop };
        return error.UnknownMethod;
    }
    if (eq(iface, codec.player)) {
        if (eq(member, "Seek")) {
            try signature(msg, "x");
            const offset = try body.int(i64);
            try body.done();
            return .{ .command = .{ .seek = offset } };
        }
        if (eq(member, "SetPosition")) {
            try signature(msg, "ox");
            const id = codec.parseTrackId(try body.objectPath());
            const position = try body.int(i64);
            try body.done();
            return .{ .command = .{ .set_position = .{ .id = id orelse return .ignore, .position_us = position } } };
        }
        if (eq(member, "OpenUri")) {
            try signature(msg, "s");
            const uri = try body.string();
            try body.done();
            if (uri.len > 64 * 1024) return error.InvalidArgs;
            return .{ .command = .{ .open_uri = uri } };
        }
        try signature(msg, "");
        try body.done();
        const action: Command = if (eq(member, "Play")) .play else if (eq(member, "Pause")) .pause else if (eq(member, "PlayPause")) .toggle else if (eq(member, "Stop")) .stop else if (eq(member, "Next")) .next else if (eq(member, "Previous")) .previous else return error.UnknownMethod;
        return .{ .command = action };
    }
    if (eq(iface, codec.tracklist)) {
        if (eq(member, "GetTracksMetadata")) {
            try signature(msg, "ao");
            return .{ .tracks_metadata = body };
        }
        if (eq(member, "GoTo") or eq(member, "RemoveTrack")) {
            try signature(msg, "o");
            const id = codec.parseTrackId(try body.objectPath());
            try body.done();
            if (eq(member, "RemoveTrack")) return .unsupported;
            return .{ .command = .{ .go_to = id orelse return .ignore } };
        }
        if (eq(member, "AddTrack")) {
            try signature(msg, "sob");
            _ = try body.string();
            _ = try body.objectPath();
            _ = try body.boolean();
            try body.done();
            return .unsupported;
        }
    }
    return error.UnknownMethod;
}

const introspection =
    "<node><interface name='org.freedesktop.DBus.Introspectable'><method name='Introspect'><arg type='s' direction='out'/></method></interface>" ++
    "<interface name='org.freedesktop.DBus.Properties'><method name='Get'><arg type='s' direction='in'/><arg type='s' direction='in'/><arg type='v' direction='out'/></method><method name='GetAll'><arg type='s' direction='in'/><arg type='a{sv}' direction='out'/></method><method name='Set'><arg type='s' direction='in'/><arg type='s' direction='in'/><arg type='v' direction='in'/></method><signal name='PropertiesChanged'><arg type='s'/><arg type='a{sv}'/><arg type='as'/></signal></interface>" ++
    "<interface name='org.mpris.MediaPlayer2'><method name='Raise'/><method name='Quit'/><property name='CanQuit' type='b' access='read'/><property name='CanRaise' type='b' access='read'/><property name='HasTrackList' type='b' access='read'/><property name='Identity' type='s' access='read'/><property name='DesktopEntry' type='s' access='read'/><property name='SupportedUriSchemes' type='as' access='read'/><property name='SupportedMimeTypes' type='as' access='read'/></interface>" ++
    "<interface name='org.mpris.MediaPlayer2.Player'><method name='Play'/><method name='Pause'/><method name='PlayPause'/><method name='Stop'/><method name='Next'/><method name='Previous'/><method name='Seek'><arg type='x' direction='in'/></method><method name='SetPosition'><arg type='o' direction='in'/><arg type='x' direction='in'/></method><method name='OpenUri'><arg type='s' direction='in'/></method><signal name='Seeked'><arg type='x'/></signal>" ++
    "<property name='PlaybackStatus' type='s' access='read'/><property name='LoopStatus' type='s' access='readwrite'/><property name='Rate' type='d' access='readwrite'/><property name='MinimumRate' type='d' access='read'/><property name='MaximumRate' type='d' access='read'/><property name='Volume' type='d' access='readwrite'/><property name='Position' type='x' access='read'><annotation name='org.freedesktop.DBus.Property.EmitsChangedSignal' value='false'/></property><property name='Metadata' type='a{sv}' access='read'/><property name='CanGoNext' type='b' access='read'/><property name='CanGoPrevious' type='b' access='read'/><property name='CanPlay' type='b' access='read'/><property name='CanPause' type='b' access='read'/><property name='CanSeek' type='b' access='read'/><property name='CanControl' type='b' access='read'><annotation name='org.freedesktop.DBus.Property.EmitsChangedSignal' value='false'/></property></interface>" ++
    "<interface name='org.mpris.MediaPlayer2.TrackList'><method name='GetTracksMetadata'><arg type='ao' direction='in'/><arg type='aa{sv}' direction='out'/></method><method name='AddTrack'><arg type='s' direction='in'/><arg type='o' direction='in'/><arg type='b' direction='in'/></method><method name='RemoveTrack'><arg type='o' direction='in'/></method><method name='GoTo'><arg type='o' direction='in'/></method><signal name='TrackListReplaced'><arg type='ao'/><arg type='o'/></signal><signal name='TrackAdded'><arg type='a{sv}'/><arg type='o'/></signal><signal name='TrackRemoved'><arg type='o'/></signal><signal name='TrackMetadataChanged'><arg type='o'/><arg type='a{sv}'/></signal><property name='Tracks' type='ao' access='read'><annotation name='org.freedesktop.DBus.Property.EmitsChangedSignal' value='invalidates'/></property><property name='CanEditTracks' type='b' access='read'/></interface></node>";

pub const Provider = struct {
    owner: *anyopaque,
    snapshot: *const fn (*anyopaque) codec.Snapshot,
    // True if accepted. The host may reject OpenUri when unsupported.
    // Stop must defer closing the connection until the method reply is queued.
    command: *const fn (*anyopaque, Command) bool,

    pub fn install(self: *Provider, conn: *dbus.Connection) !void {
        errdefer conn.unregisterMethodsByOwner(self);
        inline for (.{
            .{ properties, .{ "Get", "GetAll", "Set" } },
            .{ introspectable, .{"Introspect"} },
            .{ codec.root, .{ "Raise", "Quit" } },
            .{ codec.player, .{ "Play", "Pause", "PlayPause", "Stop", "Next", "Previous", "Seek", "SetPosition", "OpenUri" } },
            .{ codec.tracklist, .{ "GetTracksMetadata", "GoTo", "AddTrack", "RemoveTrack" } },
        }) |interface| {
            inline for (interface[1]) |member| try conn.register(.{ .path = codec.path, .interface = interface[0], .member = member, .owner = self, .callback = handle });
        }
    }

    pub fn uninstall(self: *Provider, conn: *dbus.Connection) void {
        conn.unregisterMethodsByOwner(self);
    }

    fn fail(conn: *dbus.Connection, msg: wire.Message, err: anyerror) !void {
        const name: []const u8 = switch (err) {
            error.UnknownInterface => "org.freedesktop.DBus.Error.UnknownInterface",
            error.UnknownMethod => "org.freedesktop.DBus.Error.UnknownMethod",
            error.UnknownProperty => "org.freedesktop.DBus.Error.UnknownProperty",
            error.PropertyReadOnly => "org.freedesktop.DBus.Error.PropertyReadOnly",
            error.NotSupported => "org.freedesktop.DBus.Error.NotSupported",
            error.OutOfMemory, error.TooLarge => "org.freedesktop.DBus.Error.LimitsExceeded",
            else => "org.freedesktop.DBus.Error.InvalidArgs",
        };
        return conn.replyError(msg, name, @errorName(err));
    }

    fn handle(ptr: ?*anyopaque, conn: *dbus.Connection, msg: wire.Message) !void {
        const self: *Provider = @ptrCast(@alignCast(ptr.?));
        const request = decode(msg) catch |err| return fail(conn, msg, err);
        var reply = wire.Writer{ .allocator = conn.allocator };
        defer reply.deinit();
        const reply_sig: []const u8 = switch (request) {
            .introspect => blk: {
                try reply.string(introspection);
                break :blk "s";
            },
            .get => |property| blk: {
                codec.get(&reply, property.interface, property.name, self.snapshot(self.owner)) catch |err| return fail(conn, msg, err);
                break :blk "v";
            },
            .get_all => |iface| blk: {
                codec.getAll(&reply, iface, self.snapshot(self.owner)) catch |err| return fail(conn, msg, err);
                break :blk "a{sv}";
            },
            .tracks_metadata => |body| blk: {
                codec.getTracksMetadata(&reply, body, self.snapshot(self.owner)) catch |err| return fail(conn, msg, err);
                break :blk "aa{sv}";
            },
            .command => |cmd| blk: {
                if (!self.command(self.owner, cmd) and cmd == .open_uri) return fail(conn, msg, error.NotSupported);
                break :blk "";
            },
            .ignore => "",
            .unsupported => return fail(conn, msg, error.NotSupported),
        };
        try conn.reply(msg, reply_sig, &reply);
    }
};

fn testMessage(iface: []const u8, method: []const u8, sig: []const u8, bytes: []const u8) wire.Message {
    return .{ .kind = .method_call, .serial = 1, .headers = .{ .path = codec.path, .interface = iface, .member = method, .signature = sig }, .body = .{ .bytes = bytes } };
}

test "audio provider validates signature and trailing bytes before dispatch" {
    try std.testing.expect((try decode(testMessage(codec.player, "Next", "", &.{}))).command == .next);
    try std.testing.expectError(error.InvalidArgs, decode(testMessage(codec.player, "Next", "x", &.{})));
    try std.testing.expectError(error.InvalidMessage, decode(testMessage(codec.player, "Next", "", &.{0})));
    try std.testing.expect((try decode(testMessage(codec.root, "Raise", "", &.{}))) == .ignore);
    try std.testing.expect((try decode(testMessage(codec.root, "Quit", "", &.{}))).command == .stop);
    std.testing.refAllDecls(Provider);
}

test "audio provider typed calls and writable property validation" {
    const a = std.testing.allocator;
    var body = wire.Writer{ .allocator = a };
    defer body.deinit();
    try body.objectPath(queue.track_prefix ++ "42");
    try body.int(i64, 120);
    const set_pos = (try decode(testMessage(codec.player, "SetPosition", "ox", body.bytes.items))).command.set_position;
    try std.testing.expectEqual(@as(queue.TrackId, 42), set_pos.id);
    try std.testing.expectEqual(@as(i64, 120), set_pos.position_us);
    body.bytes.clearRetainingCapacity();
    try body.string(codec.player);
    try body.string("LoopStatus");
    try body.variant("s");
    try body.string("Playlist");
    try std.testing.expectEqual(policy.Loop.playlist, (try decode(testMessage(properties, "Set", "ssv", body.bytes.items))).command.set_loop);
    body.bytes.clearRetainingCapacity();
    try body.string(codec.root);
    try body.string("CanQuit");
    try body.variant("b");
    try body.boolean(false);
    try std.testing.expectError(error.PropertyReadOnly, decode(testMessage(properties, "Set", "ssv", body.bytes.items)));
}

test "audio provider tracklist edits are unsupported and obsolete IDs inert" {
    const a = std.testing.allocator;
    var body = wire.Writer{ .allocator = a };
    defer body.deinit();
    try body.objectPath(codec.no_track);
    try std.testing.expect((try decode(testMessage(codec.tracklist, "GoTo", "o", body.bytes.items))) == .ignore);
    try std.testing.expect((try decode(testMessage(codec.tracklist, "RemoveTrack", "o", body.bytes.items))) == .unsupported);
    try std.testing.expectError(error.InvalidArgs, decode(testMessage(codec.tracklist, "RemoveTrack", "s", body.bytes.items)));
}
