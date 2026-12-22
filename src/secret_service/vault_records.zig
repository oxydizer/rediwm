//! Bounded plaintext payload inside an authenticated vault envelope.
//! No file or D-Bus I/O. Views borrow the caller's locked-memory snapshot.
const std = @import("std");
const secure = @import("../network/secure_allocator.zig").allocator;
const max_bytes = @import("vault_envelope.zig").max_payload_bytes;
const magic = "RDIITEM\x03";
const item_dates_magic = "RDIITEM\x02";
const legacy_magic = "RDIITEM\x01";
pub const max_records = 1024;
pub const max_attrs = 32;
const max_string = 4096;
pub const max_value = 64 * 1024;

pub const Attribute = struct { name: []const u8, value: []const u8 };
pub const Record = struct {
    id: u64,
    created: u64 = 0,
    modified: u64 = 0,
    label: []const u8,
    content_type: []const u8,
    value: []const u8,
    attributes: []const Attribute,
};

const Reader = struct {
    left: []const u8,
    fn take(self: *Reader, n: usize) ![]const u8 {
        if (n > self.left.len) return error.InvalidSnapshot;
        const data = self.left[0..n];
        self.left = self.left[n..];
        return data;
    }

    fn int(self: *Reader, comptime T: type) !T {
        const data = try self.take(@sizeOf(T));
        return std.mem.readInt(T, data[0..@sizeOf(T)], .little);
    }

    fn field(self: *Reader, max: usize) ![]const u8 {
        const size = try self.int(u32);
        if (size > max) return error.LimitExceeded;
        return self.take(size);
    }
};

pub const RecordView = struct {
    id: u64,
    created: u64 = 0,
    modified: u64 = 0,
    label: []const u8,
    content_type: []const u8,
    value: []const u8,
    attrs: [max_attrs]Attribute = undefined,
    count: usize,
    pub fn attributes(self: *const RecordView) []const Attribute {
        return self.attrs[0..self.count];
    }
};

fn checkText(text: []const u8) !void {
    if (text.len > max_string) return error.LimitExceeded;
    if (std.mem.indexOfScalar(u8, text, 0) != null or !std.unicode.utf8ValidateSlice(text))
        return error.InvalidSnapshot;
}

fn checkAttr(previous: []const Attribute, attr: Attribute) !void {
    if (attr.name.len == 0) return error.InvalidSnapshot;
    try checkText(attr.name);
    try checkText(attr.value);
    for (previous) |p| {
        if (std.mem.eql(u8, p.name, attr.name)) return error.InvalidSnapshot;
    }
}

pub fn validateAttributes(attributes: []const Attribute) !void {
    if (attributes.len > max_attrs) return error.LimitExceeded;
    for (attributes, 0..) |attr, i| try checkAttr(attributes[0..i], attr);
}

pub const Iterator = struct {
    reader: Reader,
    remaining: usize,
    last_id: u64 = 0,
    next_id: u64,
    legacy: bool,

    /// Call only while the authenticated snapshot remains unlocked.
    pub fn next(self: *Iterator) !?RecordView {
        if (self.remaining == 0) {
            if (self.reader.left.len != 0) return error.InvalidSnapshot;
            return null;
        }

        const id = try self.reader.int(u64);
        if (id <= self.last_id or id >= self.next_id) return error.InvalidSnapshot;
        const created = if (self.legacy) 0 else try self.reader.int(u64);
        const modified = if (self.legacy) 0 else try self.reader.int(u64);
        if (modified < created) return error.InvalidSnapshot;
        const label = try self.reader.field(max_string);
        const content_type = try self.reader.field(max_string);
        const value = try self.reader.field(max_value);
        try checkText(label);
        try checkText(content_type);
        const count = try self.reader.int(u16);
        if (count > max_attrs) return error.LimitExceeded;
        var result: RecordView = .{ .id = id, .created = created, .modified = modified, .label = label, .content_type = content_type, .value = value, .count = count };
        for (result.attrs[0..count], 0..) |*slot, i| {
            const attr: Attribute = .{ .name = try self.reader.field(max_string), .value = try self.reader.field(max_string) };
            try checkAttr(result.attrs[0..i], attr);
            slot.* = attr;
        }
        self.last_id = id;
        self.remaining -= 1;
        return result;
    }
};

pub const Snapshot = struct {
    records: []const u8,
    count: usize,
    next_id: u64,
    legacy: bool = false,
    collection_created: u64 = 0,
    collection_modified: u64 = 0,
    pub fn iterator(self: Snapshot) Iterator {
        return .{ .reader = .{ .left = self.records }, .remaining = self.count, .next_id = self.next_id, .legacy = self.legacy };
    }
};

