//! Where a transfer's data may be, and whether a folder is still the one it was.

const std = @import("std");
const c = @import("c");
const engine = @import("engine.zig");
const Transfer = @import("transfer.zig").Transfer;
const Allocator = std.mem.Allocator;
const Failure = engine.Failure;
const Error = engine.Error;

pub const partials = ".rediwm-partials";

/// `folder` with `name` in it. `folder` is kept as it was written.
pub fn join(arena: Allocator, folder: []const u8, name: []const u8) Error![:0]const u8 {
    const slash = if (std.mem.endsWith(u8, folder, "/")) "" else "/";
    return std.fmt.allocPrintSentinel(arena, "{s}{s}{s}", .{ folder, slash, name }, 0);
}

/// `path` without empty and "." parts, and without a "/" at the end. Only text:
/// it follows no link. ".." is refused, since what it means depends on links.
pub fn normalized(arena: Allocator, path: []const u8, failure: *Failure) Error![:0]const u8 {
    var result: std.ArrayList(u8) = .empty;
    if (std.mem.startsWith(u8, path, "/")) try result.append(arena, '/');
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return failure.refuse("Unsafe parent directory component");
        if (std.mem.eql(u8, part, ".")) continue;
        if (result.items.len > 1 or (result.items.len == 1 and result.items[0] != '/')) try result.append(arena, '/');
        try result.appendSlice(arena, part);
    }
    return result.toOwnedSliceSentinel(arena, 0);
}

/// The one folder this transfer may have its data in. Refuses if `storage`, what
/// libtorrent says, is another.
pub fn boundary(arena: Allocator, transfer: *const Transfer, storage: []const u8, failure: *Failure) Error![:0]const u8 {
    if (transfer.id.len != 40 and transfer.id.len != 64) return failure.refuse("Invalid torrent identity");
    for (transfer.id) |digit| switch (digit) {
        '0'...'9', 'a'...'f' => {},
        else => return failure.refuse("Invalid torrent identity"),
    };
    const destination = try normalized(arena, transfer.destination, failure);
    if (!std.mem.startsWith(u8, destination, "/")) return failure.refuse("Invalid torrent destination");
    const expected = if (transfer.published) published: {
        const publication = try normalized(arena, transfer.publication, failure);
        const parent = std.fs.path.dirname(publication) orelse "";
        if (!std.mem.startsWith(u8, publication, "/") or !std.mem.eql(u8, parent, destination) or
            !std.mem.eql(u8, std.fs.path.extension(publication), ".download"))
            return failure.refuse("Invalid torrent publication directory");
        break :published publication;
    } else try join(arena, try join(arena, destination, partials), transfer.id);
    const actual = try normalized(arena, storage, failure);
    if (!std.mem.startsWith(u8, actual, "/") or std.mem.eql(u8, actual, destination) or !std.mem.eql(u8, actual, expected))
        return failure.refuse("Torrent storage is outside its deletion boundary");
    return actual;
}

/// Opens an absolute path one part at a time, following no link.
pub fn openFolder(arena: Allocator, path: []const u8, failure: *Failure) Error!std.posix.fd_t {
    if (path.len < 2 or path[0] != '/') return failure.refuse("Invalid deletion root");
    const flags = c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC;
    var fd = c.open("/", flags);
    if (fd < 0) return failure.refuse("Cannot open filesystem root");
    var parts = std.mem.splitScalar(u8, path[1..], '/');
    while (parts.next()) |part| {
        if (part.len == 0 and parts.index != null) continue; // "//" is "/".
        const parent = fd;
        defer _ = c.close(parent);
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, ".."))
            return failure.refuse("Invalid deletion path component");
        fd = c.openat(parent, try arena.dupeSentinel(u8, part, 0), flags | c.O_NOFOLLOW);
        if (fd < 0) return failure.refuse("Cannot safely open torrent storage");
    }
    return fd;
}

/// Whether `info` is the folder the transfer was given.
pub fn isStorage(transfer: *const Transfer, info: *const c.struct_stat) bool {
    return info.st_mode & c.S_IFMT == c.S_IFDIR and
        info.st_dev == transfer.storage_device and info.st_ino == transfer.storage_inode;
}

