//! The `.ini` file of a transfer. Helpers from 0.4 on read and write the same
//! format, GLib's key files, so names, groups and meanings stay as they are.

const std = @import("std");
const c = @import("c");
const key_file = @import("key_file");
const engine = @import("engine.zig");
const transfers = @import("transfer.zig");
const Transfer = transfers.Transfer;
const Allocator = std.mem.Allocator;
const Failure = engine.Failure;
const Error = engine.Error;

/// One group of a key file, read as GLib does. What GLib refuses is refused here
/// too: a damaged file must never say what may be deleted. key_file's reader is made
/// for desktop entries: it forgives more, and trims the end of a line, where GLib
/// writes a space at the end of a path as it is.
pub const Reader = struct {
    arena: Allocator,
    group: []const u8,
    content: []const u8,

    /// g_ascii_isspace.
    const space = " \t\n\r\x0c";

    /// Null if this is no key file: GLib then refuses all of it.
    pub fn init(arena: Allocator, group: []const u8, content: []const u8) ?Reader {
        if (std.mem.indexOfScalar(u8, content, 0) != null) return null;
        var lines: Lines = .{ .rest = content };
        var inside = false;
        while (lines.next()) |line| switch (line) {
            .nothing => {},
            .group => inside = true,
            .pair => if (!inside) return null,
            .invalid => return null,
        };
        return .{ .arena = arena, .group = group, .content = content };
    }

    const Line = union(enum) { nothing, invalid, group: []const u8, pair: [2][]const u8 };

    const Lines = struct {
        rest: ?[]const u8,

        fn next(self: *Lines) ?Line {
            const rest = self.rest orelse return null;
            const end = std.mem.indexOfScalar(u8, rest, '\n') orelse {
                self.rest = null;
                return parse(rest);
            };
            self.rest = rest[end + 1 ..];
            const line = rest[0..end];
            return parse(if (std.mem.endsWith(u8, line, "\r")) line[0 .. line.len - 1] else line);
        }
    };

    fn parse(raw: []const u8) Line {
        const line = std.mem.trimStart(u8, raw, space);
        if (line.len == 0 or line[0] == '#') return .nothing;
        if (line[0] == '[') header: {
            const end = std.mem.indexOfScalar(u8, line, ']') orelse break :header;
            if (std.mem.trim(u8, line[end + 1 ..], " \t").len > 0) break :header;
            const name = line[1..end];
            if (name.len == 0) return .invalid;
            for (name) |byte| if (byte == '[' or std.ascii.isControl(byte)) return .invalid;
            return .{ .group = name };
        }
        const equals = std.mem.indexOfScalar(u8, line, '=') orelse return .invalid;
        const key = std.mem.trimEnd(u8, line[0..equals], space);
        // Nothing here writes a translated key, `name[de]`, or names an encoding.
        if (key.len == 0 or std.mem.indexOfAny(u8, key, "[]") != null or std.mem.eql(u8, key, "Encoding")) return .invalid;
        return .{ .pair = .{ key, std.mem.trimStart(u8, line[equals + 1 ..], space) } };
    }

    fn raw_value(self: Reader, key: []const u8) ?[]const u8 {
        var lines: Lines = .{ .rest = self.content };
        var inside = false;
        var result: ?[]const u8 = null;
        while (lines.next()) |line| switch (line) {
            .group => |name| inside = std.mem.eql(u8, name, self.group),
            .pair => |pair| if (inside and std.mem.eql(u8, pair[0], key)) {
                result = pair[1];
            },
            else => {},
        };
        return result;
    }

    /// Null if an escape is none that GLib knows in a single text.
    fn unescaped(arena: Allocator, raw: []const u8) Error!?[]const u8 {
        var result: std.ArrayList(u8) = try .initCapacity(arena, raw.len);
        var index: usize = 0;
        while (index < raw.len) : (index += 1) {
            var byte = raw[index];
            if (byte == '\\') {
                index += 1;
                if (index == raw.len) return null;
                byte = switch (raw[index]) {
                    's' => ' ',
                    'n' => '\n',
                    't' => '\t',
                    'r' => '\r',
                    '\\' => '\\',
                    else => return null,
                };
            }
            result.appendAssumeCapacity(byte);
        }
        return result.items;
    }

    /// Empty if it is missing, damaged or not text.
    pub fn string(self: Reader, key: []const u8) Error![]const u8 {
        const raw = self.raw_value(key) orelse return "";
        if (!std.unicode.utf8ValidateSlice(raw)) return "";
        return try unescaped(self.arena, raw) orelse "";
    }

    pub fn boolean(self: Reader, key: []const u8) bool {
        return self.maybeBoolean(key) orelse false;
    }

    pub fn integer(self: Reader, comptime T: type, key: []const u8) T {
        return self.maybeInteger(T, key) orelse 0;
    }

    /// Null if it is missing or something else.
    pub fn maybeBoolean(self: Reader, key: []const u8) ?bool {
        const value = std.mem.trimEnd(u8, self.raw_value(key) orelse return null, space);
        if (std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "1")) return true;
        if (std.mem.eql(u8, value, "false") or std.mem.eql(u8, value, "0")) return false;
        return null;
    }

    /// Null if it is missing or something else.
    pub fn maybeInteger(self: Reader, comptime T: type, key: []const u8) ?T {
        // GLib forgives a space after an `int`, and more. Nothing writes one.
        const value = self.raw_value(key) orelse return null;
        // parseInt allows "1_000".
        if (std.mem.indexOfScalar(u8, value, '_') != null) return null;
        return std.fmt.parseInt(T, value, 10) catch null;
    }
};

