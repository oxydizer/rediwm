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

/// Opens a normalized absolute path one part at a time, following no link.
pub fn openFolder(arena: Allocator, path: []const u8, failure: *Failure) Error!std.posix.fd_t {
    if (path.len < 2 or path[0] != '/') return failure.refuse("Invalid deletion root");
    const flags = c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC;
    var fd = c.open("/", flags);
    if (fd < 0) return failure.refuse("Cannot open filesystem root");
    var parts = std.mem.splitScalar(u8, path[1..], '/');
    while (parts.next()) |part| {
        const parent = fd;
        defer _ = c.close(parent);
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, ".."))
            return failure.refuse("Invalid deletion path component");
        fd = c.openat(parent, try arena.dupeSentinel(u8, part, 0), flags | c.O_NOFOLLOW);
        if (fd < 0) return failure.refuse("Cannot safely open torrent storage");
    }
    return fd;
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
