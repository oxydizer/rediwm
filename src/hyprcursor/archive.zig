//! Bounded reads of a Hyprcursor `.hlc` archive.
//!
//! Members are inflated only after the central directory agrees with the
//! local header, the name is a safe relative path, and the sizes sit under
//! the named caps. The CRC of the inflated bytes is checked before the
//! caller sees them. A bad archive fails the shape; the theme loader then
//! uses that shape's Xcursor equivalent.

const std = @import("std");

pub const max_archive_bytes: usize = 8 << 20;
pub const max_entries: usize = 64;
pub const max_inflated_bytes: usize = 4 << 20;
pub const max_member_bytes: usize = 2 << 20;
pub const max_name_bytes: usize = 128;

pub const Member = struct {
    name: []u8,
    bytes: []u8,
};

pub fn read(allocator: std.mem.Allocator, io: std.Io, file: std.Io.File) ![]Member {
    const stat = try file.stat(io);
    if (stat.kind != .file) return error.InvalidArchive;
    if (stat.size > max_archive_bytes) return error.ArchiveTooLarge;

    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    var iterator = std.zip.Iterator.init(&reader) catch return error.InvalidArchive;
    if (iterator.cd_record_count > max_entries) return error.TooManyEntries;

    var members: std.ArrayList(Member) = .empty;
    errdefer {
        for (members.items) |member| {
            allocator.free(member.name);
            allocator.free(member.bytes);
        }
        members.deinit(allocator);
    }
    var inflated: usize = 0;

    while (try nextEntry(&iterator)) |entry| {
        if (members.items.len >= max_entries) return error.TooManyEntries;
        if (entry.uncompressed_size > max_member_bytes) return error.MemberTooLarge;
        if (entry.filename_len == 0 or entry.filename_len > max_name_bytes) return error.InvalidArchive;
        inflated = std.math.add(usize, inflated, @intCast(entry.uncompressed_size)) catch return error.InflatedTooLarge;
        if (inflated > max_inflated_bytes) return error.InflatedTooLarge;

        const name_buf = try allocator.alloc(u8, entry.filename_len);
        defer allocator.free(name_buf);
        const name = entry.getFilename(&reader, name_buf, .{}) catch return error.InvalidArchive;
        if (!@import("meta.zig").safeRelative(name)) return error.InvalidArchive;
        for (members.items) |existing| if (std.mem.eql(u8, existing.name, name)) return error.AmbiguousMember;

        // The uncompressed size is known and already capped: allocate it
        // exactly, so an allocation failure propagates instead of being
        // swallowed by a growing writer, and a lying size header fails as
        // a malformed archive.
        const bytes = try allocator.alloc(u8, @intCast(entry.uncompressed_size));
        var out = std.Io.Writer.fixed(bytes);
        entry.extractTo(&reader, &out) catch {
            allocator.free(bytes);
            return error.InvalidArchive;
        };
        if (std.hash.Crc32.hash(bytes[0..out.end]) != entry.crc32) {
            allocator.free(bytes);
            return error.ChecksumMismatch;
        }
        const owned_name = allocator.dupe(u8, name) catch |err| {
            allocator.free(bytes);
            return err;
        };
        members.append(allocator, .{ .name = owned_name, .bytes = bytes }) catch |err| {
            allocator.free(owned_name);
            allocator.free(bytes);
            return err;
        };
    }
    return members.toOwnedSlice(allocator);
}

pub fn deinit(allocator: std.mem.Allocator, members: []Member) void {
    for (members) |member| {
        allocator.free(member.name);
        allocator.free(member.bytes);
    }
    allocator.free(members);
}

pub fn find(members: []const Member, name: []const u8) ?[]const u8 {
    for (members) |member| if (std.mem.eql(u8, member.name, name)) return member.bytes;
    return null;
}

fn nextEntry(iterator: *std.zip.Iterator) !?std.zip.Iterator.Entry {
    return iterator.next() catch return error.InvalidArchive;
}

