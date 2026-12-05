const std = @import("std");
const platform = @import("platform");
const c = @import("c_gfx");
const Allocator = std.mem.Allocator;
const dirwalk = platform.dirwalk;

pub const queue_capacity: usize = 256;
pub const buffer_size: usize = 65536;

pub const InodeKey = struct {
    dev: u64,
    ino: u64,
};

/// What a walk adds up.
///
/// `bytes` is a folder's size as Files shows it: the apparent size (`st_size`)
/// of every name below it. A hard link is counted at each of its names, like a
/// reflinked copy, so a folder's size is its own files plus its subfolders'
/// sizes, and it is the data a copy of the folder would write.
///
/// `allocated` (only with `Options.allocated`) is what the folder takes on
/// disk: allocated blocks, each inode once, folders included, like `du -s`.
/// It still counts reflinked extents once per file, and on Btrfs it does not
/// reflect compression.
pub const Options = struct {
    allocated: bool = false,
};

pub const Job = struct {
    allocator: Allocator,
    track_allocated: bool = false,
    ref_count: std.atomic.Value(usize) = .init(1),
    pending: std.atomic.Value(usize) = .init(0),
    bytes: std.atomic.Value(i64) = .init(0),
    allocated: std.atomic.Value(i64) = .init(0),
    files: std.atomic.Value(usize) = .init(0),
    dirs: std.atomic.Value(usize) = .init(0),
    cancelled: std.atomic.Value(bool) = .init(false),
    partial: std.atomic.Value(bool) = .init(false),
    hardlink_mutex: c.pthread_mutex_t = undefined,
    seen_hardlinks: std.AutoHashMap(InodeKey, void),

    pub fn create(allocator: Allocator, options: Options) !*Job {
        const self = try allocator.create(Job);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .track_allocated = options.allocated,
            .ref_count = .init(1),
            .pending = .init(0),
            .seen_hardlinks = std.AutoHashMap(InodeKey, void).init(allocator),
        };
        if (c.pthread_mutex_init(&self.hardlink_mutex, null) != 0) return error.MutexInitFailed;
        return self;
    }

    pub fn ref(self: *Job) void {
        _ = self.ref_count.fetchAdd(1, .monotonic);
    }

    pub fn unref(self: *Job) void {
        if (self.ref_count.fetchSub(1, .release) == 1) {
            _ = self.ref_count.load(.acquire);
            _ = c.pthread_mutex_destroy(&self.hardlink_mutex);
            self.seen_hardlinks.deinit();
            self.allocator.destroy(self);
        }
    }

    pub fn cancel(self: *Job) void {
        self.cancelled.store(true, .release);
    }

    pub fn isDone(self: *const Job) bool {
        return self.pending.load(.acquire) == 0;
    }
};

pub const QueueEntry = struct {
    job: *Job,
    dir_fd: c_int = -1,
    dev: u64 = 0,
    roots: ?[][:0]u8 = null,

    fn release(self: QueueEntry) void {
        if (self.dir_fd >= 0) _ = c.close(self.dir_fd);
        if (self.roots) |paths| {
            for (paths) |path| self.job.allocator.free(path);
            self.job.allocator.free(paths);
        }
    }
};

const WorkerContext = struct {
    allocator: Allocator,
    buffers: [64]?[]align(dirwalk.buffer_align) u8 = @splat(null),

    pub fn init(allocator: Allocator) WorkerContext {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *WorkerContext) void {
        for (&self.buffers) |*buffer| {
            if (buffer.*) |slice| {
                self.allocator.free(slice);
                buffer.* = null;
            }
        }
    }

    pub fn getBuffer(self: *WorkerContext, depth: usize) ![]align(dirwalk.buffer_align) u8 {
        if (depth < self.buffers.len) {
            if (self.buffers[depth]) |slice| {
                return slice;
            }
            const slice = try self.allocator.alignedAlloc(u8, .fromByteUnits(dirwalk.buffer_align), buffer_size);
            self.buffers[depth] = slice;
            return slice;
        }
        return self.allocator.alignedAlloc(u8, .fromByteUnits(dirwalk.buffer_align), buffer_size);
    }

    pub fn releaseBuffer(self: *WorkerContext, depth: usize, buf: []align(dirwalk.buffer_align) u8) void {
        if (depth >= self.buffers.len) {
            self.allocator.free(buf);
        }
    }
};