pub fn putNumber(out: *key_file.Writer, key: []const u8, value: anytype) !void {
    var buffer: [24]u8 = undefined;
    try out.put(key, .{ .raw = std.fmt.bufPrint(&buffer, "{d}", .{value}) catch unreachable });
}

pub fn putFlag(out: *key_file.Writer, key: []const u8, value: bool) !void {
    try out.put(key, .{ .raw = if (value) "true" else "false" });
}

pub fn encode(arena: Allocator, transfer: *const Transfer) ![]const u8 {
    var out = key_file.Writer.init(arena);
    try out.section("transfer");
    try out.put("source", .{ .string = transfer.source });
    try out.put("destination", .{ .string = transfer.destination });
    try out.put("publication", .{ .string = transfer.publication });
    try putNumber(&out, "storage_device", transfer.storage_device);
    try putNumber(&out, "storage_inode", transfer.storage_inode);
    try putFlag(&out, "pending", transfer.pending);
    try putFlag(&out, "published", transfer.published);
    try putNumber(&out, "ratio", transfer.ratio);
    try putNumber(&out, "limit", transfer.limit);
    if (transfer.failure.len > 0 and transfer.canResume()) {
        try out.put("error", .{ .string = transfer.failure });
        // A failed choice of files is absent from libtorrent's resume data.
        if (transfer.requested.len > 0) {
            const chosen = try arena.dupe(u8, transfer.requested);
            for (chosen) |*file| file.* = if (file.* == engine.skip) '0' else '1';
            try out.put("retry_files", .{ .raw = chosen });
        }
    }
    try putNumber(&out, "deletion_mode", @backingInt(transfer.deletion_mode));
    try putFlag(&out, "deletion_probe", transfer.deletion_probe);
    return out.toOwnedSlice();
}

/// Replaces a file so that a crash leaves the old or the new one, and the new one
/// stays once this returned.
pub fn replace(arena: Allocator, path: [:0]const u8, data: []const u8, failure: *Failure) Error!void {
    const cannot_save = "Cannot save transfer state";
    const temporary = try std.fmt.allocPrintSentinel(arena, "{s}.tmp", .{path}, 0);
    const file = c.open(temporary, c.O_WRONLY | c.O_CREAT | c.O_TRUNC | c.O_CLOEXEC | c.O_NOFOLLOW, @as(c_uint, 0o600));
    if (file < 0) return failure.refuse(cannot_save);
    {
        defer _ = c.close(file);
        var rest = data;
        while (rest.len > 0) {
            const written = c.write(file, rest.ptr, rest.len);
            if (written <= 0) return failure.refuse(cannot_save);
            rest = rest[@intCast(written)..];
        }
        if (c.fsync(file) != 0) return failure.refuse(cannot_save);
    }
    if (c.rename(temporary, path) != 0) return failure.refuse(cannot_save);
    // The rename must survive a crash, not just the file contents.
    const folder = try arena.dupeSentinel(u8, std.fs.path.dirname(path) orelse ".", 0);
    const directory = c.open(folder, c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC);
    if (directory < 0) return failure.refuse("Cannot open transfer state directory");
    defer _ = c.close(directory);
    if (c.fsync(directory) != 0) return failure.refuse("Cannot sync transfer state directory");
}

/// All of a regular file, or null if it cannot be read or is larger than `limit`.
pub fn read(arena: Allocator, path: [:0]const u8, limit: usize) Error!?[]const u8 {
    const file = c.open(path, c.O_RDONLY | c.O_CLOEXEC);
    if (file < 0) return null;
    defer _ = c.close(file);
    var info: c.struct_stat = undefined;
    if (c.fstat(file, &info) != 0 or info.st_mode & c.S_IFMT != c.S_IFREG or info.st_size > limit) return null;
    const data = try arena.alloc(u8, @intCast(info.st_size));
    var filled: usize = 0;
    while (filled < data.len) {
        const got = c.read(file, data.ptr + filled, data.len - filled);
        if (got < 0) return null;
        if (got == 0) break;
        filled += @intCast(got);
    }
    return data[0..filled];
}

