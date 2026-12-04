//! One thumbnail service per Files process. The UI thread owns viewports and
//! rasters. Two low-priority workers decode a shared queue and signal an eventfd.

const std = @import("std");
const platform = @import("platform");
const c = @import("c.zig").api;
const decode = @import("thumb_decode.zig");

const a = std.heap.c_allocator;
// Each raster is mapped separately so dropping the last view returns its
// pixel pages to the OS, even when the worker's libc heap stays around.
const raster_allocator = std.heap.page_allocator;
const max_bytes: usize = 12 << 20;
const max_results = 16;
const worker_count = 2;
const worker_nice = 5;

pub const RasterSize = enum {
    compact,
    normal,

    fn edge(self: RasterSize) i32 {
        return if (self == .compact) 64 else decode.box;
    }

    fn reservedBytes(self: RasterSize) usize {
        return @intCast(self.edge() * self.edge() * @sizeOf(u32));
    }
};

pub const File = struct {
    path: []const u8,
    mtime: i64,
    bytes: i64,
    is_symlink: bool = false,

    pub fn hash(self: File) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(self.path);
        hasher.update(std.mem.asBytes(&self.mtime));
        hasher.update(std.mem.asBytes(&self.bytes));
        hasher.update(&.{@intFromBool(self.is_symlink)});
        return hasher.final();
    }

    fn eql(self: File, other: File) bool {
        return self.mtime == other.mtime and self.bytes == other.bytes and
            self.is_symlink == other.is_symlink and std.mem.eql(u8, self.path, other.path);
    }
};

const FileContext = struct {
    pub fn hash(_: FileContext, file: File) u32 {
        return @truncate(file.hash());
    }

    pub fn eql(_: FileContext, file: File, other: File, _: usize) bool {
        return file.eql(other);
    }
};

pub const Thumb = decode.Raster;

/// Each window owns its request snapshot. The visible files precede prefetch.
pub const Viewport = struct {
    arena: std.heap.ArenaAllocator = .init(a),
    files: []const File = &.{},
    visible: usize = 0,
    size: RasterSize = .compact,
};

/// Lazy so windows that never show images start no thumbnail threads.
pub const Shared = struct {
    enabled: bool,
    service: ?*Service = null,

    pub fn getOrStart(self: *Shared, environ: std.process.Environ, io: std.Io) ?*Service {
        if (!self.enabled) return null;
        if (self.service) |service| return service;
        const cache_dir = decode.cacheDir(a, environ);
        defer if (cache_dir) |dir| a.free(dir);
        self.service = Service.start(cache_dir, worker_count, io) catch {
            self.enabled = false;
            return null;
        };
        return self.service;
    }
};

const Job = struct {
    file: File,
    size: RasterSize,

    fn eql(self: Job, other: Job) bool {
        return self.size == other.size and self.file.eql(other.file);
    }

    fn deinit(self: Job) void {
        a.free(terminatedPath(self.file.path));
    }
};

/// Queue and cache keys were allocated with a trailing zero for the decoder.
fn terminatedPath(path: []const u8) [:0]const u8 {
    const pointer: [*:0]const u8 = @ptrCast(path.ptr);
    return pointer[0..path.len :0];
}

const Entry = struct {
    size: RasterSize,
    thumb: ?Thumb,

    fn deinit(self: Entry) void {
        if (self.thumb) |thumb| raster_allocator.free(thumb.pixels);
    }
};

const Result = struct {
    job: Job,
    entry: Entry,

    fn deinit(self: Result) void {
        self.job.deinit();
        self.entry.deinit();
    }
};

const Demand = struct {
    size: RasterSize,
    visible: bool,
    admitted: bool = false,
};

