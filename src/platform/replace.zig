//! Gives a file new contents by moving a finished file over it. A reader sees
//! the old text or the new, and a failed write changes nothing.
//!
//! The path may be a symbolic link, or several: the file at their end is what
//! changes, and the links stay. Each is read relative to the folder it is
//! really in. Folders are held open from the first look to the move, and just
//! before it the whole way is walked again: another link, another folder or
//! another file there ends the save.
//!
//! What no program can rule out is a change by someone else between that last
//! look and the move itself. The move then still happens within the folder and
//! under the name that were checked, over whatever has been put there. Folders
//! that are links themselves (`~/.config` in another place) are followed by the
//! system and only compared, not listed.
const std = @import("std");
const builtin = @import("builtin");
const fs = @import("fs.zig");
const posix = std.posix;

/// Of one path. The system follows 40; a config needs two or three.
pub const max_links = 16;

pub const Error = error{
    OutOfMemory,
    FileNotFound,
    /// A link leads to nothing. No file is made at its end.
    DanglingLink,
    LinkLoop,
    /// A folder, a pipe or a device.
    NotRegular,
    AccessDenied,
    /// Behind a link: a file or link of another user, or a folder that anyone
    /// may change.
    UnsafeTarget,
    /// A link, a folder or the file is not the one that was looked at first.
    TargetChanged,
    /// Another save is on its way, or one was cut short just now.
    PathAlreadyExists,
    WriteFailed,
};

const Id = struct {
    dev: u64,
    ino: u64,

    fn of(found: fs.Stat) Id {
        return .{ .dev = found.dev, .ino = found.ino };
    }
};

/// A name on the way: the link, or at last the file.
const Step = struct {
    folder: Id,
    name: [:0]const u8,
    /// Null only for a file that is not there yet.
    entry: ?Id,
    /// Where a link leads, as it says.
    text: []const u8 = "",

    fn eql(self: Step, other: Step) bool {
        return std.meta.eql(self.folder, other.folder) and std.meta.eql(self.entry, other.entry) and
            std.mem.eql(u8, self.name, other.name) and std.mem.eql(u8, self.text, other.text);
    }
};

const Way = struct {
    steps: []const Step,
    /// The folder of the file, open.
    folder: c_int,
    file: ?fs.Stat,

    fn close(self: *const Way) void {
        _ = std.c.close(self.folder);
    }

    fn last(self: *const Way) Step {
        return self.steps[self.steps.len - 1];
    }

    fn eql(self: *const Way, other: *const Way) bool {
        if (self.steps.len != other.steps.len) return false;
        for (self.steps, other.steps) |a, b| if (!a.eql(b)) return false;
        return true;
    }
};

fn openFolder(from: c_int, path: [*:0]const u8) Error!c_int {
    while (true) {
        const fd = std.c.openat(from, path, posix.O{ .DIRECTORY = true, .CLOEXEC = true }, @as(c_uint, 0));
        if (fd >= 0) return fd;
        return switch (posix.errno(fd)) {
            .INTR => continue,
            .NOENT, .NOTDIR => error.FileNotFound,
            .LOOP => error.LinkLoop,
            .NOMEM => error.OutOfMemory,
            else => error.AccessDenied,
        };
    }
}

/// Follows `path` to its file. A plain path may end at a name that is free;
/// a link may not.
fn walk(a: std.mem.Allocator, path: []const u8) Error!Way {
    if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.FileNotFound;
    const user = std.c.geteuid();
    var steps: std.ArrayList(Step) = .empty;
    var folder: c_int = posix.AT.FDCWD;
    errdefer if (folder >= 0) {
        _ = std.c.close(folder);
    };
    var rest = path;
    while (true) {
        const slash = std.mem.lastIndexOfScalar(u8, rest, '/');
        const place = if (slash) |at| (if (at == 0) "/" else rest[0..at]) else ".";
        const name = try a.dupeSentinel(u8, rest[if (slash) |at| at + 1 else 0..], 0);
        if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.NotRegular;
        const linked = steps.items.len > 0;
        const next = openFolder(folder, try a.dupeSentinel(u8, place, 0)) catch |err|
            return if (linked and err == error.FileNotFound) error.DanglingLink else err;
        if (folder >= 0) _ = std.c.close(folder);
        folder = next;
        const parent = fs.statAt(folder, ".", true) orelse return error.AccessDenied;
        const entry = fs.statAt(folder, name, false) orelse {
            if (linked) return error.DanglingLink;
            try steps.append(a, .{ .folder = .of(parent), .name = name, .entry = null });
            return .{ .steps = steps.items, .folder = folder, .file = null };
        };
        const kind = entry.mode & posix.S.IFMT;
        const is_link = kind == posix.S.IFLNK;
        if (!is_link and kind != posix.S.IFREG) return error.NotRegular;
        if (is_link or linked) {
            // Links of the system are fine, those of other users are not.
            if (entry.uid != user and (!is_link or entry.uid != 0)) return error.UnsafeTarget;
            if (parent.mode & posix.S.IWOTH != 0 and parent.mode & posix.S.ISVTX == 0) return error.UnsafeTarget;
        }
        if (!is_link) {
            try steps.append(a, .{ .folder = .of(parent), .name = name, .entry = .of(entry) });
            return .{ .steps = steps.items, .folder = folder, .file = entry };
        }
        if (steps.items.len == max_links) return error.LinkLoop;
        var buffer: [posix.PATH_MAX]u8 = undefined;
        const length = std.c.readlinkat(folder, name, &buffer, buffer.len);
        if (length <= 0 or length == buffer.len) return error.TargetChanged;
        const text = try a.dupe(u8, buffer[0..@intCast(length)]);
        try steps.append(a, .{ .folder = .of(parent), .name = name, .entry = .of(entry), .text = text });
        rest = text;
    }
}