pub const Pool = struct {
    allocator: Allocator,
    threads: []std.Thread,
    mutex: c.pthread_mutex_t = undefined,
    cond: c.pthread_cond_t = undefined,
    cond_push: c.pthread_cond_t = undefined,
    stop: std.atomic.Value(bool) = .init(false),
    done_fd: c_int = -1,

    queue: [queue_capacity]QueueEntry = undefined,
    queue_head: usize = 0,
    queue_tail: usize = 0,
    queue_count: usize = 0,
    // Lifecycle qualification only: hold dequeued work until retirement.
    test_hold_worker: bool = false,
    // Models a worker blocked in an uninterruptible filesystem operation.
    // Unlike test_hold_worker, stop does not release this barrier.
    test_hold_worker_until_release: bool = false,
    test_release_worker: bool = false,
    test_worker_held: bool = false,

    pub fn init(allocator: Allocator) !*Pool {
        const self = try allocator.create(Pool);
        errdefer allocator.destroy(self);

        const done_fd = c.eventfd(0, c.EFD_CLOEXEC | c.EFD_NONBLOCK);
        if (done_fd < 0) return error.EventFdFailed;
        errdefer _ = c.close(done_fd);

        self.* = .{
            .allocator = allocator,
            .threads = &.{},
            .done_fd = done_fd,
        };

        if (c.pthread_mutex_init(&self.mutex, null) != 0) return error.MutexInitFailed;
        errdefer _ = c.pthread_mutex_destroy(&self.mutex);
        if (c.pthread_cond_init(&self.cond, null) != 0) return error.CondInitFailed;
        errdefer _ = c.pthread_cond_destroy(&self.cond);
        if (c.pthread_cond_init(&self.cond_push, null) != 0) return error.CondInitFailed;
        errdefer _ = c.pthread_cond_destroy(&self.cond_push);

        const nproc_raw = c.sysconf(c._SC_NPROCESSORS_ONLN);
        const nproc: usize = if (nproc_raw > 0) @intCast(nproc_raw) else 1;
        const thread_count: usize = @min(@max(1, 2 * nproc), 16);

        var spawned: std.ArrayList(std.Thread) = .empty;
        errdefer {
            self.stop.store(true, .release);
            _ = c.pthread_mutex_lock(&self.mutex);
            _ = c.pthread_cond_broadcast(&self.cond);
            _ = c.pthread_mutex_unlock(&self.mutex);
            for (spawned.items) |thread| thread.join();
            spawned.deinit(allocator);
        }

        for (0..thread_count) |_| {
            const thread = try std.Thread.spawn(.{}, workerLoop, .{ self, allocator });
            try spawned.append(allocator, thread);
        }

        self.threads = try spawned.toOwnedSlice(allocator);
        return self;
    }

    /// Arm before submitting work. Retirement releases this cooperative barrier.
    pub fn holdWorkerForLifecycleTest(self: *Pool) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        self.test_hold_worker = true;
    }

    /// Arm before submitting work. Stop requests deliberately do not release
    /// this barrier; the test must release it explicitly after proving that
    /// retirement was handed off without blocking its caller.
    pub fn holdWorkerUntilTestRelease(self: *Pool) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        self.test_hold_worker_until_release = true;
    }

    pub fn releaseHeldWorkerForTest(self: *Pool) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        self.test_release_worker = true;
        _ = c.pthread_cond_broadcast(&self.cond);
        _ = c.pthread_mutex_unlock(&self.mutex);
    }

    pub fn testWorkerIsHeld(self: *Pool) bool {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        return self.test_worker_held;
    }

    /// Asks the workers to stop and returns at once (`reaper.retire`).
    pub fn requestStop(self: *Pool) void {
        self.stop.store(true, .release);
        _ = c.pthread_mutex_lock(&self.mutex);
        _ = c.pthread_cond_broadcast(&self.cond);
        _ = c.pthread_cond_broadcast(&self.cond_push);
        _ = c.pthread_mutex_unlock(&self.mutex);
    }

    pub fn deinit(self: *Pool) void {
        self.requestStop();
        for (self.threads) |thread| thread.join();
        self.allocator.free(self.threads);

        while (self.queue_count > 0) {
            const entry = self.queue[self.queue_head];
            self.queue_head = (self.queue_head + 1) % queue_capacity;
            self.queue_count -= 1;
            entry.release();
            entry.job.unref();
        }

        _ = c.close(self.done_fd);
        _ = c.pthread_cond_destroy(&self.cond_push);
        _ = c.pthread_cond_destroy(&self.cond);
        _ = c.pthread_mutex_destroy(&self.mutex);
        self.allocator.destroy(self);
    }

    pub fn notifyDone(self: *Pool, job: *Job) void {
        _ = job;
        const val: u64 = 1;
        _ = c.write(self.done_fd, &val, @sizeOf(u64));
    }

    pub fn drainDone(self: *Pool) void {
        var val: u64 = undefined;
        _ = c.read(self.done_fd, &val, @sizeOf(u64));
    }

    fn tryPush(self: *Pool, entry: QueueEntry) bool {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);

        if (self.stop.load(.acquire) or self.queue_count >= queue_capacity) {
            return false;
        }
        self.queue[self.queue_tail] = entry;
        self.queue_tail = (self.queue_tail + 1) % queue_capacity;
        self.queue_count += 1;
        _ = c.pthread_cond_signal(&self.cond);
        return true;
    }

    pub fn startJob(self: *Pool, path: []const u8) !*Job {
        return self.startJobWith(path, .{});
    }

    /// Queue all selected entries together so allocated blocks can be counted
    /// once even when hard links occur under different roots.
    pub fn startSelection(self: *Pool, paths: []const []const u8) !*Job {
        const roots = try self.allocator.alloc([:0]u8, paths.len);
        var copied: usize = 0;
        errdefer {
            for (roots[0..copied]) |path| self.allocator.free(path);
            self.allocator.free(roots);
        }
        for (paths, roots) |path, *root| {
            root.* = try self.allocator.dupeSentinel(u8, path, 0);
            copied += 1;
        }

        const job = try Job.create(self.allocator, .{ .allocated = true });
        errdefer job.unref();
        job.pending.store(1, .release);
        job.ref();
        errdefer job.unref();
        if (!self.tryPush(.{ .job = job, .roots = roots })) return error.QueueFull;
        return job;
    }

    pub fn startJobWith(self: *Pool, path: []const u8, options: Options) !*Job {
        var path_buf: [4096]u8 = undefined;
        const path_z = try std.fmt.bufPrintSentinel(&path_buf, "{s}", .{path}, 0);

        const root_fd = c.open(path_z, c.O_RDONLY | c.O_DIRECTORY | c.O_NOFOLLOW | c.O_CLOEXEC);
        if (root_fd < 0) {
            const err = std.c._errno().*;
            if (err == c.EACCES) {
                const job = try Job.create(self.allocator, options);
                job.partial.store(true, .release);
                job.pending.store(0, .release);
                self.notifyDone(job);
                return job;
            }
            return switch (err) {
                c.ENOENT => error.FileNotFound,
                c.ENOTDIR => error.NotDirectory,
                else => error.OpenFailed,
            };
        }
        errdefer _ = c.close(root_fd);

        const root = dirwalk.statFd(root_fd) orelse return error.StatFailed;
        if (root.kind != .directory) return error.NotDirectory;

        const job = try Job.create(self.allocator, options);
        errdefer job.unref();
        if (options.allocated) job.allocated.store(blockBytes(root.blocks), .monotonic);

        job.pending.store(1, .release);
        job.ref();

        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);

        while (self.queue_count >= queue_capacity and !self.stop.load(.acquire)) {
            _ = c.pthread_cond_wait(&self.cond_push, &self.mutex);
        }
        if (self.stop.load(.acquire)) {
            job.unref();
            return error.PoolStopped;
        }

        self.queue[self.queue_tail] = .{ .job = job, .dir_fd = root_fd, .dev = root.dev };
        self.queue_tail = (self.queue_tail + 1) % queue_capacity;
        self.queue_count += 1;
        _ = c.pthread_cond_signal(&self.cond);

        return job;
    }
};

