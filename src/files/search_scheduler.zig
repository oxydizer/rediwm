//! Fair, bounded recursive-search directory scheduler.
//!
//! The scheduler is UI-thread owned. It never performs filesystem I/O and
//! never owns a window or App pointer. Directory paths move to workers as
//! individual tasks.
const std = @import("std");
const discovery = @import("io_discovery.zig");
const sessions = @import("search_sessions.zig");
const Allocator = std.mem.Allocator;

pub const max_queued_directories = 4096;
pub const max_session_directories = 1024;

pub const Directory = struct {
    session_id: u64,
    generation: u64,
    path: [:0]u8,

    pub fn deinit(self: *Directory, allocator: Allocator) void {
        allocator.free(self.path);
        self.* = undefined;
    }
};

const SessionQueue = struct {
    id: u64,
    generation: u64,
    paths: std.ArrayList([:0]u8) = .empty,

    fn deinit(self: *SessionQueue, allocator: Allocator) void {
        for (self.paths.items) |path| allocator.free(path);
        self.paths.deinit(allocator);
        self.* = undefined;
    }
};

pub const Scheduler = struct {
    allocator: Allocator,
    sessions: std.ArrayList(SessionQueue) = .empty,
    next_session: usize = 0,
    queued: usize = 0,

    pub fn init(allocator: Allocator) Scheduler {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Scheduler) void {
        for (self.sessions.items) |*session| {
            session.deinit(self.allocator);
        }
        self.sessions.deinit(self.allocator);
        self.* = undefined;
    }

    /// Registers or replaces a session generation.
    /// Replacing a generation discards all pending paths from the old search.
    pub fn begin(
        self: *Scheduler,
        lease: sessions.SessionLease,
    ) !void {
        if (lease.isCancelled()) return error.CancelledSession;
        if (self.find(lease.id)) |index| {
            var old = &self.sessions.items[index];
            self.queued -= old.paths.items.len;
            old.deinit(self.allocator);
            self.sessions.items[index] = .{
                .id = lease.id,
                .generation = lease.generation,
            };
            return;
        }

        try self.sessions.append(self.allocator, .{
            .id = lease.id,
            .generation = lease.generation,
        });
    }

    /// Cancels a session and releases every directory it has not dispatched.
    /// Already-dispatched tasks retain their own session leases and are
    /// rejected by the session service when their results return.
    pub fn cancel(self: *Scheduler, id: u64) void {
        const index = self.find(id) orelse return;
        var session = self.sessions.orderedRemove(index);
        self.queued -= session.paths.items.len;
        session.deinit(self.allocator);
        if (self.sessions.items.len == 0) {
            self.next_session = 0;
        } else if (index < self.next_session) {
            self.next_session -= 1;
        } else if (self.next_session >= self.sessions.items.len) {
            self.next_session = 0;
        }
    }

    /// Adds the root directory of a search.
    pub fn enqueueRoot(
        self: *Scheduler,
        lease: sessions.SessionLease,
        path: []const u8,
    ) !void {
        try self.enqueuePath(lease.id, lease.generation, path);
    }

    /// Adds discovered child directories from one worker batch.
    ///
    /// Only entries classified as real directories are considered.
    /// Symlinks, regular files and unavailable entries are never traversed.
    pub fn enqueueChildren(
        self: *Scheduler,
        lease: sessions.SessionLease,
        parent_path: []const u8,
        batch: *const discovery.SearchBatch,
    ) !usize {
        var added: usize = 0;

        for (batch.entries.items) |entry| {
            if (entry.kind != .directory) continue;

            const path = try std.fmt.allocPrint(
                self.allocator,
                "{s}/{s}",
                .{ parent_path, entry.name },
            );
            defer self.allocator.free(path);

            try self.enqueuePath(
                lease.id,
                lease.generation,
                path,
            );
            added += 1;
        }

        return added;
    }

    /// Takes one directory using round-robin session scheduling.
    ///
    /// The returned path belongs to the caller. The caller must eventually
    /// release it with Directory.deinit().
    pub fn takeNext(self: *Scheduler) ?Directory {
        if (self.sessions.items.len == 0 or self.queued == 0) return null;

        var examined: usize = 0;
        while (examined < self.sessions.items.len) : (examined += 1) {
            const index = self.next_session % self.sessions.items.len;
            self.next_session = (index + 1) % self.sessions.items.len;

            var session = &self.sessions.items[index];
            if (session.paths.items.len == 0) continue;

            const path = session.paths.orderedRemove(0);
            self.queued -= 1;

            return .{
                .session_id = session.id,
                .generation = session.generation,
                .path = path,
            };
        }

        return null;
    }

    pub fn queuedCount(self: *const Scheduler) usize {
        return self.queued;
    }

    pub fn sessionCount(self: *const Scheduler) usize {
        return self.sessions.items.len;
    }

    pub fn sessionQueuedCount(
        self: *const Scheduler,
        id: u64,
    ) usize {
        const index = self.find(id) orelse return 0;
        return self.sessions.items[index].paths.items.len;
    }

    fn enqueuePath(
        self: *Scheduler,
        id: u64,
        generation: u64,
        path: []const u8,
    ) !void {
        const index = self.find(id) orelse return error.UnknownSession;
        var session = &self.sessions.items[index];

        if (session.generation != generation)
            return error.StaleGeneration;
        if (session.paths.items.len >= max_session_directories)
            return error.SessionQueueFull;
        if (self.queued >= max_queued_directories)
            return error.QueueFull;

        const owned = try self.allocator.dupeSentinel(u8, path, 0);
        errdefer self.allocator.free(owned);

        try session.paths.append(self.allocator, owned);
        self.queued += 1;
    }

    fn find(self: *const Scheduler, id: u64) ?usize {
        for (self.sessions.items, 0..) |session, index| {
            if (session.id == id) return index;
        }
        return null;
    }
};

