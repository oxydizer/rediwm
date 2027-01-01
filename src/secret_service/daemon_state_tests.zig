const std = @import("std");
const model = @import("daemon_state.zig");
const service_path = model.service_path;
const collection_path = model.collection_path;
const default_path = model.default_path;
const service_interface = model.service_interface;
const collection_interface = model.collection_interface;
const properties_interface = model.properties_interface;
const item_prefix = collection_path ++ "/";
const test_wire = @import("dbus").wire;
const TestState = model.StateType(test_wire);

fn callFrom(state: *TestState, sender: []const u8, path: []const u8, iface: []const u8, member: []const u8, sig: []const u8, body: *test_wire.Writer, out: *test_wire.Writer) ![]const u8 {
    var packet = try test_wire.encode(std.testing.allocator, .method_call, 0, 1, .{
        .path = path,
        .interface = iface,
        .member = member,
        .sender = sender,
        .signature = sig,
    }, body);
    defer packet.deinit();
    return state.handle(try test_wire.decode(packet.bytes.items), out);
}

fn call(state: *TestState, path: []const u8, iface: []const u8, member: []const u8, sig: []const u8, body: *test_wire.Writer, out: *test_wire.Writer) ![]const u8 {
    return callFrom(state, ":1.25", path, iface, member, sig, body, out);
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

test "encoded private session negotiation checks owner and retires on lock" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "vault", .fromMode(0o700));
    const dir = try tmp.dir.openDir(io, "vault", .{ .follow_symlinks = false });
    defer dir.close(io);
    var state = try TestState.init(dir, io, a);
    defer state.deinit();
    var input: test_wire.Writer = .{ .allocator = a };
    defer input.deinit();
    var output: test_wire.Writer = .{ .allocator = a };
    defer output.deinit();
    var empty: test_wire.Writer = .{ .allocator = a };
    defer empty.deinit();
    try input.string(@import("session_handshake.zig").algorithm);
    try input.variant("ay");
    const arr = try input.beginArray(1);
    try input.byte(2); // deliberately non-secret synthetic peer
    try input.endArray(arr);
    try std.testing.expectError(error.VaultLocked, call(&state, service_path, service_interface, "OpenSession", "sv", &input, &output));
    state.negotiate_locked = true;
    try std.testing.expectEqualStrings("vo", try call(&state, service_path, service_interface, "OpenSession", "sv", &input, &output));
    try std.testing.expect(state.isLocked());
    try std.testing.expectError(error.NoSession, state.sessions.lookup(":2.8", 1));
    try std.testing.expectError(error.VaultLocked, state.store.get(1));
    try state.initialize(sample_password);
    var reply: test_wire.Reader = .{ .bytes = output.bytes.items };
    try std.testing.expectEqualStrings("ay", try reply.variant());
    var public = try reply.array(1);
    _ = try public.take(128);
    try public.done();
    const path = try reply.objectPath();
    try std.testing.expectEqualStrings(model.session_prefix ++ "1", path);
    try reply.done();
    // Copy path before clearing the output writer.
    var path_buf: [128]u8 = undefined;
    @memcpy(path_buf[0..path.len], path);
    const owned_path = path_buf[0..path.len];
    output.bytes.clearRetainingCapacity();
    try std.testing.expectError(error.NoSession, callFrom(&state, ":2.8", owned_path, model.session_interface, "Close", "", &empty, &output));
    _ = try state.sessions.lookup(":1.25", 1);
    try std.testing.expectEqualStrings("", try call(&state, owned_path, model.session_interface, "Close", "", &empty, &output));
    try std.testing.expectError(error.NoSession, state.sessions.lookup(":1.25", 1));
    try std.testing.expectError(error.NoSession, call(&state, owned_path, model.session_interface, "Close", "", &empty, &output));
    for (0..@import("session_registry.zig").max_per_owner) |_| {
        output.bytes.clearRetainingCapacity();
        _ = try call(&state, service_path, service_interface, "OpenSession", "sv", &input, &output);
    }
    output.bytes.clearRetainingCapacity();
    try std.testing.expectError(error.LimitExceeded, call(&state, service_path, service_interface, "OpenSession", "sv", &input, &output));
    // A lock retires every live session, including earlier IDs.
    state.lock();
    var ids: [@import("session_registry.zig").max_sessions]u64 = undefined;
    try std.testing.expectEqual(@as(usize, 0), state.sessions.activeIds(&ids).len);
}

