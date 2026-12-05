//! Finishes a closing window's helper threads off the UI thread (threading
//! §10, U16). The listing worker, folder sizes, thumbnails and the Trash count
//! each run threads of their own. A window that goes away tells them to stop
//! and hands them here; the reaper's one thread joins and frees them, so a
//! helper stuck in a syscall on a hung mount holds its memory, not the UI.
//!
//! Items finish in the order they were handed over. A helper that writes
//! another helper's descriptor (the Trash count writes the listing worker's
//! `wake_main`) is therefore joined before that descriptor is closed, as long
//! as it is handed over first; a window retires its listing worker last.
//!
//! The process owns one reaper (`main.run`). It is finished after the windows
//! are gone and the compositor connection is closed; that join, like the
//! coordinator's drain, is the only wait on the main thread.
const std = @import("std");
const c = @import("c_gfx");

const a = std.heap.c_allocator;

/// A helper to finish: `finish` joins its threads and frees it.
pub const Item = struct {
    context: *anyopaque,
    finish: *const fn (*anyopaque) void,

    pub fn of(helper: anytype, comptime finish: fn (@TypeOf(helper)) void) Item {
        const P = @TypeOf(helper);
        return .{ .context = helper, .finish = struct {
            fn call(context: *anyopaque) void {
                finish(@as(P, @ptrCast(@alignCast(context))));
            }
        }.call };
    }
};

pub const Reaper = struct {
    mutex: c.pthread_mutex_t = undefined,
    cond: c.pthread_cond_t = undefined,
    // Under `mutex`.
    queue: std.ArrayList(Item) = .empty,
    stopping: bool = false,
    reserved: usize = 0,
    finished: usize = 0,
    thread: ?std.Thread = null,

    pub fn start(self: *Reaper) !void {
        self.* = .{};
        if (c.pthread_mutex_init(&self.mutex, null) != 0) return error.MutexInitFailed;
        errdefer _ = c.pthread_mutex_destroy(&self.mutex);
        if (c.pthread_cond_init(&self.cond, null) != 0) return error.CondInitFailed;
        errdefer _ = c.pthread_cond_destroy(&self.cond);
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    /// Reserve a retirement slot before starting a helper. A successful
    /// reservation must be consumed by handReserved or releaseReservation.
    /// Shutdown waits for outstanding reservations, so owners must release
    /// or hand them over before joining the reaper.
    pub fn reserve(self: *Reaper) !void {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        if (self.stopping) return error.ReaperStopping;
        try self.queue.ensureUnusedCapacity(a, self.reserved + 1);
        self.reserved += 1;
    }

    /// Release a slot when helper initialization fails.
    pub fn releaseReservation(self: *Reaper) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        std.debug.assert(self.reserved > 0);
        self.reserved -= 1;
        _ = c.pthread_cond_signal(&self.cond);
    }

    /// Consume a previously reserved slot without allocating or joining.
    /// Accepted even during shutdown: the reaper waits for reservations.
    pub fn handReserved(self: *Reaper, item: Item) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        std.debug.assert(self.reserved > 0);
        self.reserved -= 1;
        self.queue.appendAssumeCapacity(item);
        _ = c.pthread_cond_signal(&self.cond);
    }

    /// Takes `item` and returns at once; the reaper thread finishes it. The
    /// lock is never held across a finish, so this never waits on a join.
    /// Out of memory, the item is finished here instead, as before the reaper.
    pub fn hand(self: *Reaper, item: Item) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        const queued = queued: {
            if (self.stopping) break :queued false;
            self.queue.ensureUnusedCapacity(a, self.reserved + 1) catch break :queued false;
            self.queue.appendAssumeCapacity(item);
            break :queued true;
        };
        if (queued) _ = c.pthread_cond_signal(&self.cond);
        _ = c.pthread_mutex_unlock(&self.mutex);
        if (!queued) item.finish(item.context);
    }

    /// How many items have been finished; for tests.
    pub fn finishedCount(self: *Reaper) usize {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        return self.finished;
    }

    /// Finishes everything handed over, then joins the reaper thread. Blocks
    /// for as long as the slowest helper takes to stop.
    pub fn deinit(self: *Reaper) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        self.stopping = true;
        _ = c.pthread_cond_signal(&self.cond);
        _ = c.pthread_mutex_unlock(&self.mutex);
        if (self.thread) |thread| thread.join();
        self.queue.deinit(a);
        _ = c.pthread_cond_destroy(&self.cond);
        _ = c.pthread_mutex_destroy(&self.mutex);
        self.* = undefined;
    }

    fn run(self: *Reaper) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        while (true) {
            if (self.queue.items.len > 0) {
                const item = self.queue.orderedRemove(0);
                _ = c.pthread_mutex_unlock(&self.mutex);
                item.finish(item.context);
                _ = c.pthread_mutex_lock(&self.mutex);
                self.finished += 1;
                continue;
            }
            if (self.stopping and self.reserved == 0) break;
            _ = c.pthread_cond_wait(&self.cond, &self.mutex);
        }
        _ = c.pthread_mutex_unlock(&self.mutex);
    }
};

/// Tells `helper` to stop (`requestStop`, which never waits) and has `finish`
/// join and free it on `reaper`, or here when there is no reaper (tests that
/// build an App on its own).
pub fn retire(reaper: ?*Reaper, helper: anytype, comptime finish: fn (@TypeOf(helper)) void) void {
    helper.requestStop();
    const owner = reaper orelse return finish(helper);
    owner.hand(Item.of(helper, finish));
}

test "reserved retirement survives ordinary handoffs and releases" {
    var reaper: Reaper = undefined;
    try reaper.start();
    var count: usize = 0;
    const finish = struct {
        fn call(value: *usize) void {
            value.* += 1;
        }
    }.call;
    try reaper.reserve();
    try reaper.reserve();
    reaper.releaseReservation();
    reaper.hand(Item.of(&count, finish));
    reaper.handReserved(Item.of(&count, finish));
    reaper.deinit();
    try std.testing.expectEqual(@as(usize, 2), count);
}

test "reserved retirement remains accepted after stop begins" {
    var reaper: Reaper = undefined;
    try reaper.start();
    var count: usize = 0;
    try reaper.reserve();
    _ = c.pthread_mutex_lock(&reaper.mutex);
    reaper.stopping = true;
    _ = c.pthread_cond_signal(&reaper.cond);
    _ = c.pthread_mutex_unlock(&reaper.mutex);
    const rejected = reaper.reserve();
    reaper.handReserved(Item.of(&count, struct {
        fn call(value: *usize) void {
            value.* += 1;
        }
    }.call));
    reaper.deinit();
    try std.testing.expectError(error.ReaperStopping, rejected);
    try std.testing.expectEqual(@as(usize, 1), count);
}
