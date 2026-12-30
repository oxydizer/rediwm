//! Watches one file by its path, also through symbolic links: every folder on
//! the way is watched for the name in it. A link that is put somewhere else,
//! a file that is replaced at the end, and a folder that is made later are all
//! noticed. Links are looked at, no file is opened.
const std = @import("std");
const fs = @import("fs.zig");
const watch = @import("watch.zig");
const max_links = @import("replace.zig").max_links;

/// A name on the way to a file.
pub const Place = struct { folder: []const u8, name: []const u8, link: bool };

/// `path`, then where its links lead. The last one may not exist.
pub fn places(a: std.mem.Allocator, path: []const u8) error{OutOfMemory}![]const Place {
    var result: std.ArrayList(Place) = .empty;
    var at = path;
    while (true) {
        const folder = std.fs.path.dirname(at) orelse ".";
        var buffer: [std.posix.PATH_MAX]u8 = undefined;
        const length = std.c.readlink(try a.dupeSentinel(u8, at, 0), &buffer, buffer.len);
        const link = length > 0 and length < buffer.len and result.items.len < max_links;
        try result.append(a, .{ .folder = folder, .name = std.fs.path.basename(at), .link = link });
        if (!link) return result.items;
        const text = buffer[0..@intCast(length)];
        // Joined as it is: the system takes `..` from where the folder really is.
        at = if (text[0] == '/') try a.dupe(u8, text) else try std.fmt.allocPrint(a, "{s}/{s}", .{ folder, text });
    }
}

pub const File = struct {
    watcher: watch.Watcher,
    path: []const u8,
    arena: std.heap.ArenaAllocator,
    points: []const Point = &.{},

    const Point = struct {
        place: Place,
        handle: watch.Watch,
        /// The folder is missing; its nearest parent is watched.
        waiting: bool,
    };
    const interest: watch.Flags = .{ .written = true, .moved_to = true, .created = true, .deleted = true, .moved_from = true };

    /// `path` is borrowed.
    pub fn init(child: std.mem.Allocator, path: []const u8) error{ Unavailable, OutOfMemory }!File {
        var self: File = .{ .watcher = try watch.Watcher.init(), .path = path, .arena = .init(child) };
        errdefer self.deinit();
        _ = try self.arm();
        return self;
    }

    pub fn deinit(self: *File) void {
        self.watcher.deinit();
        self.arena.deinit();
        self.points = &.{};
    }

    /// Follows the links again. Folders that stay keep their watch. True: the
    /// links lead another way than before.
    fn arm(self: *File) error{OutOfMemory}!bool {
        var arena = std.heap.ArenaAllocator.init(self.arena.child_allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const way = try places(a, self.path);
        const points = try a.alloc(Point, way.len);
        for (way, points) |place, *point| {
            const found = self.watcher.add(place.folder, interest);
            point.* = .{ .place = place, .waiting = found == null, .handle = found orelse self.watcher.addOrParent(place.folder, interest) orelse watch.none };
        }
        for (self.points) |old| {
            for (points) |new| {
                if (new.handle == old.handle) break;
            } else if (old.handle != watch.none) self.watcher.remove(old.handle);
        }
        const other = other: {
            if (self.points.len != points.len) break :other true;
            for (self.points, points) |old, new| {
                if (!std.mem.eql(u8, old.place.folder, new.place.folder) or !std.mem.eql(u8, old.place.name, new.place.name)) break :other true;
            }
            break :other false;
        };
        self.arena.deinit();
        self.arena = arena;
        self.points = points;
        return other;
    }

    fn waits(self: *const File) bool {
        for (self.points) |point| if (point.waiting) return true;
        return false;
    }

    const Seen = struct {
        file: *const File,
        changed: bool = false,
        moved: bool = false,

        fn event(self: *Seen, ev: watch.Event) void {
            if (ev.flags.overflow) {
                self.changed = true;
                self.moved = true;
                return;
            }
            for (self.file.points) |point| {
                if (point.handle != ev.watch) continue;
                if (point.waiting or ev.flags.lost()) {
                    self.moved = true;
                } else if (std.mem.eql(u8, ev.name, point.place.name)) {
                    // Completed writes and replacements only: never a file
                    // that is half written.
                    if (ev.flags.matches(.{ .written = true, .moved_to = true })) self.changed = true;
                    if (point.place.link or ev.flags.matches(.{ .created = true, .moved_to = true })) self.moved = true;
                }
            }
        }
    };

    /// Takes the queued events. True: the file at the end has new contents, or
    /// is another one. Also while it does not say so: a caller that finds
    /// nothing there keeps what it has.
    pub fn changed(self: *File) bool {
        var seen: Seen = .{ .file = self };
        self.watcher.drain(&seen, Seen.event) catch {};
        if (!seen.moved) return seen.changed;
        const waited = self.waits();
        var elsewhere = false;
        // Between looking and watching the way can change again.
        for (0..4) |_| {
            elsewhere = (self.arm() catch return seen.changed) or elsewhere;
            var more: Seen = .{ .file = self };
            self.watcher.drain(&more, Seen.event) catch {};
            seen.changed = seen.changed or more.changed;
            if (!more.moved) break;
        }
        // A new link leads to a whole file at once, and a folder that was
        // waited for can have it already. A file that is only just made in a
        // known folder is still being written: that is told later.
        const linked = elsewhere and self.points.len > 1;
        return seen.changed or ((linked or (waited and !self.waits())) and self.exists());
    }

    fn exists(self: *const File) bool {
        var buffer: [std.posix.PATH_MAX]u8 = undefined;
        const name = std.fmt.bufPrintSentinel(&buffer, "{s}", .{self.path}, 0) catch return false;
        return fs.stat(name) != null;
    }
};

const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,

    fn init(self: *Fixture) !void {
        self.* = .{ .tmp = std.testing.tmpDir(.{}), .arena = .init(std.testing.allocator), .root = "" };
        self.root = try self.tmp.dir.realPathFileAlloc(std.testing.io, ".", self.arena.allocator());
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn write(self: *Fixture, name: []const u8) !void {
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = name });
    }

    fn replace(self: *Fixture, name: []const u8) !void {
        try self.write("new.tmp");
        try self.tmp.dir.rename("new.tmp", self.tmp.dir, name, std.testing.io);
    }

    fn link(self: *Fixture, to: []const u8, name: []const u8) !void {
        self.tmp.dir.deleteFile(std.testing.io, name) catch {};
        try self.tmp.dir.symLink(std.testing.io, to, name, .{});
    }
};