pub const Service = struct {
    ctx: decode.Context,

    // UI thread only. Demands borrow paths from the viewports, entries own them.
    views: std.ArrayList(*Viewport) = .empty,
    demands: std.ArrayHashMapUnmanaged(File, Demand, FileContext, true) = .empty,
    entries: std.ArrayHashMapUnmanaged(File, Entry, FileContext, true) = .empty,
    views_changed: bool = false,
    changes: std.ArrayList(u64) = .empty,

    // Shared, under the mutex. Jobs own their paths independently of the UI.
    mutex: c.pthread_mutex_t = undefined,
    cond: c.pthread_cond_t = undefined,
    stopping: bool = false,
    queue: std.ArrayList(Job) = .empty,
    active: [worker_count]?Job = @splat(null),
    results: std.ArrayList(Result) = .empty,
    wake_fd: c_int,
    threads: [worker_count]?std.Thread = @splat(null),

    pub fn start(cache_dir_in: ?[]const u8, workers: usize, io: std.Io) !*Service {
        const self = try a.create(Service);
        errdefer a.destroy(self);
        const cache_dir = if (cache_dir_in) |dir| try a.dupe(u8, dir) else null;
        errdefer if (cache_dir) |dir| a.free(dir);
        const fd = c.eventfd(0, c.EFD_CLOEXEC | c.EFD_NONBLOCK);
        if (fd < 0) return error.EventFdFailed;
        errdefer _ = c.close(fd);
        self.* = .{ .ctx = .{ .cache_dir = cache_dir, .io = io }, .wake_fd = fd };
        if (c.pthread_mutex_init(&self.mutex, null) != 0) return error.MutexInitFailed;
        errdefer _ = c.pthread_mutex_destroy(&self.mutex);
        if (c.pthread_cond_init(&self.cond, null) != 0) return error.CondInitFailed;
        errdefer _ = c.pthread_cond_destroy(&self.cond);
        errdefer self.stopWorkers();
        for (0..workers) |i| self.threads[i] = try std.Thread.spawn(.{}, workerLoop, .{ self, i });
        return self;
    }

    pub fn requestStop(self: *Service) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        self.stopping = true;
        _ = c.pthread_cond_broadcast(&self.cond);
        _ = c.pthread_mutex_unlock(&self.mutex);
    }

    fn stopWorkers(self: *Service) void {
        self.requestStop();
        for (&self.threads) |*thread| {
            if (thread.*) |thread_value| thread_value.join();
            thread.* = null;
        }
    }

    /// Called after every window has detached. Joins in-progress decodes.
    pub fn deinit(self: *Service) void {
        self.stopWorkers();
        std.debug.assert(self.views.items.len == 0);
        self.views.deinit(a);
        self.demands.deinit(a);
        self.changes.deinit(a);
        for (self.queue.items) |job| job.deinit();
        self.queue.deinit(a);
        for (self.results.items) |result| result.deinit();
        self.results.deinit(a);
        for (self.entries.keys(), self.entries.values()) |file, entry| {
            a.free(terminatedPath(file.path));
            entry.deinit();
        }
        self.entries.deinit(a);
        _ = c.close(self.wake_fd);
        _ = c.pthread_cond_destroy(&self.cond);
        _ = c.pthread_mutex_destroy(&self.mutex);
        if (self.ctx.cache_dir) |dir| a.free(dir);
        a.destroy(self);
    }

    pub fn wakeFd(self: *const Service) c_int {
        return self.wake_fd;
    }

    pub fn lookup(self: *const Service, file: File) ?Thumb {
        const entry = self.entries.get(file) orelse return null;
        return entry.thumb;
    }

    pub fn request(self: *Service, view: *Viewport, files: []const File, visible: usize, size: RasterSize) !void {
        if (files.len == 0) {
            self.removeView(view);
            return;
        }
        var arena: std.heap.ArenaAllocator = .init(a);
        errdefer arena.deinit();
        const allocator = arena.allocator();
        const snapshot = try allocator.dupe(File, files);
        for (snapshot) |*file| file.path = try allocator.dupe(u8, file.path);
        if (view.files.len == 0) try self.views.append(a, view);
        self.demands.clearRetainingCapacity();
        self.views_changed = true;
        view.arena.deinit();
        view.* = .{ .arena = arena, .files = snapshot, .visible = visible, .size = size };
    }

    pub fn removeView(self: *Service, view: *Viewport) void {
        const index = std.mem.indexOfScalar(*Viewport, self.views.items, view) orelse return;
        _ = self.views.orderedRemove(index);
        self.demands.clearRetainingCapacity();
        self.views_changed = true;
        view.arena.deinit();
        view.* = .{};
    }

    /// Visit visible rows across all windows before any prefetch. Round robin
    /// within each priority gives later windows room when many are open.
    fn collectDemands(self: *Service, visible: bool) void {
        var index: usize = 0;
        while (true) : (index += 1) {
            var more = false;
            for (self.views.items) |view| {
                const files = if (visible) view.files[0..view.visible] else view.files[view.visible..];
                if (index >= files.len) continue;
                more = true;
                const wanted = self.demands.getOrPut(a, files[index]) catch continue;
                if (!wanted.found_existing) {
                    wanted.value_ptr.* = .{ .size = view.size, .visible = visible };
                } else if (wanted.value_ptr.visible == visible and view.size == .normal) {
                    wanted.value_ptr.size = .normal;
                }
            }
            if (!more) break;
        }
    }

    /// Apply all window changes together before painting. Reserve a full square
    /// for each admitted file, so completed work can never evict visible work
    /// or overshoot the budget. Drop rasters as soon as no view needs them.
    pub fn refresh(self: *Service) []const u64 {
        if (!self.views_changed) return &.{};
        self.views_changed = false;
        self.changes.clearRetainingCapacity();
        self.collectDemands(true);
        self.collectDemands(false);
        var bytes_left = max_bytes;
        for (self.demands.values()) |*want| {
            const bytes = want.size.reservedBytes();
            if (bytes > bytes_left) continue;
            want.admitted = true;
            bytes_left -= bytes;
        }
        var index = self.entries.count();
        while (index > 0) {
            index -= 1;
            const file = self.entries.keys()[index];
            const entry = self.entries.values()[index];
            if (self.demands.get(file)) |want| {
                // Keep compact pixels available while a sharper version loads.
                if (want.admitted and entry.size.edge() <= want.size.edge()) continue;
            }
            if (entry.thumb != null) self.noteChange(file);
            self.entries.swapRemoveAt(index);
            a.free(terminatedPath(file.path));
            entry.deinit();
        }
        self.rebuildQueue();
        return self.changes.items;
    }

    fn rebuildQueue(self: *Service) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        for (self.queue.items) |job| job.deinit();
        self.queue.clearRetainingCapacity();
        // Reverse insertion order makes the highest priority job cheap to pop.
        var index = self.demands.count();
        while (index > 0) {
            index -= 1;
            const want = self.demands.values()[index];
            if (!want.admitted) continue;
            var job: Job = .{ .file = self.demands.keys()[index], .size = want.size };
            if (self.entries.get(job.file)) |entry| if (entry.size == job.size) continue;
            if (self.inFlight(job)) continue;
            job.file.path = a.dupeSentinel(u8, job.file.path, 0) catch continue;
            self.queue.append(a, job) catch job.deinit();
        }
        if (self.queue.items.len > 0) _ = c.pthread_cond_broadcast(&self.cond);
    }

    fn inFlight(self: *const Service, job: Job) bool {
        for (self.active) |active| if (active != null and active.?.eql(job)) return true;
        for (self.results.items) |result| if (result.job.eql(job)) return true;
        return false;
    }

    /// Take one batch for the whole process. Every interested window can use
    /// the same change list for its own icon damage.
    pub fn drain(self: *Service) []const u64 {
        _ = c.pthread_mutex_lock(&self.mutex);
        var count: u64 = undefined;
        _ = c.read(self.wake_fd, &count, @sizeOf(u64));
        var finished = self.results;
        self.results = .empty;
        _ = c.pthread_cond_broadcast(&self.cond);
        _ = c.pthread_mutex_unlock(&self.mutex);

        self.changes.clearRetainingCapacity();
        defer finished.deinit(a);
        for (finished.items) |result| self.store(result);
        return self.changes.items;
    }

    fn store(self: *Service, result: Result) void {
        const file = result.job.file;
        const want = self.demands.get(file) orelse return result.deinit();
        if (!want.admitted or result.job.size != want.size) return result.deinit();
        const slot = self.entries.getOrPut(a, file) catch return result.deinit();
        if (slot.found_existing) {
            if (slot.value_ptr.thumb != null and result.entry.thumb == null) self.noteChange(file);
            slot.value_ptr.deinit();
        }
        if (result.entry.thumb != null) self.noteChange(file);
        if (slot.found_existing) result.job.deinit();
        slot.value_ptr.* = result.entry;
    }

    fn noteChange(self: *Service, file: File) void {
        self.changes.append(a, file.hash()) catch {};
    }

    fn workerLoop(self: *Service, index: usize) void {
        platform.process.lowerThreadPriority(worker_nice);
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        while (!self.stopping) {
            if (self.queue.items.len == 0 or self.results.items.len >= max_results) {
                _ = c.pthread_cond_wait(&self.cond, &self.mutex);
                continue;
            }
            const job = self.queue.pop().?;
            self.active[index] = job;
            _ = c.pthread_mutex_unlock(&self.mutex);
            self.decodeJob(index, job);
            _ = c.pthread_mutex_lock(&self.mutex);
        }
    }

    fn decodeJob(self: *Service, index: usize, job: Job) void {
        const file = job.file;
        const path = terminatedPath(file.path);
        const outcome = decode.generate(self.ctx, path, file.mtime, file.bytes, file.is_symlink, job.size.edge());
        const decoded = if (outcome == .ok) outcome.ok else null;
        defer if (decoded) |image| image.deinit();
        const thumb = if (decoded) |image| image.raster(raster_allocator, job.size.edge()) catch null else null;
        const write_path = if (decoded != null and decoded.?.cacheable and self.ctx.cache_dir != null)
            a.dupe(u8, path) catch null
        else
            null;
        defer if (write_path) |owned| a.free(owned);

        _ = c.pthread_mutex_lock(&self.mutex);
        self.active[index] = null;
        const stopping = self.stopping;
        const result: Result = .{ .job = job, .entry = .{ .size = job.size, .thumb = thumb } };
        if (stopping or outcome == .stale) {
            result.deinit();
        } else if (self.results.append(a, result)) {
            const one: u64 = 1;
            _ = c.write(self.wake_fd, &one, @sizeOf(u64));
        } else |_| {
            result.deinit();
        }
        _ = c.pthread_mutex_unlock(&self.mutex);

        if (!stopping) if (write_path) |owned| decode.writeShared(self.ctx, owned, decoded.?);
    }
};

test {
    _ = @import("thumbs_tests.zig");
}
