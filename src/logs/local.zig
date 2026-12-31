//! The session supervisor and some package managers log directly to files.
//! Follow append notifications and keep only a bounded tail on first open.
const std = @import("std");
const platform = @import("platform");
const watch = platform.watch;
const journal = @import("journal.zig");
const c = @import("app_kit").c;
const a = std.heap.c_allocator;
const window = 512 * 1024;
const retained = 2000;

const Tail = struct {
    path: ?[]const u8,
    kind: enum { session, pacman, dpkg },
    directory: watch.Watch = watch.none,
    inode: u64 = 0,
    offset: u64 = 0,

    fn read(self: *Tail, stream: *journal.Journal, boot: i64) !void {
        const path = self.path orelse return;
        const file = journal.openRegular(stream.io, path) catch |err| {
            // After a gap, even the same inode number can be a new file.
            if (err == error.OpenFailed) self.offset = 0;
            return err;
        };
        defer file.close(stream.io);
        const stat = try file.stat(stream.io);
        if (stat.kind != .file or stat.mtime.toSeconds() < boot) return;
        if (self.inode != stat.inode or self.offset > stat.size) {
            self.inode = stat.inode;
            self.offset = 0;
        }
        if (self.offset == stat.size) return;
        const start = @max(self.offset, stat.size -| window);
        const bytes = try a.alloc(u8, @intCast(stat.size - start));
        defer a.free(bytes);
        const length = try file.readPositionalAll(stream.io, bytes, start);
        const end = (std.mem.lastIndexOfScalar(u8, bytes[0..length], '\n') orelse return) + 1;
        var first: usize = if (start != self.offset) (std.mem.indexOfScalar(u8, bytes[0..end], '\n') orelse return) + 1 else 0;
        // Walk back before parsing so startup cost depends on displayed history.
        var cursor = end - 1;
        var count: usize = 0;
        while (cursor > first) {
            cursor -= 1;
            if (bytes[cursor] == '\n') {
                count += 1;
                if (count >= retained) {
                    first = cursor + 1;
                    break;
                }
            }
        }
        var lines = std.mem.splitScalar(u8, bytes[first..end], '\n');
        while (lines.next()) |line| {
            if (line.len == 0 or !std.unicode.utf8ValidateSlice(line)) continue;
            const session = self.kind == .session;
            const time = if (session) stat.mtime.toSeconds() else packageTime(line) orelse continue;
            if (time < boot) continue;
            const entry = try journal.Entry.fromText(stream.total, time, if (session) "RediWM" else @tagName(self.kind), line, session);
            stream.append(entry);
        }
        self.offset = start + end;
    }
};

pub fn packageTime(line: []const u8) ?i64 {
    var date = std.mem.zeroes(c.struct_tm);
    date.tm_isdst = -1;
    var buffer: [32]u8 = undefined;
    const stamp = std.fmt.bufPrintSentinel(&buffer, "{s}", .{line[0..@min(line.len, 30)]}, 0) catch return null;
    if (stamp.len == 0) return null;
    if (stamp[0] == '[') {
        if (c.strptime(stamp.ptr, "[%Y-%m-%dT%H:%M:%S%z]", &date) == null) return null;
        const offset = date.tm_gmtoff;
        return c.timegm(&date) - offset;
    }
    if (c.strptime(stamp.ptr, "%Y-%m-%d %H:%M:%S", &date) == null) return null;
    return c.mktime(&date);
}

pub const Logs = struct {
    watcher: watch.Watcher = .{},
    tails: [3]Tail,

    pub fn init(env: std.process.Environ) !Logs {
        return .{ .tails = .{
            .{ .path = try @import("app_kit").state.path(a, env, "session.log"), .kind = .session },
            .{ .path = "/var/log/pacman.log", .kind = .pacman },
            .{ .path = "/var/log/dpkg.log", .kind = .dpkg },
        } };
    }

    pub fn deinit(self: *Logs) void {
        self.watcher.deinit();
        if (self.tails[0].path) |path| a.free(path);
    }

    pub fn start(self: *Logs, stream: *journal.Journal, enabled: bool) void {
        if (!enabled) return self.watcher.deinit();
        self.arm();
        for (&self.tails) |*tail| tail.offset = 0;
        self.read(stream);
    }

    // Watch the directory before opening the file. This covers creation,
    // atomic replacement and the gap between rename and reopening. Session
    // writers can keep a descriptor open, so include writes before close.
    fn arm(self: *Logs) void {
        self.watcher.deinit();
        self.watcher = watch.Watcher.init() catch return;
        var interest = watch.Flags.listing;
        interest.modified = true;
        for (&self.tails) |*tail| {
            const parent = std.fs.path.dirname(tail.path orelse continue) orelse continue;
            // PathWatch rechecks missing ancestors after installing the
            // fallback. Only the actual log directory needs MODIFY events.
            var directory: watch.PathWatch = .{};
            _ = directory.arm(self.watcher, parent);
            tail.directory = directory.handle;
            if (!directory.fallback) tail.directory = self.watcher.add(parent, interest) orelse directory.handle;
        }
    }

    const Changes = struct {
        logs: *Logs,
        rearm: bool = false,
        dirty: bool = false,

        fn event(self: *Changes, ev: watch.Event) void {
            if (ev.flags.overflow or ev.flags.lost() or ev.flags.is_dir) {
                self.rearm = true;
                return;
            }
            for (self.logs.tails) |tail| {
                if (ev.watch != tail.directory) continue;
                if (!std.mem.eql(u8, ev.name, std.fs.path.basename(tail.path orelse continue))) continue;
                self.dirty = true;
            }
        }
    };

    pub fn drain(self: *Logs, stream: *journal.Journal) bool {
        var changes = Changes{ .logs = self };
        self.watcher.drain(&changes, Changes.event) catch {
            self.watcher.deinit();
            return false;
        };
        if (changes.rearm) self.arm() else if (!changes.dirty) return false;
        const before = stream.total;
        self.read(stream);
        return stream.total != before;
    }

    fn read(self: *Logs, stream: *journal.Journal) void {
        const boot = c.time(null) - @divFloor(platform.clock.bootMs(), 1000);
        for (&self.tails) |*tail| tail.read(stream, boot) catch continue;
    }
};
