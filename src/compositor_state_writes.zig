//! Best-effort desktop state, never file I/O on the event-loop thread.
const std = @import("std");
const sizes = @import("window_sizes.zig");
const Io = std.Io;
const is_test = @import("builtin").is_test;
const TestGate = struct { entered: Io.Event = .unset, released: Io.Event = .unset };
const allocator = std.heap.c_allocator;
const log = std.log.scoped(.desktop_state);

const Job = struct {
    arena: std.heap.ArenaAllocator,
    path: []const u8,
    data: union(enum) {
        launcher: []const u8,
        size: struct { id: []const u8, value: sizes.SavedSize },
    },

    fn sameKey(a: Job, b: Job) bool {
        if (std.meta.activeTag(a.data) != std.meta.activeTag(b.data)) return false;
        return switch (a.data) {
            .launcher => true,
            .size => |size| std.mem.eql(u8, size.id, b.data.size.id),
        };
    }

    fn write(job: Job, io: Io) !void {
        switch (job.data) {
            .launcher => |bytes| try replaceIfChanged(io, job.path, bytes),
            .size => |size| try sizes.savePath(io, job.path, size.id, size.value),
        }
    }
};

pub const Writer = struct {
    // Cap the backlog if storage stops responding. Submitters never wait
    // for a slot. A new state for an already queued key supersedes it.
    const max_pending = 256;
    thread: ?std.Thread = null,
    mutex: Io.Mutex = .init,
    ready: Io.Condition = .init,
    // Reserve one slot for Launcher pins even during a burst of closes.
    pending: [max_pending + 1]Job = undefined,
    len: usize = 0,
    closing: bool = false,
    test_gate: if (is_test) ?*TestGate else void = if (is_test) null else {},

    /// Start before compositor scheduling elevation, never on a UI action.
    pub fn start(self: *Writer, io: Io) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{ self, io });
    }

    pub fn queueLauncher(self: *Writer, io: Io, arena: std.heap.ArenaAllocator, path: []const u8, bytes: []const u8) !void {
        try self.submit(io, .{ .arena = arena, .path = path, .data = .{ .launcher = bytes } });
    }

    pub fn queueSize(self: *Writer, io: Io, env: std.process.Environ, id: []const u8, value: sizes.SavedSize) !void {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const path = (try sizes.resolveFilePath(a, env)) orelse return error.NoStateDirectory;
        try self.submit(io, .{
            .arena = arena,
            .path = path,
            .data = .{ .size = .{ .id = try a.dupe(u8, id), .value = value } },
        });
    }

    /// Only the event-loop thread submits. Ownership transfers on success.
    fn submit(self: *Writer, io: Io, job: Job) !void {
        if (self.thread == null) return error.StateWriterUnavailable;
        self.mutex.lockUncancelable(io);
        for (self.pending[0..self.len]) |*entry| {
            if (!entry.sameKey(job)) continue;
            var old = entry.arena;
            entry.* = job;
            self.mutex.unlock(io);
            old.deinit();
            return;
        }
        if (job.data == .size and self.len >= max_pending) {
            self.mutex.unlock(io);
            return error.StateWriteQueueFull;
        }
        self.pending[self.len] = job;
        self.len += 1;
        self.mutex.unlock(io);
        self.ready.signal(io);
    }

    fn take(self: *Writer, io: Io) ?Job {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (self.len == 0 and !self.closing)
            self.ready.waitUncancelable(io, &self.mutex);
        if (self.len == 0) return null;
        const next = self.pending[0];
        self.len -= 1;
        std.mem.copyForwards(Job, self.pending[0..self.len], self.pending[1 .. self.len + 1]);
        return next;
    }

    fn run(self: *Writer, io: Io) void {
        while (self.take(io)) |taken| {
            var job = taken;
            defer job.arena.deinit();
            if (is_test) if (self.test_gate) |gate| {
                gate.entered.set(io);
                gate.released.waitUncancelable(io);
            };
            job.write(io) catch |err| log.warn("save {s}: {s}", .{ job.path, @errorName(err) });
        }
    }

    /// Called after the live event loop and client teardown have finished.
    pub fn finish(self: *Writer, io: Io) void {
        const thread = self.thread orelse return;
        self.mutex.lockUncancelable(io);
        self.closing = true;
        self.mutex.unlock(io);
        self.ready.signal(io);
        thread.join();
        self.thread = null;
    }
};

fn replaceIfChanged(io: Io, path: []const u8, bytes: []const u8) !void {
    const existing = Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(128 * 515)) catch |err| switch (err) {
        error.FileNotFound, error.StreamTooLong => null,
        else => return err,
    };
    if (existing) |old| {
        defer allocator.free(old);
        if (std.mem.eql(u8, old, bytes)) return;
    }
    try sizes.replaceFile(io, path, bytes);
}

test "paused writer accepts newer state, coalesces per key and drains at shutdown" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("XDG_STATE_HOME", dir);
    const block = try env.createPosixBlock(a, .{});
    defer block.deinit(a);
    const environ: std.process.Environ = .{ .block = block };
    var gate: TestGate = .{};
    var writer: Writer = .{ .test_gate = &gate };
    try writer.start(io);
    defer writer.finish(io);
    defer gate.released.set(io);
    try writer.queueSize(io, environ, "first", .{ .width = 640, .height = 480 });
    gate.entered.waitUncancelable(io);

    try writer.queueSize(io, environ, "first", .{ .width = 800, .height = 600 });
    try writer.queueSize(io, environ, "second", .{ .width = 900, .height = 600 });
    try writer.queueSize(io, environ, "first", .{ .width = 1100, .height = 700 });
    for ([_][]const u8{ "R\tsecond.desktop\n", "P\tfirst.desktop\n" }) |value| {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const owned = arena.allocator();
        const path = try std.fs.path.join(owned, &.{ dir, "rediwm", "launcher" });
        try writer.queueLauncher(io, arena, path, try owned.dupe(u8, value));
    }
    try std.testing.expectEqual(@as(usize, 3), writer.len);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "rediwm/window_sizes", .{}));
    gate.released.set(io);
    writer.finish(io);

    const history = try tmp.dir.readFileAlloc(io, "rediwm/launcher", a, .limited(1024));
    defer a.free(history);
    try std.testing.expectEqualStrings("P\tfirst.desktop\n", history);
    var cache: sizes.Cache = .{};
    defer cache.deinit();
    try cache.preload(io, environ);
    try std.testing.expectEqual(sizes.SavedSize{ .width = 1100, .height = 700 }, cache.get("first").?);
    try std.testing.expectEqual(sizes.SavedSize{ .width = 900, .height = 600 }, cache.get("second").?);
}

test "Launcher history replaces complete snapshots and skips identical bytes" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const path = try std.fs.path.join(a, &.{ dir, "launcher" });
    defer a.free(path);
    const original = "P\tterm.desktop\n";
    try replaceIfChanged(io, path, original);
    const before = try tmp.dir.statFile(io, "launcher", .{});
    try replaceIfChanged(io, path, original);
    const after = try tmp.dir.statFile(io, "launcher", .{});
    try std.testing.expectEqual(before.inode, after.inode);
    try std.testing.expectEqual(before.mtime, after.mtime);
    const replacement = "R\tterm.desktop\n";
    try replaceIfChanged(io, path, replacement);
    const actual = try tmp.dir.readFileAlloc(io, "launcher", a, .limited(1024));
    defer a.free(actual);
    try std.testing.expectEqualStrings(replacement, actual);
}
