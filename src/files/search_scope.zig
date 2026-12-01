//! Process-wide, persistent search scope shared by every Files window.
//! The UI thread owns the value and generation. A background writer persists
//! changes so changing the scope never waits for filesystem I/O.
const std = @import("std");
const c = @import("c.zig").api;

const a = std.heap.c_allocator;
const file_header = "rediwm-files-search-scope 1\n";

pub const Scope = enum(u8) {
    current_folder = 0,
    recursive = 1,
};

pub const Store = struct {
    io: std.Io,
    path: ?[]u8 = null,
    scope: Scope = .current_folder,
    generation: u64 = 0,

    mutex: c.pthread_mutex_t = undefined,
    cond: c.pthread_cond_t = undefined,
    pending: ?[]u8 = null,
    stopping: bool = false,
    written: u64 = 0,
    thread: ?std.Thread = null,

    pub fn start(self: *Store, io: std.Io, path: ?[]const u8) !void {
        self.* = .{ .io = io };
        if (c.pthread_mutex_init(&self.mutex, null) != 0)
            return error.MutexInitFailed;
        errdefer _ = c.pthread_mutex_destroy(&self.mutex);

        if (c.pthread_cond_init(&self.cond, null) != 0)
            return error.CondInitFailed;
        errdefer _ = c.pthread_cond_destroy(&self.cond);

        if (path) |p| {
            self.path = try a.dupe(u8, p);
            self.load(p);
            self.thread = try std.Thread.spawn(.{}, run, .{self});
        }
    }

    /// Flushes the last pending value before stopping the writer.
    pub fn deinit(self: *Store) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        self.stopping = true;
        _ = c.pthread_cond_signal(&self.cond);
        _ = c.pthread_mutex_unlock(&self.mutex);

        if (self.thread) |thread| thread.join();
        if (self.pending) |bytes| a.free(bytes);
        if (self.path) |path| a.free(path);
        _ = c.pthread_cond_destroy(&self.cond);
        _ = c.pthread_mutex_destroy(&self.mutex);
        self.* = undefined;
    }

    pub fn get(self: *const Store) Scope {
        return self.scope;
    }

    /// Updates the process-wide value and schedules persistence.
    /// The caller is always on the UI thread.
    pub fn set(self: *Store, scope: Scope) void {
        if (self.scope == scope) return;
        self.scope = scope;
        self.generation +%= 1;
        self.schedule();
    }

    pub fn serialize(self: *const Store) ![]u8 {
        return std.fmt.allocPrint(
            a,
            "{s}{d}\n",
            .{ file_header, @backingInt(self.scope) },
        );
    }

    /// Accepts only the complete format emitted by serialize().
    /// Invalid or unsupported files leave the safe default unchanged.
    pub fn parse(self: *Store, bytes: []const u8) bool {
        if (!std.mem.startsWith(u8, bytes, file_header)) return false;
        const value = bytes[file_header.len..];
        if (value.len != 2 or value[1] != '\n') return false;

        const scope: Scope = switch (value[0]) {
            '0' => .current_folder,
            '1' => .recursive,
            else => return false,
        };
        self.scope = scope;
        return true;
    }

    fn load(self: *Store, path: []const u8) void {
        const bytes = std.Io.Dir.cwd().readFileAlloc(
            self.io,
            path,
            a,
            .limited(64),
        ) catch return;
        defer a.free(bytes);
        _ = self.parse(bytes);
    }

    fn schedule(self: *Store) void {
        if (self.thread == null) return;
        const bytes = self.serialize() catch return;

        _ = c.pthread_mutex_lock(&self.mutex);
        if (self.pending) |old| a.free(old);
        self.pending = bytes;
        _ = c.pthread_cond_signal(&self.cond);
        _ = c.pthread_mutex_unlock(&self.mutex);
    }

    /// Number of completed writes, exposed for tests.
    pub fn writtenCount(self: *Store) u64 {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        return self.written;
    }

    fn run(self: *Store) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        while (true) {
            if (self.pending) |bytes| {
                self.pending = null;
                _ = c.pthread_mutex_unlock(&self.mutex);
                self.write(bytes) catch |err|
                    std.log.warn("could not save Files search scope: {}", .{err});
                a.free(bytes);
                _ = c.pthread_mutex_lock(&self.mutex);
                self.written += 1;
                continue;
            }
            if (self.stopping) break;
            _ = c.pthread_cond_wait(&self.cond, &self.mutex);
        }
        _ = c.pthread_mutex_unlock(&self.mutex);
    }

    fn write(self: *Store, bytes: []const u8) !void {
        const file = self.path.?;
        const dir = std.Io.Dir.cwd();
        if (std.fs.path.dirname(file)) |parent|
            try dir.createDirPath(self.io, parent);

        const temporary = try std.fmt.allocPrint(
            a,
            "{s}.{d}.tmp",
            .{ file, c.getpid() },
        );
        defer a.free(temporary);
        defer dir.deleteFile(self.io, temporary) catch {};

        try dir.writeFile(self.io, .{
            .sub_path = temporary,
            .data = bytes,
        });
        try std.Io.Dir.rename(.cwd(), temporary, .cwd(), file, self.io);
    }
};

/// `$XDG_STATE_HOME/rediwm/files-search-scope`.
pub fn statePath(alloc: std.mem.Allocator, env: std.process.Environ) ![]u8 {
    if (env.getPosix("XDG_STATE_HOME")) |base| {
        if (std.fs.path.isAbsolute(base))
            return std.fs.path.join(alloc, &.{ base, "rediwm", "files-search-scope" });
    }
    const home = env.getPosix("HOME") orelse return error.NoHome;
    return std.fs.path.join(alloc, &.{ home, ".local/state/rediwm/files-search-scope" });
}

test "search scope defaults, changes and round trips" {
    var store: Store = undefined;
    try store.start(std.testing.io, null);
    defer store.deinit();

    try std.testing.expectEqual(Scope.current_folder, store.get());
    try std.testing.expectEqual(@as(u64, 0), store.generation);

    store.set(.recursive);
    try std.testing.expectEqual(Scope.recursive, store.get());
    try std.testing.expectEqual(@as(u64, 1), store.generation);

    store.set(.recursive);
    try std.testing.expectEqual(@as(u64, 1), store.generation);

    const bytes = try store.serialize();
    defer a.free(bytes);

    var restored: Store = undefined;
    try restored.start(std.testing.io, null);
    defer restored.deinit();

    try std.testing.expect(restored.parse(bytes));
    try std.testing.expectEqual(Scope.recursive, restored.get());
}

test "search scope rejects malformed and unsupported state" {
    var store: Store = undefined;
    try store.start(std.testing.io, null);
    defer store.deinit();

    try std.testing.expect(!store.parse("invalid\n"));
    try std.testing.expect(!store.parse(file_header ++ "2\n"));
    try std.testing.expect(!store.parse(file_header ++ "1"));
    try std.testing.expect(!store.parse(file_header ++ "1\nextra"));
    try std.testing.expectEqual(Scope.current_folder, store.get());
}