pub fn storedForTest(allocator: std.mem.Allocator, files: []const struct { name: []const u8, bytes: []const u8 }) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const Local = struct { offset: u32, crc: u32, size: u32 };
    const locals = try allocator.alloc(Local, files.len);
    defer allocator.free(locals);
    for (files, locals) |file, *local| {
        const crc = std.hash.Crc32.hash(file.bytes);
        local.* = .{ .offset = @intCast(out.items.len), .crc = crc, .size = @intCast(file.bytes.len) };
        try writeU32(&out, allocator, 0x04034b50);
        try writeU16(&out, allocator, 20);
        try writeU16(&out, allocator, 0);
        try writeU16(&out, allocator, 0);
        try writeU16(&out, allocator, 0);
        try writeU16(&out, allocator, 0);
        try writeU32(&out, allocator, crc);
        try writeU32(&out, allocator, local.size);
        try writeU32(&out, allocator, local.size);
        try writeU16(&out, allocator, @intCast(file.name.len));
        try writeU16(&out, allocator, 0);
        try out.appendSlice(allocator, file.name);
        try out.appendSlice(allocator, file.bytes);
    }
    const central_at: u32 = @intCast(out.items.len);
    for (files, locals) |file, local| {
        try writeU32(&out, allocator, 0x02014b50);
        try writeU16(&out, allocator, 20);
        try writeU16(&out, allocator, 20);
        try writeU16(&out, allocator, 0);
        try writeU16(&out, allocator, 0);
        try writeU16(&out, allocator, 0);
        try writeU16(&out, allocator, 0);
        try writeU32(&out, allocator, local.crc);
        try writeU32(&out, allocator, local.size);
        try writeU32(&out, allocator, local.size);
        try writeU16(&out, allocator, @intCast(file.name.len));
        try writeU16(&out, allocator, 0);
        try writeU16(&out, allocator, 0);
        try writeU16(&out, allocator, 0);
        try writeU16(&out, allocator, 0);
        try writeU32(&out, allocator, 0);
        try writeU32(&out, allocator, local.offset);
        try out.appendSlice(allocator, file.name);
    }
    const central_size: u32 = @intCast(out.items.len - central_at);
    try writeU32(&out, allocator, 0x06054b50);
    try writeU16(&out, allocator, 0);
    try writeU16(&out, allocator, 0);
    try writeU16(&out, allocator, @intCast(files.len));
    try writeU16(&out, allocator, @intCast(files.len));
    try writeU32(&out, allocator, central_size);
    try writeU32(&out, allocator, central_at);
    try writeU16(&out, allocator, 0);
    return out.toOwnedSlice(allocator);
}

fn writeU16(out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u16) !void {
    var buf: [2]u8 = undefined;
    std.mem.writeInt(u16, &buf, value, .little);
    try out.appendSlice(allocator, &buf);
}

fn writeU32(out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u32) !void {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, value, .little);
    try out.appendSlice(allocator, &buf);
}

test "archive reads members and checks the checksum" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const bytes = try storedForTest(a, &.{
        .{ .name = "meta.hl", .bytes = "hotspot_x = 0.5\n" },
        .{ .name = "cursor.png", .bytes = "png-bytes" },
    });
    defer a.free(bytes);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "shape.hlc", .data = bytes });
    const shape_file = try tmp.dir.openFile(io, "shape.hlc", .{});
    defer shape_file.close(io);

    const members = try read(a, io, shape_file);
    defer deinit(a, members);
    try std.testing.expectEqual(@as(usize, 2), members.len);
    try std.testing.expectEqualStrings("hotspot_x = 0.5\n", find(members, "meta.hl").?);
    try std.testing.expectEqualStrings("png-bytes", find(members, "cursor.png").?);

    var broken = try a.dupe(u8, bytes);
    defer a.free(broken);
    // Flip a stored payload byte and leave the directory CRC alone.
    const payload = 30 + "meta.hl".len;
    broken[payload] ^= 0xff;
    try tmp.dir.writeFile(io, .{ .sub_path = "broken.hlc", .data = broken });
    const broken_file = try tmp.dir.openFile(io, "broken.hlc", .{});
    defer broken_file.close(io);
    try std.testing.expectError(error.ChecksumMismatch, read(a, io, broken_file));
}

test "archive rejects traversal, duplicates and truncation" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const traversal = try storedForTest(a, &.{.{ .name = "../meta.hl", .bytes = "x" }});
    defer a.free(traversal);
    try tmp.dir.writeFile(io, .{ .sub_path = "traversal.hlc", .data = traversal });
    const traversal_file = try tmp.dir.openFile(io, "traversal.hlc", .{});
    defer traversal_file.close(io);
    try std.testing.expectError(error.InvalidArchive, read(a, io, traversal_file));

    const duplicate = try storedForTest(a, &.{
        .{ .name = "meta.hl", .bytes = "a" },
        .{ .name = "meta.hl", .bytes = "b" },
    });
    defer a.free(duplicate);
    try tmp.dir.writeFile(io, .{ .sub_path = "dup.hlc", .data = duplicate });
    const dup_file = try tmp.dir.openFile(io, "dup.hlc", .{});
    defer dup_file.close(io);
    try std.testing.expectError(error.AmbiguousMember, read(a, io, dup_file));

    const whole = try storedForTest(a, &.{.{ .name = "meta.hl", .bytes = "abcdef" }});
    defer a.free(whole);
    try tmp.dir.writeFile(io, .{ .sub_path = "cut.hlc", .data = whole[0 .. whole.len / 2] });
    const cut_file = try tmp.dir.openFile(io, "cut.hlc", .{});
    defer cut_file.close(io);
    try std.testing.expectError(error.InvalidArchive, read(a, io, cut_file));
}