/// Removes a state file, if it is there, so that it stays removed after a crash.
pub fn remove(arena: Allocator, path: [:0]const u8, failure: *Failure) Error!void {
    if (c.unlink(path) != 0 and std.c._errno().* != @backingInt(std.c.E.NOENT))
        return failure.refuse("Cannot remove torrent state file");
    const folder = try arena.dupeSentinel(u8, std.fs.path.dirname(path) orelse ".", 0);
    const directory = c.open(folder, c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC | c.O_NOFOLLOW);
    if (directory < 0) return failure.refuse("Cannot open transfer state directory");
    defer _ = c.close(directory);
    if (c.fsync(directory) != 0) return failure.refuse("Cannot sync transfer state directory");
}

const testing = std.testing;

test "what GLib wrote is read as it was" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const reader = Reader.init(arena.allocator(), "transfer", "# a comment\n[other]\nsource=wrong\n[transfer]\nsource=\\s/a\tb\\\\c;d=e#f  \ndestination=/caf\u{e9}\r\n" ++
        "publication=\nstorage_inode=18446744073709551615\nratio=-1\nlimit=2x\npending=true\npublished=1 \n" ++
        "error=first\nerror=second\nbad=\xff\n").?;
    try testing.expectEqualStrings(" /a\tb\\c;d=e#f  ", try reader.string("source"));
    try testing.expectEqualStrings("/caf\u{e9}", try reader.string("destination"));
    try testing.expectEqualStrings("", try reader.string("publication"));
    try testing.expectEqualStrings("", try reader.string("none"));
    try testing.expectEqualStrings("second", try reader.string("error"));
    try testing.expectEqualStrings("", try reader.string("bad"));
    try testing.expectEqual(std.math.maxInt(u64), reader.integer(u64, "storage_inode"));
    try testing.expectEqual(-1, reader.integer(i32, "ratio"));
    try testing.expectEqual(0, reader.integer(i32, "limit"));
    try testing.expect(reader.boolean("pending") and reader.boolean("published") and !reader.boolean("none"));
}

test "what GLib refuses is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "not a key file",        "key=before a group",     "[transfer\nx=1",      "[transfer]\n=1",
        "[transfer]garbage\n",   "[transfer] # comment\n", "[transfer]]\n",       "[tr[ansfer]\n",
        "[]\n",                  "[tr\x01ansfer]\n",       "[transfer]\nx]=1",    "[transfer]\nx=1\x00\n",
        "[transfer]\n[x]y\nz=1", "[transfer]\n =1",        "[transfer]\n\x0bx\n", "[transfer]\nEncoding=latin1\n",
    }) |text| testing.expectEqual(null, Reader.init(a, "transfer", text)) catch |err| {
        std.debug.print("accepted: {s}\n", .{text});
        return err;
    };
    // GLib allows space around a header.
    try testing.expectEqualStrings("1", try Reader.init(a, "transfer", " [transfer] \t\nx=1").?.string("x"));
    for ([_][]const u8{ "/a\\q", "/a\\;", "/a\\", "/a\\ b", "/a\\x20", "\xc3" }) |raw| {
        const text = try std.fmt.allocPrint(a, "[transfer]\nx={s}\n", .{raw});
        try testing.expectEqualStrings("", try Reader.init(a, "transfer", text).?.string("x"));
    }
    for ([_][]const u8{ "", "1 ", "1x", "1_0", "0x1", "-1", "18446744073709551616" }) |raw| {
        const text = try std.fmt.allocPrint(a, "[transfer]\nx={s}\n", .{raw});
        try testing.expectEqual(null, Reader.init(a, "transfer", text).?.maybeInteger(u64, "x"));
    }
}

test "what is written is read back" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var transfer: Transfer = .{ .gpa = a, .source = " \t/s\\n\n", .destination = "/d ", .failure = "why", .requested = &.{ 4, 0 }, .storage_device = std.math.maxInt(u64) };
    const reader = Reader.init(a, "transfer", try encode(a, &transfer)).?;
    try testing.expectEqualStrings(transfer.source, try reader.string("source"));
    try testing.expectEqualStrings(transfer.destination, try reader.string("destination"));
    try testing.expectEqualStrings("why", try reader.string("error"));
    try testing.expectEqualStrings("10", try reader.string("retry_files"));
    try testing.expectEqual(transfer.storage_device, reader.integer(u64, "storage_device"));
    // A failure that cannot be resumed from is not kept.
    transfer.moving = true;
    try testing.expectEqualStrings("", try Reader.init(a, "transfer", try encode(a, &transfer)).?.string("error"));
}