/// The real path, links resolved, of as much of `path` as exists, with the rest of
/// it added. `path` is absolute.
fn resolved(arena: Allocator, path: []const u8, failure: *Failure) Error![]const u8 {
    var end = path.len;
    while (true) {
        const start: [:0]const u8 = if (end == 0) "/" else try arena.dupeSentinel(u8, path[0..end], 0);
        if (c.realpath(start, null)) |found| {
            defer std.c.free(found);
            return appended(arena, std.mem.span(@as([*:0]const u8, @ptrCast(found))), path[end..]);
        }
        switch (std.posix.errno(@as(c_int, -1))) {
            .NOENT, .NOTDIR => {},
            else => return failure.refuse("Cannot check where the original torrent file is"),
        }
        if (end == 0) return failure.refuse("Cannot open filesystem root");
        end = std.mem.lastIndexOfScalar(u8, path[0..end], '/') orelse 0;
    }
}

/// `rest` has no links: it does not exist. ".." takes back the part before it.
fn appended(arena: Allocator, base: []const u8, rest: []const u8) Error![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    if (!std.mem.eql(u8, base, "/")) try result.appendSlice(arena, base);
    var parts = std.mem.tokenizeScalar(u8, rest, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            result.items.len = std.mem.lastIndexOfScalar(u8, result.items, '/') orelse 0;
            continue;
        }
        try result.append(arena, '/');
        try result.appendSlice(arena, part);
    }
    return if (result.items.len == 0) "/" else result.items;
}

fn contains(folder: []const u8, path: []const u8) bool {
    if (std.mem.eql(u8, folder, "/")) return true;
    return std.mem.startsWith(u8, path, folder) and (path.len == folder.len or path[folder.len] == '/');
}

/// Refuses if the torrent file the user opened is in `folder`: as it was named, or
/// as what a link there names.
pub fn protectSource(arena: Allocator, transfer: *const Transfer, folder: [:0]const u8, failure: *Failure) Error!void {
    const source = transfer.source;
    if (source.len == 0 or std.mem.startsWith(u8, source, "magnet:?")) return;
    if (source[0] != '/') return failure.refuse("Cannot check where the original torrent file is");
    const found = c.realpath(folder, null) orelse return failure.refuse("Cannot safely open torrent storage");
    defer std.c.free(found);
    const root = std.mem.span(@as([*:0]const u8, @ptrCast(found)));
    const slash = std.mem.lastIndexOfScalar(u8, source, '/').?;
    const entry = try join(arena, try resolved(arena, source[0..slash], failure), source[slash + 1 ..]);
    if (contains(root, entry) or contains(root, try resolved(arena, source, failure)))
        return failure.refuse("Torrent storage contains the original torrent file");
}

pub const Identity = struct {
    /// `st_dev`, as the state files have it. platform.fs encodes it differently.
    device: u64,
    inode: u64,
    ours: bool,
    private: bool,
};

pub fn identify(arena: Allocator, path: []const u8, failure: *Failure) Error!?Identity {
    const fd = try openFolder(arena, path, failure);
    defer _ = c.close(fd);
    var info: c.struct_stat = undefined;
    if (c.fstat(fd, &info) != 0) return null;
    return .{
        .device = @intCast(info.st_dev),
        .inode = @intCast(info.st_ino),
        .ours = info.st_uid == c.getuid(),
        .private = info.st_mode & 0o077 == 0,
    };
}

/// Refuses if `path` is not the folder the transfer was given.
pub fn verify(arena: Allocator, transfer: *const Transfer, path: []const u8, failure: *Failure) Error!void {
    if (transfer.storage_inode == 0) return failure.refuse("Torrent storage identity is not recorded");
    const now = try identify(arena, path, failure);
    if (now) |found| if (found.ours and found.device == transfer.storage_device and found.inode == transfer.storage_inode) return;
    return failure.refuse("Torrent storage directory identity changed");
}

pub const Existing = enum { missing, private_folder, unsafe };

/// Whether `path` itself, not what a link there names, is a folder only we can use.
pub fn existing(path: [:0]const u8) Existing {
    var info: c.struct_stat = undefined;
    if (c.lstat(path, &info) != 0) return .missing;
    const folder = info.st_mode & c.S_IFMT == c.S_IFDIR;
    return if (folder and info.st_uid == c.getuid() and info.st_mode & 0o077 == 0) .private_folder else .unsafe;
}

const testing = std.testing;

