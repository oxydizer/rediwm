//! Process-owned registry of independent recursive-search sessions.
//!
//! The UI thread owns the registry. Workers receive SessionLease values,
//! which contain only stable identity, generation and an atomic cancellation
//! token. They never retain an App or window pointer.
const std = @import("std");
const Allocator = std.mem.Allocator;
const watch = @import("platform").watch;
const filter = @import("search_filter_predicate.zig");

const Cancellation = struct {
    references: std.atomic.Value(usize) = .init(1),
    cancelled: std.atomic.Value(bool) = .init(false),
    root_path: ?[:0]u8 = null,
    show_hidden: bool = true,
    filter_request: ?filter.Request = null,
    watcher: watch.Watcher = .{},
    watch_incomplete: std.atomic.Value(bool) = .init(false),
    root_device: std.atomic.Value(u64) = .init(0),
    root_inode: std.atomic.Value(u64) = .init(0),
    root_identity_state: std.atomic.Value(u8) = .init(0),

    fn create() !*Cancellation {
        const allocator = std.heap.c_allocator;
        const token = try allocator.create(Cancellation);
        token.* = .{};
        return token;
    }

    fn retain(self: *Cancellation) void {
        const previous = self.references.fetchAdd(1, .acq_rel);
        std.debug.assert(previous > 0 and previous < std.math.maxInt(usize));
    }

    fn release(self: *Cancellation) void {
        const previous = self.references.fetchSub(1, .acq_rel);
        std.debug.assert(previous > 0);
        if (previous == 1) {
            self.watcher.deinit();
            if (self.root_path) |path| std.heap.c_allocator.free(path);
            if (self.filter_request) |request| std.heap.c_allocator.free(request.query);
            std.heap.c_allocator.destroy(self);
        }
    }

    fn cancel(self: *Cancellation) void {
        self.cancelled.store(true, .release);
    }

    fn isCancelled(self: *const Cancellation) bool {
        return self.cancelled.load(.acquire);
    }
};

/// A reference held by a submitted task or another asynchronous owner.
/// Every successful retain must have exactly one release.
pub const SessionLease = struct {
    id: u64,
    generation: u64,
    token: *Cancellation,

    pub fn retain(self: SessionLease) SessionLease {
        self.token.retain();
        return self;
    }

    pub fn release(self: *SessionLease) void {
        self.token.release();
        self.* = undefined;
    }

    pub fn isCancelled(self: SessionLease) bool {
        return self.token.isCancelled();
    }

    /// Read-only cancellation flag for bounded worker operations. The lease
    /// keeps the token alive for the entire operation.
    pub fn cancellationFlag(self: SessionLease) *const std.atomic.Value(bool) {
        return &self.token.cancelled;
    }

    /// Stores the immutable root path before the first worker is submitted.
    /// The cancellation token owns it until the final task lease is released.
    pub fn setRootPath(self: SessionLease, path: []const u8) !void {
        if (self.token.root_path != null) return error.RootPathAlreadySet;
        if (path.len == 0 or path[0] != '/') return error.InvalidSearchRoot;
        self.token.root_path = try std.heap.c_allocator.dupeSentinel(u8, path, 0);
    }

    /// The token owns the query until its last worker or watch lease ends.
    pub fn setFiltered(self: SessionLease, request: filter.Request) !void {
        std.debug.assert(self.token.filter_request == null);
        var owned = request;
        owned.query = try std.heap.c_allocator.dupe(u8, request.query);
        self.token.filter_request = owned;
    }

    pub fn filterRequest(self: SessionLease) ?filter.Request {
        return self.token.filter_request;
    }

    /// Initialized before workers receive this generation.
    pub fn enableWatch(self: SessionLease) void {
        self.token.watcher = watch.Watcher.init() catch {
            self.token.watch_incomplete.store(true, .release);
            return;
        };
    }

    /// Workers install watches before reading directory entries.
    pub fn watchDirectory(self: SessionLease, path: []const u8) void {
        if (self.token.watcher.fd < 0) return;
        const names_only: watch.Flags = .{ .created = true, .deleted = true, .moved_from = true, .moved_to = true };
        const metadata = if (self.filterRequest()) |request| request.criteria.needsMetadata() else false;
        if (self.token.watcher.add(path, if (metadata) .listing else names_only) == null)
            self.token.watch_incomplete.store(true, .release);
    }

    pub fn watcher(self: SessionLease) watch.Watcher {
        return self.token.watcher;
    }

    pub fn watchIncomplete(self: SessionLease) bool {
        return self.token.watch_incomplete.load(.acquire);
    }

    pub fn setShowHidden(self: SessionLease, value: bool) void {
        self.token.show_hidden = value;
    }

    pub fn showHidden(self: SessionLease) bool {
        return self.token.show_hidden;
    }

    pub fn includesName(self: SessionLease, name: []const u8) bool {
        return self.token.show_hidden or !std.mem.startsWith(u8, name, ".");
    }

    pub fn rootPath(self: SessionLease) ?[:0]const u8 {
        const path = self.token.root_path orelse return null;
        return path;
    }

    /// The first root task publishes the root's device/inode identity.
    /// Later tasks must match it before resolving any descendant beneath it.
    /// A concurrent initializer fails closed; the engine submits only one
    /// root task before any child work can be scheduled.
    pub fn setOrCheckRootIdentity(
        self: SessionLease,
        device: u64,
        inode: u64,
    ) bool {
        if (self.token.root_identity_state.cmpxchgStrong(
            0,
            1,
            .acq_rel,
            .acquire,
        ) == null) {
            self.token.root_device.store(device, .monotonic);
            self.token.root_inode.store(inode, .monotonic);
            self.token.root_identity_state.store(2, .release);
            return true;
        }

        if (self.token.root_identity_state.load(.acquire) != 2) return false;
        return self.token.root_device.load(.monotonic) == device and
            self.token.root_inode.load(.monotonic) == inode;
    }
};

