//! Ordered configuration-file work. Only completion callbacks may touch live
//! compositor state. An output transaction can reserve the lane across its
//! worker -> compositor -> worker stages without making the compositor wait.
const std = @import("std");
const wl = @import("wayland").server.wl;
const sys = std.posix.system;

const Io = std.Io;
const a = std.heap.c_allocator;
const max_pending = 64;

pub fn For(comptime Owner: type) type {
    const Entry = struct {
        context: *anyopaque,
        run: *const fn (*anyopaque, Io) void,
        complete: *const fn (*anyopaque, *Owner) void,
        dispose: *const fn (*anyopaque) void,
        lease: ?u64,
        // A plain save can still publish on orderly exit; transactions that
        // have not committed hardware must not run after dispatch has stopped.
        finish_on_shutdown: bool,
        lock_config: bool,
    };

    return struct {
        const Self = @This();
        owner: *Owner,
        io: Io,
        fd: c_int,
        source: *wl.EventSource,
        worker: std.Thread,
        mutex: Io.Mutex = .init,
        signal: Io.Condition = .init,
        queue: [max_pending + 1]Entry = undefined,
        len: usize = 0,
        done: ?Entry = null,
        after: ?Entry = null,
        delivering: bool = false,
        closing: bool = false,
        next_lease: u64 = 0,
        reserved: ?u64 = null,
        active: ?u64 = null,
        running: bool = false,
        lock_fd: c_int = -1,
        lock_all: bool = false,

        /// Called before scheduling elevation and before the event loop runs.
        pub fn create(server: *Owner) !*Self {
            return createWithConfigLock(server, server.io, server.wl_server.getEventLoop(), server.environ, true);
        }

        pub fn createWith(owner: *Owner, io: Io, loop: *wl.EventLoop) !*Self {
            return createLane(owner, io, loop, -1, false);
        }

        pub fn createWithConfigLock(owner: *Owner, io: Io, loop: *wl.EventLoop, environ: std.process.Environ, lock_all: bool) !*Self {
            const lock_fd = openLock(environ);
            errdefer if (lock_fd >= 0) {
                _ = sys.close(lock_fd);
            };
            return createLane(owner, io, loop, lock_fd, lock_all);
        }

        fn createLane(owner: *Owner, io: Io, loop: *wl.EventLoop, lock_fd: c_int, lock_all: bool) !*Self {
            const fd = @import("platform").wake.create() orelse return error.ConfigWakeFailed;
            errdefer _ = sys.close(fd);
            const self = try a.create(Self);
            errdefer a.destroy(self);
            self.* = .{ .owner = owner, .io = io, .fd = fd, .source = undefined, .worker = undefined, .lock_fd = lock_fd, .lock_all = lock_all };
            self.source = try loop.addFd(*Self, fd, .{ .readable = true }, ready, self);
            errdefer self.source.remove();
            self.worker = try std.Thread.spawn(.{}, run, .{self});
            return self;
        }

        fn openLock(environ: std.process.Environ) c_int {
            const dir = environ.getPosix("XDG_RUNTIME_DIR") orelse return -1;
            var buf: [std.fs.max_path_bytes:0]u8 = undefined;
            const path = std.fmt.bufPrintSentinel(&buf, "{s}/rediwm-config.lock", .{dir}, 0) catch return -1;
            return std.c.open(path, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, @as(std.c.mode_t, 0o600));
        }

        // A suspended writer must not keep another process waiting forever;
        // existing checked writes still detect a concurrent file edit.
        fn lockFile(self: *Self) bool {
            if (self.lock_fd < 0) return false;
            for (0..200) |_| {
                if (std.c.flock(self.lock_fd, std.posix.LOCK.EX | std.posix.LOCK.NB) == 0) return true;
                self.io.sleep(.fromMilliseconds(10), .awake) catch return false;
            }
            return false;
        }

        pub fn idle(self: *Self) bool {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            return self.len == 0 and !self.running and self.done == null and !self.delivering;
        }

        /// Only owned task data crosses threads. Ownership transfers on success.
        pub fn submit(self: *Self, comptime Task: type, context: Task) !void {
            try self.submitWith(null, Task, context);
        }

        /// Reserve before queuing the first stage, on the same event-loop turn.
        pub fn beginExclusive(self: *Self) !u64 {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.reserved != null) return error.ConfigTransactionBusy;
            self.next_lease +%= 1;
            self.reserved = self.next_lease;
            return self.next_lease;
        }

        pub fn submitExclusive(self: *Self, lease: u64, comptime Task: type, context: Task) !void {
            try self.submitWith(lease, Task, context);
        }

        /// Release after the last completion (or when first submission fails).
        pub fn endExclusive(self: *Self, lease: u64) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            std.debug.assert(self.reserved == lease);
            self.reserved = null;
            self.active = null;
            self.signal.signal(self.io);
        }

        fn submitWith(self: *Self, lease: ?u64, comptime Task: type, context: Task) !void {
            const Box = struct {
                fn execute(p: *anyopaque, io: Io) void {
                    const t: *Task = @ptrCast(@alignCast(p));
                    t.run(io);
                }
                fn publish(p: *anyopaque, server: *Owner) void {
                    const t: *Task = @ptrCast(@alignCast(p));
                    t.complete(server);
                }
                fn dispose(p: *anyopaque) void {
                    const t: *Task = @ptrCast(@alignCast(p));
                    t.deinit();
                    a.destroy(t);
                }
            };
            const ptr = try a.create(Task);
            errdefer a.destroy(ptr);
            ptr.* = context;
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.closing) return error.ConfigDiskClosed;
            if (lease) |token| {
                if (self.reserved != token) return error.ConfigTransactionExpired;
            }
            const continuation = lease != null and self.active == lease;
            if (self.len >= (if (continuation) self.queue.len else max_pending))
                return error.ConfigDiskQueueFull;
            const i = if (continuation) 0 else self.len;
            if (continuation) std.mem.copyBackwards(Entry, self.queue[1 .. self.len + 1], self.queue[0..self.len]);
            self.queue[i] = .{
                .context = ptr,
                .run = Box.execute,
                .complete = Box.publish,
                .dispose = Box.dispose,
                .lease = lease,
                .lock_config = self.lock_all or (if (@hasDecl(Task, "lock_config")) Task.lock_config else false),
                .finish_on_shutdown = if (@hasDecl(Task, "finishOnShutdown"))
                    ptr.finishOnShutdown()
                else if (@hasDecl(Task, "finish_on_shutdown"))
                    Task.finish_on_shutdown
                else
                    false,
            };
            self.len += 1;
            self.signal.signal(self.io);
        }

        // Caller holds the lock. Completions must run before the next job starts.
        fn nextLocked(self: *Self) ?Entry {
            if (self.len == 0) return null;
            const entry = self.queue[0];
            if (!self.closing and (self.delivering or self.done != null or (self.active != null and entry.lease != self.active))) return null;
            self.len -= 1;
            std.mem.copyForwards(Entry, self.queue[0..self.len], self.queue[1 .. self.len + 1]);
            if (entry.lease) |lease| self.active = lease;
            return entry;
        }

        fn run(self: *Self) void {
            next: while (true) {
                self.runOne() orelse break :next;
            }
        }

        fn runOne(self: *Self) ?void {
            self.mutex.lockUncancelable(self.io);
            const entry = while (true) {
                if (self.after) |completed| {
                    self.after = null;
                    self.mutex.unlock(self.io);
                    completed.dispose(completed.context);
                    return {};
                }
                if (self.nextLocked()) |entry| break entry;
                if (self.closing) {
                    self.mutex.unlock(self.io);
                    return null;
                }
                self.signal.waitUncancelable(self.io, &self.mutex);
            };
            const closing_before = self.closing;
            self.running = true;
            self.mutex.unlock(self.io);

            if (!closing_before or entry.finish_on_shutdown) {
                const locked = entry.lock_config and self.lockFile();
                entry.run(entry.context, self.io);
                if (locked) _ = std.c.flock(self.lock_fd, std.posix.LOCK.UN);
            }

            self.mutex.lockUncancelable(self.io);
            const closing_now = self.closing;
            self.running = false;
            if (!closing_now) self.done = entry;
            self.mutex.unlock(self.io);
            if (closing_now) {
                entry.dispose(entry.context);
            } else {
                const one: u64 = 1;
                while (std.posix.errno(sys.write(self.fd, std.mem.asBytes(&one).ptr, @sizeOf(u64))) == .INTR) {}
            }
            return {};
        }

        fn ready(_: c_int, _: wl.EventMask, self: *Self) c_int {
            var counter: u64 = 0;
            while (std.posix.errno(sys.read(self.fd, std.mem.asBytes(&counter).ptr, @sizeOf(u64))) == .INTR) {}
            self.mutex.lockUncancelable(self.io);
            const entry = self.done orelse {
                self.mutex.unlock(self.io);
                return 0;
            };
            self.done = null;
            self.delivering = true;
            self.mutex.unlock(self.io);
            entry.complete(entry.context, self.owner);
            self.mutex.lockUncancelable(self.io);
            self.after = entry;
            self.delivering = false;
            self.signal.signal(self.io);
            self.mutex.unlock(self.io);
            return 0;
        }

        pub fn destroy(self: *Self) void {
            self.source.remove();
            self.mutex.lockUncancelable(self.io);
            self.closing = true;
            if (self.done) |entry| {
                std.debug.assert(self.after == null);
                self.after = entry;
                self.done = null;
            }
            self.signal.signal(self.io);
            self.mutex.unlock(self.io);
            self.worker.join();
            _ = sys.close(self.fd);
            if (self.lock_fd >= 0) _ = sys.close(self.lock_fd);
            a.destroy(self);
        }
    };
}
