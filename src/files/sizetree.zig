//! Folder sizes for every Files window: one service per process that keeps a
//! tree of the folders it has measured and adds sizes up from it
//! (docs: project plan "folder-size-cache", stage 2).
//!
//! Each node is one directory, keyed by device and inode. A node knows the
//! apparent size of the files directly in it (`own`) and holds, for its whole
//! subtree, the total size, how many directories are still waiting to be
//! read (`pending`) and how many could not be read fully (`unreadable`).
//! Totals are only ever changed by one thread holding the lock, so a parent's
//! total is always its own files plus its children's totals. Work is one
//! directory at a time, so a huge folder cannot hold up the others, and a
//! folder measured as part of its parent is never walked twice.
//!
//! Windows ask by path from the UI thread and never wait: `request` queues
//! work, `lookup` reads what is known. Workers resolve a path to its node
//! (opening it, which may block on a slow disk) and read directories.
//!
//! A process-wide notification listener wakes workers on directory changes.
//! Explicit revalidation also refreshes old measurements, keeping the last
//! total (shown as approximate) while the walk runs.
//! A first scan publishes an evolving subtotal, not a complete measurement.
//! Revalidation retains the previous total until individual directory reads
//! replace their cached contributions, so that total can also change during
//! the walk. A completed result describes the last successful scan, not
//! necessarily the filesystem's current contents.
const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform");
const c = @import("c_gfx");
const Allocator = std.mem.Allocator;
const worker = @import("sizetree_worker.zig");
const schedule = @import("sizetree_schedule.zig");
const reconcile = @import("sizetree_reconcile.zig");
const demand = @import("sizetree_demand.zig");
const resolution = @import("sizetree_resolution.zig");
const eviction = @import("sizetree_eviction.zig");
const path_cache = @import("sizetree_path_cache.zig");
const reclaim = @import("sizetree_reclaim.zig");

pub const revalidate_after_ms: i64 = 120_000;

/// How urgently a folder is wanted. Lower runs first.
pub const Level = enum(u2) {
    /// On screen now.
    visible = 0,
    /// Wanted, but nobody is looking at it.
    background = 1,
};
const level_count = 2;

pub const Status = enum {
    /// Never asked for, or the path could not be opened.
    unknown,
    /// Not measured automatically (a network or unidentified filesystem),
    /// or stopped by the user; a click measures it.
    idle,
    /// Initial scan in progress: `bytes` is an evolving subtotal.
    measuring,
    /// Revalidation in progress: `bytes` retains and updates cached totals.
    revalidating,
    /// The last total remains available while measurement is stopped.
    stale,
    /// At least one directory was unreadable: `bytes` is the known subtotal.
    partial,
    /// Last completed scan; not guaranteed current without filesystem watching.
    exact,
};

pub const Info = struct {
    bytes: i64 = 0,
    status: Status = .unknown,

    pub fn known(self: Info) bool {
        return switch (self.status) {
            .partial, .exact, .revalidating, .stale => true,
            else => false,
        };
    }
};

pub const RequestOptions = struct {
    /// Directory identity observed by the listing worker, when available.
    directory_key: ?Key = null,
    /// Measure even on a disk that is not measured automatically, and undo a
    /// `stop`. A click on the size does this.
    force: bool = false,
    /// Measure again if the last result is older than `revalidate_after_ms`.
    revalidate: bool = false,
};

pub const Key = struct {
    dev: u64,
    ino: u64,

    /// Convert libc stat identity to the representation used by dirwalk.
    pub fn fromStat(info: *const c.struct_stat) Key {
        return fromDeviceInode(@intCast(info.st_dev), @intCast(info.st_ino));
    }

    /// Convert raw libc device and inode fields already recorded by a worker.
    pub fn fromDeviceInode(raw: u64, ino: u64) Key {
        const dev = if (builtin.os.tag == .linux) blk: {
            const major = ((raw >> 8) & 0xfff) | ((raw >> 32) & 0xfffff000);
            const minor = (raw & 0xff) | ((raw >> 12) & 0xffffff00);
            break :blk (major << 32) | minor;
        } else raw;
        return .{ .dev = dev, .ino = ino };
    }
};
pub const Id = u32;
pub const no_id: Id = std.math.maxInt(Id);
const Ref = struct { id: Id, key: Key, gen: u64 };

pub const Node = struct {
    gen: u64 = 0,
    /// Content revision, independent of node lifetime and demand.
    mutation_revision: u64 = 0,
    watch: platform.watch.Watch = platform.watch.none,
    live: bool = false,
    retired_root: bool = false,
    key: Key = .{ .dev = 0, .ino = 0 },
    /// Parent of a live node, or the next free slot after deletion.
    parent: Id = no_id,
    children: std.ArrayList(Id) = .empty,
    child_index: usize = 0,
    shrink_prev: Id = no_id,
    shrink_next: Id = no_id,
    /// The base name under a parent; the full path for a root.
    name: []u8 = &.{},
    own: i64 = 0,
    total: i64 = 0,
    /// Directories in the subtree, this one included, waiting to be read.
    pending: u32 = 0,
    /// Directories in the subtree that could not be read fully.
    unreadable: u32 = 0,
    self_pending: bool = false,
    self_unreadable: bool = false,
    /// The subtree has been added up completely at least once.
    complete: bool = false,
    completed_ms: i64 = 0,
    queued: ?Level = null,
    queue_prev: Id = no_id,
    queue_next: Id = no_id,
    level: Level = .background,
    scanning: bool = false,
    /// No direct or inherited demand currently covers this node.
    paused: bool = true,
    direct_demand: [2]usize = .{ 0, 0 },
    subtree_demand: usize = 0,
    recency: u64 = 0,
    eviction_index: usize = eviction.not_indexed,
    paths: ?*PathEntry = null,
    path_missing: bool = false,
    waiting_for_parent: bool = false,
    /// Asked for again while a worker was reading it.
    rescan: bool = false,
};

