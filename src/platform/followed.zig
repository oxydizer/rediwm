//! Watches a file by its path, also through symbolic links, of the file as of
//! any folder on the way. Each folder with a link, or with the file, is watched
//! for that name; the folders that are only passed are watched for being moved
//! or deleted themselves, which stays silent about what goes on in them. So a
//! link that is put somewhere else, a folder that is exchanged, a file that is
//! replaced and a folder that is made later are all noticed, without any event
//! from the place it was before. Links are looked at, no file is opened.
//!
//! What this cannot tell: whether a file that is there when its folder or link
//! turns up is still being written. It is told of at once, and again when its
//! writer closes it. A folder that may not be read cannot be watched, and
//! something mounted over a folder is not noticed.
const std = @import("std");
const fs = @import("fs.zig");
const watch = @import("watch.zig");

/// As many as the system follows.
const max_links = 40;
/// Of one path. Beyond it, only the last folder is watched.
pub const max_places = 64;

/// Something on the way to a file. `folder` has no links in it.
pub const Place = struct {
    folder: []const u8,
    /// Empty for a folder that is only passed.
    name: []const u8,
    kind: enum { passed, link, missing, file },

    fn eql(self: Place, other: Place) bool {
        return self.kind == other.kind and std.mem.eql(u8, self.folder, other.folder) and std.mem.eql(u8, self.name, other.name);
    }
};

/// The way of `path`. It ends with the file, which may not exist, with a
/// folder on the way that is missing, or at a loop of links.
pub fn places(a: std.mem.Allocator, path: []const u8) error{OutOfMemory}![]const Place {
    var result: std.ArrayList(Place) = .empty;
    var buffer: [std.posix.PATH_MAX]u8 = undefined;
    var folder: []const u8 = "/";
    if (!std.fs.path.isAbsolute(path)) {
        folder = if (std.c.getcwd(&buffer, buffer.len)) |cwd| try a.dupe(u8, std.mem.sliceTo(cwd, 0)) else ".";
    }
    var rest = path;
    var links: usize = 0;
    while (true) {
        rest = std.mem.trimStart(u8, rest, "/");
        if (rest.len == 0) return result.items;
        const name = rest[0 .. std.mem.indexOfScalar(u8, rest, '/') orelse rest.len];
        const after = std.mem.trimStart(u8, rest[name.len..], "/");
        if (std.mem.eql(u8, name, ".")) {
            rest = after;
            continue;
        }
        if (std.mem.eql(u8, name, "..")) {
            folder = std.fs.path.dirname(folder) orelse "/";
            rest = after;
            continue;
        }
        if (result.items.len == max_places - 1) {
            const whole = try std.fs.path.join(a, &.{ folder, rest });
            try result.append(a, .{ .folder = std.fs.path.dirname(whole) orelse "/", .name = std.fs.path.basename(whole), .kind = .file });
            return result.items;
        }
        const at = try std.fs.path.joinZ(a, &.{ folder, name });
        const length = std.c.readlink(at, &buffer, buffer.len);
        if (length > 0 and length < buffer.len) {
            try result.append(a, .{ .folder = folder, .name = name, .kind = .link });
            links += 1;
            if (links == max_links) return result.items;
            const text = buffer[0..@intCast(length)];
            if (text[0] == '/') folder = "/";
            rest = try std.fmt.allocPrint(a, "{s}/{s}", .{ text, after });
            continue;
        }
        const gone = length < 0 and switch (std.posix.errno(length)) {
            .NOENT, .NOTDIR => true,
            else => false,
        };
        if (after.len == 0 or gone) {
            try result.append(a, .{ .folder = folder, .name = name, .kind = if (after.len == 0) .file else .missing });
            return result.items;
        }
        try result.append(a, .{ .folder = at, .name = "", .kind = .passed });
        folder = at;
        rest = after;
    }
}

const interest: watch.Flags = .{ .written = true, .moved_to = true, .created = true, .deleted = true, .moved_from = true };