/// Whether a file is at the end of `path`, or what is wrong with it.
pub fn check(path: []const u8) Error!void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const way = try walk(arena.allocator(), path);
    defer way.close();
    if (way.file == null) return error.FileNotFound;
}

/// A finished file beside the one it will replace.
pub const Staged = struct {
    arena: std.heap.ArenaAllocator,
    path: []const u8,
    way: Way,
    temporary: [:0]const u8,
    published: bool = false,

    /// Writes `data` to `<name><suffix>` in the folder of the file, with the
    /// file's mode, group and attributes. That name is also the lock between
    /// programs that save the same file, whichever links they come by.
    pub fn init(child: std.mem.Allocator, io: std.Io, path: []const u8, suffix: []const u8, data: []const u8) Error!Staged {
        var arena = std.heap.ArenaAllocator.init(child);
        errdefer arena.deinit();
        const a = arena.allocator();
        const way = try walk(a, path);
        errdefer way.close();
        const file = way.file orelse return error.FileNotFound;
        const temporary = try std.fmt.allocPrintSentinel(a, "{s}{s}", .{ way.last().name, suffix }, 0);
        const fd = create(way.folder, temporary, 0o600) catch |err| again: {
            // One left by a program that was killed while saving.
            if (err != error.PathAlreadyExists or !abandoned(io, way.folder, temporary)) return err;
            _ = std.c.unlinkat(way.folder, temporary, 0);
            break :again try create(way.folder, temporary, 0o600);
        };
        defer _ = std.c.close(fd);
        errdefer _ = std.c.unlinkat(way.folder, temporary, 0);
        fs.writeAll(fd, data) catch return error.WriteFailed;
        try likeOriginal(a, &way, file, fd);
        if (std.c.fsync(fd) != 0) return error.WriteFailed;
        // The arena is copied only after its last use here.
        const own = try a.dupe(u8, path);
        return .{ .arena = arena, .path = own, .way = way, .temporary = temporary };
    }

    /// Moves it over the file, if that and the way to it are still the same.
    pub fn publish(self: *Staged) Error!void {
        const now = walk(self.arena.allocator(), self.path) catch |err| return switch (err) {
            error.FileNotFound, error.DanglingLink => error.TargetChanged,
            else => err,
        };
        defer now.close();
        if (!self.way.eql(&now)) return error.TargetChanged;
        const folder = self.way.folder;
        if (std.c.renameat(folder, self.temporary, folder, self.way.last().name) != 0) return error.WriteFailed;
        self.published = true;
        // The new text shows by now; this is only for a power cut.
        _ = std.c.fsync(folder);
    }

    pub fn deinit(self: *Staged) void {
        if (!self.published) _ = std.c.unlinkat(self.way.folder, self.temporary, 0);
        self.way.close();
        self.arena.deinit();
    }
};