test "encrypted read replies are bound to the session owner and never contain plaintext" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "vault", .fromMode(0o700));
    const dir = try tmp.dir.openDir(io, "vault", .{ .follow_symlinks = false });
    defer dir.close(io);
    var state = try TestState.init(dir, io, a);
    defer state.deinit();
    try state.initialize(sample_password);
    const item = try state.store.create(.{
        .label = "Synthetic read",
        .content_type = "application/octet-stream",
        .value = "synthetic\x00\xffbinary reply",
        .attributes = &.{},
    });
    try std.testing.expectEqual(@as(u64, 1), item);
    const key: [16]u8 = @splat(0x33);
    const session_id = try state.sessions.insert(":1.25", &key);
    try std.testing.expectEqual(@as(u64, 1), session_id);
    var input: test_wire.Writer = .{ .allocator = a };
    defer input.deinit();
    var output: test_wire.Writer = .{ .allocator = a };
    defer output.deinit();
    const array = try input.beginArray(4);
    try input.objectPath(item_prefix ++ "1");
    try input.objectPath(item_prefix ++ "99"); // Missing items yield no map entry.
    try input.endArray(array);
    try input.objectPath(model.session_prefix ++ "1");
    try std.testing.expectError(error.NoSession, callFrom(&state, ":1.26", service_path, service_interface, "GetSecrets", "aoo", &input, &output));
    try std.testing.expectEqual(@as(usize, 0), output.bytes.items.len);
    try std.testing.expectEqualStrings("a{o(oayays)}", try call(&state, service_path, service_interface, "GetSecrets", "aoo", &input, &output));
    var reply: test_wire.Reader = .{ .bytes = output.bytes.items };
    var map = try reply.array(8);
    try map.alignTo(8);
    try std.testing.expectEqualStrings(item_prefix ++ "1", try map.objectPath());
    try map.alignTo(8);
    try std.testing.expectEqualStrings(model.session_prefix ++ "1", try map.objectPath());
    var iv = try map.array(1);
    const iv_bytes = try iv.take(iv.bytes.len - iv.offset);
    try iv.done();
    var ciphertext = try map.array(1);
    const encrypted = try ciphertext.take(ciphertext.bytes.len - ciphertext.offset);
    try ciphertext.done();
    try std.testing.expectEqualStrings("application/octet-stream", try map.string());
    try map.done();
    try reply.done();
    var plaintext = try @import("session_cipher.zig").decrypt(&key, iv_bytes, encrypted);
    defer plaintext.deinit();
    try std.testing.expectEqualSlices(u8, "synthetic\x00\xffbinary reply", plaintext.value());
    try std.testing.expect(std.mem.indexOf(u8, output.bytes.items, plaintext.value()) == null);

    var duplicate: test_wire.Writer = .{ .allocator = a };
    defer duplicate.deinit();
    const duplicates = try duplicate.beginArray(4);
    try duplicate.objectPath(item_prefix ++ "1");
    try duplicate.objectPath(item_prefix ++ "1");
    try duplicate.endArray(duplicates);
    try duplicate.objectPath(model.session_prefix ++ "1");
    output.bytes.clearRetainingCapacity();
    try std.testing.expectError(error.InvalidArguments, call(&state, service_path, service_interface, "GetSecrets", "aoo", &duplicate, &output));
    try std.testing.expectEqual(@as(usize, 0), output.bytes.items.len);
    state.lock();
    try std.testing.expectError(error.NoSession, call(&state, service_path, service_interface, "GetSecrets", "aoo", &input, &output));
    try std.testing.expectEqual(@as(usize, 0), output.bytes.items.len);
}

fn createRequest(input: *test_wire.Writer, encrypted: *const @import("session_cipher.zig").Encrypted, replace: bool, malformed: bool) !void {
    input.bytes.clearRetainingCapacity();
    const props = try input.beginArray(8);
    try input.alignTo(8);
    try input.string("org.freedesktop.Secret.Item.Label");
    try input.variant("s");
    try input.string("Synthetic encrypted write");
    try input.alignTo(8);
    try input.string("org.freedesktop.Secret.Item.Attributes");
    try input.variant("a{ss}");
    const attrs = try input.beginArray(8);
    try input.alignTo(8);
    try input.string("fixture");
    try input.string("encrypted-write");
    try input.endArray(attrs);
    try input.endArray(props);
    try input.alignTo(8);
    try input.objectPath(model.session_prefix ++ "1");
    const iv = try input.beginArray(1);
    try input.raw(&encrypted.iv);
    try input.endArray(iv);
    const value = try input.beginArray(1);
    if (!malformed) try input.raw(encrypted.bytes);
    try input.endArray(value);
    try input.string("application/octet-stream");
    try input.boolean(replace);
}

