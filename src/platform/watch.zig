//! File-change notification for directories. A `Watcher` is one pollable fd
//! that turns readable while events are queued; hand `fd` to the Wayland
//! loop or a `poll` and call `drain` when it fires. Linux and FreeBSD (15 and
//! later, which have inotify in libc) back it with inotify; events carry the
//! entry name and neutral flags, so a backend without names can synthesize
//! them by diffing the directory.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

comptime {
    if (builtin.os.tag != .linux and builtin.os.tag != .freebsd)
        @compileError("platform.watch is not ported to this OS yet (docs/plans/freebsd.md, phase 1)");
}

/// inotify's event mask and record, identical on both systems
/// (`sys/inotify.h`).
const IN = struct {
    const MODIFY = 0x00000002;
    const ATTRIB = 0x00000004;
    const CLOSE_WRITE = 0x00000008;
    const MOVED_FROM = 0x00000040;
    const MOVED_TO = 0x00000080;
    const CREATE = 0x00000100;
    const DELETE = 0x00000200;
    const DELETE_SELF = 0x00000400;
    const MOVE_SELF = 0x00000800;
    const UNMOUNT = 0x00002000;
    const Q_OVERFLOW = 0x00004000;
    const IGNORED = 0x00008000;
    const ISDIR = 0x40000000;
};

const InotifyEvent = extern struct {
    wd: i32,
    mask: u32,
    cookie: u32,
    len: u32,
};

/// The system calls: raw syscalls on Linux, libc on FreeBSD, whose errno the
/// raw Linux calls would not set.
const sys = switch (builtin.os.tag) {
    .linux => struct {
        fn init() ?i32 {
            const result = linux.inotify_init1(linux.IN.NONBLOCK | linux.IN.CLOEXEC);
            return if (linux.errno(result) == .SUCCESS) @intCast(result) else null;
        }
        fn close(fd: i32) void {
            _ = linux.close(fd);
        }
        fn add(fd: i32, path: [*:0]const u8, bits: u32) ?i32 {
            const result = linux.inotify_add_watch(fd, path, bits);
            return if (linux.errno(result) == .SUCCESS) @intCast(result) else null;
        }
        fn remove(fd: i32, watch: i32) void {
            _ = linux.inotify_rm_watch(fd, watch);
        }
        /// Bytes read, or why not.
        fn read(fd: i32, buf: []u8) union(enum) { bytes: usize, interrupted, empty, broken } {
            const result = linux.read(fd, buf.ptr, buf.len);
            return switch (linux.errno(result)) {
                .SUCCESS => .{ .bytes = result },
                .INTR => .interrupted,
                .AGAIN => .empty,
                else => .broken,
            };
        }
    },
    .freebsd => struct {
        // IN_NONBLOCK is O_NONBLOCK and IN_CLOEXEC is O_CLOEXEC (sys/inotify.h).
        fn init() ?i32 {
            const fd = std.c.inotify_init1(0x00000004 | 0x00100000);
            return if (fd < 0) null else fd;
        }
        fn close(fd: i32) void {
            _ = std.c.close(fd);
        }
        fn add(fd: i32, path: [*:0]const u8, bits: u32) ?i32 {
            const watch = std.c.inotify_add_watch(fd, path, bits);
            return if (watch < 0) null else watch;
        }
        fn remove(fd: i32, watch: i32) void {
            _ = std.c.inotify_rm_watch(fd, watch);
        }
        fn read(fd: i32, buf: []u8) union(enum) { bytes: usize, interrupted, empty, broken } {
            const result = std.c.read(fd, buf.ptr, buf.len);
            if (result >= 0) return .{ .bytes = @intCast(result) };
            return switch (std.posix.errno(result)) {
                .INTR => .interrupted,
                .AGAIN => .empty,
                else => .broken,
            };
        }
    },
    else => unreachable,
};

/// One watched directory. Negative means none.
pub const Watch = i32;
pub const none: Watch = -1;