/// Makes a file that is not there yet, whole or not at all. Never at the end
/// of a link, and never over what someone else has made meanwhile.
pub fn createNew(child: std.mem.Allocator, io: std.Io, path: []const u8, suffix: []const u8, data: []const u8) Error!void {
    var arena = std.heap.ArenaAllocator.init(child);
    defer arena.deinit();
    const a = arena.allocator();
    const way = try walk(a, path);
    defer way.close();
    if (way.file != null) return error.PathAlreadyExists;
    const name = way.last().name;
    const temporary = try std.fmt.allocPrintSentinel(a, "{s}{s}", .{ name, suffix }, 0);
    const fd = create(way.folder, temporary, 0o666) catch |err| again: {
        if (err != error.PathAlreadyExists or !abandoned(io, way.folder, temporary)) return err;
        _ = std.c.unlinkat(way.folder, temporary, 0);
        break :again try create(way.folder, temporary, 0o666);
    };
    defer _ = std.c.close(fd);
    errdefer _ = std.c.unlinkat(way.folder, temporary, 0);
    fs.writeAll(fd, data) catch return error.WriteFailed;
    if (std.c.fsync(fd) != 0) return error.WriteFailed;
    fs.renameNoReplaceAt(way.folder, temporary, way.folder, name) catch |err| switch (err) {
        error.PathAlreadyExists => return error.PathAlreadyExists,
        // Some file systems have no such move, but links.
        else => {
            const made = std.c.linkat(way.folder, temporary, way.folder, name, 0);
            if (made != 0) return if (posix.errno(made) == .EXIST) error.PathAlreadyExists else error.WriteFailed;
            _ = std.c.unlinkat(way.folder, temporary, 0);
        },
    };
    _ = std.c.fsync(way.folder);
}

fn create(folder: c_int, name: [*:0]const u8, mode: c_uint) Error!c_int {
    while (true) {
        const fd = std.c.openat(folder, name, posix.O{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, mode);
        if (fd >= 0) return fd;
        return switch (posix.errno(fd)) {
            .INTR => continue,
            .EXIST => error.PathAlreadyExists,
            .ACCES, .PERM, .ROFS => error.AccessDenied,
            else => error.WriteFailed,
        };
    }
}

/// A save takes milliseconds; its temporary file never gets this old.
fn abandoned(io: std.Io, folder: c_int, name: []const u8) bool {
    const stat = (std.Io.Dir{ .handle = folder }).statFile(io, name, .{ .follow_symlinks = false }) catch return false;
    return stat.kind == .file and stat.mtime.durationTo(std.Io.Clock.real.now(io)).toSeconds() > 30;
}

/// Mode, group and attributes of the file that goes. Where the group or an
/// access list cannot be kept, the new group gets no more than everyone.
fn likeOriginal(a: std.mem.Allocator, way: *const Way, file: fs.Stat, fd: c_int) Error!void {
    var mode: u32 = file.mode & 0o777;
    const everyone = mode & 0o007;
    const narrow = (mode & 0o707) | (mode & (everyone << 3));
    if (std.c.fchown(fd, std.math.maxInt(std.c.uid_t), file.gid) != 0) mode = narrow;
    if (std.c.fchmod(fd, @intCast(mode)) != 0) return error.WriteFailed;
    const source = std.c.openat(way.folder, way.last().name, posix.O{ .NOFOLLOW = true, .NONBLOCK = true, .NOCTTY = true, .CLOEXEC = true }, @as(c_uint, 0));
    if (source < 0) return error.AccessDenied;
    defer _ = std.c.close(source);
    fs.copyAttributes(a, source, fd) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (std.c.fchmod(fd, @intCast(narrow)) != 0) return error.WriteFailed;
    };
}

