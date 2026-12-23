//! Native MPRIS owner and snapshot transport for the Files player link.
//! All methods run on one event loop. The connection must be closed and
//! destroyed before the observer is released (pending callbacks borrow it).
const std = @import("std");
const dbus = @import("dbus");
const wire = dbus.wire;
const Connection = dbus.Connection;
const codec = @import("player_link_protocol.zig");

const service = "org.mpris.MediaPlayer2.rediwm";
const path = "/org/mpris/MediaPlayer2";
const player = "org.mpris.MediaPlayer2.Player";
const tracks = "org.mpris.MediaPlayer2.TrackList";
const props = "org.freedesktop.DBus.Properties";
const bus = dbus.connection.bus_name;
const bus_path = dbus.connection.bus_path;
const timeout = 3000;

fn equal(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

const Kind = enum { state, playlist };
const Lane = struct {
    pending: bool = false,
    again: bool = false,
    generation: u64 = 0,

    fn request(self: *Lane, generation: u64) bool {
        if (self.pending) {
            self.again = true;
            return false;
        }
        self.* = .{ .pending = true, .generation = generation };
        return true;
    }

    fn current(self: *const Lane, generation: u64) bool {
        return self.pending and !self.again and self.generation == generation;
    }

    fn finish(self: *Lane) bool {
        const again = self.again;
        self.* = .{};
        return again;
    }
};

pub const Observer = struct {
    allocator: std.mem.Allocator,
    owner: [256]u8 = @splat(0),
    generation: u64 = 0,
    owner_events: u64 = 0,
    discovery_generation: u64 = 0,
    subscribed: bool = false,
    discovery_ready: bool = false,
    playlist_revision: u64 = 0,
    batch_ids: ?[]codec.TrackId = null,
    batch_tracks: std.ArrayList(codec.Track) = .empty,
    batch_offset: usize = 0,
    batch_end: usize = 0,
    state_lane: Lane = .{},
    track_lane: Lane = .{},
    state: codec.State = .{},
    playlist: ?[]codec.Track = null,
    dirty: bool = false,

    // The consumer copies the snapshot on this event loop, not on the UI loop.
    context: ?*anyopaque = null,
    on_change: ?*const fn (?*anyopaque, *const Observer) void = null,

    pub fn deinit(self: *Observer) void {
        self.clearBatch();
        if (self.playlist) |list| self.allocator.free(list);
        self.playlist = null;
    }

    pub fn name(self: *const Observer) []const u8 {
        return std.mem.sliceTo(&self.owner, 0);
    }

    fn changed(self: *Observer) void {
        self.dirty = true;
        if (self.on_change) |notify| notify(self.context, self);
    }

    fn clear(self: *Observer) void {
        self.state = .{};
        if (self.playlist) |list| self.allocator.free(list);
        self.playlist = null;
        self.playlist_revision +%= 1;
    }

    fn updateOwner(self: *Observer, next: []const u8) bool {
        const valid = wire.validUniqueName(next) and next.len < self.owner.len;
        const value = if (valid) next else "";
        if (equal(self.name(), value)) return false;
        self.generation +%= 1;
        @memset(&self.owner, 0);
        @memcpy(self.owner[0..value.len], value);
        self.clear();
        self.changed();
        return true;
    }

    fn from(ptr: ?*anyopaque) *Observer {
        return @ptrCast(@alignCast(ptr.?));
    }

    /// Call on an exclusively owned connection after Hello succeeds. The
    /// watch is installed before discovery. Failure closes the connection.
    pub fn attach(self: *Observer, conn: *Connection) !void {
        try conn.registerSignal(.{ .owner = self, .callback = signal });
        conn.on_disconnect = .{ .owner = self, .callback = disconnected };
        errdefer conn.close();
        _ = try conn.addMatch("type='signal',sender='org.freedesktop.DBus',path='/org/freedesktop/DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='" ++ service ++ "'", self, watched);
    }

    fn busReturn(result: Connection.Failure!wire.Message, signature: []const u8) ?wire.Message {
        const msg = result catch return null;
        if (msg.kind != .method_return or !equal(msg.headers.sender orelse "", bus) or !equal(msg.headers.signature, signature)) return null;
        return msg;
    }

    fn watched(ptr: ?*anyopaque, conn: *Connection, result: Connection.Failure!wire.Message) void {
        const self = from(ptr);
        if (busReturn(result, "") == null or conn.closed) return conn.close();
        _ = conn.addMatch("type='signal',sender='" ++ service ++ "',path='" ++ path ++ "'", self, ready) catch return conn.close();
    }

    fn ready(ptr: ?*anyopaque, conn: *Connection, result: Connection.Failure!wire.Message) void {
        const self = from(ptr);
        if (busReturn(result, "") == null or conn.closed) return conn.close();
        self.subscribed = true;
        self.discovery_generation = self.owner_events;
        var body = wire.Writer{ .allocator = self.allocator };
        defer body.deinit();
        body.string(service) catch return conn.close();
        _ = conn.call(bus, bus_path, bus, "GetNameOwner", "s", &body, self, discovered, timeout) catch return conn.close();
        // A NameOwnerChanged may have arrived while AddMatch was pending.
        if (self.name().len != 0) {
            self.discovery_ready = true;
            self.refreshBoth(conn);
        }
    }

    fn discovered(ptr: ?*anyopaque, conn: *Connection, result: Connection.Failure!wire.Message) void {
        const self = from(ptr);
        if (conn.closed or self.discovery_generation != self.owner_events) return;
        // NameHasNoOwner is ordinary idle startup, not a retry timer.
        const raw = result catch return conn.close();
        if (raw.kind == .error_reply and equal(raw.headers.sender orelse "", bus) and equal(raw.headers.error_name orelse "", "org.freedesktop.DBus.Error.NameHasNoOwner")) {
            self.discovery_ready = true;
            return;
        }
        const msg = busReturn(result, "s") orelse return conn.close();
        var reader = msg.body;
        const value = reader.string() catch return conn.close();
        reader.done() catch return conn.close();
        self.discovery_ready = true;
        if (self.updateOwner(value)) self.refreshBoth(conn);
    }

    fn disconnected(ptr: ?*anyopaque) void {
        const self = from(ptr);
        self.subscribed = false;
        self.discovery_ready = false;
        _ = self.updateOwner("");
    }

    fn signal(ptr: ?*anyopaque, conn: *Connection, msg: wire.Message) !void {
        const self = from(ptr);
        const sender = msg.headers.sender orelse return;
        const iface = msg.headers.interface orelse return;
        const member = msg.headers.member orelse return;
        const object = msg.headers.path orelse return;
        if (equal(sender, bus) and equal(object, bus_path) and equal(iface, bus) and equal(member, "NameOwnerChanged") and equal(msg.headers.signature, "sss")) {
            var reader = msg.body;
            if (!equal(try reader.string(), service)) return;
            _ = try reader.string();
            const value = try reader.string();
            try reader.done();
            self.owner_events +%= 1;
            if (self.subscribed) self.discovery_ready = true;
            if (self.updateOwner(value) and self.subscribed) self.refreshBoth(conn);
            return;
        }
        if (!self.subscribed or self.name().len == 0 or !equal(sender, self.name()) or !equal(object, path)) return;
        if (equal(iface, props) and equal(member, "PropertiesChanged") and equal(msg.headers.signature, "sa{sv}as")) {
            var reader = msg.body;
            if (equal(try reader.string(), player)) self.refresh(conn, .state);
        } else if (equal(iface, player) and equal(member, "Seeked") and equal(msg.headers.signature, "x")) {
            self.refresh(conn, .state);
        } else if (equal(iface, tracks) and equal(member, "TrackListReplaced") and equal(msg.headers.signature, "aoo")) {
            self.refresh(conn, .playlist);
        }
    }

    fn lane(self: *Observer, kind: Kind) *Lane {
        return if (kind == .state) &self.state_lane else &self.track_lane;
    }

    fn refreshBoth(self: *Observer, conn: *Connection) void {
        self.refresh(conn, .state);
        self.refresh(conn, .playlist);
    }

    fn refresh(self: *Observer, conn: *Connection, kind: Kind) void {
        if (conn.closed or !self.subscribed or self.name().len == 0) return;
        const request = self.lane(kind);
        if (!request.request(self.generation)) return;
        self.sendRefresh(conn, kind) catch {
            _ = request.finish();
        };
    }

    fn sendRefresh(self: *Observer, conn: *Connection, kind: Kind) !void {
        var body = wire.Writer{ .allocator = self.allocator };
        defer body.deinit();
        if (kind == .state) {
            try body.string(player);
            _ = try conn.callWithFlags(self.name(), path, props, "GetAll", "s", &body, self, stateReply, timeout, wire.flag_no_auto_start);
        } else {
            try body.string(tracks);
            try body.string("Tracks");
            _ = try conn.callWithFlags(self.name(), path, props, "Get", "ss", &body, self, tracksReply, timeout, wire.flag_no_auto_start);
        }
    }

    fn complete(self: *Observer, conn: *Connection, kind: Kind) void {
        if (kind == .playlist) self.clearBatch();
        if (self.lane(kind).finish()) self.refresh(conn, kind);
    }

    fn accepted(self: *Observer, conn: *Connection, kind: Kind, result: Connection.Failure!wire.Message, signature: []const u8) ?wire.Message {
        if (conn.closed or !self.lane(kind).current(self.generation) or self.name().len == 0) return null;
        const msg = result catch return null;
        if (msg.kind != .method_return or !equal(msg.headers.sender orelse "", self.name()) or !equal(msg.headers.signature, signature)) return null;
        return msg;
    }

    fn stateReply(ptr: ?*anyopaque, conn: *Connection, result: Connection.Failure!wire.Message) void {
        const self = from(ptr);
        defer self.complete(conn, .state);
        const msg = self.accepted(conn, .state, result, "a{sv}") orelse return;
        self.state = codec.decodeState(self.allocator, msg.body, dbus.connection.nowMs()) catch return;
        self.changed();
    }

    fn tracksReply(ptr: ?*anyopaque, conn: *Connection, result: Connection.Failure!wire.Message) void {
        const self = from(ptr);
        self.sendMetadata(conn, result) catch self.complete(conn, .playlist);
    }

    fn clearBatch(self: *Observer) void {
        if (self.batch_ids) |ids| self.allocator.free(ids);
        self.batch_ids = null;
        self.batch_tracks.deinit(self.allocator);
        self.batch_tracks = .empty;
        self.batch_offset = 0;
        self.batch_end = 0;
    }

    fn publishBatch(self: *Observer) !void {
        const list = try self.batch_tracks.toOwnedSlice(self.allocator);
        if (self.playlist) |old| self.allocator.free(old);
        self.playlist = list;
        self.playlist_revision +%= 1;
        self.changed();
    }

    fn sendMetadata(self: *Observer, conn: *Connection, result: Connection.Failure!wire.Message) !void {
        const msg = self.accepted(conn, .playlist, result, "v") orelse return error.Stale;
        self.batch_ids = try codec.decodeTrackIds(self.allocator, msg.body);
        if (self.batch_ids.?.len == 0) {
            try self.publishBatch();
            self.complete(conn, .playlist);
            return;
        }
        try self.nextMetadata(conn);
    }

    fn nextMetadata(self: *Observer, conn: *Connection) !void {
        const ids = self.batch_ids orelse return error.Stale;
        self.batch_end = @min(ids.len, self.batch_offset + codec.metadata_batch);
        var body = try codec.batchRequest(self.allocator, ids[self.batch_offset..self.batch_end]);
        defer body.deinit();
        _ = try conn.callWithFlags(self.name(), path, tracks, "GetTracksMetadata", "ao", &body, self, metadataReply, timeout, wire.flag_no_auto_start);
    }

    fn acceptMetadata(self: *Observer, conn: *Connection, result: Connection.Failure!wire.Message) !void {
        const msg = self.accepted(conn, .playlist, result, "aa{sv}") orelse return error.Stale;
        const list = try codec.decodePlaylist(self.allocator, msg.body);
        defer self.allocator.free(list);
        const ids = self.batch_ids orelse return error.Stale;
        var index = self.batch_offset;
        for (list) |*entry| {
            while (index < self.batch_end and !equal(ids[index].text(), entry.trackId())) index += 1;
            if (index >= self.batch_end) return error.InvalidMetadataOrder;
            index += 1;
        }
        try self.batch_tracks.appendSlice(self.allocator, list);
        self.batch_offset = self.batch_end;
        if (self.batch_offset < ids.len) {
            try self.nextMetadata(conn);
        } else {
            try self.publishBatch();
            self.complete(conn, .playlist);
        }
    }

    fn metadataReply(ptr: ?*anyopaque, conn: *Connection, result: Connection.Failure!wire.Message) void {
        const self = from(ptr);
        self.acceptMetadata(conn, result) catch self.complete(conn, .playlist);
    }
};

test "MPRIS coalesces refreshes and retires previous-owner replies" {
    var request: Lane = .{};
    try std.testing.expect(request.request(1));
    try std.testing.expect(request.current(1));
    try std.testing.expect(!request.request(1));
    try std.testing.expect(!request.current(1));
    try std.testing.expect(request.finish());
    try std.testing.expect(request.request(2));
    try std.testing.expect(!request.current(3));
    try std.testing.expect(!request.request(3));
    try std.testing.expect(request.finish());
    try std.testing.expect(request.request(3));
    try std.testing.expect(request.current(3));
    try std.testing.expect(!request.finish());
}

test "MPRIS owner loss clears both state and playlist, duplicate owner is inert" {
    var observer = Observer{ .allocator = std.testing.allocator };
    defer observer.deinit();
    try std.testing.expect(observer.updateOwner(":1.2"));
    const generation = observer.generation;
    observer.state.status = .playing;
    observer.playlist = try observer.allocator.alloc(codec.Track, 1);
    try std.testing.expect(!observer.updateOwner(":1.2"));
    try std.testing.expectEqual(generation, observer.generation);
    try std.testing.expect(observer.updateOwner(":1.3"));
    try std.testing.expect(observer.state.status == .none and observer.playlist == null);
    try std.testing.expect(observer.updateOwner(""));
    try std.testing.expectEqualStrings("", observer.name());
    try std.testing.expect(!observer.updateOwner("not.a.unique.name"));
    // Force the compiler to check the full transport graph in the Files lane.
    std.testing.refAllDecls(Observer);
}

test "MPRIS stale discovery cannot resurrect a player after an owner signal" {
    var observer = Observer{ .allocator = std.testing.allocator };
    defer observer.deinit();
    var conn = Connection{ .allocator = std.testing.allocator, .fd = -1 };
    var body = wire.Writer{ .allocator = std.testing.allocator };
    defer body.deinit();
    try body.string(service);
    try body.string(":1.7");
    try body.string("");
    try Observer.signal(&observer, &conn, .{
        .kind = .signal,
        .serial = 1,
        .headers = .{ .sender = bus, .interface = bus, .path = bus_path, .member = "NameOwnerChanged", .signature = "sss" },
        .body = .{ .bytes = body.bytes.items },
    });
    try std.testing.expectEqual(@as(u64, 1), observer.owner_events);
    try std.testing.expectEqual(@as(u64, 0), observer.generation);
    var reply = wire.Writer{ .allocator = std.testing.allocator };
    defer reply.deinit();
    try reply.string(":1.7");
    Observer.discovered(&observer, &conn, .{
        .kind = .method_return,
        .serial = 2,
        .headers = .{ .sender = bus, .signature = "s" },
        .body = .{ .bytes = reply.bytes.items },
    });
    try std.testing.expectEqualStrings("", observer.name());
}

test "MPRIS accepts only the current unique sender, signature, and request generation" {
    var observer = Observer{ .allocator = std.testing.allocator };
    defer observer.deinit();
    var conn = Connection{ .allocator = std.testing.allocator, .fd = -1 };
    try std.testing.expect(observer.updateOwner(":1.8"));
    try std.testing.expect(observer.state_lane.request(observer.generation));
    var msg = wire.Message{
        .kind = .method_return,
        .serial = 1,
        .headers = .{ .sender = ":1.9", .signature = "a{sv}" },
        .body = .{ .bytes = &.{} },
    };
    try std.testing.expect(observer.accepted(&conn, .state, msg, "a{sv}") == null);
    msg.headers.sender = ":1.8";
    try std.testing.expect(observer.accepted(&conn, .state, msg, "s") == null);
    try std.testing.expect(observer.accepted(&conn, .state, msg, "a{sv}") != null);
    try std.testing.expect(observer.updateOwner(":1.9"));
    msg.headers.sender = ":1.9";
    try std.testing.expect(observer.accepted(&conn, .state, msg, "a{sv}") == null);
}