test "encrypted CreateItem commits and replaces only exact attributes after owner validation" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    const cipher = @import("session_cipher.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "vault", .fromMode(0o700));
    const dir = try tmp.dir.openDir(io, "vault", .{ .follow_symlinks = false });
    defer dir.close(io);
    const key: [16]u8 = @splat(0x89);
    const initial = "synthetic first";
    const replacement = "synthetic replacement\x00\xff";
    {
        var state = try TestState.init(dir, io, a);
        defer state.deinit();
        try state.initialize(sample_password);
        // The existing item is a superset: it must never be selected as
        // the replacement for this exact dictionary.
        _ = try state.store.create(.{
            .label = "Superset",
            .content_type = "text/plain",
            .value = "unrelated synthetic value",
            .attributes = &.{ .{ .name = "fixture", .value = "encrypted-write" }, .{ .name = "extra", .value = "preserve" } },
        });
        _ = try state.sessions.insert(":1.25", &key);
        var input: test_wire.Writer = .{ .allocator = a };
        defer input.deinit();
        var output: test_wire.Writer = .{ .allocator = a };
        defer output.deinit();
        var packet = try cipher.encrypt(a, &key, initial);
        defer packet.deinit();
        try createRequest(&input, &packet, true, false);
        try std.testing.expectError(error.NoSession, callFrom(&state, ":1.26", collection_path, collection_interface, "CreateItem", "a{sv}(oayays)b", &input, &output));
        try std.testing.expectEqual(@as(usize, 0), output.bytes.items.len);
        try std.testing.expectError(error.NoSuchItem, state.store.get(2));
        try createRequest(&input, &packet, true, true);
        try std.testing.expectError(error.InvalidEncryptedValue, call(&state, collection_path, collection_interface, "CreateItem", "a{sv}(oayays)b", &input, &output));
        try std.testing.expectError(error.NoSuchItem, state.store.get(2));
        try createRequest(&input, &packet, true, false);
        try std.testing.expectEqualStrings("oo", try call(&state, collection_path, collection_interface, "CreateItem", "a{sv}(oayays)b", &input, &output));
        var reply: test_wire.Reader = .{ .bytes = output.bytes.items };
        try std.testing.expectEqualStrings(item_prefix ++ "2", try reply.objectPath());
        try std.testing.expectEqualStrings("/", try reply.objectPath());
        try reply.done();
        try std.testing.expectEqual(model.Change{ .created = 2 }, state.change.?);
        try std.testing.expectEqualSlices(u8, initial, (try state.store.get(2)).value);
        try std.testing.expectEqualStrings("unrelated synthetic value", (try state.store.get(1)).value);

        var next = try cipher.encrypt(a, &key, replacement);
        defer next.deinit();
        output.bytes.clearRetainingCapacity();
        try createRequest(&input, &next, true, false);
        try std.testing.expectEqualStrings("oo", try call(&state, default_path, collection_interface, "CreateItem", "a{sv}(oayays)b", &input, &output));
        reply = .{ .bytes = output.bytes.items };
        try std.testing.expectEqualStrings(item_prefix ++ "2", try reply.objectPath());
        try std.testing.expectEqualStrings("/", try reply.objectPath());
        try reply.done();
        try std.testing.expectEqual(model.Change{ .changed = 2 }, state.change.?);
        try std.testing.expectError(error.NoSuchItem, state.store.get(3));
        try std.testing.expectEqualSlices(u8, replacement, (try state.store.get(2)).value);
        // A client can explicitly request a duplicate. A later replacement
        // must refuse ambiguity and leave both existing records intact.
        output.bytes.clearRetainingCapacity();
        try createRequest(&input, &packet, false, false);
        _ = try call(&state, collection_path, collection_interface, "CreateItem", "a{sv}(oayays)b", &input, &output);
        try std.testing.expectEqualSlices(u8, initial, (try state.store.get(3)).value);
        output.bytes.clearRetainingCapacity();
        try createRequest(&input, &next, true, false);
        try std.testing.expectError(error.AmbiguousItem, call(&state, collection_path, collection_interface, "CreateItem", "a{sv}(oayays)b", &input, &output));
        try std.testing.expectEqual(@as(usize, 0), output.bytes.items.len);
        try std.testing.expectEqualSlices(u8, initial, (try state.store.get(3)).value);
        try std.testing.expectEqualSlices(u8, replacement, (try state.store.get(2)).value);
    }
    var reopened = try TestState.init(dir, io, a);
    defer reopened.deinit();
    try reopened.unlock(sample_password);
    try std.testing.expectEqualStrings("unrelated synthetic value", (try reopened.store.get(1)).value);
    try std.testing.expectEqualSlices(u8, replacement, (try reopened.store.get(2)).value);
    const ciphertext = try dir.readFileAlloc(io, "vault.bin", a, .limited(8192));
    defer a.free(ciphertext);
    try std.testing.expect(std.mem.indexOf(u8, ciphertext, replacement) == null);
}

