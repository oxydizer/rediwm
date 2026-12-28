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
    inode: u64 = 0,
    offset: u64 = 0,

    fn read(self: *Tail, stream: *journal.Journal, boot: i64, watcher: watch.Watcher) !void {
        const path = self.path orelse return;
        const file = try journal.openRegular(stream.io, path);
        defer file.close(stream.io);
        if (watcher.fd >= 0) _ = watcher.add(path, .{ .modified = true, .attrib = true });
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
        self.watcher.deinit();
        if (!enabled) return;
        self.watcher = watch.Watcher.init() catch .{};
        for (&self.tails) |*tail| tail.offset = 0;
        self.read(stream);
    }

    pub fn read(self: *Logs, stream: *journal.Journal) void {
        const boot = c.time(null) - @divFloor(platform.clock.bootMs(), 1000);
        for (&self.tails) |*tail| tail.read(stream, boot, self.watcher) catch continue;
    }
};
