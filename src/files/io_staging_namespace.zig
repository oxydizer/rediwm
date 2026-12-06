//! Generation-bound staging basenames. No filesystem ownership is granted
//! by parsing or authenticating a name. Registry validation is separate.
const std = @import("std");
const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;

pub const Epoch = [16]u8;
pub const Key = [32]u8;
pub const Tag = [16]u8;
pub const prefix = ".rediwm-staging-v1-";
pub const name_len = prefix.len + 32 + 1 + 16 + 1 + 32;
pub const Name = [name_len]u8;
const domain = "rediwm.files.staging.v1\x00";

pub const Identity = struct {
    epoch: Epoch,
    id: u64,
};

pub const Parsed = struct {
    identity: Identity,
    tag: Tag,
};

pub const Classification = union(enum) {
    ordinary,
    ambiguous,
    stale,
    // Candidate only: caller must validate registry and object identity.
    current: Identity,
};

pub const PathClassification = union(enum) {
    ordinary,
    ambiguous,
    stale,
    current: struct { identity: Identity, root: []const u8 },
};

/// Injectable entropy boundary; never return a partially initialized epoch.
pub fn generateEpoch(fill: *const fn ([]u8) anyerror!void) !Epoch {
    var epoch: Epoch = undefined;
    try fill(&epoch);
    return epoch;
}

fn tagFor(key: *const Key, identity: Identity) Tag {
    var message: [domain.len + 16 + 8]u8 = undefined;
    @memcpy(message[0..domain.len], domain);
    @memcpy(message[domain.len..][0..16], &identity.epoch);
    std.mem.writeInt(u64, message[domain.len + 16 ..][0..8], identity.id, .big);
    var digest: [Hmac.mac_length]u8 = undefined;
    Hmac.create(&digest, &message, key);
    return digest[0..16].*;
}

pub fn encode(key: *const Key, identity: Identity) !Name {
    if (identity.id == 0) return error.InvalidIdentity;
    var id_bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &id_bytes, identity.id, .big);
    const epoch_hex = std.fmt.bytesToHex(identity.epoch, .lower);
    const id_hex = std.fmt.bytesToHex(id_bytes, .lower);
    const tag_hex = std.fmt.bytesToHex(tagFor(key, identity), .lower);
    var name: Name = undefined;
    @memcpy(name[0..prefix.len], prefix);
    const rest = name[prefix.len..];
    @memcpy(rest[0..32], &epoch_hex);
    rest[32] = '-';
    @memcpy(rest[33..49], &id_hex);
    rest[49] = '-';
    @memcpy(rest[50..82], &tag_hex);
    return name;
}

fn lowerHex(bytes: []const u8) bool {
    for (bytes) |byte| {
        if (!(byte >= '0' and byte <= '9') and !(byte >= 'a' and byte <= 'f')) return false;
    }
    return true;
}

/// Recognize the reserved grammar even if the ID is invalid or the tag
/// cannot be authenticated. Such names must not fall through to ordinary.
pub fn reserved(name: []const u8) bool {
    if (name.len != name_len or !std.mem.startsWith(u8, name, prefix)) return false;
    const rest = name[prefix.len..];
    return rest[32] == '-' and rest[49] == '-' and
        lowerHex(rest[0..32]) and lowerHex(rest[33..49]) and lowerHex(rest[50..82]);
}

pub fn parse(name: []const u8) !Parsed {
    if (!reserved(name)) return error.InvalidName;
    const rest = name[prefix.len..];
    var epoch: Epoch = undefined;
    var id_bytes: [8]u8 = undefined;
    var tag: Tag = undefined;
    _ = try std.fmt.hexToBytes(&epoch, rest[0..32]);
    _ = try std.fmt.hexToBytes(&id_bytes, rest[33..49]);
    _ = try std.fmt.hexToBytes(&tag, rest[50..82]);
    const id = std.mem.readInt(u64, &id_bytes, .big);
    if (id == 0) return error.InvalidIdentity;
    return .{ .identity = .{ .epoch = epoch, .id = id }, .tag = tag };
}

pub fn classify(name: []const u8, key: ?*const Key, epoch: Epoch) Classification {
    if (!reserved(name)) return .ordinary;
    const parsed = parse(name) catch return .ambiguous;
    const actual_key = key orelse return .ambiguous;
    if (!std.crypto.timing_safe.eql(Tag, parsed.tag, tagFor(actual_key, parsed.identity))) return .ambiguous;
    if (!std.mem.eql(u8, &epoch, &parsed.identity.epoch)) return .stale;
    return .{ .current = parsed.identity };
}