test "stale encrypted write locks the vault and retires every session" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "vault", .fromMode(0o700));
    const dir = try tmp.dir.openDir(io, "vault", .{ .follow_symlinks = false });
    defer dir.close(io);
    var state = try TestState.init(dir, io, a);
    defer state.deinit();
    try state.initialize(sample_password);
    var other = try @import("vault_items.zig").ItemStore.init(dir, io, a);
    defer other.deinit();
    try other.unlock(sample_password);
    const key: [16]u8 = @splat(0x17);
    _ = try state.sessions.insert(":1.25", &key);
    _ = try state.sessions.insert(":1.26", &key);
    _ = try other.create(.{ .label = "Other writer", .content_type = "text/plain", .value = "winner", .attributes = &.{} });
    var input: test_wire.Writer = .{ .allocator = a };
    defer input.deinit();
    var output: test_wire.Writer = .{ .allocator = a };
    defer output.deinit();
    var encrypted = try @import("session_cipher.zig").encrypt(a, &key, "stale synthetic write");
    defer encrypted.deinit();
    try createRequest(&input, &encrypted, false, false);
    try std.testing.expectError(error.VaultChanged, call(&state, collection_path, collection_interface, "CreateItem", "a{sv}(oayays)b", &input, &output));
    // The fixture discards the prepared reply on failure.
    try std.testing.expect(state.isLocked());
    try std.testing.expectError(error.NoSession, state.sessions.lookup(":1.25", 1));
    try std.testing.expectError(error.NoSession, state.sessions.lookup(":1.26", 2));
    try state.unlock(sample_password);
    try std.testing.expectEqualStrings("winner", (try state.store.get(1)).value);
    try std.testing.expectError(error.NoSuchItem, state.store.get(2));
}

