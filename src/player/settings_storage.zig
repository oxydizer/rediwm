//! Player preferences: compatible state path and atomic file replacement.
//! Start the writer before accepting MPRIS commands. Setters only coalesce
//! one pending value; disk access remains on a separate thread.
const std = @import("std");
const storage = @import("../window_sizes.zig");
const model = @import("settings_model.zig");
const Loop = @import("playback_policy.zig").Loop;
const log = std.log.scoped(.player_settings);
const Io = std.Io;

pub fn resolvePath(a: std.mem.Allocator, environ: std.process.Environ) !?[]const u8 {
    const dir = (try storage.resolveStateDir(a, environ)) orelse return null;
    defer a.free(dir);
    return try std.fs.path.join(a, &.{ dir, "player.ini" });
}

pub fn loadPath(io: Io, path: []const u8) !Loop {
    const a = std.heap.c_allocator;
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(model.max_bytes)) catch |err| switch (err) {
        error.FileNotFound => return .none,
        else => return err,
    };
    defer a.free(bytes);
    return model.read(bytes);
}

pub fn savePath(io: Io, path: []const u8, loop: Loop) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const existing = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(model.max_bytes)) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
    // Do not rewrite a file when its effective value is already correct.
    if (try model.read(existing) == loop) return;
    const updated = try model.update(a, existing, loop);
    try storage.replaceFile(io, path, updated);
}

pub const Writer = struct {
    thread: ?std.Thread = null,
    path: []const u8 = "",
    mutex: Io.Mutex = .init,
    ready: Io.Condition = .init,
    pending: ?Loop = null,
    closing: bool = false,
    failed: bool = false,

    /// The supplied state path must remain valid through finish().
    pub fn start(self: *Writer, io: Io, path: []const u8) !void {
        if (self.thread != null) return error.AlreadyStarted;
        self.path = path;
        self.thread = try std.Thread.spawn(.{}, run, .{ self, io });
    }

    pub fn submit(self: *Writer, io: Io, loop: Loop) !void {
        if (self.thread == null) return error.SettingsWriterUnavailable;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.closing) return error.SettingsWriterUnavailable;
        self.pending = loop;
        self.ready.signal(io);
    }

    fn take(self: *Writer, io: Io) ?Loop {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (self.pending == null and !self.closing) self.ready.waitUncancelable(io, &self.mutex);
        const value = self.pending;
        self.pending = null;
        return value;
    }

    fn run(self: *Writer, io: Io) void {
        while (self.take(io)) |value| {
            savePath(io, self.path, value) catch |err| {
                self.failed = true;
                log.warn("cannot save player loop preference: {s}", .{@errorName(err)});
                continue;
            };
            self.failed = false;
        }
    }

    /// After the live session loop has ended, drain the final accepted
    /// preference, join and report whether publication succeeded.
    pub fn finish(self: *Writer, io: Io) !void {
        const thread = self.thread orelse return;
        self.mutex.lockUncancelable(io);
        self.closing = true;
        self.mutex.unlock(io);
        self.ready.signal(io);
        thread.join();
        self.thread = null;
        if (self.failed) return error.SettingsWriteFailed;
    }
};

test "player preferences persist the latest value and preserve other records" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(folder);
    const path = try std.fs.path.join(t.allocator, &.{ folder, "player.ini" });
    defer t.allocator.free(path);
    try t.expectEqual(Loop.none, try loadPath(t.io, path));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "player.ini", .data = "# retain\n[player]\nloop=None\nother=1\n" });
    const before = try tmp.dir.statFile(t.io, "player.ini", .{});
    try savePath(t.io, path, .none);
    const after = try tmp.dir.statFile(t.io, "player.ini", .{});
    try t.expectEqual(before.inode, after.inode);
    var writer: Writer = .{};
    try writer.start(t.io, path);
    defer writer.finish(t.io) catch {};
    try writer.submit(t.io, .track);
    try writer.submit(t.io, .playlist);
    try writer.finish(t.io);
    try t.expectEqual(Loop.playlist, try loadPath(t.io, path));
    const saved = try tmp.dir.readFileAlloc(t.io, "player.ini", t.allocator, .limited(model.max_bytes));
    defer t.allocator.free(saved);
    try t.expectEqualStrings("# retain\n[player]\nloop=Playlist\nother=1\n", saved);
}