test "scheduler distributes directories fairly between sessions" {
    var service = sessions.Service.init(std.testing.allocator);
    defer service.deinit();

    const first_id = try service.createSession();
    const second_id = try service.createSession();
    var first = try service.begin(first_id);
    defer first.release();
    var second = try service.begin(second_id);
    defer second.release();

    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();

    try scheduler.begin(first);
    try scheduler.begin(second);

    try scheduler.enqueueRoot(first, "/first/a");
    try scheduler.enqueueRoot(first, "/first/b");
    try scheduler.enqueueRoot(first, "/first/c");
    try scheduler.enqueueRoot(second, "/second/a");
    try scheduler.enqueueRoot(second, "/second/b");

    const expected = [_][]const u8{
        "/first/a",
        "/second/a",
        "/first/b",
        "/second/b",
        "/first/c",
    };

    for (expected) |path| {
        var directory = scheduler.takeNext().?;
        defer directory.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(path, directory.path);
    }

    try std.testing.expectEqual(@as(usize, 0), scheduler.queuedCount());
}

test "scheduler queues discovered children for recursive traversal" {
    var service = sessions.Service.init(std.testing.allocator);
    defer service.deinit();

    const id = try service.createSession();
    var lease = try service.begin(id);
    defer lease.release();

    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();
    try scheduler.begin(lease);

    var batch: discovery.SearchBatch = .{
        .allocator = std.testing.allocator,
        .complete = true,
    };
    defer batch.deinit();

    try batch.entries.append(std.testing.allocator, .{
        .name = try std.testing.allocator.dupe(u8, "nested"),
        .kind = .directory,
    });
    try batch.entries.append(std.testing.allocator, .{
        .name = try std.testing.allocator.dupe(u8, "file.txt"),
        .kind = .other,
    });
    try batch.entries.append(std.testing.allocator, .{
        .name = try std.testing.allocator.dupe(u8, "linked"),
        .kind = .other,
    });

    const added = try scheduler.enqueueChildren(
        lease,
        "/root",
        &batch,
    );

    try std.testing.expectEqual(@as(usize, 1), added);
    try std.testing.expectEqual(@as(usize, 1), scheduler.queuedCount());

    var child = scheduler.takeNext().?;
    defer child.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("/root/nested", child.path);
}

test "scheduler rejects stale generations and cancels pending paths" {
    var service = sessions.Service.init(std.testing.allocator);
    defer service.deinit();

    const id = try service.createSession();
    var old = try service.begin(id);
    defer old.release();
    var current = try service.begin(id);
    defer current.release();

    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();
    try scheduler.begin(current);
    try std.testing.expectError(
        error.StaleGeneration,
        scheduler.enqueueRoot(old, "/stale"),
    );

    try scheduler.enqueueRoot(current, "/current/a");
    try scheduler.enqueueRoot(current, "/current/b");
    try std.testing.expectEqual(@as(usize, 2), scheduler.queuedCount());

    scheduler.cancel(id);
    try std.testing.expectEqual(@as(usize, 0), scheduler.queuedCount());
    try std.testing.expectEqual(@as(usize, 0), scheduler.sessionCount());
    try std.testing.expect(scheduler.takeNext() == null);
}

test "scheduler enforces per-session queue capacity" {
    var service = sessions.Service.init(std.testing.allocator);
    defer service.deinit();

    const id = try service.createSession();
    var lease = try service.begin(id);
    defer lease.release();

    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();
    try scheduler.begin(lease);

    for (0..max_session_directories) |i| {
        const path = try std.fmt.allocPrint(
            std.testing.allocator,
            "/root/{d}",
            .{i},
        );
        defer std.testing.allocator.free(path);
        try scheduler.enqueueRoot(lease, path);
    }

    try std.testing.expectError(
        error.SessionQueueFull,
        scheduler.enqueueRoot(lease, "/root/overflow"),
    );
    try std.testing.expectEqual(
        max_session_directories,
        scheduler.sessionQueuedCount(id),
    );
}