const Session = struct {
    id: u64,
    generation: u64 = 0,
    token: ?*Cancellation = null,
    exhausted: bool = false,
};

/// One instance belongs to the Files process and outlives its windows.
/// All registry methods are called on the UI thread. Only token reference
/// counts and cancellation state are accessed across threads.
pub const Service = struct {
    allocator: Allocator,
    sessions: std.ArrayList(Session) = .empty,
    next_id: u64 = 1,
    ids_exhausted: bool = false,

    pub fn init(allocator: Allocator) Service {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Service) void {
        for (self.sessions.items) |*session| self.invalidate(session);
        self.sessions.deinit(self.allocator);
        self.* = undefined;
    }

    /// Registers one window. IDs are never reused during this process.
    pub fn createSession(self: *Service) !u64 {
        if (self.ids_exhausted) return error.SessionIdsExhausted;

        const id = self.next_id;
        if (id == std.math.maxInt(u64)) {
            self.ids_exhausted = true;
        } else {
            self.next_id += 1;
        }

        try self.sessions.append(self.allocator, .{ .id = id });
        return id;
    }

    /// Starts or replaces a search in an existing window session.
    /// The returned lease belongs to the caller.
    pub fn begin(self: *Service, id: u64) !SessionLease {
        const session = self.find(id) orelse return error.UnknownSession;
        if (session.exhausted or session.generation == std.math.maxInt(u64))
            return error.SessionGenerationExhausted;

        // Allocate first so an allocation failure leaves the current search
        // intact rather than cancelling work without a replacement.
        const next_token = try Cancellation.create();
        errdefer next_token.release();

        self.invalidateToken(session);
        session.generation += 1;
        session.token = next_token;

        next_token.retain();
        return .{
            .id = id,
            .generation = session.generation,
            .token = next_token,
        };
    }

    /// Invalidates the active generation. Safe to call repeatedly.
    pub fn cancel(self: *Service, id: u64) void {
        const session = self.find(id) orelse return;
        self.invalidate(session);
    }

    /// Removes a window session. Outstanding leases remain valid until their
    /// owners release them, but are immediately marked cancelled.
    pub fn closeSession(self: *Service, id: u64) void {
        for (self.sessions.items, 0..) |*session, i| {
            if (session.id != id) continue;
            self.invalidate(session);
            _ = self.sessions.orderedRemove(i);
            return;
        }
    }

    /// Whether a completion still belongs to a live search generation.
    pub fn accepts(self: *const Service, lease: SessionLease) bool {
        for (self.sessions.items) |session| {
            if (session.id != lease.id) continue;
            return session.generation == lease.generation and
                session.token == lease.token and
                !lease.isCancelled();
        }
        return false;
    }

    pub fn sessionCount(self: *const Service) usize {
        return self.sessions.items.len;
    }

    fn find(self: *Service, id: u64) ?*Session {
        for (self.sessions.items) |*session| {
            if (session.id == id) return session;
        }
        return null;
    }

    fn invalidateToken(_: *Service, session: *Session) void {
        if (session.token) |token| {
            token.cancel();
            token.release();
            session.token = null;
        }
    }

    fn invalidate(self: *Service, session: *Session) void {
        self.invalidateToken(session);
        if (session.generation == std.math.maxInt(u64)) {
            session.exhausted = true;
        } else {
            session.generation += 1;
        }
    }
};