test "individual encrypted item operations preserve metadata and retire deleted IDs" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    const cipher = @import("session_cipher.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "vault", .fromMode(0o700));
    const dir = try tmp.dir.openDir(io, "vault", .{ .follow_symlinks = false });
    defer dir.close(io);
    var state = try TestState.init(dir, io, a);
    defer state.deinit();
    try state.initialize(sample_password);
    _ = try state.store.create(.{
        .label = "Synthetic metadata",
        .content_type = "text/plain",
        .value = "initial synthetic",
        .attributes = &.{.{ .name = "fixture", .value = "item-operations" }},
    });
    const key: [16]u8 = @splat(0xa3);
    _ = try state.sessions.insert(":1.25", &key);
    var input: test_wire.Writer = .{ .allocator = a };
    defer input.deinit();
    var output: test_wire.Writer = .{ .allocator = a };
    defer output.deinit();
    const item_path = item_prefix ++ "1";
    try input.string(model.item_interface);
    try input.string("Label");
    try std.testing.expectEqualStrings("v", try call(&state, item_path, properties_interface, "Get", "ss", &input, &output));
    var reply: test_wire.Reader = .{ .bytes = output.bytes.items };
    try std.testing.expectEqualStrings("s", try reply.variant());
    try std.testing.expectEqualStrings("Synthetic metadata", try reply.string());
    try reply.done();

    input.bytes.clearRetainingCapacity();
    output.bytes.clearRetainingCapacity();
    try input.objectPath(model.session_prefix ++ "1");
    try std.testing.expectError(error.NoSession, callFrom(&state, ":1.26", item_path, model.item_interface, "GetSecret", "o", &input, &output));
    try std.testing.expectEqualStrings("(oayays)", try call(&state, item_path, model.item_interface, "GetSecret", "o", &input, &output));
    reply = .{ .bytes = output.bytes.items };
    try reply.alignTo(8);
    try std.testing.expectEqualStrings(model.session_prefix ++ "1", try reply.objectPath());
    var iv = try reply.array(1);
    const iv_bytes = try iv.take(iv.bytes.len - iv.offset);
    var ciphertext = try reply.array(1);
    const encrypted = try ciphertext.take(ciphertext.bytes.len - ciphertext.offset);
    try std.testing.expectEqualStrings("text/plain", try reply.string());
    try reply.done();
    var decoded = try cipher.decrypt(&key, iv_bytes, encrypted);
    defer decoded.deinit();
    try std.testing.expectEqualStrings("initial synthetic", decoded.value());

    input.bytes.clearRetainingCapacity();
    output.bytes.clearRetainingCapacity();
    var packet = try cipher.encrypt(a, &key, "updated\x00\xffsynthetic");
    defer packet.deinit();
    try input.alignTo(8);
    try input.objectPath(model.session_prefix ++ "1");
    const iv_arr = try input.beginArray(1);
    try input.raw(&packet.iv);
    try input.endArray(iv_arr);
    const values = try input.beginArray(1);
    try input.raw(packet.bytes);
    try input.endArray(values);
    try input.string("application/octet-stream");
    try std.testing.expectError(error.NoSession, callFrom(&state, ":1.26", item_path, model.item_interface, "SetSecret", "(oayays)", &input, &output));
    try std.testing.expectEqualStrings("initial synthetic", (try state.store.get(1)).value);
    try std.testing.expectEqualStrings("", try call(&state, item_path, model.item_interface, "SetSecret", "(oayays)", &input, &output));
    try std.testing.expectEqual(model.Change{ .changed = 1 }, state.change.?);
    const updated = try state.store.get(1);
    try std.testing.expectEqualStrings("updated\x00\xffsynthetic", updated.value);
    try std.testing.expectEqualStrings("application/octet-stream", updated.content_type);
    try std.testing.expectEqualStrings("Synthetic metadata", updated.label);
    try std.testing.expectEqualStrings("item-operations", updated.attributes()[0].value);

    // A restart preserves the updated value. Deletion is durable and the ID
    // is not reused even after another lock/unlock.
    state.lock();
    try state.unlock(sample_password);
    try std.testing.expectEqualStrings("updated\x00\xffsynthetic", (try state.store.get(1)).value);
    input.bytes.clearRetainingCapacity();
    output.bytes.clearRetainingCapacity();
    try std.testing.expectEqualStrings("o", try call(&state, item_path, model.item_interface, "Delete", "", &input, &output));
    try std.testing.expectEqual(model.Change{ .deleted = 1 }, state.change.?);
    reply = .{ .bytes = output.bytes.items };
    try std.testing.expectEqualStrings("/", try reply.objectPath());
    try reply.done();
    try std.testing.expectError(error.NoSuchItem, state.store.get(1));
    state.lock();
    try state.unlock(sample_password);
    try std.testing.expectError(error.NoSuchItem, state.store.get(1));
    const new_id = try state.store.create(.{ .label = "New", .content_type = "text/plain", .value = "synthetic new", .attributes = &.{} });
    try std.testing.expectEqual(@as(u64, 2), new_id);
}

