//! Freedesktop application activation wire contract shared by launch hosts.
const std = @import("std");
const Allocator = std.mem.Allocator;
const dbus = @import("dbus");
const wire = dbus.wire;

pub fn activateApplication(allocator: Allocator, conn: *dbus.Connection, id: []const u8, uris: []const []const u8, token: ?[]const u8, owner: ?*anyopaque, callback: dbus.Connection.Callback) !void {
    return activateWithTimeout(allocator, conn, id, uris, token, owner, callback, 5000);
}

pub fn activateWithTimeout(allocator: Allocator, conn: *dbus.Connection, id: []const u8, uris: []const []const u8, token: ?[]const u8, owner: ?*anyopaque, callback: dbus.Connection.Callback, timeout_ms: u32) !void {
    const name = trimDesktopSuffix(id);
    const path = try makeObjectPath(allocator, name);
    defer allocator.free(path);
    var body = wire.Writer{ .allocator = allocator };
    defer body.deinit();
    try writeActivationBody(&body, uris, token);
    _ = try conn.call(name, path, "org.freedesktop.Application", if (uris.len == 0) "Activate" else "Open", if (uris.len == 0) "a{sv}" else "asa{sv}", &body, owner, callback, timeout_ms);
}

fn writeActivationBody(body: *wire.Writer, uris: []const []const u8, token: ?[]const u8) !void {
    if (uris.len != 0) {
        const list = try body.beginArray(4);
        for (uris) |uri| try body.string(uri);
        try body.endArray(list);
    }
    const dict = try body.beginArray(8);
    if (token) |value| {
        inline for (.{ "activation-token", "desktop-startup-id" }) |key| {
            try body.alignTo(8);
            try body.string(key);
            try body.variant("s");
            try body.string(value);
        }
    }
    try body.endArray(dict);
}

pub fn trimDesktopSuffix(id: []const u8) []const u8 {
    if (std.mem.endsWith(u8, id, ".desktop")) {
        return id[0 .. id.len - ".desktop".len];
    }
    return id;
}

fn makeObjectPath(allocator: Allocator, service_name: []const u8) ![]const u8 {
    const out = try allocator.alloc(u8, service_name.len + 1);
    out[0] = '/';
    for (service_name, 0..) |char, i| {
        out[i + 1] = switch (char) {
            '.' => '/',
            '-' => '_',
            else => char,
        };
    }
    return out;
}

test "application object path converts dashes and dots" {
    const path = try makeObjectPath(std.testing.allocator, "org.example.Photo-Viewer");
    defer std.testing.allocator.free(path);
    try std.testing.expectEqualStrings("/org/example/Photo_Viewer", path);
}

test "application Activate and Open bodies carry activation platform data" {
    const a = std.testing.allocator;
    inline for (.{ false, true }) |open| {
        var body = wire.Writer{ .allocator = a };
        defer body.deinit();
        try writeActivationBody(&body, if (open) &.{"file:///tmp/a%20b"} else &.{}, "token");
        var encoded = try wire.encode(a, .method_call, 0, 1, .{
            .path = "/org/example/App",
            .member = if (open) "Open" else "Activate",
            .signature = if (open) "asa{sv}" else "a{sv}",
        }, &body);
        defer encoded.deinit();
        var reader = (try wire.decode(encoded.bytes.items)).body;
        if (open) {
            var uris = try reader.array(4);
            try std.testing.expectEqualStrings("file:///tmp/a%20b", try uris.string());
            try uris.done();
        }
        var dict = try reader.array(8);
        inline for (.{ "activation-token", "desktop-startup-id" }) |key| {
            try dict.alignTo(8);
            try std.testing.expectEqualStrings(key, try dict.string());
            try std.testing.expectEqualStrings("s", try dict.signature());
            try std.testing.expectEqualStrings("token", try dict.string());
        }
        try dict.done();
        try reader.done();
    }
}
