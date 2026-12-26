//! What the helper says to Files, and how it reads what Files asks. One JSON
//! object is one packet.

const std = @import("std");
const engine = @import("engine.zig");
const transfers = @import("transfer.zig");
const Transfer = transfers.Transfer;
const Allocator = std.mem.Allocator;
const Failure = engine.Failure;
const Error = engine.Error;
const Json = std.json.Stringify;

pub const max_packet = 192 * 1024;
pub const max_files = 512;
const max_name = 512;

/// The longest start of `text` that is whole UTF-8 characters, at most `limit` bytes.
pub fn validPrefix(text: []const u8, limit: usize) []const u8 {
    var end: usize = 0;
    while (end < text.len and text[end] != 0) {
        const length = std.unicode.utf8ByteSequenceLength(text[end]) catch break;
        if (end + length > @min(text.len, limit)) break;
        if (!std.unicode.utf8ValidateSlice(text[end..][0..length])) break;
        end += length;
    }
    return text[0..end];
}

/// `text` as JSON can carry it. std.json writes text that is not UTF-8 as an array
/// of numbers, which Files does not expect: replace what is not a character.
fn printable(arena: Allocator, text: []const u8) Error![]const u8 {
    if (std.unicode.utf8ValidateSlice(text)) return text;
    var result: std.ArrayList(u8) = .empty;
    var rest = text;
    while (rest.len > 0) {
        const length = std.unicode.utf8ByteSequenceLength(rest[0]) catch 1;
        if (length <= rest.len and std.unicode.utf8ValidateSlice(rest[0..length])) {
            try result.appendSlice(arena, rest[0..length]);
            rest = rest[length..];
        } else {
            try result.appendSlice(arena, "\u{fffd}");
            rest = rest[1..];
        }
    }
    return result.items;
}

const Packet = struct {
    arena: Allocator,
    out: std.Io.Writer.Allocating,
    json: Json,

    fn init(self: *Packet, arena: Allocator) void {
        self.arena = arena;
        self.out = .init(arena);
        self.json = .{ .writer = &self.out.writer };
    }

    fn member(self: *Packet, name: []const u8, value: anytype) !void {
        try self.json.objectField(name);
        if (@TypeOf(value) == []const u8 or @TypeOf(value) == [:0]const u8) {
            try self.json.write(try printable(self.arena, value));
        } else try self.json.write(value);
    }

    fn open(self: *Packet, name: []const u8) !void {
        try self.json.beginObject();
        try self.json.objectField(name);
        try self.json.beginObject();
    }

    fn close(self: *Packet) !void {
        try self.json.endObject();
        try self.json.endObject();
    }
};

/// Writing to memory fails only without memory.
fn memory(err: anyerror) Error {
    return if (err == error.Refused) error.Refused else error.OutOfMemory;
}

/// Every transfer, in the order given.
pub fn snapshot(arena: Allocator, all: []const *Transfer, failure: *Failure) Error![]const u8 {
    var packet: Packet = undefined;
    packet.init(arena);
    writeSnapshot(&packet, all, failure) catch |err| return memory(err);
    return packet.out.written();
}