test "item property updates are durable and publish metadata-free change descriptors" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "vault", .fromMode(0o700));
    const dir = try tmp.dir.openDir(io, "vault", .{ .follow_symlinks = false });
    defer dir.close(io);
    var state = try TestState.init(dir, io, a);
    defer state.deinit();
    try state.initialize(sample_password);
    _ = try state.store.create(.{
        .label = "Original",
        .content_type = "text/plain",
        .value = "synthetic value",
        .attributes = &.{.{ .name = "one", .value = "old" }},
    });
    var input: test_wire.Writer = .{ .allocator = a };
    defer input.deinit();
    var output: test_wire.Writer = .{ .allocator = a };
    defer output.deinit();
    const path = item_prefix ++ "1";
    try input.string(model.item_interface);
    try input.string("Label");
    try input.variant("s");
    try input.string("Renamed");
    try std.testing.expectEqualStrings("", try call(&state, path, properties_interface, "Set", "ssv", &input, &output));
    try std.testing.expectEqual(model.Change{ .label = 1 }, state.change.?);
    try std.testing.expectEqualStrings("Renamed", (try state.store.get(1)).label);
    try std.testing.expectEqualStrings("old", (try state.store.get(1)).attributes()[0].value);
    input.bytes.clearRetainingCapacity();
    try input.string(model.item_interface);
    try input.string("Attributes");
    try input.variant("a{ss}");
    const arr = try input.beginArray(8);
    try input.alignTo(8);
    try input.string("two");
    try input.string("new");
    try input.alignTo(8);
    try input.string("two");
    try input.string("duplicate");
    try input.endArray(arr);
    try std.testing.expectError(error.InvalidSnapshot, call(&state, path, properties_interface, "Set", "ssv", &input, &output));
    try std.testing.expect(state.change == null);
    try std.testing.expectEqualStrings("old", (try state.store.get(1)).attributes()[0].value);
    input.bytes.clearRetainingCapacity();
    try input.string(model.item_interface);
    try input.string("Attributes");
    try input.variant("a{ss}");
    const valid = try input.beginArray(8);
    try input.alignTo(8);
    try input.string("two");
    try input.string("new");
    try input.endArray(valid);
    try std.testing.expectEqualStrings("", try call(&state, path, properties_interface, "Set", "ssv", &input, &output));
    try std.testing.expectEqual(model.Change{ .attributes = 1 }, state.change.?);
    state.lock();
    try state.unlock(sample_password);
    const record = try state.store.get(1);
    try std.testing.expectEqualStrings("Renamed", record.label);
    try std.testing.expectEqualStrings("synthetic value", record.value);
    try std.testing.expectEqualStrings("text/plain", record.content_type);
    try std.testing.expectEqualStrings("two", record.attributes()[0].name);
    try std.testing.expectEqualStrings("new", record.attributes()[0].value);
    input.bytes.clearRetainingCapacity();
    try input.string(model.item_interface);
    try std.testing.expectEqualStrings("a{sv}", try call(&state, path, properties_interface, "GetAll", "s", &input, &output));
    try std.testing.expect(state.change == null);
    var reply: test_wire.Reader = .{ .bytes = output.bytes.items };
    var props = try reply.array(8);
    try props.alignTo(8);
    try std.testing.expectEqualStrings("Label", try props.string());
    try std.testing.expectEqualStrings("s", try props.variant());
    try std.testing.expectEqualStrings("Renamed", try props.string());
    try props.alignTo(8);
    try std.testing.expectEqualStrings("Attributes", try props.string());
    try std.testing.expectEqualStrings("a{ss}", try props.variant());
    var attributes = try props.array(8);
    try attributes.alignTo(8);
    try std.testing.expectEqualStrings("two", try attributes.string());
    try std.testing.expectEqualStrings("new", try attributes.string());
    try attributes.done();
    try props.alignTo(8);
    try std.testing.expectEqualStrings("Locked", try props.string());
    try std.testing.expectEqualStrings("b", try props.variant());
    try std.testing.expect(!try props.boolean());
    try props.alignTo(8);
    try std.testing.expectEqualStrings("Created", try props.string());
    try std.testing.expectEqualStrings("t", try props.variant());
    const created = try props.uint64();
    try std.testing.expect(created > 0);
    try props.alignTo(8);
    try std.testing.expectEqualStrings("Modified", try props.string());
    try std.testing.expectEqualStrings("t", try props.variant());
    try std.testing.expect(try props.uint64() >= created);
    try props.done();
    try reply.done();

    input.bytes.clearRetainingCapacity();
    output.bytes.clearRetainingCapacity();
    try input.string(model.item_interface);
    try input.string("Locked");
    try input.variant("b");
    try input.boolean(false);
    try std.testing.expectError(error.PropertyReadOnly, call(&state, path, properties_interface, "Set", "ssv", &input, &output));
    try std.testing.expect(state.change == null);
    state.lock();
    input.bytes.clearRetainingCapacity();
    try input.string(model.item_interface);
    try std.testing.expectError(error.VaultLocked, call(&state, path, properties_interface, "GetAll", "s", &input, &output));
}