test "a followed file is told of at the end of its links, wherever they lead now" {
    const t = std.testing;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    for ([_][]const u8{ "home", "one", "two" }) |name| try f.tmp.dir.createDir(t.io, name, .default_dir);
    try f.write("one/file");
    try f.write("two/file");
    try f.link("file", "one/current");
    try f.link("../one/current", "home/config");
    const path = try std.fs.path.join(f.arena.allocator(), &.{ f.root, "home/config" });
    const way = try places(f.arena.allocator(), path);
    try t.expectEqual(@as(usize, 3), way.len);
    try t.expect(way[0].link and way[1].link and !way[2].link);

    var file = try File.init(t.allocator, path);
    defer file.deinit();
    try t.expect(!file.changed());
    // In place and by a move, at the end only.
    try f.write("one/file");
    try t.expect(file.changed());
    try f.replace("one/file");
    try t.expect(file.changed());
    try f.write("one/other");
    try f.write("home/other");
    try f.write("two/file");
    try t.expect(!file.changed());
    // The link in the middle, then the first one, by a move as `ln -sfn` does.
    try f.link("../two/file", "one/current");
    try t.expect(file.changed());
    try f.write("one/file");
    try t.expect(!file.changed());
    try f.replace("two/file");
    try t.expect(file.changed());
    try f.link("../one/file", "home/config.new");
    try f.tmp.dir.rename("home/config.new", f.tmp.dir, "home/config", t.io);
    try t.expect(file.changed());
    try f.write("two/file");
    try t.expect(!file.changed());
    try f.write("one/file");
    try t.expect(file.changed());

    // Into nothing, then something comes there. A file being made is not told
    // of before it is closed.
    try f.link("../three/file", "home/config");
    try t.expect(!file.changed());
    try f.tmp.dir.createDir(t.io, "three", .default_dir);
    try t.expect(!file.changed());
    {
        const made = try f.tmp.dir.createFile(t.io, "three/file", .{});
        defer made.close(t.io);
        try t.expect(!file.changed());
    }
    try t.expect(file.changed());

    // The link becomes a plain file, and a loop ends nothing.
    try f.replace("home/config");
    try t.expect(file.changed());
    try f.write("three/file");
    try t.expect(!file.changed());
    try f.link("config", "home/config");
    _ = file.changed();
    try f.replace("home/config");
    try t.expect(file.changed());
}

test "a followed file may be plain, or in a folder that is not there yet" {
    const t = std.testing;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const path = try std.fs.path.join(f.arena.allocator(), &.{ f.root, "a/b/config" });
    var file = try File.init(t.allocator, path);
    defer file.deinit();
    try f.tmp.dir.createDir(t.io, "a", .default_dir);
    try t.expect(!file.changed());
    try f.tmp.dir.createDir(t.io, "a/b", .default_dir);
    try f.write("a/b/config");
    try t.expect(file.changed());
    try t.expect(!file.changed());
    try f.replace("a/b/config");
    try t.expect(file.changed());
    try f.tmp.dir.deleteFile(t.io, "a/b/config");
    try t.expect(!file.changed());
    try f.write("a/b/config");
    try t.expect(file.changed());
}