/// What to be told about (`add`), and what happened (`Event.flags`).
pub const Flags = packed struct(u16) {
    /// An entry appeared in the directory.
    created: bool = false,
    deleted: bool = false,
    /// An entry's contents changed. Often half-written; prefer `written`.
    modified: bool = false,
    moved_from: bool = false,
    moved_to: bool = false,
    /// A writer closed an entry: the contents are complete.
    written: bool = false,
    attrib: bool = false,
    /// Event only: the watched directory itself was deleted, moved or
    /// unmounted. Always reported, and followed by `dropped`.
    self_gone: bool = false,
    /// Event only: the watch no longer exists (removed, or its directory
    /// went away). Always reported.
    dropped: bool = false,
    /// Event only: the queue overflowed and events were lost.
    overflow: bool = false,
    /// Event only: the entry is a directory.
    is_dir: bool = false,
    _: u5 = 0,

    /// What a directory listing shows: names, contents, attributes.
    pub const listing: Flags = .{ .created = true, .deleted = true, .moved_from = true, .moved_to = true, .written = true, .attrib = true };

    pub fn matches(self: Flags, other: Flags) bool {
        return @as(u16, @bitCast(self)) & @as(u16, @bitCast(other)) != 0;
    }

    /// Something happened to the directory's contents or the directory
    /// itself, or events were lost. Not the bookkeeping `dropped` alone.
    pub fn isChange(self: Flags) bool {
        const bookkeeping: Flags = .{ .dropped = true, .is_dir = true };
        return @as(u16, @bitCast(self)) & ~@as(u16, @bitCast(bookkeeping)) != 0;
    }

    /// The watch is dead: re-add it if the directory is still wanted.
    pub fn lost(self: Flags) bool {
        return self.matches(.{ .self_gone = true, .dropped = true });
    }
};

pub const Event = struct {
    watch: Watch,
    /// The entry inside the watched directory; empty for the directory itself.
    /// Valid only during the callback.
    name: []const u8,
    flags: Flags,
};

pub const Watcher = struct {
    fd: i32 = -1,

    pub fn init() error{Unavailable}!Watcher {
        return .{ .fd = sys.init() orelse return error.Unavailable };
    }

    pub fn deinit(self: *Watcher) void {
        if (self.fd >= 0) sys.close(self.fd);
        self.fd = -1;
    }

    /// Watches a directory, which must exist. Adding one already watched
    /// returns its existing `Watch`, changes only the interest, and queues no
    /// events, so a set of watches can be refreshed before the old ones go.
    pub fn add(self: Watcher, path: []const u8, interest: Flags) ?Watch {
        var buf: [std.posix.PATH_MAX]u8 = undefined;
        const path_z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return null;
        return sys.add(self.fd, path_z.ptr, mask(interest));
    }

    /// `add`, falling back to the nearest existing parent directory, for
    /// places that may not exist yet. Call again after events to move the
    /// watch down once the directory has been created.
    pub fn addOrParent(self: Watcher, path: []const u8, interest: Flags) ?Watch {
        var at = path;
        while (true) {
            if (self.add(at, interest)) |watch| return watch;
            at = std.fs.path.dirname(at) orelse return null;
        }
    }

    pub fn remove(self: Watcher, watch: Watch) void {
        sys.remove(self.fd, watch);
    }

    /// Calls `onEvent(ctx, event)` for every queued event. `Broken` means the
    /// stream ended or was malformed: stop using this watcher.
    pub fn drain(self: Watcher, ctx: anytype, comptime onEvent: fn (@TypeOf(ctx), Event) void) error{Broken}!void {
        return self.drainBounded(ctx, onEvent, std.math.maxInt(usize));
    }

    /// `drain`, reading at most `max_batches` buffers (8 KiB, a few hundred
    /// events each); the fd stays readable if more remain.
    pub fn drainBounded(self: Watcher, ctx: anytype, comptime onEvent: fn (@TypeOf(ctx), Event) void, max_batches: usize) error{Broken}!void {
        var buf: [8192]u8 align(@alignOf(InotifyEvent)) = undefined;
        var batches: usize = 0;
        while (batches < max_batches) : (batches += 1) {
            const result = switch (sys.read(self.fd, &buf)) {
                .bytes => |count| count,
                .interrupted => continue,
                .empty => return,
                .broken => return error.Broken,
            };
            if (result == 0) return error.Broken;
            var off: usize = 0;
            while (off < result) {
                const body = off + @sizeOf(InotifyEvent);
                if (body > result) return error.Broken;
                const raw: *const InotifyEvent = @ptrCast(@alignCast(&buf[off]));
                if (raw.len > result - body) return error.Broken;
                onEvent(ctx, .{
                    .watch = raw.wd,
                    .name = std.mem.sliceTo(buf[body..][0..raw.len], 0),
                    .flags = flags(raw.mask),
                });
                off = body + raw.len;
            }
        }
    }

    /// Discards the queued events. True when there were any.
    pub fn flush(self: Watcher) bool {
        var seen = false;
        self.drain(&seen, struct {
            fn event(flag: *bool, _: Event) void {
                flag.* = true;
            }
        }.event) catch return true;
        return seen;
    }
};