fn workerLoop(self: *Pool, allocator: Allocator) void {
    var ctx = WorkerContext.init(allocator);
    defer ctx.deinit();

    while (true) {
        var entry: QueueEntry = undefined;
        {
            _ = c.pthread_mutex_lock(&self.mutex);
            while (self.queue_count == 0 and !self.stop.load(.acquire)) {
                _ = c.pthread_cond_wait(&self.cond, &self.mutex);
            }
            if (self.stop.load(.acquire) and self.queue_count == 0) {
                _ = c.pthread_mutex_unlock(&self.mutex);
                return;
            }
            entry = self.queue[self.queue_head];
            self.queue_head = (self.queue_head + 1) % queue_capacity;
            self.queue_count -= 1;
            _ = c.pthread_cond_signal(&self.cond_push);
            _ = c.pthread_mutex_unlock(&self.mutex);
        }

        defer {
            entry.release();
            if (entry.job.pending.fetchSub(1, .acq_rel) == 1) {
                self.notifyDone(entry.job);
            }
            entry.job.unref();
        }

        {
            _ = c.pthread_mutex_lock(&self.mutex);
            defer _ = c.pthread_mutex_unlock(&self.mutex);
            if (self.test_hold_worker or self.test_hold_worker_until_release) {
                if (self.test_hold_worker) {
                    std.log.info("properties lifecycle: scanner worker held", .{});
                }
                self.test_worker_held = true;
                _ = c.pthread_cond_broadcast(&self.cond);
                if (self.test_hold_worker_until_release) {
                    while (!self.test_release_worker) {
                        _ = c.pthread_cond_wait(&self.cond, &self.mutex);
                    }
                } else {
                    while (!self.stop.load(.acquire)) {
                        _ = c.pthread_cond_wait(&self.cond, &self.mutex);
                    }
                }
                if (entry.job.cancelled.load(.acquire) and self.test_hold_worker) {
                    std.log.info("properties lifecycle: held scanner cancelled", .{});
                }
            }
        }

        if (entry.job.cancelled.load(.acquire)) {
            continue;
        }

        if (entry.roots) |roots| {
            walkSelection(self, &ctx, entry.job, roots);
        } else {
            walkDirectory(self, &ctx, entry.job, entry.dev, entry.dir_fd, 0);
        }
    }
}