/// The watches for some paths, no more than their ways have folders.
pub const Watches = struct {
    arena: std.heap.ArenaAllocator,
    points: []const Point = &.{},

    const Point = struct { place: Place, handle: watch.Watch };

    pub fn init(child: std.mem.Allocator) Watches {
        return .{ .arena = .init(child) };
    }

    /// Leaves the watches to the end of their watcher.
    pub fn deinit(self: *Watches) void {
        self.arena.deinit();
        self.points = &.{};
    }

    /// Follows the paths again. Folders that stay keep their watch, the others
    /// lose it. Looks once more afterwards, as a link can move just before its
    /// folder is watched; what moves all the time is left to the next event.
    pub fn arm(self: *Watches, watcher: watch.Watcher, paths: []const []const u8) error{OutOfMemory}!void {
        for (0..4) |_| if (try self.once(watcher, paths)) return;
    }

    /// True when the ways are the ones that are watched already.
    fn once(self: *Watches, watcher: watch.Watcher, paths: []const []const u8) error{OutOfMemory}!bool {
        var arena = std.heap.ArenaAllocator.init(self.arena.child_allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        var points: std.ArrayList(Point) = .empty;
        for (paths) |path| for (try places(a, path)) |place| try points.append(a, .{ .place = place, .handle = watch.none });
        for (points.items) |*point| {
            if (point.place.kind != .passed) point.handle = watcher.add(point.place.folder, interest) orelse watch.none;
        }
        for (points.items) |*point| {
            if (point.place.kind != .passed) continue;
            // One watch has one interest: the fuller one stays.
            for (points.items) |other| {
                if (other.place.kind == .passed or !std.mem.eql(u8, other.place.folder, point.place.folder)) continue;
                point.handle = other.handle;
                break;
            } else {
                point.handle = watcher.add(point.place.folder, .{}) orelse watch.none;
                // The same folder by another name, as a bind mount gives it.
                for (points.items) |other| {
                    if (other.place.kind == .passed or other.handle != point.handle or point.handle == watch.none) continue;
                    _ = watcher.add(other.place.folder, interest);
                    break;
                }
            }
        }
        for (self.points) |old| {
            for (points.items) |new| {
                if (new.handle == old.handle) break;
            } else if (old.handle != watch.none) watcher.remove(old.handle);
        }
        const same = self.points.len == points.items.len and for (self.points, points.items) |old, new| {
            if (old.handle != new.handle or !old.place.eql(new.place)) break false;
        } else true;
        self.arena.deinit();
        self.arena = arena;
        self.points = points.items;
        return same;
    }
};

pub const File = struct {
    watcher: watch.Watcher,
    path: []const u8,
    watches: Watches,
    /// Where the file is. Another folder under the same name counts as another
    /// place.
    end: ?End = null,

    const End = struct {
        dev: u64,
        ino: u64,
        name: [std.posix.NAME_MAX]u8 = @splat(0),
    };

    /// `path` is borrowed.
    pub fn init(child: std.mem.Allocator, path: []const u8) error{ Unavailable, OutOfMemory }!File {
        var self: File = .{ .watcher = try watch.Watcher.init(), .path = path, .watches = .init(child) };
        errdefer self.deinit();
        _ = try self.arm();
        return self;
    }

    pub fn deinit(self: *File) void {
        self.watcher.deinit();
        self.watches.deinit();
    }

    /// Follows the links again. True: the way ends in another place than
    /// before.
    fn arm(self: *File) error{OutOfMemory}!bool {
        try self.watches.arm(self.watcher, &.{self.path});
        const end = self.findEnd();
        defer self.end = end;
        return !std.meta.eql(end, self.end);
    }

    fn findEnd(self: *const File) ?End {
        const points = self.watches.points;
        if (points.len == 0) return null;
        const last = points[points.len - 1].place;
        if (last.kind != .file) return null;
        var buffer: [std.posix.PATH_MAX]u8 = undefined;
        const folder = fs.stat(std.fmt.bufPrintSentinel(&buffer, "{s}", .{last.folder}, 0) catch return null) orelse return null;
        var end: End = .{ .dev = folder.dev, .ino = folder.ino };
        if (last.name.len > end.name.len) return null;
        @memcpy(end.name[0..last.name.len], last.name);
        return end;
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
            for (self.file.watches.points) |point| {
                if (point.handle != ev.watch) continue;
                if (ev.flags.lost()) {
                    self.moved = true;
                } else if (point.place.kind != .passed and std.mem.eql(u8, ev.name, point.place.name)) {
                    if (point.place.kind != .file) {
                        self.moved = true;
                        continue;
                    }
                    // Completed writes and replacements only: never a file
                    // that is half written.
                    if (ev.flags.matches(.{ .written = true, .moved_to = true })) self.changed = true;
                    // It may be a link now.
                    if (ev.flags.matches(.{ .created = true, .moved_to = true })) self.moved = true;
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
        var elsewhere = false;
        // Between looking and watching the way can change again.
        for (0..4) |_| {
            elsewhere = (self.arm() catch return seen.changed) or elsewhere;
            var more: Seen = .{ .file = self };
            self.watcher.drain(&more, Seen.event) catch {};
            seen.changed = seen.changed or more.changed;
            if (!more.moved) break;
        }
        // Another place can have the whole file at once. One that is only just
        // made in the same folder is still being written: that is told later.
        return seen.changed or (elsewhere and self.exists());
    }

    fn exists(self: *const File) bool {
        var buffer: [std.posix.PATH_MAX]u8 = undefined;
        const name = std.fmt.bufPrintSentinel(&buffer, "{s}", .{self.path}, 0) catch return false;
        return fs.stat(name) != null;
    }

    /// The watches the system keeps for it. Linux only, for tests.
    fn count(self: *const File, a: std.mem.Allocator) !usize {
        var buffer: [64]u8 = undefined;
        const text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.fmt.bufPrint(&buffer, "/proc/self/fdinfo/{d}", .{self.watcher.fd}), a, .limited(1 << 16));
        return std.mem.count(u8, text, "inotify wd:");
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
    var links: usize = 0;
    for (way) |place| links += @intFromBool(place.kind == .link);
    try t.expectEqual(@as(usize, 2), links);
    try t.expect(way[way.len - 1].kind == .file);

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

test "a followed file is told of when a folder on its way is another one" {
    const t = std.testing;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    for ([_][]const u8{ "home", "dots", "one/deep/desk", "two/deep/desk" }) |name| try f.tmp.dir.createDirPath(t.io, name);
    for ([_][]const u8{ "one/deep/desk/file", "two/deep/desk/file" }) |name| try f.write(name);
    // `~/.config/rediwm` is a link, and a folder above where it leads another.
    try f.link("../one", "dots/current");
    try f.link("../dots/current/deep/desk", "home/rediwm");
    var file = try File.init(t.allocator, try std.fs.path.join(a, &.{ f.root, "home/rediwm/file" }));
    defer file.deinit();
    const linux = @import("builtin").os.tag == .linux;
    const watches = if (linux) try file.count(a) else 0;
    try t.expect(!file.changed());
    // Back and forth, by a new link and by one that is moved over it. Nothing
    // happens in the folder that was left.
    for (0..3) |_| for ([_][]const u8{ "two", "one" }) |name| {
        const old = if (name[0] == 't') "one/deep/desk/file" else "two/deep/desk/file";
        const new = if (name[0] == 't') "two/deep/desk/file" else "one/deep/desk/file";
        const to = try std.fmt.allocPrint(a, "../{s}", .{name});
        if (name[0] == 't') try f.link(to, "dots/current") else {
            try f.link(to, "dots/new");
            try f.tmp.dir.rename("dots/new", f.tmp.dir, "dots/current", t.io);
        }
        try t.expect(file.changed());
        try t.expect(!file.changed());
        try f.write(old);
        try f.replace(old);
        try t.expect(!file.changed());
        try f.write(new);
        try t.expect(file.changed());
        try f.replace(new);
        try t.expect(file.changed());
        if (linux) try t.expectEqual(watches, try file.count(a));
    };
    // The first link, then a plain folder far above that is exchanged.
    try f.link("../two/deep/desk", "home/rediwm");
    try t.expect(file.changed());
    try f.tmp.dir.rename("two", f.tmp.dir, "old", t.io);
    try t.expect(!file.changed());
    try f.tmp.dir.rename("one", f.tmp.dir, "two", t.io);
    try t.expect(file.changed());
    try f.write("old/deep/desk/file");
    try t.expect(!file.changed());
    try f.write("two/deep/desk/file");
    try t.expect(file.changed());
    // What goes on in the folders that are passed is nobody's business.
    try f.write("two/deep/other");
    try f.write("two/other");
    if (linux) {
        var none: std.posix.pollfd = .{ .fd = file.watcher.fd, .events = std.posix.POLL.IN, .revents = 0 };
        try t.expectEqual(@as(usize, 0), try std.posix.poll((&none)[0..1], 0));
    }
    // Gone, back with nothing in it, then a file that takes its time.
    try f.tmp.dir.deleteTree(t.io, "two");
    try t.expect(!file.changed());
    try f.tmp.dir.createDir(t.io, "two", .default_dir);
    try t.expect(!file.changed());
    try f.tmp.dir.createDirPath(t.io, "two/deep/desk");
    try t.expect(!file.changed());
    {
        const made = try f.tmp.dir.createFile(t.io, "two/deep/desk/file", .{});
        defer made.close(t.io);
        try made.writeStreamingAll(t.io, "ha");
        try t.expect(!file.changed());
    }
    try t.expect(file.changed());
    // The same folder, away for a while.
    try f.tmp.dir.rename("two", f.tmp.dir, "away", t.io);
    try t.expect(!file.changed());
    try f.tmp.dir.rename("away", f.tmp.dir, "two", t.io);
    try t.expect(file.changed());
}

test "a very long way is still watched at its end" {
    const t = std.testing;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    var path: []const u8 = "d";
    for (0..max_places + 10) |_| path = try std.fmt.allocPrint(a, "{s}/d", .{path});
    try f.tmp.dir.createDirPath(t.io, path);
    const name = try std.fmt.allocPrint(a, "{s}/file", .{path});
    try f.write(name);
    const whole = try std.fs.path.join(a, &.{ f.root, name });
    try t.expectEqual(@as(usize, max_places), (try places(a, whole)).len);
    var file = try File.init(t.allocator, whole);
    defer file.deinit();
    try f.replace(name);
    try t.expect(file.changed());
}