pub const PathWatch = struct {
    handle: Watch = none,
    fallback: bool = false,

    pub const Update = struct {
        changed: bool = false,
        rearm: bool = false,
    };

    pub fn reset(self: *PathWatch, watcher: Watcher) void {
        if (self.handle != none) watcher.remove(self.handle);
        self.* = .{};
    }

    /// Watch the target itself, or its nearest watchable ancestor when it is
    /// missing. Recheck after installing an ancestor watch to close the race
    /// between a failed add and recreation. Return false only after bounded
    /// repeated changes, so the caller can retry without spinning.
    pub fn arm(self: *PathWatch, watcher: Watcher, path: []const u8) bool {
        var previous_path: ?[]const u8 = null;
        for (0..8) |_| {
            var at = path;
            const next = blk: {
                while (true) {
                    if (watcher.add(at, .listing)) |id| break :blk id;
                    at = std.fs.path.dirname(at) orelse {
                        self.reset(watcher);
                        return true;
                    };
                }
            };
            const stable = self.handle == next and
                (if (previous_path) |previous| std.mem.eql(u8, previous, at) else false);
            if (self.handle != none and self.handle != next) watcher.remove(self.handle);
            self.handle = next;
            self.fallback = !std.mem.eql(u8, path, at);
            if (!self.fallback or stable) return true;
            previous_path = at;
        }
        return false;
    }

    const Events = struct {
        handle: Watch,
        fallback: bool,
        lost: bool = false,
        update: Update = .{},

        fn event(self: *Events, ev: Event) void {
            if (ev.flags.overflow) {
                self.update = .{ .changed = true, .rearm = true };
                return;
            }
            if (self.handle == none or ev.watch != self.handle) return;
            if (ev.flags.lost()) {
                self.lost = true;
                self.update = .{ .changed = true, .rearm = true };
            } else if (ev.flags.isChange()) {
                self.update.changed = true;
                if (self.fallback) self.update.rearm = true;
            }
        }
    };

    pub fn drain(self: *PathWatch, watcher: Watcher) error{Broken}!Update {
        var events: Events = .{ .handle = self.handle, .fallback = self.fallback };
        try watcher.drain(&events, Events.event);
        // A moved directory can still hold its old inode watch. Explicitly
        // remove it before re-arming the pathname, even if deletion already
        // removed it from the kernel.
        if (events.lost) self.reset(watcher);
        return events.update;
    }
};

fn mask(interest: Flags) u32 {
    var bits: u32 = IN.DELETE_SELF | IN.MOVE_SELF;
    if (interest.created) bits |= IN.CREATE;
    if (interest.deleted) bits |= IN.DELETE;
    if (interest.modified) bits |= IN.MODIFY;
    if (interest.moved_from) bits |= IN.MOVED_FROM;
    if (interest.moved_to) bits |= IN.MOVED_TO;
    if (interest.written) bits |= IN.CLOSE_WRITE;
    if (interest.attrib) bits |= IN.ATTRIB;
    return bits;
}

