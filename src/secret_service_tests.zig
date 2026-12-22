const std = @import("std");
const wire = @import("dbus/wire.zig");
const fixture = @import("secret_service/fixture.zig");
const State = fixture.StateType(wire);

fn writer() wire.Writer {
    return .{ .allocator = std.testing.allocator };
}

fn call(state: *State, sender: []const u8, path: []const u8, iface: []const u8, member: []const u8, sig: []const u8, body: *wire.Writer, out: *wire.Writer) ![]const u8 {
    var packet = try wire.encode(std.testing.allocator, .method_call, 0, 1, .{
        .path = path,
        .interface = iface,
        .member = member,
        .sender = sender,
        .signature = sig,
    }, body);
    defer packet.deinit();
    return state.handle(try wire.decode(packet.bytes.items), out);
}

fn open(state: *State, sender: []const u8, out: *wire.Writer) ![]const u8 {
    var body = writer();
    defer body.deinit();
    try body.string("plain");
    try body.variant("s");
    try body.string("");
    try std.testing.expectEqualStrings("vo", try call(state, sender, fixture.service_path, fixture.service_interface, "OpenSession", "sv", &body, out));
    var reply = wire.Reader{ .bytes = out.bytes.items };
    try std.testing.expectEqualStrings("s", try reply.variant());
    try std.testing.expectEqualStrings("", try reply.string());
    const path = try reply.objectPath();
    try reply.done();
    return path;
}

fn writeAttributes(body: *wire.Writer) !void {
    const attrs = try body.beginArray(8);
    try body.alignTo(8);
    try body.string("fixture-id");
    try body.string("round-trip");
    try body.endArray(attrs);
}

fn create(state: *State, session: []const u8, value: []const u8, replace: bool, out: *wire.Writer) ![]const u8 {
    var body = writer();
    defer body.deinit();
    const props = try body.beginArray(8);
    try body.alignTo(8);
    try body.string("org.freedesktop.Secret.Item.Label");
    try body.variant("s");
    try body.string("Synthetic test item");
    try body.alignTo(8);
    try body.string("org.freedesktop.Secret.Item.Attributes");
    try body.variant("a{ss}");
    try writeAttributes(&body);
    try body.endArray(props);
    try body.alignTo(8);
    try body.objectPath(session);
    try body.endArray(try body.beginArray(1));
    const data = try body.beginArray(1);
    try body.raw(value);
    try body.endArray(data);
    try body.string("application/octet-stream");
    try body.boolean(replace);

    try std.testing.expectEqualStrings("oo", try call(state, ":1.25", fixture.default_path, fixture.collection_interface, "CreateItem", "a{sv}(oayays)b", &body, out));
    var reply = wire.Reader{ .bytes = out.bytes.items };
    const path = try reply.objectPath();
    try std.testing.expectEqualStrings("/", try reply.objectPath());
    try reply.done();
    return path;
}

fn get(state: *State, sender: []const u8, session: []const u8, item: []const u8, out: *wire.Writer) ![]const u8 {
    var body = writer();
    defer body.deinit();
    const items = try body.beginArray(4);
    try body.objectPath(item);
    try body.objectPath(item); // The dictionary response must deduplicate paths.
    try body.endArray(items);
    try body.objectPath(session);

    try std.testing.expectEqualStrings("a{o(oayays)}", try call(state, sender, fixture.service_path, fixture.service_interface, "GetSecrets", "aoo", &body, out));
    var reply = wire.Reader{ .bytes = out.bytes.items };
    var entries = try reply.array(8);
    try std.testing.expectEqualStrings(item, try entries.objectPath());
    try entries.alignTo(8);
    try std.testing.expectEqualStrings(session, try entries.objectPath());
    try (try entries.array(1)).done();
    const value = try entries.array(1);
    try std.testing.expectEqualStrings("application/octet-stream", try entries.string());
    try entries.done();
    try reply.done();
    return value.bytes[value.offset..];
}

