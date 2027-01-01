//! A single asynchronous XDG FileChooser request on the session bus.
const std = @import("std");
const wl = @import("wayland").server.wl;
const dbus = @import("dbus");
const Connection = dbus.Connection;
const wire = dbus.wire;
const decodeLocalPath = @import("../files/clipboard.zig").decodeLocalPath;
const a = std.heap.c_allocator;
const destination = "org.freedesktop.portal.Desktop";
const portal_path = "/org/freedesktop/portal/desktop";
const request_interface = "org.freedesktop.portal.Request";
const request_prefix = "/org/freedesktop/portal/desktop/request/";
const response_rule = "type='signal',sender='" ++ destination ++ "',interface='" ++ request_interface ++ "',member='Response'";

pub const Kind = enum { open, open_layer, save_as, save_project, save_jpeg, save_webp };
pub const Selection = union(enum) { canceled, failed, path: [:0]u8 };

pub const Chooser = struct {
    kind: Kind,
    loop: *wl.EventLoop,
    opener: dbus.Opener = .{},
    conn: ?*Connection = null,
    predicted_path: [256]u8 = undefined,
    predicted_len: usize = 0,
    actual_path: ?[]u8 = null,
    portal_sender: ?[]u8 = null,
    early: ?Early = null,
    result: ?Selection = null,
    started_at: i64,
    token: [32]u8 = undefined,

    const Early = struct { sender: []u8, result: Selection };

    pub fn start(self: *Chooser, kind: Kind, address: []const u8, io: std.Io, now: i64) !void {
        const loop = try wl.EventLoop.create();
        errdefer loop.destroy();
        self.* = .{ .kind = kind, .loop = loop, .started_at = now };
        var random: [16]u8 = undefined;
        try io.randomSecure(&random);
        self.token = std.fmt.bytesToHex(random, .lower);
        try self.opener.start(a, loop, address, false, self, connected);
    }

    pub fn deinit(self: *Chooser) void {
        self.opener.cancel();
        if (self.conn) |conn| {
            if (self.result == null) {
                const path = self.actual_path orelse self.predicted_path[0..self.predicted_len];
                if (path.len != 0 and !conn.closed) {
                    var body: wire.Writer = .{ .allocator = a };
                    defer body.deinit();
                    _ = conn.callWithFlags(destination, path, request_interface, "Close", "", &body, null, null, 5000, 1) catch 0;
                    conn.flush() catch {};
                }
            }
            conn.on_disconnect = null;
            conn.destroy();
        }
        if (self.actual_path) |p| a.free(p);
        if (self.portal_sender) |s| a.free(s);
        if (self.early) |early| {
            a.free(early.sender);
            freeSelection(early.result);
        }
        if (self.result) |result| freeSelection(result);
        self.loop.destroy();
    }

    pub fn fd(self: *const Chooser) std.posix.fd_t {
        return self.loop.getFd();
    }

    pub fn dispatch(self: *Chooser) void {
        self.loop.dispatch(0) catch self.fail();
    }

    fn fail(self: *Chooser) void {
        if (self.result == null) self.result = .failed;
    }

    fn fromContext(ctx: ?*anyopaque) *Chooser {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn disconnected(ctx: ?*anyopaque) void {
        fromContext(ctx).fail();
    }

    fn connected(ctx: ?*anyopaque, result: anyerror!*Connection) void {
        const self = fromContext(ctx);
        const conn = result catch return self.fail();
        self.conn = conn;
        conn.on_disconnect = .{ .owner = self, .callback = disconnected };
        _ = conn.hello(self, helloDone) catch return self.fail();
    }

    fn helloDone(ctx: ?*anyopaque, conn: *Connection, reply: Connection.Failure!wire.Message) void {
        const self = fromContext(ctx);
        const message = reply catch return self.fail();
        if (message.kind != .method_return) return self.fail();
        conn.registerSignal(.{
            .interface = request_interface,
            .member = "Response",
            .owner = self,
            .callback = response,
        }) catch return self.fail();
        _ = conn.addMatch(response_rule, self, matchDone) catch return self.fail();
    }

    fn matchDone(ctx: ?*anyopaque, conn: *Connection, reply: Connection.Failure!wire.Message) void {
        const self = fromContext(ctx);
        const message = reply catch return self.fail();
        if (message.kind != .method_return) return self.fail();
        self.request(conn) catch self.fail();
    }

    fn request(self: *Chooser, conn: *Connection) !void {
        const unique = conn.unique_name orelse return error.NoUniqueName;
        if (unique.len < 2 or unique[0] != ':') return error.InvalidUniqueName;
        const path = try std.fmt.bufPrint(&self.predicted_path, request_prefix ++ "{s}/paint_{s}", .{ unique[1..], &self.token });
        std.mem.replaceScalar(u8, path, '.', '_');
        self.predicted_len = path.len;

        var body: wire.Writer = .{ .allocator = a };
        defer body.deinit();
        try requestBody(&body, self.kind, &self.token);
        _ = try conn.call(destination, portal_path, "org.freedesktop.portal.FileChooser", if (self.kind == .open or self.kind == .open_layer) "OpenFile" else "SaveFile", "ssa{sv}", &body, self, requestDone, 10000);
    }

    fn requestDone(ctx: ?*anyopaque, _: *Connection, reply: Connection.Failure!wire.Message) void {
        const self = fromContext(ctx);
        const message = reply catch return self.fail();
        if (message.kind != .method_return or !std.mem.eql(u8, message.headers.signature, "o")) return self.fail();
        const sender = message.headers.sender orelse return self.fail();
        if (!wire.validUniqueName(sender)) return self.fail();
        var body = message.body;
        const path = body.objectPath() catch return self.fail();
        if (!std.mem.startsWith(u8, path, request_prefix)) return self.fail();
        self.actual_path = a.dupe(u8, path) catch return self.fail();
        self.portal_sender = a.dupe(u8, sender) catch return self.fail();
        if (self.early) |early| {
            if (std.mem.eql(u8, path, self.predicted_path[0..self.predicted_len]) and std.mem.eql(u8, sender, early.sender)) {
                self.result = early.result;
                a.free(early.sender);
                self.early = null;
            }
        }
    }

    fn response(ctx: ?*anyopaque, _: *Connection, message: wire.Message) !void {
        const self = fromContext(ctx);
        if (self.result != null or !std.mem.eql(u8, message.headers.signature, "ua{sv}")) return;
        const path = message.headers.path orelse return;
        const sender = message.headers.sender orelse return;
        if (self.actual_path) |actual| {
            if (!std.mem.eql(u8, path, actual) or !std.mem.eql(u8, sender, self.portal_sender orelse return)) return;
            self.result = parseResponse(message.body) catch .failed;
        } else if (self.early == null and std.mem.eql(u8, path, self.predicted_path[0..self.predicted_len])) {
            self.early = .{ .sender = try a.dupe(u8, sender), .result = parseResponse(message.body) catch .failed };
        }
    }
};

/// FileChooser wire body (ssa{sv}). Keep both supported formats visible when
/// opening. Saving a layered project and exporting a flattened PNG are
/// separate operations with unambiguous default names and filters.
fn requestBody(body: *wire.Writer, kind: Kind, token: *const [32]u8) !void {
    // No desktop-specific window identifier is required by the portal.
    try body.string("");
    try body.string(switch (kind) {
        .open => "Open Image or Project",
        .open_layer => "Import PNG into a layer",
        .save_as => "Export PNG",
        .save_jpeg => "Export JPEG",
        .save_webp => "Export WebP",
        .save_project => "Save Paint Project",
    });
    const options = try body.beginArray(8);
    try body.alignTo(8);
    try body.string("handle_token");
    try body.variant("s");
    var token_buf: [38]u8 = undefined;
    try body.string(try std.fmt.bufPrint(&token_buf, "paint_{s}", .{token}));
    if (kind != .open and kind != .open_layer) {
        try body.alignTo(8);
        try body.string("current_name");
        try body.variant("s");
        try body.string(switch (kind) {
            .open, .open_layer => unreachable,
            .save_as => "drawing.png",
            .save_project => "drawing.rpaint",
            .save_jpeg => "drawing.jpg",
            .save_webp => "drawing.webp",
        });
    }
    try body.alignTo(8);
    try body.string("filters");
    try body.variant("a(sa(us))");
    const filters = try body.beginArray(8);
    try body.alignTo(8);
    try body.string(switch (kind) {
        .open => "Paint projects and PNG images",
        .open_layer, .save_as => "PNG images",
        .save_jpeg => "JPEG images",
        .save_webp => "WebP images",
        .save_project => "Paint projects",
    });
    const rules = try body.beginArray(8);
    if (kind != .save_project) {
        try body.alignTo(8);
        try body.uint32(1); // MIME type.
        try body.string(switch (kind) {
            .open, .open_layer, .save_as => "image/png",
            .save_project => unreachable,
            .save_jpeg => "image/jpeg",
            .save_webp => "image/webp",
        });
    }
    if (kind == .open or kind == .save_project) {
        // This native extension has no registered MIME type yet.
        try body.alignTo(8);
        try body.uint32(0); // Glob pattern.
        try body.string("*.rpaint");
    }
    try body.endArray(rules);
    try body.endArray(filters);
    try body.endArray(options);
}

pub fn freeSelection(selection: Selection) void {
    if (selection == .path) a.free(selection.path);
}

fn parseResponse(reader: wire.Reader) !Selection {
    var body = reader;
    const code = try body.uint32();
    if (code == 1) return .canceled;
    if (code != 0) return .failed;
    var results = try body.array(8);
    while (results.offset < results.bytes.len) {
        try results.alignTo(8);
        const key = try results.string();
        const sig = try results.variant();
        if (!std.mem.eql(u8, key, "uris")) {
            try results.skip(sig);
            continue;
        }
        if (!std.mem.eql(u8, sig, "as")) return error.InvalidPortalResult;
        var uris = try results.array(4);
        const uri = try uris.string();
        try uris.done();
        if (uri.len > 16384) return error.InvalidPortalResult;
        const path = try decodeLocalPath(a, uri);
        defer a.free(path);
        return .{ .path = try a.dupeSentinel(u8, path, 0) };
    }
    return error.MissingPortalUri;
}

fn responseBody(writer: *wire.Writer, code: u32, uris: []const []const u8) !wire.Reader {
    try writer.uint32(code);
    const options = try writer.beginArray(8);
    if (uris.len > 0) {
        try writer.alignTo(8);
        try writer.string("uris");
        try writer.variant("as");
        const array = try writer.beginArray(4);
        for (uris) |uri| try writer.string(uri);
        try writer.endArray(array);
    }
    try writer.endArray(options);
    return .{ .bytes = writer.bytes.items, .endian = writer.endian };
}

test "cancellation is distinct from a missing or failed file selection" {
    var writer: wire.Writer = .{ .allocator = std.testing.allocator };
    defer writer.deinit();
    try std.testing.expect((try parseResponse(try responseBody(&writer, 1, &.{}))) == .canceled);
    writer.bytes.clearRetainingCapacity();
    try std.testing.expect((try parseResponse(try responseBody(&writer, 2, &.{}))) == .failed);
    writer.bytes.clearRetainingCapacity();
    try std.testing.expectError(error.MissingPortalUri, parseResponse(try responseBody(&writer, 0, &.{})));
}

test "one local URI preserves encoded spaces and rejects remote or multiple files" {
    var writer: wire.Writer = .{ .allocator = std.testing.allocator };
    defer writer.deinit();
    const chosen = try parseResponse(try responseBody(&writer, 0, &.{"file:///tmp/drawing%20%231.png"}));
    defer freeSelection(chosen);
    try std.testing.expectEqualStrings("/tmp/drawing #1.png", chosen.path);
    writer.bytes.clearRetainingCapacity();
    try std.testing.expectError(error.NotLocalFile, parseResponse(try responseBody(&writer, 0, &.{"file://remote/drawing.png"})));
    writer.bytes.clearRetainingCapacity();
    try std.testing.expectError(error.InvalidMessage, parseResponse(try responseBody(&writer, 0, &.{ "file:///tmp/a.png", "file:///tmp/b.png" })));
}

test "portal open and save requests advertise the correct formats and names" {
    const t = std.testing;
    const token = "0123456789abcdef0123456789abcdef";
    for ([_]Kind{ .open, .open_layer, .save_as, .save_project, .save_jpeg, .save_webp }) |kind| {
        var writer: wire.Writer = .{ .allocator = t.allocator };
        defer writer.deinit();
        try requestBody(&writer, kind, token);
        var body: wire.Reader = .{ .bytes = writer.bytes.items };
        try t.expectEqualStrings("", try body.string());
        try t.expectEqualStrings(switch (kind) {
            .open => "Open Image or Project",
            .open_layer => "Import PNG into a layer",
            .save_as => "Export PNG",
            .save_jpeg => "Export JPEG",
            .save_webp => "Export WebP",
            .save_project => "Save Paint Project",
        }, try body.string());
        var options = try body.array(8);
        try body.done();
        try options.alignTo(8);
        try t.expectEqualStrings("handle_token", try options.string());
        try t.expectEqualStrings("s", try options.variant());
        try t.expectEqualStrings("paint_" ++ token, try options.string());
        if (kind != .open and kind != .open_layer) {
            try options.alignTo(8);
            try t.expectEqualStrings("current_name", try options.string());
            try t.expectEqualStrings("s", try options.variant());
            try t.expectEqualStrings(switch (kind) {
                .open, .open_layer => unreachable,
                .save_as => "drawing.png",
                .save_project => "drawing.rpaint",
                .save_jpeg => "drawing.jpg",
                .save_webp => "drawing.webp",
            }, try options.string());
        }
        try options.alignTo(8);
        try t.expectEqualStrings("filters", try options.string());
        try t.expectEqualStrings("a(sa(us))", try options.variant());
        var filters = try options.array(8);
        try options.done();
        try filters.alignTo(8);
        try t.expectEqualStrings(switch (kind) {
            .open => "Paint projects and PNG images",
            .open_layer, .save_as => "PNG images",
            .save_jpeg => "JPEG images",
            .save_webp => "WebP images",
            .save_project => "Paint projects",
        }, try filters.string());
        var rules = try filters.array(8);
        try filters.done();
        if (kind != .save_project) {
            try rules.alignTo(8);
            try t.expectEqual(@as(u32, 1), try rules.uint32());
            try t.expectEqualStrings(switch (kind) {
                .open, .open_layer, .save_as => "image/png",
                .save_project => unreachable,
                .save_jpeg => "image/jpeg",
                .save_webp => "image/webp",
            }, try rules.string());
        }
        if (kind == .open or kind == .save_project) {
            try rules.alignTo(8);
            try t.expectEqual(@as(u32, 0), try rules.uint32());
            try t.expectEqualStrings("*.rpaint", try rules.string());
        }
        try rules.done();
    }
}
