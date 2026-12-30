//! What others can do to a save while it is on its way, in private folders.
const std = @import("std");
const builtin = @import("builtin");
const fs = @import("fs.zig");
const replace = @import("replace.zig");
const t = std.testing;
const io = t.io;
const Staged = replace.Staged;

extern "c" fn utimensat(c_int, [*:0]const u8, *const [2]std.c.timespec, c_uint) c_int;
extern "c" fn setxattr([*:0]const u8, [*:0]const u8, [*]const u8, usize, c_int) c_int;
extern "c" fn getxattr([*:0]const u8, [*:0]const u8, [*]u8, usize) isize;

const Place = struct {
    tmp: t.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,

    fn init(self: *Place) !void {
        self.* = .{ .tmp = t.tmpDir(.{ .iterate = true }), .arena = .init(t.allocator), .root = "" };
        self.root = try self.tmp.dir.realPathFileAlloc(io, ".", self.arena.allocator());
    }

    fn deinit(self: *Place) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn at(self: *Place, name: []const u8) ![:0]const u8 {
        return std.fmt.allocPrintSentinel(self.arena.allocator(), "{s}/{s}", .{ self.root, name }, 0);
    }

    fn write(self: *Place, name: []const u8, data: []const u8) !void {
        try self.tmp.dir.writeFile(io, .{ .sub_path = name, .data = data });
    }

    fn expect(self: *Place, name: []const u8, data: []const u8) !void {
        try t.expectEqualStrings(data, try fs.readRegular(self.arena.allocator(), try self.at(name), 100, false));
    }

    fn stage(self: *Place, name: []const u8, data: []const u8) !Staged {
        return Staged.init(t.allocator, io, try self.at(name), ".tmp", data);
    }

    /// As if its save had begun an hour ago.
    fn age(self: *Place, name: []const u8) !void {
        const past: std.c.timespec = .{ .sec = @intCast(@divTrunc(std.Io.Clock.real.now(io).toMilliseconds(), 1000) - 3600), .nsec = 0 };
        try t.expectEqual(@as(c_int, 0), utimensat(std.posix.AT.FDCWD, try self.at(name), &.{ past, past }, 0));
    }

    fn missing(self: *Place, name: []const u8) !bool {
        return fs.statAt(std.posix.AT.FDCWD, try self.at(name), false) == null;
    }
};

test "a slow save keeps its temporary file, and one that was cut short gives it up" {
    var p: Place = undefined;
    try p.init();
    defer p.deinit();
    try p.write("file", "old");
    var slow = try p.stage("file", "slow");
    try p.age("file.tmp");
    // Longer than any save should take, but its writer lives.
    try t.expectError(error.PathAlreadyExists, p.stage("file", "eager"));
    try slow.publish("old");
    slow.deinit();
    try p.expect("file", "slow");
    // Nobody holds this one. While it is new its writer may just have made it.
    try p.write("file.tmp", "half");
    try t.expectError(error.PathAlreadyExists, p.stage("file", "next"));
    try p.age("file.tmp");
    var next = try p.stage("file", "next");
    defer next.deinit();
    try next.publish("slow");
    try p.expect("file", "next");
    try t.expect(try p.missing("file.tmp"));
    // What is no file of ours is nobody's leftover.
    try p.tmp.dir.symLink(io, "file", "file.tmp", .{});
    try t.expectError(error.PathAlreadyExists, p.stage("file", "x"));
    try p.expect("file", "next");
}

test "only the file that was staged is moved, and only that one is removed" {
    var p: Place = undefined;
    try p.init();
    defer p.deinit();
    for ([_]bool{ true, false }) |present| {
        try p.write("file", "old");
        var staged = try p.stage("file", "mine");
        try p.tmp.dir.deleteFile(io, "file.tmp");
        if (present) try p.write("file.tmp", "theirs");
        try t.expectError(error.TargetChanged, staged.publish("old"));
        staged.deinit();
        try p.expect("file", "old");
        if (present) try p.expect("file.tmp", "theirs");
        p.tmp.dir.deleteFile(io, "file.tmp") catch {};
    }
    // The text is that of the file itself, also when it is written in place.
    var staged = try p.stage("file", "mine");
    defer staged.deinit();
    try p.write("file", "OLD");
    try t.expectError(error.TargetChanged, staged.publish("old"));
    try p.expect("file", "OLD");
}