test "service alias, search and replacement round trip through real D-Bus frames" {
    var state: State = .{};
    defer state.deinit();
    var alias = writer();
    defer alias.deinit();
    try alias.string("default");
    var alias_reply = writer();
    defer alias_reply.deinit();
    try std.testing.expectEqualStrings("o", try call(&state, ":1.25", fixture.service_path, fixture.service_interface, "ReadAlias", "s", &alias, &alias_reply));
    var alias_reader = wire.Reader{ .bytes = alias_reply.bytes.items };
    try std.testing.expectEqualStrings(fixture.collection_path, try alias_reader.objectPath());

    var opened = writer();
    defer opened.deinit();
    const session = try open(&state, ":1.25", &opened);

    var created = writer();
    defer created.deinit();
    const item = try create(&state, session, "first\x00fixture", false, &created);

    var query = writer();
    defer query.deinit();
    try writeAttributes(&query);
    var found = writer();
    defer found.deinit();
    try std.testing.expectEqualStrings("aoao", try call(&state, ":1.25", fixture.service_path, fixture.service_interface, "SearchItems", "a{ss}", &query, &found));
    var reply = wire.Reader{ .bytes = found.bytes.items };
    var hits = try reply.array(4);
    try std.testing.expectEqualStrings(item, try hits.objectPath());
    try hits.done();
    try (try reply.array(4)).done();
    try reply.done();

    var replaced = writer();
    defer replaced.deinit();
    try std.testing.expectEqualStrings(item, try create(&state, session, "second\x00fixture", true, &replaced));
    var fetched = writer();
    defer fetched.deinit();
    try std.testing.expectEqualStrings("second\x00fixture", try get(&state, ":1.25", session, item, &fetched));
}

test "foreign and retired session handles do not read items" {
    var state: State = .{};
    defer state.deinit();
    var opened = writer();
    defer opened.deinit();
    const session = try open(&state, ":1.25", &opened);
    var created = writer();
    defer created.deinit();
    const item = try create(&state, session, "synthetic", false, &created);

    var fetched = writer();
    defer fetched.deinit();
    try std.testing.expectError(error.NoSession, get(&state, ":1.26", session, item, &fetched));
    try std.testing.expectEqual(@as(usize, 0), fetched.bytes.items.len);
    state.retire(":1.25");
    try std.testing.expectError(error.NoSession, get(&state, ":1.25", session, item, &fetched));
    var reopened = writer();
    defer reopened.deinit();
    const next = try open(&state, ":1.27", &reopened);
    try std.testing.expect(!std.mem.eql(u8, session, next));
    try std.testing.expectEqualStrings("synthetic", try get(&state, ":1.27", next, item, &fetched));
}

test "session quota is bounded and released on disconnect" {
    var state: State = .{};
    defer state.deinit();
    var reply = writer();
    defer reply.deinit();
    for (0..fixture.max_sessions) |_| {
        reply.bytes.clearRetainingCapacity();
        _ = try open(&state, ":1.25", &reply);
    }
    reply.bytes.clearRetainingCapacity();
    try std.testing.expectError(error.LimitExceeded, open(&state, ":1.26", &reply));
    state.retire(":1.25");
    _ = try open(&state, ":1.26", &reply);
}

test "bad signatures and unsupported transfer do not allocate a session" {
    var state: State = .{};
    defer state.deinit();
    var request = writer();
    defer request.deinit();
    var reply = writer();
    defer reply.deinit();
    try std.testing.expectError(error.InvalidArguments, call(&state, ":1.25", fixture.service_path, fixture.service_interface, "OpenSession", "", &request, &reply));
    try request.string("unsupported-for-fixture");
    try request.variant("s");
    try request.string("");
    try std.testing.expectError(error.NotSupported, call(&state, ":1.25", fixture.service_path, fixture.service_interface, "OpenSession", "sv", &request, &reply));
    try std.testing.expectEqual(@as(u64, 1), state.next_id);
}

test "oversized replacement fails without changing the stored item" {
    var state: State = .{};
    defer state.deinit();
    var opened = writer();
    defer opened.deinit();
    const session = try open(&state, ":1.25", &opened);
    var created = writer();
    defer created.deinit();
    const item = try create(&state, session, "original", false, &created);

    var rejected = writer();
    defer rejected.deinit();
    const oversized: [2049]u8 = @splat('X');
    try std.testing.expectError(error.LimitExceeded, create(&state, session, &oversized, true, &rejected));
    try std.testing.expectEqual(@as(usize, 0), rejected.bytes.items.len);
    var fetched = writer();
    defer fetched.deinit();
    try std.testing.expectEqualStrings("original", try get(&state, ":1.25", session, item, &fetched));
}
