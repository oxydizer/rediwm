//! Pure decoder for read-only queries to the D-Bus daemon. No provider calls.
const std = @import("std");
const wire = @import("dbus").wire;
const policy = @import("provider_policy.zig");

pub const service_name = "org.freedesktop.secrets";
pub const Status = enum { idle, checking, running, activatable, absent, unavailable };

/// Discovery cannot identify a RediWM owner by name alone. Treat any owner
/// as external until the separate launcher verifies its own connection.
pub fn availability(status: Status) policy.Availability {
    return switch (status) {
        .idle, .checking, .unavailable => .unknown,
        .running => .external_running,
        .activatable => .external_activatable,
        .absent => .none,
    };
}

pub fn hasOwner(message: wire.Message) !bool {
    if (message.kind != .method_return or !std.mem.eql(u8, message.headers.signature, "b")) return error.InvalidReply;
    var body = message.body;
    const found = try body.boolean();
    try body.done();
    return found;
}

pub fn isActivatable(message: wire.Message) !bool {
    return isNameActivatable(message, service_name);
}

/// Internal caller selects a fixed service name; the disposable fixture uses
/// its own test name, never a standard provider claim.
pub fn isNameActivatable(message: wire.Message, name_to_check: []const u8) !bool {
    if (message.kind != .method_return or !std.mem.eql(u8, message.headers.signature, "as")) return error.InvalidReply;
    var body = message.body;
    var names = try body.array(4);
    var found = false;
    while (names.offset < names.bytes.len) {
        const name = try names.string();
        found = found or std.mem.eql(u8, name, name_to_check);
    }
    try body.done();
    return found;
}

pub fn classify(has_owner: bool, activatable: bool) Status {
    return if (has_owner) .running else if (activatable) .activatable else .absent;
}

fn reply(signature: []const u8, body: []const u8) wire.Message {
    return .{ .kind = .method_return, .serial = 1, .headers = .{ .signature = signature }, .body = .{ .bytes = body } };
}

test "provider discovery validates complete bus replies" {
    const a = std.testing.allocator;
    var body: wire.Writer = .{ .allocator = a };
    defer body.deinit();
    try body.boolean(false);
    try std.testing.expect(!try hasOwner(reply("b", body.bytes.items)));
    try std.testing.expectError(error.InvalidReply, hasOwner(reply("s", body.bytes.items)));
    try body.byte(0);
    try std.testing.expectError(error.InvalidMessage, hasOwner(reply("b", body.bytes.items)));

    body.bytes.clearRetainingCapacity();
    const array = try body.beginArray(4);
    try body.string("org.example.Unsupported");
    try body.string(service_name);
    try body.endArray(array);
    try std.testing.expect(try isActivatable(reply("as", body.bytes.items)));
    body.bytes.clearRetainingCapacity();
    const empty = try body.beginArray(4);
    try body.endArray(empty);
    try std.testing.expect(!try isActivatable(reply("as", body.bytes.items)));
}

test "only a complete negative probe permits fallback startup" {
    try std.testing.expectEqual(Status.running, classify(true, true));
    try std.testing.expectEqual(Status.running, classify(true, false));
    try std.testing.expectEqual(Status.activatable, classify(false, true));
    try std.testing.expectEqual(Status.absent, classify(false, false));
    try std.testing.expectEqual(policy.Startup.wait_for_probe, policy.startup(true, availability(.unavailable), true));
    try std.testing.expectEqual(policy.Startup.leave_external_provider, policy.startup(true, availability(.running), true));
    try std.testing.expectEqual(policy.Startup.leave_external_provider, policy.startup(true, availability(.activatable), true));
    try std.testing.expectEqual(policy.Startup.start_without_replacing, policy.startup(true, availability(.absent), true));
}