test "search sessions have independent identities and generations" {
    var service = Service.init(std.testing.allocator);
    defer service.deinit();

    const first_id = try service.createSession();
    const second_id = try service.createSession();
    try std.testing.expect(first_id != second_id);

    var first = try service.begin(first_id);
    defer first.release();
    var second = try service.begin(second_id);
    defer second.release();

    try std.testing.expect(service.accepts(first));
    try std.testing.expect(service.accepts(second));

    service.cancel(first_id);
    try std.testing.expect(first.isCancelled());
    try std.testing.expect(!service.accepts(first));
    try std.testing.expect(service.accepts(second));
}

test "replacing a search invalidates its previous generation" {
    var service = Service.init(std.testing.allocator);
    defer service.deinit();

    const id = try service.createSession();
    var previous = try service.begin(id);
    defer previous.release();
    var current = try service.begin(id);
    defer current.release();

    try std.testing.expect(previous.generation < current.generation);
    try std.testing.expect(previous.isCancelled());
    try std.testing.expect(!service.accepts(previous));
    try std.testing.expect(service.accepts(current));
}

test "closing a window cancels leases without invalidating their memory" {
    var service = Service.init(std.testing.allocator);
    defer service.deinit();

    const id = try service.createSession();
    var lease = try service.begin(id);

    service.closeSession(id);

    try std.testing.expect(lease.isCancelled());
    try std.testing.expect(!service.accepts(lease));
    try std.testing.expectEqual(@as(usize, 0), service.sessionCount());

    // The task-owned reference keeps the token alive after window closure.
    lease.release();
}

test "session service teardown cancels outstanding leases" {
    var service = Service.init(std.testing.allocator);
    const id = try service.createSession();
    var lease = try service.begin(id);

    service.deinit();

    try std.testing.expect(lease.isCancelled());
    lease.release();
}

test "final cancellation lease can be released by a worker thread" {
    const ThreadContext = struct {
        fn release(lease: SessionLease) void {
            var owned = lease;
            owned.release();
        }
    };

    var service = Service.init(std.testing.allocator);
    const id = try service.createSession();
    var lease = try service.begin(id);
    var worker_lease = lease.retain();

    service.cancel(id);
    try std.testing.expect(lease.isCancelled());

    // Leave the worker holding the final reference. Its release must be
    // able to destroy the token without touching the UI allocator.
    lease.release();

    const thread = std.Thread.spawn(
        .{},
        ThreadContext.release,
        .{worker_lease},
    ) catch {
        worker_lease.release();
        service.deinit();
        return error.ThreadSpawnFailed;
    };
    worker_lease = undefined;
    thread.join();

    service.deinit();
}

test "unknown and closed search sessions reject new searches" {
    var service = Service.init(std.testing.allocator);
    defer service.deinit();

    try std.testing.expectError(
        error.UnknownSession,
        service.begin(42),
    );

    const id = try service.createSession();
    service.closeSession(id);

    try std.testing.expectError(
        error.UnknownSession,
        service.begin(id),
    );
}