/// Validate the entire payload before returning any view. Empty bytes denote
/// a freshly initialized vault; subsequent saves preserve the next item ID.
pub fn decode(bytes: []const u8) !Snapshot {
    if (bytes.len == 0) return .{ .records = bytes, .count = 0, .next_id = 1 };
    if (bytes.len > max_bytes) return error.LimitExceeded;
    var reader: Reader = .{ .left = bytes };
    const signature = try reader.take(magic.len);
    const legacy = std.mem.eql(u8, signature, legacy_magic);
    const current = std.mem.eql(u8, signature, magic);
    if (!legacy and !current and !std.mem.eql(u8, signature, item_dates_magic)) return error.UnsupportedSnapshot;
    const next_id = try reader.int(u64);
    if (next_id == 0) return error.InvalidSnapshot;
    const count = try reader.int(u16);
    const created = if (current) try reader.int(u64) else 0;
    const modified = if (current) try reader.int(u64) else 0;
    if (modified < created) return error.InvalidSnapshot;
    if (count > max_records) return error.LimitExceeded;
    const result: Snapshot = .{ .records = reader.left, .count = count, .next_id = next_id, .legacy = legacy, .collection_created = created, .collection_modified = modified };
    var it = result.iterator();
    while (try it.next() != null) {}
    return result;
}

const Writer = struct {
    left: []u8,
    fn data(self: *Writer, bytes: []const u8) void {
        @memcpy(self.left[0..bytes.len], bytes);
        self.left = self.left[bytes.len..];
    }
    fn int(self: *Writer, comptime T: type, value: T) void {
        std.mem.writeInt(T, self.left[0..@sizeOf(T)], value, .little);
        self.left = self.left[@sizeOf(T)..];
    }
    fn field(self: *Writer, bytes: []const u8) void {
        self.int(u32, @intCast(bytes.len));
        self.data(bytes);
    }
};

/// The returned plaintext is page-locked. Always release it through free().
pub fn encode(next_id: u64, records: []const Record) ![]u8 {
    return encodeCollection(next_id, records, 0, 0);
}

pub fn encodeCollection(next_id: u64, records: []const Record, created: u64, modified: u64) ![]u8 {
    if (modified < created) return error.InvalidSnapshot;
    if (next_id == 0) return error.InvalidSnapshot;
    if (records.len > max_records) return error.LimitExceeded;
    var size: usize = magic.len + 3 * @sizeOf(u64) + @sizeOf(u16);
    var last_id: u64 = 0;
    for (records) |r| {
        if (r.id <= last_id or r.id >= next_id) return error.InvalidSnapshot;
        last_id = r.id;
        if (r.modified < r.created) return error.InvalidSnapshot;
        try checkText(r.label);
        try checkText(r.content_type);
        if (r.value.len > max_value) return error.LimitExceeded;
        try validateAttributes(r.attributes);
        size += 3 * @sizeOf(u64) + 3 * @sizeOf(u32) + @sizeOf(u16) + r.label.len + r.content_type.len + r.value.len;
        for (r.attributes) |attr| {
            size += 2 * @sizeOf(u32) + attr.name.len + attr.value.len;
        }
        if (size > max_bytes) return error.LimitExceeded;
    }

    const out = try secure.alloc(u8, size);
    var w: Writer = .{ .left = out };
    w.data(magic);
    w.int(u64, next_id);
    w.int(u16, @intCast(records.len));
    w.int(u64, created);
    w.int(u64, modified);
    for (records) |r| {
        w.int(u64, r.id);
        w.int(u64, r.created);
        w.int(u64, r.modified);
        w.field(r.label);
        w.field(r.content_type);
        w.field(r.value);
        w.int(u16, @intCast(r.attributes.len));
        for (r.attributes) |attr| {
            w.field(attr.name);
            w.field(attr.value);
        }
    }
    std.debug.assert(w.left.len == 0);
    return out;
}

pub fn free(bytes: []u8) void {
    secure.free(bytes);
}

test "record round trip preserves stable IDs, attributes and binary secrets" {
    const input: []const Record = &.{
        .{ .id = 2, .created = 100, .modified = 110, .label = "Café", .content_type = "application/octet-stream", .value = "a\x00\xff", .attributes = &.{.{ .name = "application", .value = "fixture" }} },
        .{ .id = 4, .label = "", .content_type = "text/plain", .value = "", .attributes = &.{} },
    };
    const bytes = try encode(6, input);
    defer free(bytes);
    const decoded = try decode(bytes);
    try std.testing.expectEqual(@as(u64, 6), decoded.next_id);
    var it = decoded.iterator();
    const first = (try it.next()).?;
    try std.testing.expectEqual(@as(u64, 2), first.id);
    try std.testing.expectEqual(@as(u64, 100), first.created);
    try std.testing.expectEqual(@as(u64, 110), first.modified);
    try std.testing.expectEqualStrings(input[0].label, first.label);
    try std.testing.expectEqualStrings(input[0].content_type, first.content_type);
    try std.testing.expectEqualSlices(u8, input[0].value, first.value);
    try std.testing.expectEqualStrings("fixture", first.attributes()[0].value);
    try std.testing.expectEqual(@as(u64, 4), (try it.next()).?.id);
    try std.testing.expect((try it.next()) == null);
    try std.testing.expectEqual(@as(u64, 1), (try decode("")).next_id);
    const cleared = try encode(6, &.{});
    defer free(cleared);
    try std.testing.expectEqual(@as(u64, 6), (try decode(cleared)).next_id);
}