pub const PathEntry = resolution.PathEntry;
pub const Resolution = resolution.Job;
pub const Owner = demand.Owner;

/// Whether a filesystem is measured without being asked: any identified
/// local block device, including rotational and USB storage, or tmpfs.
/// Null means it is not known to be an eligible local filesystem.
pub const AutoPolicy = *const fn (dev_major: u32, dev_minor: u32, mount_id: ?u64) ?bool;

pub fn defaultAutoPolicy(dev_major: u32, dev_minor: u32, mount_id: ?u64) ?bool {
    if (builtin.os.tag != .linux) return null;
    if (mount_id) |id| {
        if (platform.mounts.diskOfMount(id) != null or platform.mounts.isTmpfs(dev_major, dev_minor, id)) return true;
        return null;
    }
    const major: u64 = dev_major;
    const minor: u64 = dev_minor;
    // `stat`'s encoding of the device number (glibc `makedev`).
    const st_dev = ((major & 0xfff) << 8) | ((major & ~@as(u64, 0xfff)) << 32) | (minor & 0xff) | ((minor & ~@as(u64, 0xff)) << 12);
    if (platform.mounts.diskOf(st_dev) != null or platform.mounts.isTmpfs(dev_major, dev_minor, null)) return true;
    return null;
}

/// Tree, queue, and scan helpers exposed for the worker and tests are internal.
/// Call them with the service mutex held, or from a test with no workers.
/// The worker entry point and path resolution helpers manage their own
/// locking and must be entered with the mutex unlocked.
pub const Service = struct {
    allocator: Allocator,
    threads: []std.Thread = &.{},
    // Optional until the process-owned dispatcher is integrated.
    mutation_hub: ?*@import("mutation_hub.zig").Hub = null,
    mutation_applied_epoch: u64 = 0,
    watcher: ?platform.watch.Watcher = null,
    notifications_enabled: bool = false,
    notification_thread: ?std.Thread = null,
    /// Control descriptor interrupts the listener on shutdown or watch replacement.
    notification_wake_fd: c_int = -1,
    /// Results wake the Files process when it is otherwise idle.
    update_wake_fd: c_int = -1,
    update_pending: std.atomic.Value(bool) = .init(false),
    notification_degraded: bool = false,
    notification_reset: bool = false,
    notification_retry_ms: i64 = 0,
    watched: std.AutoHashMapUnmanaged(platform.watch.Watch, Ref) = .empty,
    mutex: c.pthread_mutex_t = undefined,
    lock_debug: bool = false,
    lock_acquired_ns: i64 = 0,
    lock_wait_ns: i64 = 0,
    lock_caller: std.builtin.SourceLocation = undefined,
    cond: c.pthread_cond_t = undefined,
    stop: bool = false,
    park_stop: std.atomic.Value(bool) = .init(false),
    policy: AutoPolicy,
    /// Results older than this are measured again on a `revalidate` request.
    revalidate_ms: i64 = revalidate_after_ms,
    live_node_budget: usize,
    path_entry_budget: usize,
    inactive_roots: std.ArrayList(Id) = .empty,
    inactive_paths: std.ArrayList(*PathEntry) = .empty,
    access_clock: u64 = 0,

    nodes: std.ArrayList(Node) = .empty,
    live_nodes: usize = 0,
    free_head: Id = no_id,
    next_node_generation: u64 = 0,
    by_key: std.AutoHashMapUnmanaged(Key, Id) = .empty,
    paths: std.StringHashMapUnmanaged(*PathEntry) = .empty,
    resolve_ready: [level_count]resolution.Queue = @splat(.{}),
    next_resolution: u64 = 0,
    /// Give scans the next turn after dispatching a resolution.
    prefer_scan: bool = false,
    queues: [level_count]schedule.Queue = .{ .{}, .{} },
    /// Known per device: measured automatically or not.
    auto: resolution.DevicePolicyCache = .{},
    reclamation: reclaim.State = .{},
    working: usize = 0,
    /// Nodes whose `queued` is set.
    queued_count: usize = 0,
    /// Active reclaim cursors retain physical slot IDs. Compaction must
    /// wait until the final cursor completes.
    reclaim_cursors: usize = 0,
    pending_removed: Id = no_id,
    pending_cursor: ?ReclaimCursor = null,
    retired_roots: usize = 0,
    /// Changes whenever a total or status may have changed.
    generation: std.atomic.Value(u64) = .init(0),

    pub const Budgets = struct {
        live_nodes: usize = eviction.default_live_node_budget,
        path_entries: usize = path_cache.default_path_budget,
    };

    pub fn create(allocator: Allocator, threads: usize, policy: AutoPolicy) !*Service {
        return createWithBudgets(allocator, threads, policy, .{});
    }

    /// Soft limit on live directory nodes. Demanded trees may exceed it.
    pub fn createWithBudget(allocator: Allocator, threads: usize, policy: AutoPolicy, live_node_budget: usize) !*Service {
        return createWithBudgets(allocator, threads, policy, .{ .live_nodes = live_node_budget });
    }

    pub fn createWithBudgets(allocator: Allocator, threads: usize, policy: AutoPolicy, budgets: Budgets) !*Service {
        const self = try allocator.create(Service);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .policy = policy,
            .lock_debug = if (c.getenv("REDIWM_FILES_SIZE_LOCK_DEBUG")) |value|
                std.mem.eql(u8, std.mem.span(value), "1")
            else
                false,
            .live_node_budget = budgets.live_nodes,
            .path_entry_budget = budgets.path_entries,
        };
        if (c.pthread_mutex_init(&self.mutex, null) != 0) return error.MutexInitFailed;
        errdefer _ = c.pthread_mutex_destroy(&self.mutex);
        if (c.pthread_cond_init(&self.cond, null) != 0) return error.CondInitFailed;
        errdefer _ = c.pthread_cond_destroy(&self.cond);
        self.notification_wake_fd = platform.wake.create() orelse return error.WakeDescriptorCreateFailed;
        errdefer _ = c.close(self.notification_wake_fd);
        self.update_wake_fd = platform.wake.create() orelse return error.WakeDescriptorCreateFailed;
        errdefer _ = c.close(self.update_wake_fd);
        var spawned: std.ArrayList(std.Thread) = .empty;
        errdefer {
            self.requestStop();
            for (spawned.items) |thread| thread.join();
            spawned.deinit(allocator);
        }
        // No threads: nothing is ever measured (tests).
        for (0..threads) |_| try spawned.append(allocator, try std.Thread.spawn(.{}, workerLoop, .{self}));
        self.threads = try spawned.toOwnedSlice(allocator);
        return self;
    }

    /// A sensible worker count: metadata reads gain little past a few.
    pub fn defaultThreads() usize {
        const online = c.sysconf(c._SC_NPROCESSORS_ONLN);
        const count: usize = if (online > 0) @intCast(online) else 1;
        return std.math.clamp(count / 2, 2, 6);
    }

    pub fn requestStop(self: *Service) void {
        self.lockAt(@src());
        self.stop = true;
        platform.wake.signal(self.notification_wake_fd);
        self.park_stop.store(true, .release);
        if (self.mutation_hub) |hub| hub.wakeWaiters();
        _ = c.pthread_cond_broadcast(&self.cond);
        self.unlock();
    }

    /// Stops the workers (waiting for each to finish its directory) and frees
    /// everything. Safe from a reaper thread.
    pub fn destroy(self: *Service) void {
        self.requestStop();
        for (self.threads) |thread| thread.join();
        if (self.notification_thread) |thread| thread.join();
        // Workers have joined. Drain service-owned retirement before freeing storage.
        while (!self.advanceRemoved(std.math.maxInt(usize))) {}
        if (self.watcher) |*watcher| watcher.deinit();
        self.watched.deinit(self.allocator);
        const a = self.allocator;
        a.free(self.threads);
        for (self.nodes.items) |*node| if (node.live) {
            a.free(node.name);
            node.children.deinit(a);
        };
        self.nodes.deinit(a);
        self.inactive_roots.deinit(a);
        self.inactive_paths.deinit(a);
        self.by_key.deinit(a);
        var iterator = self.paths.valueIterator();
        while (iterator.next()) |entry| {
            std.debug.assert(entry.*.owners == 0);
            entry.*.release(a);
        }
        self.paths.deinit(a);
        _ = c.pthread_cond_destroy(&self.cond);
        _ = c.pthread_mutex_destroy(&self.mutex);
        _ = c.close(self.notification_wake_fd);
        _ = c.close(self.update_wake_fd);
        a.destroy(self);
    }

    pub fn lock(self: *Service) void {
        self.lockAt(@src());
    }

    pub fn lockAt(self: *Service, caller: std.builtin.SourceLocation) void {
        const started = if (self.lock_debug) monotonicNs() else 0;
        _ = c.pthread_mutex_lock(&self.mutex);
        if (self.lock_debug) {
            self.lock_acquired_ns = monotonicNs();
            self.lock_wait_ns = self.lock_acquired_ns - started;
            self.lock_caller = caller;
        }
    }

    pub const LockSample = struct {
        hold: i64,
        wait: i64,
        caller: std.builtin.SourceLocation,
        nodes: usize,
    };

    threadlocal var pre_wait_samples: [16]LockSample = undefined;
    threadlocal var pre_wait_count: usize = 0;
    threadlocal var pre_wait_dropped: usize = 0;

    pub fn beforeWait(self: *Service) void {
        const sample = self.lockSample() orelse return;
        if (pre_wait_count == pre_wait_samples.len) {
            pre_wait_dropped += 1;
            return;
        }
        pre_wait_samples[pre_wait_count] = sample;
        pre_wait_count += 1;
    }

    pub fn lockSample(self: *Service) ?LockSample {
        if (!self.lock_debug) return null;
        const hold = monotonicNs() - self.lock_acquired_ns;
        const wait = self.lock_wait_ns;
        if (hold < 2_000_000 and wait < 2_000_000) return null;
        return .{
            .hold = hold,
            .wait = wait,
            .caller = self.lock_caller,
            .nodes = self.liveNodeCount(),
        };
    }

    pub fn reportLockSample(sample: ?LockSample) void {
        const taken = sample orelse return;
        std.log.warn("size-lock: {s}:{d} {s} wait_us={d} hold_us={d} nodes={d}", .{
            taken.caller.file,
            taken.caller.line,
            taken.caller.fn_name,
            @divTrunc(taken.wait, 1000),
            @divTrunc(taken.hold, 1000),
            taken.nodes,
        });
    }

    /// A condition wait releases and reacquires the mutex internally.
    pub fn resumedAfterWait(self: *Service, caller: std.builtin.SourceLocation) void {
        if (self.lock_debug) {
            self.lock_acquired_ns = monotonicNs();
            self.lock_wait_ns = 0;
            self.lock_caller = caller;
        }
    }

    pub fn unlock(self: *Service) void {
        const sample = self.lockSample();
        _ = c.pthread_mutex_unlock(&self.mutex);
        reportLockSample(sample);
        if (self.lock_debug) {
            for (pre_wait_samples[0..pre_wait_count]) |saved|
                reportLockSample(saved);
            pre_wait_count = 0;
            if (pre_wait_dropped != 0) {
                std.log.warn("size-lock: dropped {d} pre-wait samples", .{pre_wait_dropped});
                pre_wait_dropped = 0;
            }
        }
    }

    pub fn bump(self: *Service) void {
        _ = self.generation.fetchAdd(1, .release);
        // While scans are active, the UI already has its bounded progress
        // cadence. Notify on idle changes and when the last worker finishes.
        if (self.working == 0 and !self.update_pending.swap(true, .acq_rel))
            platform.wake.signal(self.update_wake_fd);
    }

    pub fn wakeFd(self: *const Service) c_int {
        return self.update_wake_fd;
    }

    pub fn drainWake(self: *Service) void {
        platform.wake.drain(self.update_wake_fd);
        // The UI next reads the generation, including any bumps coalesced
        // before this clear. Later bumps must leave a fresh readable wake.
        _ = self.update_pending.swap(false, .acq_rel);
    }

    // ---- UI side ----

    /// Attach the process-owned mutation hub. If no mutation is active,
    /// synchronize the initial cache watermark before exposing the association.
    pub fn attachMutationHub(self: *Service, hub: *@import("mutation_hub.zig").Hub) !void {
        self.lockAt(@src());
        defer self.unlock();
        if (self.mutation_hub) |attached| {
            if (attached != hub) return error.MutationHubAlreadyAttached;
            return;
        }
        if (self.next_node_generation != 0 or self.next_resolution != 0 or self.paths.count() != 0 or self.working != 0)
            return error.MeasurementAlreadyStarted;
        self.mutation_hub = hub;
        if (hub.synchronizedEpoch()) |epoch| self.mutation_applied_epoch = epoch;
        self.bump();
    }

    /// The caller owns this registration and releases it before the service.
    pub fn enableNotifications(self: *Service) void {
        self.lockAt(@src());
        defer self.unlock();
        if (self.notifications_enabled) return;
        self.notifications_enabled = true;
        self.watcher = platform.watch.Watcher.init() catch blk: {
            self.degradeNotifications();
            break :blk null;
        };
        if (self.threads.len != 0) {
            self.notification_thread = std.Thread.spawn(.{}, @import("sizetree_notifications.zig").run, .{self}) catch blk: {
                // Preserve live updates under thread resource exhaustion.
                std.log.warn("folder sizes: notification listener unavailable; using retry polling", .{});
                break :blk null;
            };
        }
        _ = c.pthread_cond_broadcast(&self.cond);
    }

    // Worker-only registration before reading the directory. The service
    // lock serializes watch ownership, event delivery and node retirement.
    /// Return whether the scan has a watch. A pathname may disappear before
    /// readDirectory checks its identity (notably during a rename). Do not
    /// treat that normal race as a service-wide notification failure: the
    /// worker reports an actual coverage failure only if the read succeeds.
    pub fn watchDirectory(self: *Service, ref: Ref, path: []const u8) bool {
        if (!self.notifications_enabled) return true;
        const watcher = self.watcher orelse return false;
        const id = self.liveId(ref) orelse return false;
        if (self.nodes.items[id].watch != platform.watch.none) return true;
        self.watched.ensureUnusedCapacity(self.allocator, 1) catch return false;
        const wd = watcher.add(path, platform.watch.Flags.listing) orelse return false;
        if (self.watched.get(wd)) |old| {
            if (self.liveId(old)) |previous| {
                self.nodes.items[previous].watch = platform.watch.none;
                self.invalidateDirectoryLocked(old.key, false);
            }
        }
        self.watched.putAssumeCapacity(wd, ref);
        self.nodes.items[id].watch = wd;
        return true;
    }

    fn forgetWatch(self: *Service, id: Id) void {
        const node = &self.nodes.items[id];
        const wd = node.watch;
        node.watch = platform.watch.none;
        if (wd == platform.watch.none) return;
        if (self.watched.get(wd)) |ref| {
            if (ref.gen != node.gen or !std.meta.eql(ref.key, node.key)) return;
            _ = self.watched.remove(wd);
            if (self.watcher) |watcher| watcher.remove(wd);
        }
    }

    fn dirtyAllWatched(self: *Service) void {
        for (self.nodes.items, 0..) |node, index| {
            if (node.live and node.parent == no_id and self.isVisible(@intCast(index)))
                self.invalidateDirectoryLocked(node.key, true);
        }
        resolution.invalidateScopeLocked(self, "/");
    }

    fn notification(self: *Service, event: platform.watch.Event) void {
        if (event.flags.overflow) {
            self.notification_reset = true;
            return;
        }
        const ref = self.watched.get(event.watch) orelse return;
        const id = self.liveId(ref) orelse return;
        if (event.flags.lost()) {
            var path_buf: [4096]u8 = undefined;
            const parent = self.nodes.items[id].parent;
            self.forgetWatch(id);
            if (parent != no_id) self.invalidateDirectoryLocked(self.nodes.items[parent].key, false);
            self.invalidateDirectoryLocked(ref.key, true);
            if (self.pathOf(id, &path_buf)) |path| resolution.invalidateScopeLocked(self, path);
        } else if (event.flags.isChange()) {
            self.invalidateDirectoryLocked(ref.key, false);
        }
    }

    /// Called with the service mutex held after a real directory read
    /// confirms its notification watch could not be installed.
    pub fn degradeNotifications(self: *Service) void {
        if (!self.notification_degraded) {
            self.notification_degraded = true;
            self.notification_retry_ms = nowMs() + 5000;
            platform.wake.signal(self.notification_wake_fd);
            self.bump();
        }
    }

    fn resetNotifications(self: *Service) void {
        if (self.watcher) |*watcher| watcher.deinit();
        self.watcher = null;
        self.watched.clearRetainingCapacity();
        for (self.nodes.items) |*node| node.watch = platform.watch.none;
        self.notification_reset = false;
        // A prior degradation may already be active; always interrupt the
        // listener when the watched descriptor changes.
        platform.wake.signal(self.notification_wake_fd);
        self.degradeNotifications();
        self.dirtyAllWatched();
    }

    pub fn drainNotifications(self: *Service) void {
        if (!self.notifications_enabled) return;
        if (self.notification_degraded and nowMs() >= self.notification_retry_ms) {
            self.notification_degraded = false;
            self.watcher = self.watcher orelse (platform.watch.Watcher.init() catch blk: {
                self.degradeNotifications();
                break :blk null;
            });
            // Retry missing registrations through the normal scan path.
            self.dirtyAllWatched();
        }
        if (self.watcher) |watcher| {
            watcher.drainBounded(self, notification, 4) catch {
                self.notification_reset = true;
            };
            // Do not close the descriptor from inside the drain callback.
            if (self.notification_reset) self.resetNotifications();
        }
    }

    pub fn registerOwner(self: *Service) Owner {
        return .{ .service = self };
    }

    pub const request = demand.request;
    pub const requestOwned = demand.requestOwned;
    pub const stopPath = demand.stopPath;
    pub const forgetPath = demand.forgetPath;
    pub const getOrCreatePath = resolution.getOrCreatePath;
    pub const queueResolution = resolution.queue;
    pub const cancelResolution = resolution.cancel;

    pub fn revalidateNode(self: *Service, id: Id) void {
        const node = &self.nodes.items[id];
        if (!node.paused and node.complete and node.pending == 0 and nowMs() - node.completed_ms >= self.revalidate_ms)
            self.markSubtree(id);
    }

    /// Cached information is shared. The requesting view controls its own
    /// running/idle status while another view can continue measuring.
    pub fn lookup(self: *Service, path: []const u8) Info {
        return self.lookupOwned(null, path);
    }

    pub fn lookupOwned(self: *Service, owner: ?*const Owner, path: []const u8) Info {
        return self.lookupIdentity(owner, path, null);
    }

    pub fn lookupIdentity(self: *Service, owner: ?*const Owner, path: []const u8, expected: ?Key) Info {
        self.lockAt(@src());
        defer self.unlock();
        const entry = self.paths.get(path) orelse return .{};
        if (entry.node != no_id and !self.isVisible(entry.node)) return .{};
        if (expected) |key| {
            if (entry.node != no_id and !std.meta.eql(self.nodes.items[entry.node].key, key))
                return .{};
        }
        path_cache.touch(self, entry);
        const is_stopped = if (owner) |view| demand.stopped(view, entry) else false;
        if (entry.node == no_id) {
            if (is_stopped or !entry.auto_allowed) return .{ .status = .idle };
            return .{ .status = if (entry.resolution != null) .measuring else .unknown };
        }
        const node = &self.nodes.items[entry.node];
        if (node.pending > 0) {
            const status: Status = if (is_stopped or node.paused)
                (if (node.complete) .stale else .idle)
            else if (node.complete)
                .revalidating
            else
                .measuring;
            return .{ .bytes = node.total, .status = status };
        }
        if (self.notification_degraded)
            return .{ .bytes = node.total, .status = .stale };
        // Exact/partial status is a publication too. Hold the hub gate
        // until the result is constructed, with the cache mutex held.
        if (self.mutation_hub) |hub| {
            if (!hub.authorize(self.mutation_applied_epoch, path))
                return .{ .bytes = node.total, .status = if (node.complete) .stale else .measuring };
            defer hub.unlock();
            return .{ .bytes = node.total, .status = if (node.unreadable > 0) .partial else .exact };
        }
        return .{ .bytes = node.total, .status = if (node.unreadable > 0) .partial else .exact };
    }

    /// Constant-time query under the service mutex for structural roots.
    pub fn rootHasDemand(self: *const Service, root: Id) bool {
        const node = &self.nodes.items[root];
        std.debug.assert(node.live and node.parent == no_id);
        return node.subtree_demand != 0;
    }

    /// Count owned slots even if a newer node has superseded their index entry.
    pub fn liveNodeCount(self: *const Service) usize {
        return self.live_nodes;
    }

    pub fn maintainBudget(self: *Service) void {
        // Pending slots remain charged, but do not evict unrelated trees
        // to compensate for storage already scheduled for removal.
        if (!self.hasPendingRemoval()) eviction.maintain(self);
        path_cache.maintain(self);
    }

    /// Whether any directory is waiting or being read.
    pub fn busy(self: *Service) bool {
        self.lockAt(@src());
        defer self.unlock();
        if (self.working > 0 or self.hasPendingRemoval()) return true;
        return resolution.hasReady(self) or self.queued_count > 0;
    }

    // ---- the tree ----

    /// Logical visibility is independent of physical slot ownership.
    pub fn isVisible(self: *const Service, id: Id) bool {
        if (!self.nodes.items[id].live) return false;
        if (self.retired_roots == 0) return true;
        var current = id;
        while (current != no_id) {
            const node = &self.nodes.items[current];
            if (node.retired_root) return false;
            current = node.parent;
        }
        return true;
    }

    pub fn retireRoot(self: *Service, id: Id) void {
        const node = &self.nodes.items[id];
        std.debug.assert(node.live and node.parent == no_id);
        if (node.retired_root) return;
        node.retired_root = true;
        self.retired_roots += 1;
    }

    pub fn findNode(self: *const Service, key: Key) ?Id {
        const id = self.by_key.get(key) orelse return null;
        std.debug.assert(self.nodes.items[id].live);
        return if (self.isVisible(id)) id else null;
    }

    pub fn liveId(self: *Service, ref: Ref) ?Id {
        if (ref.id < self.nodes.items.len) {
            const node = &self.nodes.items[ref.id];
            if (node.live and node.gen == ref.gen and self.isVisible(ref.id)) return ref.id;
        }
        // A worker can finish after compaction moved its node. The inode
        // index finds its new slot and the generation rejects reincarnation.
        const id = self.findNode(ref.key) orelse return null;
        return if (self.nodes.items[id].gen == ref.gen) id else null;
    }

    pub fn refOf(self: *Service, id: Id) Ref {
        const node = &self.nodes.items[id];
        std.debug.assert(node.live);
        return .{ .id = id, .key = node.key, .gen = node.gen };
    }

    pub fn newNode(self: *Service, key: Key, name: []const u8, level: Level) !Id {
        const a = self.allocator;
        const owned = try a.dupe(u8, name);
        errdefer a.free(owned);
        try self.by_key.ensureUnusedCapacity(a, 1);
        if (self.free_head == no_id) try self.reserveNodeSlots(1);
        const id = self.newNodePrepared(key, owned, level);
        eviction.syncRoot(self, id);
        return id;
    }

    pub fn reserveNodeSlots(self: *Service, extra: usize) !void {
        const slots = self.nodes.items.len + extra;
        // Every slot could become an inactive root. Reserve during fallible
        // preparation so releasing demand and changing topology never allocate.
        try self.inactive_roots.ensureTotalCapacity(self.allocator, slots);
        try self.nodes.ensureTotalCapacity(self.allocator, slots);
    }

    /// Takes ownership of the name after reservation. The caller must attach
    /// the node or register it as a root before running maintenance.
    pub fn newNodePrepared(self: *Service, key: Key, owned: []u8, level: Level) Id {
        const id: Id = if (self.free_head != no_id) blk: {
            const reused = self.free_head;
            self.free_head = self.nodes.items[reused].parent;
            break :blk reused;
        } else blk: {
            self.nodes.appendAssumeCapacity(.{});
            break :blk @intCast(self.nodes.items.len - 1);
        };
        const node = &self.nodes.items[id];
        self.next_node_generation += 1;
        node.* = .{ .gen = self.next_node_generation, .live = true, .key = key, .name = owned, .level = level, .self_pending = true, .pending = 1 };
        self.by_key.putAssumeCapacity(key, id);
        self.live_nodes += 1;
        return id;
    }

    /// Adds deltas to `id` and every ancestor, noting subtrees that become
    /// complete.
    pub fn propagate(self: *Service, start: Id, total: i64, pending: i64, unreadable: i64) void {
        var id = start;
        const now = nowMs();
        while (id != no_id) {
            const node = &self.nodes.items[id];
            node.total += total;
            node.pending = @intCast(@as(i64, node.pending) + pending);
            node.unreadable = @intCast(@as(i64, node.unreadable) + unreadable);
            if (node.pending == 0 and pending < 0) {
                node.complete = true;
                node.completed_ms = now;
            }
            id = node.parent;
        }
    }

    pub fn attach(self: *Service, parent: Id, child: Id) !void {
        try self.nodes.items[parent].children.ensureUnusedCapacity(self.allocator, 1);
        self.attachPrepared(parent, child);
    }

    pub fn attachPrepared(self: *Service, parent: Id, child: Id) void {
        const children = &self.nodes.items[parent].children;
        const index = children.items.len;
        children.appendAssumeCapacity(child);
        const node = &self.nodes.items[child];
        std.debug.assert(node.parent == no_id);
        eviction.remove(self, child);
        node.parent = parent;
        node.child_index = index;
        self.clearPathMissing(child);
        self.propagate(parent, node.total, node.pending, node.unreadable);
        demand.adjustAncestors(self, parent, 0, node.subtree_demand);
        // A merged root inherits the most recent access to either tree.
        if (node.recency != 0) eviction.touch(self, parent, node.recency);
        node.recency = 0;
        demand.refresh(self, child);
    }

    pub fn detach(self: *Service, child: Id) void {
        const node = &self.nodes.items[child];
        const parent = node.parent;
        if (parent == no_id) return;
        node.recency = self.nodes.items[eviction.rootOf(self, parent)].recency;
        self.unlinkChild(parent, child);
        reclaim.childrenRemoved(self, parent);
        self.propagate(parent, -node.total, -@as(i64, node.pending), -@as(i64, node.unreadable));
        demand.adjustAncestors(self, parent, node.subtree_demand, 0);
        eviction.syncRoot(self, child);
    }

    /// Change only the child links. The caller must account for the subtree
    /// and either register or reclaim the detached root before unlocking.
    pub fn unlinkChild(self: *Service, parent: Id, child: Id) void {
        const node = &self.nodes.items[child];
        std.debug.assert(node.parent == parent);
        const siblings = &self.nodes.items[parent].children;
        const index = node.child_index;
        std.debug.assert(siblings.items[index] == child);
        _ = siblings.swapRemove(index);
        if (index < siblings.items.len) self.nodes.items[siblings.items[index]].child_index = index;
        node.parent = no_id;
    }

    pub const Removal = enum { removed, evicted };

    /// The service mutex must stay held from initialization through the last
    /// step. Unvisited nodes still have reachable identities and bindings.
    pub const ReclaimCursor = struct {
        node: Id,
        reason: Removal,

        pub fn init(svc: *Service, root: Id, reason: Removal) ReclaimCursor {
            std.debug.assert(svc.nodes.items[root].parent == no_id);
            eviction.remove(svc, root);
            svc.retireRoot(root);
            svc.reclaim_cursors += 1;
            return .{ .node = root, .reason = reason };
        }

        /// Charge descents, individual path bindings and slot retirements.
        pub fn advance(self: *ReclaimCursor, svc: *Service, budget: usize) bool {
            if (self.node == no_id) return true;
            var remaining = budget;
            while (remaining != 0 and self.node != no_id) : (remaining -= 1) {
                const id = self.node;
                const node = &svc.nodes.items[id];
                if (node.children.pop()) |child| {
                    self.node = child;
                } else if (node.paths != null) {
                    demand.invalidateOne(svc, id, self.reason);
                } else {
                    self.node = node.parent;
                    svc.freeOne(id);
                }
            }
            if (self.node == no_id) {
                std.debug.assert(svc.reclaim_cursors != 0);
                svc.reclaim_cursors -= 1;
                return true;
            }
            return false;
        }
    };

    /// Transfer a detached root to service ownership without allocation.
    pub fn queueRemoved(self: *Service, root: Id) void {
        self.retireRoot(root);
        self.nodes.items[root].child_index = @intCast(self.pending_removed);
        self.pending_removed = root;
    }

    pub fn hasPendingRemoval(self: *const Service) bool {
        return self.pending_removed != no_id or self.pending_cursor != null;
    }

    /// Process at most one cursor slice. Physical slots remain charged to
    /// live_nodes until they are actually freed.
    pub const removal_slice_budget: usize = 256;

    pub fn advanceRemoved(self: *Service, budget: usize) bool {
        if (self.pending_cursor == null) {
            if (self.pending_removed == no_id) return true;
            const root = self.pending_removed;
            self.pending_removed = @intCast(self.nodes.items[root].child_index);
            self.pending_cursor = ReclaimCursor.init(self, root, .removed);
        }
        if (self.pending_cursor) |*cursor| {
            if (cursor.advance(self, budget)) self.pending_cursor = null;
        }
        return !self.hasPendingRemoval();
    }

    pub fn freeSubtree(self: *Service, root: Id, reason: Removal) void {
        var cursor = ReclaimCursor.init(self, root, reason);
        while (!cursor.advance(self, std.math.maxInt(usize))) {}
    }

    fn freeOne(self: *Service, id: Id) void {
        const node = &self.nodes.items[id];
        if (!node.live) return;
        self.forgetWatch(id);
        self.unqueue(id);
        reclaim.unlinkChildren(self, id);
        std.debug.assert(node.paths == null);
        if (self.by_key.getEntry(node.key)) |entry| {
            if (entry.value_ptr.* == id) self.by_key.removeByPtr(entry.key_ptr);
        }
        self.allocator.free(node.name);
        node.children.deinit(self.allocator);
        if (node.retired_root) self.retired_roots -= 1;
        node.* = .{ .parent = self.free_head };
        self.free_head = id;
        self.live_nodes -= 1;
    }

    pub const unqueue = schedule.unqueue;
    pub const enqueue = schedule.enqueue;
    const markSubtree = schedule.markSubtree;
    pub const retryScan = schedule.retryScan;

    /// Mark a cached directory (or its cached subtree) dirty by identity.
    /// No path resolution or filesystem access is performed here.
    pub fn invalidateDirectory(self: *Service, key: Key, recursive: bool) void {
        self.lockAt(@src());
        defer self.unlock();
        self.invalidateDirectoryLocked(key, recursive);
    }

    fn invalidateDirectoryLocked(self: *Service, key: Key, recursive: bool) void {
        const root = self.findNode(key) orelse return;
        var id = root;
        while (id != no_id) : (id = schedule.next(self, root, id, true)) {
            const node = &self.nodes.items[id];
            node.mutation_revision += 1;
            if (!node.self_pending) {
                node.self_pending = true;
                self.propagate(id, 0, 1, 0);
            }
            if (!node.scanning and !node.waiting_for_parent) self.enqueue(id, node.level);
            if (!recursive) break;
        }
        self.bump();
    }

    pub const DirtyDirectory = struct { key: Key, recursive: bool = false };

    /// Apply related content and path changes as one cache transaction.
    /// Callers include both parents and any moved/removed subtree identity.
    pub fn invalidateMutation(self: *Service, directories: []const DirtyDirectory, scopes: []const []const u8) void {
        self.lockAt(@src());
        defer self.unlock();
        for (directories) |dir| self.invalidateDirectoryLocked(dir.key, dir.recursive);
        for (scopes) |scope| resolution.invalidateScopeLocked(self, scope);
    }

    /// Acknowledge a mutation only after its cache delivery has been applied.
    /// The hub advances the watermark only when every token's delivery is done.
    pub fn mutationDeliveryComplete(self: *Service, token: @import("mutation_hub.zig").Hub.Token) !void {
        self.lockAt(@src());
        defer self.unlock();
        const hub = self.mutation_hub orelse return error.NoMutationHub;
        if (try hub.completeDelivery(token)) |epoch| {
            self.mutation_applied_epoch = epoch;
            self.bump();
        }
    }

    /// Called under the mutex before interpreting any scan outcome.
    /// An obsolete read must not reconcile children or publish errors.
    pub fn acceptScan(self: *Service, ref: Ref, revision: u64) ?Id {
        const id = self.liveId(ref) orelse return null;
        const node = &self.nodes.items[id];
        if (node.mutation_revision == revision) return id;
        node.scanning = false;
        node.rescan = false;
        if (!node.waiting_for_parent) self.enqueue(id, node.level);
        self.bump();
        return null;
    }

    /// The node's path, built from its ancestors' names.
    fn pathOf(self: *Service, id: Id, buf: []u8) ?[:0]const u8 {
        var parts: [256][]const u8 = undefined;
        var count: usize = 0;
        var at = id;
        while (at != no_id) {
            if (count == parts.len) return null;
            const node = &self.nodes.items[at];
            if (node.path_missing) if (node.paths) |entry| {
                // A path resolved directly after the cached location went
                // missing. Use it until a parent scan repairs the topology.
                parts[count] = entry.path;
                count += 1;
                break;
            };
            parts[count] = node.name;
            count += 1;
            at = node.parent;
        }
        var len: usize = 0;
        var i = count;
        while (i > 0) {
            i -= 1;
            const part = parts[i];
            const sep: usize = if (i == count - 1 or (len > 0 and buf[len - 1] == '/')) 0 else 1;
            if (len + sep + part.len + 1 > buf.len) return null;
            if (sep == 1) {
                buf[len] = '/';
                len += 1;
            }
            @memcpy(buf[len .. len + part.len], part);
            len += part.len;
        }
        buf[len] = 0;
        return buf[0..len :0];
    }

    // ---- workers ----

    const Work = union(enum) {
        resolve: Resolution,
        scan: struct { ref: Ref, revision: u64, hub_epoch: u64 },
    };

    pub const TakenWork = struct { work: Work, path: ?[:0]const u8 };

    pub fn take(self: *Service, path_buf: []u8) ?TakenWork {
        var exhausted = false;
        return self.takeBudgeted(path_buf, std.math.maxInt(usize), &exhausted);
    }

    /// Null with exhausted set means retry after releasing the service mutex.
    pub fn takeBudgeted(self: *Service, path_buf: []u8, budget: usize, exhausted: *bool) ?TakenWork {
        exhausted.* = false;
        var remaining = budget;
        while (!self.stop) {
            if (!self.prefer_scan) if (resolution.take(self)) |job| {
                self.prefer_scan = true;
                return .{ .work = .{ .resolve = job }, .path = null };
            };
            for (&self.queues) |*queue| {
                while (queue.first != no_id) {
                    if (remaining == 0) {
                        exhausted.* = true;
                        return null;
                    }
                    remaining -= 1;
                    const id = queue.first;
                    const node = &self.nodes.items[id];
                    const ref = self.refOf(id);
                    self.unqueue(id);
                    if (!self.isVisible(id) or node.scanning or !node.self_pending) continue;
                    const path = self.pathOf(id, path_buf) orelse {
                        self.failScan(id);
                        continue;
                    };
                    node.scanning = true;
                    self.prefer_scan = false;
                    const hub_epoch = if (self.mutation_hub != null) self.mutation_applied_epoch else 0;
                    return .{ .work = .{ .scan = .{
                        .ref = ref,
                        .revision = node.mutation_revision,
                        .hub_epoch = hub_epoch,
                    } }, .path = path };
                }
            }
            // No eligible scan remains. Allow resolution to proceed
            // without waiting for another worker or request.
            if (resolution.hasReady(self)) {
                self.prefer_scan = false;
                continue;
            }
            return null;
        }
        return null;
    }

    pub const Child = struct { key: Key, name: []u8 };

    pub fn clearPathMissing(self: *Service, id: Id) void {
        const node = &self.nodes.items[id];
        if (!node.path_missing) return;
        node.path_missing = false;
        if (node.paths) |entry| path_cache.sync(self, entry);
    }

    /// The directory is not where its path says: renamed or removed since
    /// its parent was read. Its parent is read again, which renames or drops
    /// it; it stays waiting meanwhile.
    pub fn lostScan(self: *Service, id: Id, path: []const u8) void {
        const node = &self.nodes.items[id];
        node.scanning = false;
        node.rescan = false;
        node.waiting_for_parent = false;
        var current_buf: [4096]u8 = undefined;
        if (self.pathOf(id, &current_buf)) |current| {
            if (!std.mem.eql(u8, current, path)) {
                // The cached location changed while the worker was reading.
                self.enqueue(id, node.level);
                return;
            }
        }
        if (node.path_missing) {
            if (node.paths) |head| {
                if (head.bound_next) |next| {
                    const old = demand.pathLevel(head);
                    demand.unbind(head, self);
                    demand.adjustDirect(self, id, old, null);
                    head.auto_allowed = true;
                    self.queueResolution(head);
                    std.debug.assert(node.paths == next);
                    self.enqueue(id, node.level);
                    return;
                }
            }
        }
        const parent = node.parent;
        const parent_active = demand.effective(self, parent) != null;
        const parent_failed = if (parent_active) blk: {
            const up = self.nodes.items[parent];
            break :blk up.self_unreadable and !up.self_pending and !up.scanning;
        } else false;
        if (!parent_active or parent_failed) {
            while (node.paths) |entry| {
                const old = demand.pathLevel(entry);
                demand.unbind(entry, self);
                demand.adjustDirect(self, id, old, null);
                entry.auto_allowed = true;
                if (demand.pathLevel(entry) != null) self.queueResolution(entry);
            }
            node.path_missing = true;
            if (parent_failed) self.failScan(id) else self.bump();
            return;
        }
        node.waiting_for_parent = true;
        const up = &self.nodes.items[parent];
        if (up.scanning) {
            up.rescan = true;
        } else {
            if (!up.self_pending) {
                up.self_pending = true;
                self.propagate(parent, 0, 1, 0);
            }
            self.enqueue(parent, up.level);
        }
    }

    /// The directory could not be opened: it counts as unreadable and keeps
    /// what was known below it.
    pub fn failScan(self: *Service, id: Id) void {
        const node = &self.nodes.items[id];
        node.scanning = false;
        node.rescan = false;
        const unread_delta: i64 = @as(i64, 1) - @intFromBool(node.self_unreadable);
        node.self_unreadable = true;
        if (node.self_pending) {
            node.self_pending = false;
            self.propagate(id, 0, -1, unread_delta);
        } else self.propagate(id, 0, 0, unread_delta);
        for (node.children.items) |child| {
            const member = &self.nodes.items[child];
            if (!member.waiting_for_parent) continue;
            member.waiting_for_parent = false;
            self.enqueue(child, member.level);
        }
        self.bump();
    }

    pub const finishScan = reconcile.finishScan;

    pub fn isAncestor(self: *Service, maybe: Id, ancestor: Id) bool {
        var at = self.nodes.items[ancestor].parent;
        while (at != no_id) : (at = self.nodes.items[at].parent) if (at == maybe) return true;
        return false;
    }

    pub const workerLoop = worker.workerLoop;

    pub const resolvePath = resolution.resolvePath;
    pub const resolved = resolution.resolved;
};

fn monotonicNs() i64 {
    return @intCast(platform.clock.monotonicNs());
}

pub const nowMs = platform.clock.monotonicMs;

test {
    _ = @import("sizetree_internal_tests.zig");
    _ = @import("sizetree_reconcile_tests.zig");
    _ = @import("sizetree_resolution_tests.zig");
    _ = @import("sizetree_demand_tests.zig");
    _ = @import("sizetree_eviction_tests.zig");
    _ = @import("sizetree_path_cache_tests.zig");
    _ = @import("sizetree_reclaim_tests.zig");
}