test "a replacement keeps links, mode and the old text until it is whole" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const at = struct {
        fn at(b: std.mem.Allocator, folder: []const u8, name: []const u8) ![:0]const u8 {
            return std.fmt.allocPrintSentinel(b, "{s}/{s}", .{ folder, name }, 0);
        }
    }.at;
    const read = struct {
        fn read(b: std.mem.Allocator, folder: []const u8, name: []const u8) ![]const u8 {
            return fs.readRegular(b, try at(b, folder, name), 100, false);
        }
    }.read;
    const libc = struct {
        extern "c" fn mkfifo([*:0]const u8, std.c.mode_t) c_int;
    };
    try tmp.dir.createDirPath(io, "real/deep");
    try tmp.dir.createDir(io, "away", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "real/file", .data = "old" });
    try t.expectEqual(@as(c_int, 0), std.c.chmod(try at(a, root, "real/file"), 0o666));
    // `..` counts from where the folder really is, not from how it was reached.
    try tmp.dir.symLink(io, "real/deep", "deep", .{});
    try tmp.dir.symLink(io, "../file", "real/deep/up", .{});
    for ([_][]const u8{ "real/file", "deep/up" }) |name| {
        var staged = try Staged.init(t.allocator, io, try at(a, root, name), ".tmp", name);
        defer staged.deinit();
        try t.expect(!std.mem.eql(u8, name, try read(a, root, "real/file")));
        // It is the lock of everyone who saves this file, by any way.
        try t.expectError(error.PathAlreadyExists, Staged.init(t.allocator, io, try at(a, root, "real/deep/up"), ".tmp", "x"));
        try staged.publish();
        try t.expectEqualStrings(name, try read(a, root, "real/file"));
        try t.expectEqual(@as(u32, 0o666), fs.stat(try at(a, root, "real/file")).?.mode & 0o777);
    }

    // What is refused, and stays as it is.
    try tmp.dir.symLink(io, "nothing", "dangling", .{});
    try tmp.dir.symLink(io, "none/file", "no-folder", .{});
    try tmp.dir.symLink(io, "round", "loop", .{});
    try tmp.dir.symLink(io, "loop", "round", .{});
    try tmp.dir.symLink(io, "real", "to-folder", .{});
    try tmp.dir.symLink(io, "/dev/null", "to-device", .{});
    try tmp.dir.symLink(io, "/etc/passwd", "to-system", .{});
    try t.expectEqual(@as(c_int, 0), libc.mkfifo(try at(a, root, "pipe"), 0o600));
    try tmp.dir.symLink(io, "pipe", "to-pipe", .{});
    try tmp.dir.createDir(io, "open", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "open/file", .data = "old" });
    try t.expectEqual(@as(c_int, 0), std.c.chmod(try at(a, root, "open"), 0o777));
    try tmp.dir.symLink(io, "open/file", "to-open", .{});
    const refused = [_]struct { []const u8, Error }{
        .{ "missing", error.FileNotFound },   .{ "none/file", error.FileNotFound }, .{ "dangling", error.DanglingLink },
        .{ "no-folder", error.DanglingLink }, .{ "loop", error.LinkLoop },          .{ "to-folder", error.NotRegular },
        .{ "to-device", error.NotRegular },   .{ "pipe", error.NotRegular },        .{ "to-pipe", error.NotRegular },
        .{ "to-open", error.UnsafeTarget },
    };
    for (refused) |case| {
        try t.expectError(case[1], Staged.init(t.allocator, io, try at(a, root, case[0]), ".tmp", "x"));
        try t.expectError(case[1], check(try at(a, root, case[0])));
        if (case[1] != error.FileNotFound) try t.expectError(case[1], createNew(t.allocator, io, try at(a, root, case[0]), ".tmp", "x"));
    }
    // The system's own files, unless the tests run as the system itself.
    if (std.c.geteuid() != 0) try t.expectError(error.UnsafeTarget, check(try at(a, root, "to-system")));
    try t.expect(fs.statAt(posix.AT.FDCWD, try at(a, root, "nothing"), false) == null);

    // Another file, another link or another folder there before the move.
    const Change = enum { file, link, folder };
    for (std.enums.values(Change)) |change| {
        try tmp.dir.createDirPath(io, "way");
        try tmp.dir.writeFile(io, .{ .sub_path = "way/file", .data = "old" });
        try tmp.dir.symLink(io, "way/file", "entry", .{});
        defer {
            tmp.dir.deleteTree(io, "way") catch {};
            tmp.dir.deleteTree(io, "moved") catch {};
            tmp.dir.deleteFile(io, "entry") catch {};
        }
        var staged = try Staged.init(t.allocator, io, try at(a, root, "entry"), ".tmp", "new");
        switch (change) {
            .file => {
                try tmp.dir.writeFile(io, .{ .sub_path = "other", .data = "theirs" });
                try tmp.dir.rename("other", tmp.dir, "way/file", io);
            },
            .link => {
                try tmp.dir.deleteFile(io, "entry");
                try tmp.dir.symLink(io, "real/file", "entry", .{});
            },
            .folder => {
                try tmp.dir.rename("way", tmp.dir, "moved", io);
                try tmp.dir.createDir(io, "way", .default_dir);
                try tmp.dir.writeFile(io, .{ .sub_path = "way/file", .data = "theirs" });
            },
        }
        try t.expectError(error.TargetChanged, staged.publish());
        staged.deinit();
        try t.expectEqualStrings(if (change == .link) "old" else "theirs", try read(a, root, "way/file"));
        try t.expectEqualStrings("deep/up", try read(a, root, "real/file"));
        if (change == .folder) try t.expectEqualStrings("old", try read(a, root, "moved/file"));
    }

    // New files: whole, never over another one.
    try createNew(t.allocator, io, try at(a, root, "made"), ".tmp", "made");
    try t.expectEqualStrings("made", try read(a, root, "made"));
    try t.expectError(error.PathAlreadyExists, createNew(t.allocator, io, try at(a, root, "made"), ".tmp", "again"));
    for ([_][]const u8{ ".", "real", "real/deep", "open" }) |folder| {
        var dir = try tmp.dir.openDir(io, folder, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| try t.expect(!std.mem.endsWith(u8, entry.name, ".tmp"));
    }
}