fn flags(bits: u32) Flags {
    return .{
        .created = bits & IN.CREATE != 0,
        .deleted = bits & IN.DELETE != 0,
        .modified = bits & IN.MODIFY != 0,
        .moved_from = bits & IN.MOVED_FROM != 0,
        .moved_to = bits & IN.MOVED_TO != 0,
        .written = bits & IN.CLOSE_WRITE != 0,
        .attrib = bits & IN.ATTRIB != 0,
        .self_gone = bits & (IN.DELETE_SELF | IN.MOVE_SELF | IN.UNMOUNT) != 0,
        .dropped = bits & IN.IGNORED != 0,
        .overflow = bits & IN.Q_OVERFLOW != 0,
        .is_dir = bits & IN.ISDIR != 0,
    };
}

const Seen = struct {
    watch: Watch = none,
    names: [8][16]u8 = undefined,
    flags: [8]Flags = undefined,
    count: usize = 0,

    fn event(self: *Seen, ev: Event) void {
        if (self.count == self.names.len) return;
        self.watch = ev.watch;
        self.names[self.count] = @splat(0);
        @memcpy(self.names[self.count][0..ev.name.len], ev.name);
        self.flags[self.count] = ev.flags;
        self.count += 1;
    }

    fn name(self: *const Seen, i: usize) []const u8 {
        return std.mem.sliceTo(&self.names[i], 0);
    }
};

fn tempDirectory(tmp: anytype) ![:0]u8 {
    return tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
}

test "a watcher reports names and completed writes in a directory" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tempDirectory(&tmp);
    defer t.allocator.free(root);
    var watcher = try Watcher.init();
    defer watcher.deinit();
    const watch = watcher.add(root, .{ .written = true, .moved_to = true }).?;
    try t.expect(!watcher.flush());

    try tmp.dir.writeFile(t.io, .{ .sub_path = "config.toml", .data = "a" });
    var seen: Seen = .{};
    try watcher.drain(&seen, Seen.event);
    try t.expectEqual(@as(usize, 1), seen.count);
    try t.expectEqual(watch, seen.watch);
    try t.expectEqualStrings("config.toml", seen.name(0));
    try t.expect(seen.flags[0].written and seen.flags[0].isChange() and !seen.flags[0].lost());

    // An atomic replacement arrives as a move into the directory.
    try tmp.dir.writeFile(t.io, .{ .sub_path = "config.tmp", .data = "b" });
    _ = watcher.flush();
    try tmp.dir.rename("config.tmp", tmp.dir, "config.toml", t.io);
    seen = .{};
    try watcher.drain(&seen, Seen.event);
    try t.expectEqual(@as(usize, 1), seen.count);
    try t.expect(seen.flags[0].moved_to and !seen.flags[0].written);
}

test "a directory that goes away reports a lost watch" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tempDirectory(&tmp);
    defer t.allocator.free(root);
    const inner = try std.fs.path.join(t.allocator, &.{ root, "inner" });
    defer t.allocator.free(inner);
    try tmp.dir.createDir(t.io, "inner", .default_dir);
    var watcher = try Watcher.init();
    defer watcher.deinit();
    const watch = watcher.add(inner, Flags.listing).?;
    try tmp.dir.deleteDir(t.io, "inner");
    var seen: Seen = .{};
    try watcher.drain(&seen, Seen.event);
    try t.expect(seen.count >= 1);
    var lost = false;
    for (seen.flags[0..seen.count]) |flag| lost = lost or flag.lost();
    try t.expect(lost);
    try t.expectEqual(watch, seen.watch);
    // A removal made by the owner only drops the watch: not a change.
    try tmp.dir.createDir(t.io, "inner", .default_dir);
    const readded = watcher.add(inner, Flags.listing).?;
    _ = watcher.flush();
    watcher.remove(readded);
    seen = .{};
    try watcher.drain(&seen, Seen.event);
    try t.expectEqual(@as(usize, 1), seen.count);
    try t.expect(seen.flags[0].dropped and !seen.flags[0].isChange());
}