fn writeSnapshot(packet: *Packet, all: []const *Transfer, failure: *Failure) !void {
    const json = &packet.json;
    try json.beginObject();
    try json.objectField("transfers");
    try json.beginArray();
    for (all) |transfer| {
        const status = try transfer.status(packet.arena, failure);
        const values = &status.values;
        const files = try transfer.files(failure);
        defer if (files) |found| found.deinit();
        try json.beginObject();
        try packet.member("id", transfer.id);
        try packet.member("deletion_phase", @as([]const u8, @tagName(transfer.deletion_phase)));
        try packet.member("name", @as([]const u8, if (status.name.len == 0) "Fetching file list\u{2026}" else validPrefix(status.name, max_name)));
        try packet.member("source", transfer.source);
        try packet.member("download_directory", transfer.destination);
        try packet.member("destination", if (transfer.published) transfer.publication else transfer.destination);
        try packet.member("storage", status.save_path);
        const reason: []const u8 = if (transfer.failure.len > 0) transfer.failure else if (values.failed) engine.errorText(&values.@"error") else "";
        try packet.member("error", reason);
        try packet.member("pending", transfer.pending);
        try packet.member("metadata", files != null);
        try packet.member("paused", values.paused);
        try packet.member("can_resume", transfer.canResume());
        try packet.member("finished", values.finished);
        try packet.member("published", transfer.published);
        try packet.member("progress", values.progress_ppm);
        try packet.member("download_rate", values.download_rate);
        try packet.member("upload_rate", values.upload_rate);
        try packet.member("peers", values.peers);
        try packet.member("known_peers", values.known_peers);
        try packet.member("seeds", values.seeds);
        try packet.member("total", values.wanted);
        try packet.member("done", values.wanted_done);
        try packet.member("uploaded", values.uploaded);
        try packet.member("ratio", transfer.ratio);
        try packet.member("limit", transfer.limit);
        try json.objectField("files");
        try json.beginArray();
        if (transfer.pending and transfer.failure.len == 0) if (files) |found|
            if (found.info.fileCount() <= max_files) try writeFiles(packet, found.info, failure);
        try json.endArray();
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
}

fn writeFiles(packet: *Packet, info: engine.Info, failure: *Failure) !void {
    for (0..info.fileCount()) |index| {
        const file = try info.file(packet.arena, index, failure);
        if (file.pad) continue;
        try packet.json.beginObject();
        try packet.member("index", index);
        try packet.member("path", file.path);
        try packet.member("size", file.size);
        try packet.json.endObject();
    }
}

/// The reply about a torrent file that is not a transfer (yet).
pub fn inspection(arena: Allocator, info: engine.Info, source: []const u8, failure: *Failure) Error![]const u8 {
    var packet: Packet = undefined;
    packet.init(arena);
    writeInspection(&packet, info, source, failure) catch |err| return memory(err);
    return fitting(&packet, failure);
}

fn writeInspection(packet: *Packet, info: engine.Info, source: []const u8, failure: *Failure) !void {
    try packet.open("inspect");
    try packet.member("id", try info.id(packet.arena, failure));
    try packet.member("source", source);
    try packet.member("name", validPrefix(try info.name(packet.arena), max_name));
    try packet.json.objectField("files");
    try packet.json.beginArray();
    try writeFiles(packet, info, failure);
    try packet.json.endArray();
    try packet.close();
}

/// The reply with every file of a transfer: what is wanted, and what is done.
pub fn detail(arena: Allocator, transfer: *const Transfer, failure: *Failure) Error![]const u8 {
    var packet: Packet = undefined;
    packet.init(arena);
    writeDetail(&packet, transfer, failure) catch |err| return memory(err);
    return fitting(&packet, failure);
}

fn writeDetail(packet: *Packet, transfer: *const Transfer, failure: *Failure) !void {
    const files = try transfer.files(failure);
    defer if (files) |found| found.deinit();
    const requested = transfer.requested.len > 0;
    try packet.open("detail");
    try packet.member("id", transfer.id);
    try packet.member("name", @as([]const u8, if (files) |found| validPrefix(try found.info.name(packet.arena), max_name) else ""));
    try packet.member("metadata", files != null);
    try packet.json.objectField("files");
    try packet.json.beginArray();
    if (files) |found| if (found.info.fileCount() <= max_files) {
        const progress = try transfer.progress(packet.arena, failure);
        const priorities = if (requested) transfer.requested else try transfer.priorities(packet.arena, failure);
        for (0..found.info.fileCount()) |index| {
            const file = try found.info.file(packet.arena, index, failure);
            if (file.pad) continue;
            try packet.json.beginObject();
            try packet.member("index", index);
            try packet.member("path", file.path);
            try packet.member("size", file.size);
            try packet.member("done", if (index < progress.len) progress[index] else 0);
            try packet.member("wanted", (!transfer.pending or requested) and index < priorities.len and priorities[index] != engine.skip);
            try packet.json.endObject();
        }
    };
    try packet.json.endArray();
    try packet.close();
}

fn fitting(packet: *Packet, failure: *Failure) Error![]const u8 {
    const data = packet.out.written();
    if (data.len > max_packet - 1024) return failure.refuse("This torrent's file list is too long to show");
    return data;
}

pub fn refusal(arena: Allocator, reason: []const u8) Error![]const u8 {
    var packet: Packet = undefined;
    packet.init(arena);
    packet.json.beginObject() catch return error.OutOfMemory;
    packet.member("error", reason) catch return error.OutOfMemory;
    packet.json.endObject() catch return error.OutOfMemory;
    return packet.out.written();
}

/// What Files asks for.
pub const Request = struct {
    object: std.json.ObjectMap,

    pub fn parse(arena: Allocator, data: []const u8, failure: *Failure) Error!Request {
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena, data, .{ .duplicate_field_behavior = .use_last }) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else failure.refuse("Invalid transfer request");
        return switch (value) {
            .object => |object| .{ .object = object },
            else => failure.refuse("Invalid request"),
        };
    }

    pub fn has(self: Request, name: []const u8) bool {
        return self.object.contains(name);
    }

    pub fn string(self: Request, arena: Allocator, name: []const u8, failure: *Failure) Error![:0]const u8 {
        const value = self.object.get(name) orelse return failure.refuse("Missing string field");
        return switch (value) {
            // Paths go to the system as C strings.
            .string => |text| arena.dupeSentinel(u8, std.mem.sliceTo(text, 0), 0),
            else => failure.refuse("Missing string field"),
        };
    }

    pub fn integer(self: Request, name: []const u8, default: i64) i64 {
        const value = self.object.get(name) orelse return default;
        return switch (value) {
            .integer => |number| number,
            .null => default,
            // Not a number we can use: out of every range.
            else => std.math.minInt(i64),
        };
    }

    /// A priority for each file: wanted if `files` lists it.
    pub fn chosen(self: Request, arena: Allocator, count: usize, failure: *Failure) Error![]const u8 {
        const value = self.object.get("files") orelse return failure.refuse("Choose at least one file");
        if (value != .array) return failure.refuse("Choose at least one file");
        const result = try arena.alloc(u8, count);
        @memset(result, engine.skip);
        for (value.array.items) |item| {
            if (item != .integer or item.integer < 0 or item.integer >= count) return failure.refuse("Invalid file index");
            result[@intCast(item.integer)] = engine.wanted;
        }
        return result;
    }
};