test "a file that is made private during a save stays private" {
    var p: Place = undefined;
    try p.init();
    defer p.deinit();
    try p.write("file", "old");
    const file = try p.at("file");
    try t.expectEqual(@as(c_int, 0), std.c.chmod(file, 0o644));
    var staged = try p.stage("file", "new");
    defer staged.deinit();
    try t.expectEqual(@as(c_int, 0), std.c.chmod(file, 0o600));
    try t.expectError(error.TargetChanged, staged.publish("old"));
    try t.expectEqual(@as(u32, 0o600), fs.stat(file).?.mode & 0o777);
}

test "a save gives no one access through the folder's access list" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var p: Place = undefined;
    try p.init();
    defer p.deinit();
    const no_id = std.math.maxInt(u32);
    const Entry = extern struct { tag: u16, bits: u16, id: u32 = no_id };
    const List = extern struct { version: u32 = 2, entries: [5]Entry };
    const list: List = .{ .entries = .{
        .{ .tag = 0x01, .bits = 6 }, .{ .tag = 0x02, .bits = 6, .id = 12345 }, .{ .tag = 0x04, .bits = 4 },
        .{ .tag = 0x10, .bits = 6 }, .{ .tag = 0x20, .bits = 0 },
    } };
    try p.write("file", "old");
    const file = try p.at("file");
    try t.expectEqual(@as(c_int, 0), std.c.chmod(file, 0o640));
    var buffer: [256]u8 = undefined;
    const name = "system.posix_acl_access";
    // New files in the folder let 12345 in; this one never did.
    if (setxattr(try p.at("."), "system.posix_acl_default", std.mem.asBytes(&list), @sizeOf(List), 0) != 0) return error.SkipZigTest;
    {
        var staged = try p.stage("file", "new");
        defer staged.deinit();
        try staged.publish("old");
    }
    try p.expect("file", "new");
    try t.expect(getxattr(file, name, &buffer, buffer.len) < 0);
    try t.expectEqual(@as(u32, 0o640), fs.stat(file).?.mode & 0o777);
    // A list of its own is kept as it is.
    try t.expectEqual(@as(c_int, 0), setxattr(file, name, std.mem.asBytes(&list), @sizeOf(List), 0));
    var before: [256]u8 = undefined;
    const length = getxattr(file, name, &before, before.len);
    {
        var staged = try p.stage("file", "newer");
        defer staged.deinit();
        try staged.publish("new");
    }
    try t.expectEqualStrings(before[0..@intCast(length)], buffer[0..@intCast(getxattr(file, name, &buffer, buffer.len))]);
}

test "links do not lead into folders that others can change" {
    // Only the system can give a folder away.
    if (std.c.geteuid() != 0) return error.SkipZigTest;
    var p: Place = undefined;
    try p.init();
    defer p.deinit();
    const libc = struct {
        extern "c" fn chown([*:0]const u8, std.c.uid_t, std.c.gid_t) c_int;
    };
    try p.tmp.dir.createDir(io, "folder", .default_dir);
    try p.write("folder/file", "old");
    try p.tmp.dir.symLink(io, "folder/file", "link", .{});
    const folder = try p.at("folder");
    const Case = struct { uid: u32, gid: u32, mode: u16, fine: bool };
    for ([_]Case{
        // Also the group of one's own number: others can be in it.
        .{ .uid = 0, .gid = 0, .mode = 0o775, .fine = false },
        .{ .uid = 0, .gid = 4242, .mode = 0o755, .fine = true },
        .{ .uid = 0, .gid = 4242, .mode = 0o775, .fine = false },
        .{ .uid = 0, .gid = 4242, .mode = 0o1775, .fine = true }, // as /tmp
        .{ .uid = 4242, .gid = 0, .mode = 0o755, .fine = false },
        .{ .uid = 0, .gid = 0, .mode = 0o777, .fine = false },
    }) |case| {
        try t.expectEqual(@as(c_int, 0), libc.chown(folder, case.uid, case.gid));
        try t.expectEqual(@as(c_int, 0), std.c.chmod(folder, case.mode));
        if (case.fine) try replace.check(try p.at("link")) else try t.expectError(error.UnsafeTarget, replace.check(try p.at("link")));
        // A plain path is the user's own choice.
        try replace.check(try p.at("folder/file"));
    }
}