fn walkSelection(pool: *Pool, ctx: *WorkerContext, job: *Job, roots: []const [:0]u8) void {
    for (roots) |path| {
        if (job.cancelled.load(.acquire)) return;
        const entry = dirwalk.statAt(c.AT_FDCWD, path) orelse {
            job.partial.store(true, .release);
            continue;
        };
        if (entry.kind != .directory) {
            _ = job.bytes.fetchAdd(@intCast(entry.size), .monotonic);
            if (entry.kind == .regular) _ = job.files.fetchAdd(1, .monotonic);
            if (firstSighting(job, entry)) _ = job.allocated.fetchAdd(blockBytes(entry.blocks), .monotonic);
            continue;
        }
        const fd = c.open(path, c.O_RDONLY | c.O_DIRECTORY | c.O_NOFOLLOW | c.O_CLOEXEC);
        if (fd < 0) {
            job.partial.store(true, .release);
            continue;
        }
        const root = dirwalk.statFd(fd) orelse {
            _ = c.close(fd);
            job.partial.store(true, .release);
            continue;
        };
        if (root.dev != entry.dev or root.ino != entry.ino) {
            _ = c.close(fd);
            job.partial.store(true, .release);
            continue;
        }
        _ = job.allocated.fetchAdd(blockBytes(root.blocks), .monotonic);
        _ = job.pending.fetchAdd(1, .monotonic);
        job.ref();
        if (!pool.tryPush(.{ .job = job, .dir_fd = fd, .dev = root.dev })) {
            walkDirectory(pool, ctx, job, root.dev, fd, 0);
            _ = c.close(fd);
            _ = job.pending.fetchSub(1, .acq_rel);
            job.unref();
        }
    }
}