/// Lexical namespace evidence. Current paths still require filesystem and
/// registry validation, and ordinary paths may resolve through an alias.
pub fn classifyPath(path: []const u8, key: ?*const Key, epoch: Epoch) PathClassification {
    const absolute = path.len > 0 and path[0] == '/';
    var canonical = absolute and std.mem.indexOfScalar(u8, path, 0) == null;
    var components = std.mem.splitScalar(u8, path[@intFromBool(absolute)..], '/');
    var candidate: ?[]const u8 = null;
    while (components.next()) |component| {
        if (component.len == 0 or std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, ".."))
            canonical = false;
        if (!reserved(component)) continue;
        if (candidate != null) return .ambiguous;
        candidate = component;
    }
    const component = candidate orelse return .ordinary;
    if (!canonical) return .ambiguous;
    const root_end = @intFromPtr(component.ptr) - @intFromPtr(path.ptr) + component.len;
    return switch (classify(component, key, epoch)) {
        .ordinary => unreachable,
        .ambiguous => .ambiguous,
        .stale => .stale,
        .current => |id| .{ .current = .{ .identity = id, .root = path[0..root_end] } },
    };
}

test "path classification preserves exact root and fails closed on ambiguous components" {
    const key: Key = @splat(0xa1);
    const epoch: Epoch = @splat(0xa2);
    const older: Epoch = @splat(0xa3);
    const name = try encode(&key, .{ .epoch = epoch, .id = 7 });
    var buffer: [512]u8 = undefined;
    const path = try std.fmt.bufPrint(&buffer, "/tmp/{s}/folder/file", .{&name});
    const candidate = classifyPath(path, &key, epoch).current;
    try std.testing.expectEqual(@as(u64, 7), candidate.identity.id);
    try std.testing.expectEqualStrings(path[0 .. "/tmp/".len + name_len], candidate.root);
    try std.testing.expect(classifyPath(path, &key, older) == .stale);
    try std.testing.expect(classifyPath(path, null, epoch) == .ambiguous);
    try std.testing.expect(classifyPath("/tmp/.rediwm-staging-v1-family-photos/file", &key, epoch) == .ordinary);

    const traversing = try std.fmt.bufPrint(&buffer, "/tmp/{s}/../file", .{&name});
    try std.testing.expect(classifyPath(traversing, &key, epoch) == .ambiguous);
    const nested = try std.fmt.bufPrint(&buffer, "/tmp/{s}/{s}/file", .{ &name, &name });
    try std.testing.expect(classifyPath(nested, &key, epoch) == .ambiguous);
}

test "canonical name round trip and generation classification" {
    const key: Key = @splat(0x11);
    const epoch: Epoch = @splat(0x22);
    const identity: Identity = .{ .epoch = epoch, .id = 42 };
    const name = try encode(&key, identity);
    try std.testing.expectEqual(@as(usize, 101), name.len);
    try std.testing.expectEqual(identity, (try parse(&name)).identity);
    try std.testing.expectEqual(identity, classify(&name, &key, epoch).current);
    const other: Epoch = @splat(0x33);
    try std.testing.expect(classify(&name, &key, other) == .stale);
    const other_name = try encode(&key, .{ .epoch = other, .id = 42 });
    try std.testing.expect(!std.mem.eql(u8, &name, &other_name));
}

test "tampering and unavailable keys fail closed" {
    const key: Key = @splat(0x11);
    const epoch: Epoch = @splat(0x22);
    const name = try encode(&key, .{ .epoch = epoch, .id = 42 });
    try std.testing.expect(classify(&name, null, epoch) == .ambiguous);
    var changed = name;
    changed[name_len - 1] = if (changed[name_len - 1] == '0') '1' else '0';
    try std.testing.expect(classify(&changed, &key, epoch) == .ambiguous);
    changed = name;
    changed[prefix.len + 48] = '3';
    try std.testing.expect(classify(&changed, &key, epoch) == .ambiguous);
    changed = name;
    @memset(changed[prefix.len + 33 ..][0..16], '0');
    try std.testing.expect(classify(&changed, &key, epoch) == .ambiguous);
    try std.testing.expectError(error.InvalidIdentity, encode(&key, .{ .epoch = epoch, .id = 0 }));
    try std.testing.expect(classify("ordinary.txt", &key, epoch) == .ordinary);
    try std.testing.expect(classify(".rediwm-staging-v1-not-a-name", &key, epoch) == .ordinary);
    try std.testing.expectError(error.InvalidName, parse(name[0 .. name.len - 1]));
}

test "epoch generation propagates entropy failure" {
    const Fake = struct {
        fn success(bytes: []u8) !void {
            @memset(bytes, 0x42);
        }
        fn failure(bytes: []u8) !void {
            bytes[0] = 1;
            return error.EntropyUnavailable;
        }
    };
    try std.testing.expectEqual(@as(Epoch, @splat(0x42)), try generateEpoch(Fake.success));
    try std.testing.expectError(error.EntropyUnavailable, generateEpoch(Fake.failure));
}