test "a new file is not made in a folder that was exchanged meanwhile" {
    var p: Place = undefined;
    try p.init();
    defer p.deinit();
    for ([_][]const u8{ "one", "two" }) |name| try p.tmp.dir.createDir(io, name, .default_dir);
    try p.tmp.dir.symLink(io, "one", "current", .{});
    var staged = try Staged.initNew(t.allocator, io, try p.at("current/file"), ".tmp", "new");
    try p.tmp.dir.deleteFile(io, "current");
    try p.tmp.dir.symLink(io, "two", "current", .{});
    try t.expectError(error.TargetChanged, staged.publish(null));
    staged.deinit();
    for ([_][]const u8{ "one/file", "two/file", "one/file.tmp" }) |name| try t.expect(try p.missing(name));

    // Someone else was first.
    staged = try Staged.initNew(t.allocator, io, try p.at("current/file"), ".tmp", "new");
    defer staged.deinit();
    try p.write("two/file", "theirs");
    try t.expectError(error.PathAlreadyExists, staged.publish(null));
    try p.expect("two/file", "theirs");
}

test "links do not lead into folders whose access list lets others write" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var p: Place = undefined;
    try p.init();
    defer p.deinit();
    try p.tmp.dir.createDir(io, "folder", .default_dir);
    try p.write("folder/file", "old");
    try p.tmp.dir.symLink(io, "folder/file", "link", .{});
    const folder = try p.at("folder");
    const link = try p.at("link");
    const no_id = std.math.maxInt(u32);
    const Entry = extern struct { tag: u16, bits: u16, id: u32 = no_id };
    const me = std.c.geteuid();
    const Case = struct { user: u32 = 12345, user_bits: u16 = 0, group: u16 = 5, named_group: u16 = 0, mask: u16 = 7, sticky: bool = false, fine: bool };
    for ([_]Case{
        .{ .fine = true }, // the mask alone lets nobody in
        .{ .user_bits = 7, .fine = false },
        .{ .user_bits = 7, .mask = 5, .fine = true },
        .{ .user_bits = 7, .sticky = true, .fine = true },
        .{ .user = me, .user_bits = 7, .fine = true },
        .{ .user = 0, .user_bits = 7, .fine = true },
        .{ .group = 7, .fine = false },
        .{ .named_group = 7, .fine = false },
        .{ .named_group = 2, .fine = false },
    }) |case| {
        const list: extern struct { version: u32 = 2, entries: [6]Entry } = .{ .entries = .{
            .{ .tag = 0x01, .bits = 7 },
            .{ .tag = 0x02, .bits = case.user_bits, .id = case.user },
            .{ .tag = 0x04, .bits = case.group },
            .{ .tag = 0x08, .bits = case.named_group, .id = 12345 },
            .{ .tag = 0x10, .bits = case.mask },
            .{ .tag = 0x20, .bits = 0 },
        } };
        if (setxattr(folder, "system.posix_acl_access", std.mem.asBytes(&list), @sizeOf(@TypeOf(list)), 0) != 0) return error.SkipZigTest;
        const mode = fs.stat(folder).?.mode & 0o777;
        try t.expectEqual(@as(c_int, 0), std.c.chmod(folder, @intCast(mode | @as(u32, if (case.sticky) 0o1000 else 0))));
        errdefer std.debug.print("{any}\n", .{case});
        if (case.fine) {
            var staged = try p.stage("link", "old");
            defer staged.deinit();
            try staged.publish("old");
        } else {
            try t.expectError(error.UnsafeTarget, p.stage("link", "new"));
            try p.expect("folder/file", "old");
        }
        // A plain path, there or not, is the user's own choice.
        try replace.check(try p.at("folder/file"));
        try replace.createNew(t.allocator, io, try p.at("folder/new"), ".tmp", "new");
        try p.tmp.dir.deleteFile(io, "folder/new");
    }
    try t.expectEqual(@as(c_int, 0), std.c.chmod(folder, 0o755));
    try replace.check(link);
}