fn walkDirectory(pool: *Pool, ctx: *WorkerContext, job: *Job, dev: u64, dir_fd: c_int, depth: usize) void {
    const buf = ctx.getBuffer(depth) catch {
        job.partial.store(true, .release);
        return;
    };
    defer ctx.releaseBuffer(depth, buf);

    var reader = dirwalk.Reader.init(dir_fd, buf) catch {
        job.partial.store(true, .release);
        return;
    };
    defer reader.deinit();

    var local_bytes: i64 = 0;
    var local_allocated: i64 = 0;
    var local_files: usize = 0;
    var local_dirs: usize = 0;
    var local_count: usize = 0;

    defer {
        if (local_bytes > 0 or local_allocated > 0 or local_files > 0 or local_dirs > 0) {
            _ = job.bytes.fetchAdd(local_bytes, .monotonic);
            _ = job.allocated.fetchAdd(local_allocated, .monotonic);
            _ = job.files.fetchAdd(local_files, .monotonic);
            _ = job.dirs.fetchAdd(local_dirs, .monotonic);
        }
    }

    while (true) {
        if (job.cancelled.load(.acquire)) return;
        const name_ptr = (reader.next() catch |err| {
            if (err == error.Failed) job.partial.store(true, .release);
            return;
        }) orelse return;

        const entry = dirwalk.statAt(dir_fd, name_ptr) orelse {
            job.partial.store(true, .release);
            continue;
        };

        if (entry.kind == .directory) {
            if (entry.mount_root) continue;
            if (entry.dev != dev) continue;

            const sub_fd = c.openat(dir_fd, name_ptr, c.O_RDONLY | c.O_DIRECTORY | c.O_NOFOLLOW | c.O_CLOEXEC);
            if (sub_fd < 0) {
                job.partial.store(true, .release);
                continue;
            }
            local_dirs += 1;
            if (job.track_allocated) local_allocated += blockBytes(entry.blocks);

            _ = job.pending.fetchAdd(1, .monotonic);
            job.ref();
            if (!pool.tryPush(.{ .job = job, .dir_fd = sub_fd, .dev = dev })) {
                walkDirectory(pool, ctx, job, dev, sub_fd, depth + 1);
                _ = c.close(sub_fd);
                if (job.pending.fetchSub(1, .acq_rel) == 1) {
                    pool.notifyDone(job);
                }
                job.unref();
            }
        } else {
            if (entry.kind == .regular) {
                local_bytes += @intCast(entry.size);
                local_files += 1;
            }
            if (job.track_allocated and firstSighting(job, entry)) local_allocated += blockBytes(entry.blocks);
        }

        local_count += 1;
        if (local_count >= 4096) {
            _ = job.bytes.fetchAdd(local_bytes, .monotonic);
            _ = job.allocated.fetchAdd(local_allocated, .monotonic);
            _ = job.files.fetchAdd(local_files, .monotonic);
            _ = job.dirs.fetchAdd(local_dirs, .monotonic);
            local_bytes = 0;
            local_allocated = 0;
            local_files = 0;
            local_dirs = 0;
            local_count = 0;
            if (job.cancelled.load(.acquire)) return;
        }
    }
}

fn blockBytes(blocks: u64) i64 {
    return @intCast(@min(blocks, std.math.maxInt(i64) / 512) * 512);
}

/// Whether the walk meets this inode for the first time; a file with several
/// names takes its blocks once. Without memory to remember it, the job is
/// marked partial and the file is not counted again.
fn firstSighting(job: *Job, entry: dirwalk.Entry) bool {
    if (entry.nlink <= 1) return true;
    const key = InodeKey{ .dev = entry.dev, .ino = entry.ino };
    _ = c.pthread_mutex_lock(&job.hardlink_mutex);
    defer _ = c.pthread_mutex_unlock(&job.hardlink_mutex);
    const gop = job.seen_hardlinks.getOrPut(key) catch {
        job.partial.store(true, .release);
        return false;
    };
    return !gop.found_existing;
}