test "introspection describes supported routes without enumerating items while locked" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "vault", .fromMode(0o700));
    const dir = try tmp.dir.openDir(io, "vault", .{ .follow_symlinks = false });
    defer dir.close(io);
    var state = try TestState.init(dir, io, a);
    defer state.deinit();
    try state.initialize(sample_password);
    _ = try state.store.create(.{ .label = "Synthetic", .content_type = "text/plain", .value = "synthetic", .attributes = &.{} });
    var input: test_wire.Writer = .{ .allocator = a };
    defer input.deinit();
    var output: test_wire.Writer = .{ .allocator = a };
    defer output.deinit();
    try std.testing.expectEqualStrings("s", try call(&state, item_prefix ++ "1", model.introspect_interface, "Introspect", "", &input, &output));
    var reader: test_wire.Reader = .{ .bytes = output.bytes.items };
    const xml = try reader.string();
    try reader.done();
    try std.testing.expect(std.mem.indexOf(u8, xml, "name=\"Modified\" type=\"t\" access=\"read\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, xml, "Synthetic") == null);
    output.bytes.clearRetainingCapacity();
    const key: [16]u8 = @splat(1);
    _ = try state.sessions.insert(":1.25", &key);
    try std.testing.expectError(error.NoSession, callFrom(&state, ":1.26", model.session_prefix ++ "1", model.introspect_interface, "Introspect", "", &input, &output));
    try std.testing.expectEqualStrings("s", try call(&state, model.session_prefix ++ "1", model.introspect_interface, "Introspect", "", &input, &output));
    state.lock();
    output.bytes.clearRetainingCapacity();
    try std.testing.expectError(error.VaultLocked, call(&state, item_prefix ++ "1", model.introspect_interface, "Introspect", "", &input, &output));
    try input.string(collection_interface);
    try std.testing.expectEqualStrings("a{sv}", try call(&state, default_path, properties_interface, "GetAll", "s", &input, &output));
    reader = .{ .bytes = output.bytes.items };
    var props = try reader.array(8);
    try props.alignTo(8);
    try std.testing.expectEqualStrings("Label", try props.string());
    try std.testing.expectEqualStrings("s", try props.variant());
    try std.testing.expectEqualStrings("RediWM", try props.string());
    try props.alignTo(8);
    try std.testing.expectEqualStrings("Locked", try props.string());
    try std.testing.expectEqualStrings("b", try props.variant());
    try std.testing.expect(try props.boolean());
    try props.done();
    try reader.done();
}

fn collectionRequest(input: *test_wire.Writer) !void {
    input.bytes.clearRetainingCapacity();
    const paths = try input.beginArray(4);
    try input.objectPath(default_path);
    try input.endArray(paths);
}

test "Unlock offers an owner-bound prompt and requires authenticated local completion" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "vault", .fromMode(0o700));
    const dir = try tmp.dir.openDir(io, "vault", .{ .follow_symlinks = false });
    defer dir.close(io);
    var state = try TestState.init(dir, io, a);
    defer state.deinit();
    try state.initialize(sample_password);
    state.lock();
    var input: test_wire.Writer = .{ .allocator = a };
    defer input.deinit();
    var output: test_wire.Writer = .{ .allocator = a };
    defer output.deinit();
    try collectionRequest(&input);
    try std.testing.expectEqualStrings("aoo", try call(&state, service_path, service_interface, "Unlock", "ao", &input, &output));
    var reply: test_wire.Reader = .{ .bytes = output.bytes.items };
    var paths = try reply.array(4);
    try paths.done();
    try std.testing.expectEqualStrings(model.prompt_prefix ++ "1", try reply.objectPath());
    try reply.done();
    try std.testing.expect(state.isLocked());
    output.bytes.clearRetainingCapacity();
    try std.testing.expectError(error.LimitExceeded, callFrom(&state, ":1.26", service_path, service_interface, "Unlock", "ao", &input, &output));
    input.bytes.clearRetainingCapacity();
    output.bytes.clearRetainingCapacity();
    try std.testing.expectError(error.NoPrompt, callFrom(&state, ":1.26", model.prompt_prefix ++ "1", model.prompt_interface, "Dismiss", "", &input, &output));
    try input.string("");
    try std.testing.expectError(error.NoPrompt, callFrom(&state, ":1.26", model.prompt_prefix ++ "1", model.prompt_interface, "Prompt", "s", &input, &output));
    try std.testing.expectEqualStrings("", try call(&state, model.prompt_prefix ++ "1", model.prompt_interface, "Prompt", "s", &input, &output));
    try std.testing.expectEqual(@as(?u64, 1), state.prompt_to_start);
    try std.testing.expectError(error.PromptBusy, call(&state, model.prompt_prefix ++ "1", model.prompt_interface, "Prompt", "s", &input, &output));
    try std.testing.expectError(error.VaultLocked, state.completeLocalPrompt(1, true));
    try std.testing.expect(state.prompts.pending != null);
    try state.unlock(sample_password);
    try state.completeLocalPrompt(1, true);
    const completion = state.prompt_completion.?;
    try std.testing.expectEqualStrings(":1.25", completion.request.ownerName());
    try std.testing.expect(!completion.dismissed);
    try TestState.encodePromptCompletion(completion, &output);
    reply = .{ .bytes = output.bytes.items };
    try std.testing.expect(!try reply.boolean());
    try std.testing.expectEqualStrings("ao", try reply.variant());
    paths = try reply.array(4);
    try std.testing.expectEqualStrings(collection_path, try paths.objectPath());
    try paths.done();
    try reply.done();
    try std.testing.expectError(error.NoPrompt, state.completeLocalPrompt(1, true));
    output.bytes.clearRetainingCapacity();
    try collectionRequest(&input);
    try std.testing.expectEqualStrings("aoo", try call(&state, service_path, service_interface, "Unlock", "ao", &input, &output));
    reply = .{ .bytes = output.bytes.items };
    paths = try reply.array(4);
    try std.testing.expectEqualStrings(collection_path, try paths.objectPath());
    try paths.done();
    try std.testing.expectEqualStrings("/", try reply.objectPath());
    try reply.done();
}