test "a missing directory falls back to its nearest parent and re-adding keeps the watch" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tempDirectory(&tmp);
    defer t.allocator.free(root);
    const missing = try std.fs.path.join(t.allocator, &.{ root, "not", "yet" });
    defer t.allocator.free(missing);
    var watcher = try Watcher.init();
    defer watcher.deinit();
    try t.expect(watcher.add(missing, Flags.listing) == null);
    const parent = watcher.addOrParent(missing, Flags.listing).?;
    try t.expectEqual(parent, watcher.add(root, Flags.listing).?);
    try tmp.dir.createDir(t.io, "not", .default_dir);
    var seen: Seen = .{};
    try watcher.drain(&seen, Seen.event);
    try t.expectEqual(@as(usize, 1), seen.count);
    try t.expect(seen.flags[0].created and seen.flags[0].is_dir);
    try t.expectEqualStrings("not", seen.name(0));
}

test "path watch recovers after deletion recreation and replacement" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tempDirectory(&tmp);
    defer t.allocator.free(root);
    const path = try std.fs.path.join(t.allocator, &.{ root, "browsed" });
    defer t.allocator.free(path);
    try tmp.dir.createDir(t.io, "browsed", .default_dir);
    var watcher = try Watcher.init();
    defer watcher.deinit();
    var state: PathWatch = .{};
    defer state.reset(watcher);
    try t.expect(state.arm(watcher, path));
    try t.expect(!state.fallback);

    try tmp.dir.deleteDir(t.io, "browsed");
    const gone = try state.drain(watcher);
    try t.expect(gone.changed and gone.rearm);
    try t.expectEqual(none, state.handle);
    try t.expect(state.arm(watcher, path));
    try t.expect(state.fallback);

    try tmp.dir.createDir(t.io, "browsed", .default_dir);
    const returned = try state.drain(watcher);
    try t.expect(returned.changed and returned.rearm);
    try t.expect(state.arm(watcher, path));
    try t.expect(!state.fallback);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "browsed/new.txt", .data = "a" });
    const content = try state.drain(watcher);
    try t.expect(content.changed and !content.rearm);

    // Moving the old inode out of the pathname may not drop its watch.
    try tmp.dir.rename("browsed", tmp.dir, "old", t.io);
    try tmp.dir.createDir(t.io, "browsed", .default_dir);
    const replaced = try state.drain(watcher);
    try t.expect(replaced.changed and replaced.rearm);
    try t.expect(state.arm(watcher, path));
    try t.expect(!state.fallback);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "old/irrelevant.txt", .data = "old" });
    try t.expect(!(try state.drain(watcher)).changed);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "browsed/visible.txt", .data = "new" });
    try t.expect((try state.drain(watcher)).changed);
}

test "path watch follows a missing chain of parent directories" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tempDirectory(&tmp);
    defer t.allocator.free(root);
    const path = try std.fs.path.join(t.allocator, &.{ root, "parent", "child" });
    defer t.allocator.free(path);
    var watcher = try Watcher.init();
    defer watcher.deinit();
    var state: PathWatch = .{};
    defer state.reset(watcher);
    try t.expect(state.arm(watcher, path));
    try t.expect(state.fallback);
    try tmp.dir.createDir(t.io, "parent", .default_dir);
    try t.expect((try state.drain(watcher)).rearm);
    try t.expect(state.arm(watcher, path));
    try t.expect(state.fallback);
    try tmp.dir.createDir(t.io, "parent/child", .default_dir);
    try t.expect((try state.drain(watcher)).rearm);
    try t.expect(state.arm(watcher, path));
    try t.expect(!state.fallback);
}