const testing = std.testing;

test "names are cut at a whole character" {
    for ([_]struct { []const u8, usize, []const u8 }{
        .{ "abc", 512, "abc" },                   .{ "abc", 2, "ab" },           .{ "a\u{e9}\u{e9}", 4, "a\u{e9}" },
        .{ "a\u{e9}\u{e9}", 5, "a\u{e9}\u{e9}" }, .{ "ab\xff\xfec", 512, "ab" }, .{ "a\xc3", 512, "a" },
        .{ "a\x00b", 512, "a" },                  .{ "", 512, "" },
    }) |case| try testing.expectEqualStrings(case[2], validPrefix(case[0], case[1]));
}

test "text that is not UTF-8 stays a string" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const packet = try refusal(arena.allocator(), "a\xff\u{e9}\xc3 \"q\"");
    try testing.expectEqualStrings("{\"error\":\"a\u{fffd}\u{e9}\u{fffd} \\\"q\\\"\"}", packet);
}

test "requests" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var failure: Failure = .{};
    const request = try Request.parse(a, "{\"op\":\"x\",\"op\":\"add\",\"n\":3,\"f\":1.5,\"files\":[0,2]}", &failure);
    try testing.expectEqualStrings("add", try request.string(a, "op", &failure));
    try testing.expectError(error.Refused, request.string(a, "n", &failure));
    try testing.expectEqual(3, request.integer("n", 7));
    try testing.expectEqual(7, request.integer("none", 7));
    try testing.expect(request.integer("f", 7) < 0);
    try testing.expectEqualSlices(u8, &.{ engine.wanted, engine.skip, engine.wanted }, try request.chosen(a, 3, &failure));
    try testing.expectError(error.Refused, request.chosen(a, 2, &failure));
    try testing.expectEqualStrings("Invalid file index", failure.text());
    try testing.expectError(error.Refused, Request.parse(a, "[]", &failure));
    try testing.expectEqualStrings("Invalid request", failure.text());
    try testing.expectError(error.Refused, Request.parse(a, "{\"a\":\"\xff\"}", &failure));
    try testing.expectEqualStrings("Invalid transfer request", failure.text());
}