test "normalized paths" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var failure: Failure = .{};
    for ([_][2][]const u8{
        .{ "/a/b", "/a/b" },               .{ "/a/b/", "/a/b" }, .{ "/a//b/./c//", "/a/b/c" }, .{ "//a", "/a" },
        .{ "/", "/" },                     .{ "/./", "/" },      .{ "a/./b/", "a/b" },         .{ "", "" },
        .{ "/a/...b/ c ", "/a/...b/ c " },
    }) |case| try testing.expectEqualStrings(case[1], try normalized(arena.allocator(), case[0], &failure));
    for ([_][]const u8{ "/a/../b", "..", "/a/.." }) |path|
        try testing.expectError(error.Refused, normalized(arena.allocator(), path, &failure));
}

test "a transfer has one folder" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var failure: Failure = .{};
    const id: [40]u8 = @splat('a');
    var transfer: Transfer = .{ .gpa = a, .id = &id, .destination = "/d//x/" };
    const staging = "/d/x/.rediwm-partials/" ++ id;
    try testing.expectEqualStrings(staging, try boundary(a, &transfer, "/d//x/.rediwm-partials/" ++ id, &failure));
    for ([_][]const u8{ "/d/x", "/d/x/other", "/d/x/.rediwm-partials", staging ++ "/in", "relative" }) |path|
        try testing.expectError(error.Refused, boundary(a, &transfer, path, &failure));
    transfer.published = true;
    for ([_][]const u8{ "", "/d/x/a", "/d/a.download", "/d/x/y/a.download", "x/a.download", "/d/x/.download" }) |publication| {
        transfer.publication = publication;
        try testing.expectError(error.Refused, boundary(a, &transfer, publication, &failure));
    }
    transfer.publication = "/d/x/a.b.download";
    try testing.expectEqualStrings("/d/x/a.b.download", try boundary(a, &transfer, "/d/x/a.b.download/", &failure));
    try testing.expectError(error.Refused, boundary(a, &transfer, staging, &failure));
    transfer.id = "../../../../../../../../../../../../etc/x";
    try testing.expectError(error.Refused, boundary(a, &transfer, staging, &failure));
}

test "a path that does not exist, resolved" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_][3][]const u8{
        .{ "/a", "", "/a" },              .{ "/a", "/b/c", "/a/b/c" }, .{ "/a/b", "/x/../c", "/a/b/c" },
        .{ "/a/b", "/../../../c", "/c" }, .{ "/", "b/./c/", "/b/c" },  .{ "/a", "/..", "/" },
    }) |case| try testing.expectEqualStrings(case[2], try appended(arena.allocator(), case[0], case[1]));
    for ([_][2][]const u8{ .{ "/a", "/a" }, .{ "/a", "/a/b" }, .{ "/", "/x" } }) |inside|
        try testing.expect(contains(inside[0], inside[1]));
    for ([_][2][]const u8{ .{ "/a", "/ab" }, .{ "/a/b", "/a" }, .{ "/a", "/" } }) |outside|
        try testing.expect(!contains(outside[0], outside[1]));
}

test "the torrent file is found in the storage, however it is named" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "storage/sub");
    try tmp.dir.createDirPath(io, "storage2");
    try tmp.dir.writeFile(io, .{ .sub_path = "storage/in.torrent", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "out.torrent", .data = "x" });
    for ([_][2][:0]const u8{ .{ "storage/in.torrent", "to-in" }, .{ "out.torrent", "storage/to-out" }, .{ "storage", "to-storage" } }) |link|
        try testing.expectEqual(0, c.symlink(try join(a, root, link[0]), try join(a, root, link[1])));
    const storage = try join(a, root, "storage");
    var failure: Failure = .{};
    var transfer: Transfer = .{ .gpa = a };
    for ([_][]const u8{
        "storage/in.torrent",   "storage/sub/../in.torrent", "to-in",             "storage/to-out",    "to-storage/in.torrent",
        "storage/gone.torrent", "storage/gone/a.torrent",    "to-storage/gone/x", "gone/../storage/x", "storage",
    }) |name| {
        transfer.source = try join(a, root, name);
        try testing.expectError(error.Refused, protectSource(a, &transfer, storage, &failure));
        try testing.expectEqualStrings("Torrent storage contains the original torrent file", failure.text());
    }
    for ([_][]const u8{ "out.torrent", "gone.torrent", "storage2/in.torrent", "storage/../out.torrent" }) |name| {
        transfer.source = try join(a, root, name);
        try protectSource(a, &transfer, storage, &failure);
    }
    transfer.source = "magnet:?xt=urn:btih:storage";
    try protectSource(a, &transfer, storage, &failure);
    transfer.source = "relative.torrent";
    try testing.expectError(error.Refused, protectSource(a, &transfer, storage, &failure));
}