test "reject partial, invalid and over-limit records before exposing data" {
    const r: Record = .{ .id = 1, .label = "synthetic", .content_type = "text/plain", .value = "value", .attributes = &.{} };
    const valid = try encode(2, &.{r});
    defer free(valid);
    for (1..valid.len) |n| {
        try std.testing.expectError(error.InvalidSnapshot, decode(valid[0..n]));
    }
    const trailing = try secure.alloc(u8, valid.len + 1);
    defer free(trailing);
    @memcpy(trailing[0..valid.len], valid);
    trailing[valid.len] = 0;
    try std.testing.expectError(error.InvalidSnapshot, decode(trailing));
    valid[magic.len - 1] = 4;
    try std.testing.expectError(error.UnsupportedSnapshot, decode(valid));
    valid[magic.len - 1] = 3;
    std.mem.writeInt(u64, valid[magic.len..][0..8], 1, .little);
    try std.testing.expectError(error.InvalidSnapshot, decode(valid));
    try std.testing.expectError(error.InvalidSnapshot, encode(2, &.{ r, r }));

    var bad = r;
    bad.label = "\xff";
    try std.testing.expectError(error.InvalidSnapshot, encode(2, &.{bad}));
    bad = r;
    bad.attributes = &.{ .{ .name = "repeat", .value = "1" }, .{ .name = "repeat", .value = "2" } };
    try std.testing.expectError(error.InvalidSnapshot, encode(2, &.{bad}));
    const big: [max_value + 1]u8 = @splat(0);
    bad = r;
    bad.value = &big;
    try std.testing.expectError(error.LimitExceeded, encode(2, &.{bad}));
}

test "legacy record payload has unknown dates and upgrades without fabricating them" {
    // Exact v1 bytes: next ID 2, one record with ID 1, label L, type T,
    // value V, no attributes. The authenticated envelope is unchanged.
    const old = legacy_magic ++ "\x02\x00\x00\x00\x00\x00\x00\x00\x01\x00" ++
        "\x01\x00\x00\x00\x00\x00\x00\x00" ++
        "\x01\x00\x00\x00L\x01\x00\x00\x00T\x01\x00\x00\x00V\x00\x00";
    const snapshot = try decode(old);
    try std.testing.expect(snapshot.legacy);
    var iterator = snapshot.iterator();
    const record = (try iterator.next()).?;
    try std.testing.expectEqual(@as(u64, 0), record.created);
    try std.testing.expectEqual(@as(u64, 0), record.modified);
    try std.testing.expectEqualStrings("V", record.value);
    const upgraded = try encode(snapshot.next_id, &.{.{
        .id = record.id,
        .created = record.created,
        .modified = record.modified,
        .label = record.label,
        .content_type = record.content_type,
        .value = record.value,
        .attributes = record.attributes(),
    }});
    defer free(upgraded);
    const modern = try decode(upgraded);
    try std.testing.expect(!modern.legacy);
    var iter = modern.iterator();
    const result = (try iter.next()).?;
    try std.testing.expectEqual(@as(u64, 0), result.created);
    try std.testing.expectEqual(@as(u64, 0), result.modified);
    try std.testing.expectError(error.InvalidSnapshot, encode(2, &.{.{
        .id = 1,
        .created = 2,
        .modified = 1,
        .label = "L",
        .content_type = "T",
        .value = "V",
        .attributes = &.{},
    }}));
}

test "v2 item dates remain readable without inventing collection dates" {
    const old = item_dates_magic ++ "\x02\x00\x00\x00\x00\x00\x00\x00\x01\x00" ++
        "\x01\x00\x00\x00\x00\x00\x00\x00" ++
        "\x03\x00\x00\x00\x00\x00\x00\x00\x04\x00\x00\x00\x00\x00\x00\x00" ++
        "\x01\x00\x00\x00L\x01\x00\x00\x00T\x01\x00\x00\x00V\x00\x00";
    const snapshot = try decode(old);
    try std.testing.expectEqual(@as(u64, 0), snapshot.collection_created);
    try std.testing.expectEqual(@as(u64, 0), snapshot.collection_modified);
    var iterator = snapshot.iterator();
    const record = (try iterator.next()).?;
    try std.testing.expectEqual(@as(u64, 3), record.created);
    try std.testing.expectEqual(@as(u64, 4), record.modified);
    try std.testing.expectError(error.InvalidSnapshot, encodeCollection(1, &.{}, 20, 10));
}
