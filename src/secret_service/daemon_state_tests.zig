const std = @import("std");
const model = @import("daemon_state.zig");
const service_path = model.service_path;
const collection_path = model.collection_path;
const default_path = model.default_path;
const service_interface = model.service_interface;
const collection_interface = model.collection_interface;
const properties_interface = model.properties_interface;
const item_prefix = collection_path ++ "/";
const test_wire = @import("../dbus/wire.zig");
const TestState = model.StateType(test_wire);

fn call(state: *TestState, path: []const u8, iface: []const u8, member: []const u8, sig: []const u8, body: *test_wire.Writer, out: *test_wire.Writer) ![]const u8 {
    var packet = try test_wire.encode(std.testing.allocator, .method_call, 0, 1, .{
        .path = path,
        .interface = iface,
        .member = member,
        .sender = ":1.25",
        .signature = sig,
    }, body);
    defer packet.deinit();
    return state.handle(try test_wire.decode(packet.bytes.items), out);
}

const sample_password = "synthetic daemon-state test password";
const sample_value = "synthetic daemon-state item value";

test "vault-backed metadata reopens and disappears behind a collection lock" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "vault", .fromMode(0o700));
    const dir = try tmp.dir.openDir(io, "vault", .{ .follow_symlinks = false });
    defer dir.close(io);
    {
        var state = try TestState.init(dir, io, a);
        defer state.deinit();
        try std.testing.expect(state.isLocked());
        try state.initialize(sample_password);
        _ = try state.store.create(.{
            .label = "Synthetic",
            .content_type = "text/plain",
            .value = sample_value,
            .attributes = &.{.{ .name = "fixture", .value = "daemon" }},
        });
    }
    var state = try TestState.init(dir, io, a);
    defer state.deinit();
    try std.testing.expect(state.isLocked());
    var input: test_wire.Writer = .{ .allocator = a };
    defer input.deinit();
    var output: test_wire.Writer = .{ .allocator = a };
    defer output.deinit();
    try input.string(collection_interface);
    try input.string("Locked");
    try std.testing.expectEqualStrings("v", try call(&state, default_path, properties_interface, "Get", "ss", &input, &output));
    var reply: test_wire.Reader = .{ .bytes = output.bytes.items };
    try std.testing.expectEqualStrings("b", try reply.variant());
    try std.testing.expect(try reply.boolean());
    try reply.done();

    input.bytes.clearRetainingCapacity();
    output.bytes.clearRetainingCapacity();
    const q = try input.beginArray(8);
    try input.alignTo(8);
    try input.string("fixture");
    try input.string("daemon");
    try input.endArray(q);
    try std.testing.expectError(error.VaultLocked, call(&state, service_path, service_interface, "SearchItems", "a{ss}", &input, &output));
    try std.testing.expectEqual(@as(usize, 0), output.bytes.items.len);
    var negotiation: test_wire.Writer = .{ .allocator = a };
    defer negotiation.deinit();
    try negotiation.string("plain");
    try negotiation.variant("s");
    try negotiation.string("");
    try std.testing.expectError(error.NotSupported, call(&state, service_path, service_interface, "OpenSession", "sv", &negotiation, &output));
    try std.testing.expectEqual(@as(usize, 0), output.bytes.items.len);
    try state.unlock(sample_password);
    const synthetic_session_key: [16]u8 = @splat(0x21);
    const retired_session = try state.sessions.insert(":1.38", &synthetic_session_key);
    const live_session = try state.sessions.insert(":1.25", &synthetic_session_key);
    state.retire(":1.38");
    try std.testing.expectError(error.NoSession, state.sessions.lookup(":1.38", retired_session));
    _ = try state.sessions.lookup(":1.25", live_session);
    try std.testing.expectEqualStrings("aoao", try call(&state, service_path, service_interface, "SearchItems", "a{ss}", &input, &output));
    reply = .{ .bytes = output.bytes.items };
    var found = try reply.array(4);
    try std.testing.expectEqualStrings(item_prefix ++ "1", try found.objectPath());
    try found.done();
    try (try reply.array(4)).done();
    try reply.done();
    try std.testing.expect(std.mem.indexOf(u8, output.bytes.items, sample_value) == null);

    // Bounded, exact dictionary matching rejects duplicate attributes.
    input.bytes.clearRetainingCapacity();
    output.bytes.clearRetainingCapacity();
    const duplicate = try input.beginArray(8);
    for ([_][]const u8{ "daemon", "other" }) |value| {
        try input.alignTo(8);
        try input.string("fixture");
        try input.string(value);
    }
    try input.endArray(duplicate);
    try std.testing.expectError(error.InvalidSnapshot, call(&state, service_path, service_interface, "SearchItems", "a{ss}", &input, &output));
    try std.testing.expectEqual(@as(usize, 0), output.bytes.items.len);

    // Empty Lock requests never lock the collection.
    input.bytes.clearRetainingCapacity();
    try input.endArray(try input.beginArray(4));
    try std.testing.expectEqualStrings("aoo", try call(&state, service_path, service_interface, "Lock", "ao", &input, &output));
    try std.testing.expect(!state.isLocked());

    input.bytes.clearRetainingCapacity();
    output.bytes.clearRetainingCapacity();
    const invalid = try input.beginArray(4);
    try input.objectPath(collection_path);
    try input.objectPath("/unknown");
    try input.endArray(invalid);
    try std.testing.expectError(error.InvalidArguments, call(&state, service_path, service_interface, "Lock", "ao", &input, &output));
    try std.testing.expect(!state.isLocked());

    input.bytes.clearRetainingCapacity();
    const locked = try input.beginArray(4);
    try input.objectPath(default_path);
    try input.objectPath(collection_path);
    try input.endArray(locked);
    try std.testing.expectEqualStrings("aoo", try call(&state, service_path, service_interface, "Lock", "ao", &input, &output));
    try std.testing.expect(state.isLocked());
    reply = .{ .bytes = output.bytes.items };
    var locked_paths = try reply.array(4);
    try std.testing.expectEqualStrings(collection_path, try locked_paths.objectPath());
    try locked_paths.done();
    try std.testing.expectEqualStrings("/", try reply.objectPath());
    try reply.done();
    try std.testing.expectError(error.VaultLocked, state.store.get(1));
    try std.testing.expectError(error.NoSession, state.sessions.lookup(":1.25", live_session));
}
