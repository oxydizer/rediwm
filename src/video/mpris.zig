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
    seek_serial: u64 = 0,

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

fn stringValue(w: *wire.Writer, val: []const u8) !void {
    try w.variant("s");
    try w.string(val);
}
fn boolValue(w: *wire.Writer, val: bool) !void {
    try w.variant("b");
    try w.boolean(val);
}
fn doubleValue(w: *wire.Writer, val: f64) !void {
    try w.variant("d");
    try w.double(val);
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

const introspection = "<node><interface name='org.freedesktop.DBus.Introspectable'><method name='Introspect'><arg type='s' direction='out'/></method></interface>" ++
    "<interface name='org.freedesktop.DBus.Properties'><method name='Get'><arg type='s' direction='in'/><arg type='s' direction='in'/><arg type='v' direction='out'/></method><method name='GetAll'><arg type='s' direction='in'/><arg type='a{sv}' direction='out'/></method><method name='Set'><arg type='s' direction='in'/><arg type='s' direction='in'/><arg type='v' direction='in'/></method><signal name='PropertiesChanged'><arg type='s'/><arg type='a{sv}'/><arg type='as'/></signal></interface>" ++
    "<interface name='org.mpris.MediaPlayer2'>" ++
    "<property name='Identity' type='s' access='read'/><property name='DesktopEntry' type='s' access='read'/><property name='CanQuit' type='b' access='read'/><property name='CanRaise' type='b' access='read'/><property name='HasTrackList' type='b' access='read'/><property name='SupportedUriSchemes' type='as' access='read'/><property name='SupportedMimeTypes' type='as' access='read'/></interface>" ++
    "<interface name='org.mpris.MediaPlayer2.Player'><method name='Play'/><method name='Pause'/><method name='PlayPause'/><method name='Stop'/><method name='Seek'><arg type='x' direction='in'/></method><method name='SetPosition'><arg type='o' direction='in'/><arg type='x' direction='in'/></method><signal name='Seeked'><arg type='x'/></signal>" ++
    "<property name='PlaybackStatus' type='s' access='read'/><property name='Rate' type='d' access='read'/><property name='MinimumRate' type='d' access='read'/><property name='MaximumRate' type='d' access='read'/><property name='Metadata' type='a{sv}' access='read'/><property name='Volume' type='d' access='readwrite'/><property name='Position' type='x' access='read'/><property name='CanGoNext' type='b' access='read'/><property name='CanGoPrevious' type='b' access='read'/><property name='CanPlay' type='b' access='read'/><property name='CanPause' type='b' access='read'/><property name='CanSeek' type='b' access='read'/><property name='CanControl' type='b' access='read'/></interface></node>";

pub const Command = union(enum) {
    play,
    pause,
    toggle,
    stop,
    seek: i64,
    position: i64,
    volume: i32,
};

pub const Provider = struct {
    owner: *anyopaque,
    snapshot: *const fn (*anyopaque) Snapshot,
    command: *const fn (*anyopaque, Command) void,
    published: bool = false,
    previous: ?State = null,

    const State = struct { loaded: bool, paused: bool, ended: bool, generation: u64, volume: f64, seek_serial: u64, duration_ns: i64 };

    pub fn install(self: *Provider, conn: *dbus.Connection) !void {
        errdefer conn.unregisterMethodsByOwner(self);
        inline for (.{"Get", "GetAll", "Set"}) |method| {
            try conn.register(.{ .path = path, .interface = properties, .member = method, .owner = self, .callback = property });
        }
        inline for (.{"Play", "Pause", "PlayPause", "Stop", "Seek", "SetPosition"}) |method| {
            try conn.register(.{ .path = path, .interface = player, .member = method, .owner = self, .callback = playback });
        }
        try conn.register(.{ .path = path, .interface = "org.freedesktop.DBus.Introspectable", .member = "Introspect", .owner = self, .callback = introspect });
    }

    pub fn publish(self: *Provider, conn: *dbus.Connection, name: []const u8) !void {
        _ = try conn.requestName(name, 4, self, named);
    }

    fn named(owner: ?*anyopaque, conn: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const self: *Provider = @ptrCast(@alignCast(owner.?));
        const msg = result catch { conn.close(); return; };
        var reader = msg.body;
        if (msg.kind != .method_return or !eq(u8, msg.headers.signature, "u") or (reader.uint32() catch 0) != 1) {
            conn.close();
            return;
        }
        reader.done() catch { conn.close(); return; };
        self.previous = state(self.snapshot(self.owner));
        self.published = true;
    }

    fn state(s: Snapshot) State {
        return .{ .loaded = s.loaded, .paused = s.paused, .ended = s.ended, .generation = s.generation, .volume = s.volume, .seek_serial = s.seek_serial, .duration_ns = s.duration_ns };
    }

    pub fn notify(self: *Provider, conn: *dbus.Connection) !void {
        if (!self.published) return;
        const s = self.snapshot(self.owner);
        const current = state(s);
        const old = self.previous orelse { self.previous = current; return; };
        const track_changed = old.loaded != current.loaded or old.generation != current.generation;
        const old_status = Snapshot{ .loaded = old.loaded, .paused = old.paused, .ended = old.ended };
        const status_changed = !eq(u8, old_status.status(), s.status());
        const metadata_changed = track_changed or old.duration_ns != current.duration_ns;
        const seekable_changed = (old.loaded and old.duration_ns > 0) != (current.loaded and current.duration_ns > 0);
        const Change = struct { key: []const u8, changed: bool };
        const changes = [_]Change{
            .{ .key = "PlaybackStatus", .changed = status_changed },
            .{ .key = "Metadata", .changed = metadata_changed },
            .{ .key = "Volume", .changed = old.volume != current.volume },
            .{ .key = "CanPlay", .changed = old.loaded != current.loaded },
            .{ .key = "CanPause", .changed = old.loaded != current.loaded },
            .{ .key = "CanSeek", .changed = seekable_changed },
        };
        var any_changed = false;
        for (changes) |change| any_changed = any_changed or change.changed;
        if (any_changed) {
            var body: wire.Writer = .{ .allocator = std.heap.c_allocator };
            defer body.deinit();
            try body.string(player);
            const array = try body.beginArray(8);
            for (changes) |change| {
                if (!change.changed) continue;
                try entry(&body, change.key);
                try value(&body, s, player, change.key);
            }
            try body.endArray(array);
            const invalidated = try body.beginArray(4);
            try body.endArray(invalidated);
            try conn.signal(path, properties, "PropertiesChanged", "sa{sv}as", &body);
        }
        if (!track_changed and s.loaded and old.seek_serial != current.seek_serial) {
            var body: wire.Writer = .{ .allocator = std.heap.c_allocator };
            defer body.deinit();
            try body.int(i64, micros(s.position_ns));
            try conn.signal(path, player, "Seeked", "x", &body);
        }
        self.previous = current;
    }

    fn playback(owner: ?*anyopaque, conn: *dbus.Connection, request: wire.Message) !void {
        const self: *Provider = @ptrCast(@alignCast(owner.?));
        var reader = request.body;
        const method = request.headers.member.?;
        const invalid = "org.freedesktop.DBus.Error.InvalidArgs";
        const expected: []const u8 = if (eq(u8, method, "Seek")) "x" else if (eq(u8, method, "SetPosition")) "ox" else "";
        if (!eq(u8, request.headers.signature, expected)) return conn.replyError(request, invalid, "Unexpected signature");
        var action: ?Command = null;
        if (eq(u8, method, "Seek")) {
            action = .{ .seek = (reader.int(i64) catch return conn.replyError(request, invalid, "Expected offset")) *| 1000 };
        } else if (eq(u8, method, "SetPosition")) {
            const track = reader.objectPath() catch return conn.replyError(request, invalid, "Expected track");
            const pos = reader.int(i64) catch return conn.replyError(request, invalid, "Expected position");
            const s = self.snapshot(self.owner);
            var buf: [96]u8 = undefined;
            if (s.loaded and pos >= 0 and pos <= micros(s.duration_ns) and eq(u8, track, try s.track(&buf))) action = .{ .position = pos *| 1000 };
        } else if (eq(u8, method, "Play")) action = .play else if (eq(u8, method, "Pause")) action = .pause else if (eq(u8, method, "PlayPause")) action = .toggle else if (eq(u8, method, "Stop")) action = .stop;
        reader.done() catch return conn.replyError(request, invalid, "Unexpected arguments");
        if (action) |cmd| self.command(self.owner, cmd);
        var body: wire.Writer = .{ .allocator = std.heap.c_allocator };
        defer body.deinit();
        try conn.reply(request, "", &body);
        try self.notify(conn);
    }

    fn introspect(_: ?*anyopaque, conn: *dbus.Connection, request: wire.Message) !void {
        if (request.headers.signature.len != 0) return conn.replyError(request, "org.freedesktop.DBus.Error.InvalidArgs", "Unexpected signature");
        request.body.done() catch return conn.replyError(request, "org.freedesktop.DBus.Error.InvalidArgs", "Expected no arguments");
        var body: wire.Writer = .{ .allocator = std.heap.c_allocator };
        defer body.deinit();
        try body.string(introspection);
        try conn.reply(request, "s", &body);
    }

    fn property(owner: ?*anyopaque, conn: *dbus.Connection, request: wire.Message) !void {
        const self: *Provider = @ptrCast(@alignCast(owner.?));
        var reader = request.body;
        const member = request.headers.member.?;
        const expected: []const u8 = if (eq(u8, member, "Set")) "ssv" else if (eq(u8, member, "Get")) "ss" else "s";
        if (!eq(u8, request.headers.signature, expected)) return conn.replyError(request, "org.freedesktop.DBus.Error.InvalidArgs", "Unexpected signature");
        const iface = reader.string() catch return conn.replyError(request, "org.freedesktop.DBus.Error.InvalidArgs", "Expected interface");
        if (eq(u8, request.headers.member.?, "Set")) {
            const key = reader.string() catch return conn.replyError(request, "org.freedesktop.DBus.Error.InvalidArgs", "Expected property");
            if (!eq(u8, iface, player) or !eq(u8, key, "Volume")) return conn.replyError(request, "org.freedesktop.DBus.Error.PropertyReadOnly", "Property is not writable");
            const sig = reader.variant() catch return conn.replyError(request, "org.freedesktop.DBus.Error.InvalidArgs", "Expected variant");
            if (!eq(u8, sig, "d")) return conn.replyError(request, "org.freedesktop.DBus.Error.InvalidArgs", "Expected double");
            const vol = reader.double() catch return conn.replyError(request, "org.freedesktop.DBus.Error.InvalidArgs", "Expected volume");
            reader.done() catch return conn.replyError(request, "org.freedesktop.DBus.Error.InvalidArgs", "Unexpected arguments");
            if (!std.math.isFinite(vol)) return conn.replyError(request, "org.freedesktop.DBus.Error.InvalidArgs", "Nonfinite volume");
            self.command(self.owner, .{ .volume = @intFromFloat(@round(std.math.clamp(vol, 0, 1.5) * 100)) });
            var body: wire.Writer = .{ .allocator = std.heap.c_allocator };
            defer body.deinit();
            try conn.reply(request, "", &body);
            return self.notify(conn);
        }
        const single = eq(u8, request.headers.member.?, "Get");
        const key = if (single) reader.string() catch return conn.replyError(request, "org.freedesktop.DBus.Error.InvalidArgs", "Expected property") else "";
        reader.done() catch return conn.replyError(request, "org.freedesktop.DBus.Error.InvalidArgs", "Unexpected arguments");
        var body: wire.Writer = .{ .allocator = std.heap.c_allocator };
        defer body.deinit();
        const s = self.snapshot(self.owner);
        (if (single) value(&body, s, iface, key) else all(&body, s, iface)) catch |err| switch (err) {
            error.UnknownInterface => return conn.replyError(request, "org.freedesktop.DBus.Error.UnknownInterface", "Unknown interface"),
            error.UnknownProperty => return conn.replyError(request, "org.freedesktop.DBus.Error.UnknownProperty", "Unknown property"),
            else => return err,
        };
        try conn.reply(request, if (single) "v" else "a{sv}", &body);
    }
};

test "property encoding rejects unknown properties and interfaces" {
    var body: wire.Writer = .{ .allocator = std.testing.allocator };
    defer body.deinit();
    try std.testing.expectError(error.UnknownProperty, value(&body, .{}, player, "Unknown"));
    try std.testing.expectError(error.UnknownInterface, all(&body, .{}, "Unknown"));
    try all(&body, .{}, player);
}