test "dismiss, lock, timeout and disconnect retire prompt paths without ID reuse" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "vault", .fromMode(0o700));
    const dir = try tmp.dir.openDir(io, "vault", .{ .follow_symlinks = false });
    defer dir.close(io);
    var state = try TestState.init(dir, io, a);
    defer state.deinit();
    try state.initialize(sample_password);
    state.lock();
    var input: test_wire.Writer = .{ .allocator = a };
    defer input.deinit();
    var output: test_wire.Writer = .{ .allocator = a };
    defer output.deinit();
    try collectionRequest(&input);
    _ = try call(&state, service_path, service_interface, "Unlock", "ao", &input, &output);
    input.bytes.clearRetainingCapacity();
    output.bytes.clearRetainingCapacity();
    _ = try call(&state, model.prompt_prefix ++ "1", model.prompt_interface, "Dismiss", "", &input, &output);
    try std.testing.expect(state.prompt_completion.?.dismissed);
    try TestState.encodePromptCompletion(state.prompt_completion.?, &output);
    var reply: test_wire.Reader = .{ .bytes = output.bytes.items };
    try std.testing.expect(try reply.boolean());
    try std.testing.expectEqualStrings("ao", try reply.variant());
    var paths = try reply.array(4);
    try paths.done();
    try reply.done();
    output.bytes.clearRetainingCapacity();
    try collectionRequest(&input);
    _ = try call(&state, service_path, service_interface, "Unlock", "ao", &input, &output);
    try std.testing.expectEqual(@as(u64, 2), state.prompts.pending.?.id);
    output.bytes.clearRetainingCapacity();
    _ = try call(&state, service_path, service_interface, "Lock", "ao", &input, &output);
    try std.testing.expect(state.prompt_completion.?.dismissed);
    try std.testing.expect(state.prompts.pending == null);
    output.bytes.clearRetainingCapacity();
    _ = try call(&state, service_path, service_interface, "Unlock", "ao", &input, &output);
    try std.testing.expectEqual(@as(u64, 3), state.prompts.pending.?.id);
    state.expirePrompt();
    try std.testing.expectEqual(@as(u64, 3), state.prompt_completion.?.request.id);
    output.bytes.clearRetainingCapacity();
    _ = try call(&state, service_path, service_interface, "Unlock", "ao", &input, &output);
    state.retire(":1.25");
    try std.testing.expect(state.prompts.pending == null);
    try std.testing.expect(state.prompt_completion == null);
    output.bytes.clearRetainingCapacity();
    _ = try callFrom(&state, ":1.26", service_path, service_interface, "Unlock", "ao", &input, &output);
    try std.testing.expectEqual(@as(u64, 5), state.prompts.pending.?.id);
    try std.testing.expect(state.isLocked());
}

test "trusted session retirement locks a synthetic store and resume does not restore sessions" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    const lifecycle = @import("session_guard.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "vault", .fromMode(0o700));
    const dir = try tmp.dir.openDir(io, "vault", .{ .follow_symlinks = false });
    defer dir.close(io);
    var state = try TestState.init(dir, io, a);
    defer state.deinit();
    try state.initialize(sample_password);
    state.lock();

    var guard: lifecycle.Guard = .{};
    _ = guard.enforce(&state, .desktop_confirmed_unlocked);
    try std.testing.expect(state.isLocked());
    const local_ticket = guard.beginPrompt().?;
    try state.unlock(sample_password);
    try std.testing.expect(guard.completeLocal(local_ticket, !state.isLocked()));
    const synthetic: [16]u8 = @splat(0x42);
    const session = try state.sessions.insert(":1.25", &synthetic);
    try std.testing.expectEqual(lifecycle.Action.lock_and_retire, guard.enforce(&state, .compositor_lost));
    try std.testing.expect(state.isLocked());
    try std.testing.expectError(error.NoSession, state.sessions.lookup(":1.25", session));

    _ = guard.enforce(&state, .desktop_confirmed_unlocked);
    try std.testing.expect(state.isLocked());
    try std.testing.expect(!guard.completeLocal(local_ticket, true));
    const next = guard.beginPrompt().?;
    try std.testing.expectEqual(lifecycle.Action.lock_and_retire, guard.enforce(&state, .suspended));
    try std.testing.expect(!guard.completeLocal(next, true));
    try std.testing.expect(state.isLocked());
    try std.testing.expectEqual(lifecycle.Action.stop_locked, guard.enforce(&state, .session_ended));
}
