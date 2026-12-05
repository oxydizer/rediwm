// Nonblocking icon preparation for the compositor thread. `icon_cache.zig`/
// `icon_theme.zig` do synchronous filesystem lookup, theme indexing, and
// SVG/PNG decode; calling them directly from the compositor's single thread
// (as every consumer used to) stalls input/rendering on a cold lookup. This
// module puts one worker thread between them and the compositor.
//
// The worker calls icon_cache.lookup for owned pixels. The compositor thread
// publishes them and evicts unpinned entries. A pin keeps a raster readable
// even after a theme reload removes its name from the current cache. The
// synchronous cache used by Files and Desktop owns its own rasters.
//
// Queue mechanics mirror `screenshot/worker.zig`'s `WorkerPool`: one
// mutex+cond-guarded job queue (worker waits on the cond instead of
// polling), a result queue drained via an eventfd registered with the
// compositor's `wl.EventLoop` — same shape as `audio/pipewire.zig`'s wake
// fd, down to "never call back into compositor code from the worker
// thread directly."
const std = @import("std");
const platform = @import("platform");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const posix = std.posix;
const c = std.posix.system;

const icon_theme = @import("icon_theme.zig");
const icon_cache = @import("icon_cache.zig");
const stats = @import("ipc/stats.zig");

const log = std.log.scoped(.icon_service);

/// Published icon, handed to consumers. Shaped like `icon_cache.Entry` plus
/// a stable `id`: every existing pixel-blitting call site only needs
/// `.pixels`/`.size`, unchanged; `.id` exists so consumers can check "is this
/// still the same icon as before" without comparing `.pixels.ptr` (a raw
/// pointer identity check that eviction would invalidate via address reuse
/// — see chrome.zig's `iconEql`), and so `acquire`/`release` below can pin
/// an entry against eviction without holding a raw pointer into a map that
/// can be resized.
pub const Entry = struct {
    id: u64,
    pixels: []const u32,
    size: i32,
};

pub const Lookup = union(enum) {
    ready: Entry,
    pending,
    missing,
};

/// Request priority (step 5): essential covers currently visible icons and
/// newly mapped windows and is never budget-gated (a visible icon must
/// still resolve, eventually, no matter how full the speculative cache is).
/// Speculative covers scroll-ahead/prefetch work only; see `prefetch`.
pub const Priority = enum { essential, speculative };

const Published = struct {
    entry: ?Entry, // null: permanently absent (mirrors icon_cache's cached-null misses)
    refcount: u32 = 0,
    bytes: usize = 0, // pixels.len * 4; 0 for a `null` entry — nothing to reclaim by evicting it
    last_used: u64 = 0, // IconService.touch_clock reading as of the last touch; smaller = evict first
};

const IconId = union(enum) {
    published: []const u8,
    retired: struct { pixels: []const u32, refcount: u32 },
};

const Job = struct {
    key: []const u8, // owned by `in_flight` until published; see `enqueue`/`publish`
    epoch: u64 = 0, // `installed_epoch` when queued; see `refreshInstalled`
};

/// Outcome of one worker-thread decode. `missing` is a resolved, permanent
/// "no such icon" (mirrors `icon_cache`'s cached-null misses) and is safe to
/// publish and remember. `failed` is a transient failure (allocator/OOM, or
/// an I/O error other than "file doesn't exist" — see `icon_cache.loadPng`)
/// and must NOT be cached as a permanent miss, or a momentary hiccup would
/// hide a real icon forever.
const Decoded = union(enum) {
    ready: icon_cache.Entry,
    missing,
    failed,
};

const Result = struct {
    key: []const u8,
    decoded: Decoded,
    decode_ns: u64, // worker-thread wall time for this job (theme lookup + decode combined)
    epoch: u64 = 0, // copied from the `Job`
};

pub const IconService = struct {
    /// Unpinned (refcount == 0) raster bytes above this are evicted
    /// LRU-first before more speculative work is queued. Pinned bytes
    /// (a visible titlebar/chip/logo icon) are tracked and evicted
    /// separately — see `unpinned_bytes` — so a full cache never breaks a
    /// currently-displayed icon, only stops speculating ahead of need.
    pub const speculative_budget_bytes: usize = 32 << 20;

    allocator: Allocator,
    // Must match the allocator used by the decoder.
    pixel_allocator: Allocator = icon_cache.gpa,
    cfg: icon_theme.Config,
    io: Io,

    eventfd: posix.fd_t = -1,

    mutex: c.pthread_mutex_t = c.PTHREAD_MUTEX_INITIALIZER,
    cond: c.pthread_cond_t = c.PTHREAD_COND_INITIALIZER,
    running: bool = true,
    in_flight: std.StringHashMapUnmanaged(void) = .empty,
    job_queue_essential: std.ArrayList(Job) = .empty,
    job_queue_speculative: std.ArrayList(Job) = .empty,
    result_queue: std.ArrayList(Result) = .empty,
    thread: ?std.Thread = null,

    // Compositor-thread only.
    published: std.StringHashMapUnmanaged(Published) = .empty,
    ids: std.AutoHashMapUnmanaged(u64, IconId) = .empty,
    next_id: u64 = 1,
    owns_config: bool = false,
    unpinned_bytes: usize = 0, // sum of .bytes over published entries with refcount == 0
    touch_clock: u64 = 0,
    installed_epoch: u64 = 0, // bumped by `refreshInstalled`

    pub const testing = if (@import("builtin").is_test) struct {
        pub const publish = IconService.publish;
        pub const freeFieldsForTest = IconService.freeFieldsForTest;
    } else struct {};

    pub fn create(allocator: Allocator, cfg: icon_theme.Config, io: Io) !*IconService {
        const self = try allocator.create(IconService);
        errdefer allocator.destroy(self);

        const efd = platform.wake.create() orelse return error.EventFdFailed;
        errdefer _ = c.close(efd);

        self.* = .{ .allocator = allocator, .cfg = cfg, .io = io, .eventfd = efd };
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }

    /// Registers `fd` (== `self.eventfd`, exposed via `wakeFd`) with the
    /// caller's own event loop; the caller owns and removes the resulting
    /// `wl.EventSource`, same split as `audio_wake_source` in `Server.zig`.
    pub fn wakeFd(self: *const IconService) posix.fd_t {
        return self.eventfd;
    }

    /// Step 10: stop accepting new work, drop what's still queued but not
    /// yet started (a job the worker already popped still finishes normally
    /// — no preemption), join, then drain and discard any completion that
    /// raced the join (its raster, if any, never got published so nobody
    /// else can free it), and finally free every published entry.
    pub fn deinit(self: *IconService) void {
        self.lock();
        self.running = false; // enqueue() checks this; no new work is accepted from here on
        self.dropQueuedLocked(&self.job_queue_essential);
        self.dropQueuedLocked(&self.job_queue_speculative);
        self.broadcast();
        self.unlock();
        if (self.thread) |thread| thread.join();

        if (self.eventfd >= 0) _ = c.close(self.eventfd);

        for (self.result_queue.items) |res| {
            if (res.decoded == .ready) self.pixel_allocator.free(res.decoded.ready.pixels);
        }
        self.result_queue.deinit(self.allocator);
        self.job_queue_essential.deinit(self.allocator);
        self.job_queue_speculative.deinit(self.allocator);

        var in_flight_it = self.in_flight.keyIterator();
        while (in_flight_it.next()) |k| self.allocator.free(k.*);
        self.in_flight.deinit(self.allocator);

        self.freeAllPublished();
        self.published.deinit(self.allocator);
        self.ids.deinit(self.allocator);

        if (self.owns_config) {
            self.allocator.free(self.cfg.theme_name);
            self.allocator.free(self.cfg.override_root);
        }
        self.allocator.destroy(self);
    }

    /// Test-only teardown for a stack-allocated `IconService` value (never
    /// spawned a thread, never `create`d, so `deinit`'s destroy-self would be
    /// wrong here).
    fn freeFieldsForTest(self: *IconService) void {
        for (self.result_queue.items) |res| {
            if (res.decoded == .ready) self.pixel_allocator.free(res.decoded.ready.pixels);
        }
        self.result_queue.deinit(self.allocator);
        self.job_queue_essential.deinit(self.allocator);
        self.job_queue_speculative.deinit(self.allocator);

        var in_flight_it = self.in_flight.keyIterator();
        while (in_flight_it.next()) |k| self.allocator.free(k.*);
        self.in_flight.deinit(self.allocator);

        self.freeAllPublished();
        self.published.deinit(self.allocator);
        self.ids.deinit(self.allocator);
    }

    fn freeAllPublished(self: *IconService) void {
        self.invalidateAll();
        var ids = self.ids.valueIterator();
        while (ids.next()) |id| self.pixel_allocator.free(id.retired.pixels);
        self.ids.clearRetainingCapacity();
    }

    fn lock(self: *IconService) void {
        _ = c.pthread_mutex_lock(&self.mutex);
    }
    fn unlock(self: *IconService) void {
        _ = c.pthread_mutex_unlock(&self.mutex);
    }
    fn wait(self: *IconService) void {
        _ = c.pthread_cond_wait(&self.cond, &self.mutex);
    }
    fn signal(self: *IconService) void {
        _ = c.pthread_cond_signal(&self.cond);
    }
    fn broadcast(self: *IconService) void {
        _ = c.pthread_cond_broadcast(&self.cond);
    }

    fn formatKey(buf: []u8, size_px: i32, name: []const u8) ?[]const u8 {
        return std.fmt.bufPrint(buf, "{d}:{s}", .{ size_px, name }) catch null;
    }

    fn nextTouch(self: *IconService) u64 {
        self.touch_clock += 1;
        return self.touch_clock;
    }

    /// Compositor-thread only. Never blocks on filesystem/decode work.
    /// Essential priority: never budget-gated. See `prefetch` for the
    /// speculative counterpart.
    pub fn request(self: *IconService, name: []const u8, size_px: i32) Lookup {
        if (name.len == 0 or !self.running) return .missing;
        var buf: [512]u8 = undefined;
        const key = formatKey(&buf, size_px, name) orelse return .missing;

        if (self.published.getPtr(key)) |entry| {
            entry.last_used = self.nextTouch();
            stats.recordIconCacheHit();
            return if (entry.entry) |entry_value| .{ .ready = entry_value } else .missing;
        }
        stats.recordIconCacheMiss();
        self.enqueue(key, .essential);
        return .pending;
    }

    /// Compositor-thread only. Speculative, fire-and-forget: a scroll-ahead
    /// or initial-results prefetch (step 5) that a caller doesn't need a
    /// `Lookup` for right now. A no-op once already resolved (ready or
    /// permanently missing) or once unpinned bytes are at/over
    /// `speculative_budget_bytes` — "stop speculation when over budget"
    /// (step 8); a currently-visible icon still goes through `request`,
    /// which is never gated.
    pub fn prefetch(self: *IconService, name: []const u8, size_px: i32) void {
        if (name.len == 0) return;
        var buf: [512]u8 = undefined;
        const key = formatKey(&buf, size_px, name) orelse return;
        if (self.published.contains(key)) return;
        if (self.unpinned_bytes >= speculative_budget_bytes) return;
        self.enqueue(key, .speculative);
    }

    /// Compositor-thread only. Drops speculative jobs that are still queued
    /// (not yet popped by the worker) — step 6's "rapid query changes cancel
    /// stale interest." A job the worker already started still finishes and
    /// gets published normally (cheap, and simply becomes evictable later if
    /// nothing ends up wanting it); this only trims what hasn't started.
    pub fn cancelSpeculative(self: *IconService) void {
        self.lock();
        defer self.unlock();
        self.dropQueuedLocked(&self.job_queue_speculative);
    }

    // Removes every job still in `queue` from `in_flight` (freeing its
    // owned key — `in_flight` is the canonical owner; `Job.key` only
    // aliases it, see the module comment) and empties `queue`. Caller holds
    // `self.mutex`.
    fn dropQueuedLocked(self: *IconService, queue: *std.ArrayList(Job)) void {
        for (queue.items) |job| {
            if (self.in_flight.fetchRemove(job.key)) |removed| self.allocator.free(removed.key);
        }
        queue.clearRetainingCapacity();
    }

    /// Stop and drain the decoder before switching themes. Consumers can
    /// keep using pinned rasters until they publish replacements.
    pub fn reconfigure(self: *IconService, cfg: icon_theme.Config) !void {
        var transferred = false;
        const name = try self.allocator.dupe(u8, cfg.theme_name);
        errdefer if (!transferred) self.allocator.free(name);
        const root = try self.allocator.dupe(u8, cfg.override_root);
        errdefer if (!transferred) self.allocator.free(root);
        self.lock();
        self.running = false;
        self.dropQueuedLocked(&self.job_queue_essential);
        self.dropQueuedLocked(&self.job_queue_speculative);
        self.broadcast();
        self.unlock();
        if (self.thread) |thread| thread.join();
        self.thread = null;
        self.drainCompletions();
        self.invalidateAll();
        icon_theme.forgetParsedThemes(icon_cache.gpa);
        if (self.owns_config) {
            self.allocator.free(self.cfg.theme_name);
            self.allocator.free(self.cfg.override_root);
        }
        self.cfg = cfg;
        self.cfg.theme_name = name;
        self.cfg.override_root = root;
        self.owns_config = true;
        transferred = true;
        self.running = true;
        self.thread = std.Thread.spawn(.{}, run, .{self}) catch |err| {
            self.running = false;
            return err;
        };
    }

    /// Forget published names and reclaim unpinned rasters. Reuse the ID
    /// records for pinned rasters so this transition needs no allocation.
    pub fn invalidateAll(self: *IconService) void {
        var iterator = self.published.iterator();
        while (iterator.next()) |record| {
            const published = record.value_ptr.*;
            if (published.entry) |entry| {
                if (published.refcount == 0) {
                    _ = self.ids.remove(entry.id);
                    self.pixel_allocator.free(entry.pixels);
                } else {
                    self.ids.getPtr(entry.id).?.* = .{ .retired = .{
                        .pixels = entry.pixels,
                        .refcount = published.refcount,
                    } };
                }
            }
            self.allocator.free(record.key_ptr.*);
        }
        self.published.clearRetainingCapacity();
        self.unpinned_bytes = 0;
    }

    /// Compositor-thread only. Icons may have been installed or removed
    /// (an application appeared at runtime): forget every cached miss and
    /// have the worker re-read the theme directories on its next lookup.
    /// Found icons, pinned or not, stay published. Never blocks.
    pub fn refreshInstalled(self: *IconService) void {
        icon_theme.invalidateInstalled();
        self.installed_epoch += 1;
        var misses: std.ArrayList([]const u8) = .empty;
        defer misses.deinit(self.allocator);
        var iterator = self.published.iterator();
        while (iterator.next()) |item| {
            if (item.value_ptr.entry == null) misses.append(self.allocator, item.key_ptr.*) catch break;
        }
        for (misses.items) |key| self.evictKey(key);
    }

    /// Pin a raster across eviction and theme changes. A released ID that
    /// no longer has a raster is ignored.
    pub fn acquire(self: *IconService, id: u64) void {
        const record = self.ids.getPtr(id) orelse return;
        switch (record.*) {
            .published => |key| {
                const entry = self.published.getPtr(key).?;
                if (entry.refcount == 0) self.unpinned_bytes -= entry.bytes;
                entry.refcount +|= 1;
            },
            .retired => |*raster| raster.refcount +|= 1,
        }
    }

    /// Active rasters re-enter the LRU on their final release. Retired
    /// rasters have no current lookup key and are reclaimed immediately.
    pub fn release(self: *IconService, id: u64) void {
        const record = self.ids.getPtr(id) orelse return;
        switch (record.*) {
            .published => |key| {
                const entry = self.published.getPtr(key).?;
                if (entry.refcount == 0) return;
                entry.refcount -= 1;
                if (entry.refcount == 0) {
                    entry.last_used = self.nextTouch();
                    self.unpinned_bytes += entry.bytes;
                    self.evictOverBudget();
                }
            },
            .retired => |*raster| {
                raster.refcount -= 1;
                if (raster.refcount == 0) {
                    self.pixel_allocator.free(raster.pixels);
                    _ = self.ids.remove(id);
                }
            },
        }
    }

    /// Called from the compositor's eventfd wake handler. Moves finished
    /// work into `published`; does not itself know or care which consumer
    /// wanted it — the caller is expected to re-`request()` from every
    /// still-live consumer afterward (cheap: existing per-consumer memoing
    /// makes an unchanged re-request a no-op).
    pub fn drainCompletions(self: *IconService) void {
        var discard: [8]u8 = undefined;
        _ = c.read(self.eventfd, &discard, discard.len);

        while (true) {
            self.lock();
            if (self.result_queue.items.len == 0) {
                self.unlock();
                return;
            }
            const res = self.result_queue.orderedRemove(0);
            self.unlock();

            self.lock();
            const removed = self.in_flight.fetchRemove(res.key);
            self.unlock();

            // Every job is enqueued through `enqueue`, which inserts into
            // `in_flight` before it's ever queued, so this should always
            // hit. If it doesn't, `res.key`'s true owner is unknown — drop
            // it (freeing any decoded raster) rather than risk a double
            // free by guessing. This is also the "stale completion" path: a
            // completion whose in-flight record is already gone is dropped,
            // never published.
            const removed_entry = removed orelse {
                log.err("drainCompletions: completed key missing from in_flight: {s}", .{res.key});
                if (res.decoded == .ready) self.pixel_allocator.free(res.decoded.ready.pixels);
                continue;
            };
            // A miss from before `refreshInstalled` may be the very icon that
            // just arrived: don't remember it; the re-request decodes again.
            const decoded: Decoded = if (res.decoded == .missing and res.epoch != self.installed_epoch) .failed else res.decoded;
            self.publish(removed_entry.key, decoded, res.decode_ns);
        }
    }

    fn enqueue(self: *IconService, key: []const u8, priority: Priority) void {
        self.lock();
        defer self.unlock();
        if (!self.running) return; // stopping: reject new work (step 10)
        if (self.in_flight.contains(key)) return;

        const owned = self.allocator.dupe(u8, key) catch return;
        self.in_flight.put(self.allocator, owned, {}) catch {
            self.allocator.free(owned);
            return;
        };
        const queue = switch (priority) {
            .essential => &self.job_queue_essential,
            .speculative => &self.job_queue_speculative,
        };
        queue.append(self.allocator, .{ .key = owned, .epoch = self.installed_epoch }) catch {
            // `owned` stays parked in `in_flight` forever (freed at
            // `deinit`); allocation failure here is already an exceptional,
            // low-memory condition, not something to special-case further.
            return;
        };
        stats.recordIconQueueDepth(self.job_queue_essential.items.len + self.job_queue_speculative.items.len);
        self.signal();
    }

    fn publish(self: *IconService, owned_key: []const u8, decoded: Decoded, decode_ns: u64) void {
        switch (decoded) {
            .failed => {
                // Transient: don't cache a permanent miss; let a future
                // request()/prefetch() for the same key retry the decode.
                self.allocator.free(owned_key);
                stats.recordIconDecode(decode_ns, 0);
            },
            .missing => {
                self.insertPublished(owned_key, null, 0);
                stats.recordIconDecode(decode_ns, 0);
            },
            .ready => |done| {
                const bytes = done.pixels.len * @sizeOf(u32);
                self.insertPublished(owned_key, done, bytes);
                stats.recordIconDecode(decode_ns, bytes);
            },
        }
    }

    fn insertPublished(self: *IconService, owned_key: []const u8, raw: ?icon_cache.Entry, bytes: usize) void {
        var committed = false;
        defer if (!committed) {
            self.allocator.free(owned_key);
            if (raw) |raster| self.pixel_allocator.free(raster.pixels);
        };
        if (self.published.contains(owned_key)) return;
        self.published.ensureUnusedCapacity(self.allocator, 1) catch return;
        if (raw != null) self.ids.ensureUnusedCapacity(self.allocator, 1) catch return;

        const entry: ?Entry = if (raw) |raster| blk: {
            const id = self.next_id;
            self.next_id += 1;
            self.ids.putAssumeCapacityNoClobber(id, .{ .published = owned_key });
            break :blk .{ .id = id, .pixels = raster.pixels, .size = raster.size };
        } else null;

        self.published.putAssumeCapacityNoClobber(owned_key, .{
            .entry = entry,
            .bytes = bytes,
            .last_used = self.nextTouch(),
        });
        self.unpinned_bytes += bytes;
        committed = true;
        self.evictOverBudget();
    }

    // Step 8: byte-based LRU eviction of unpinned rasters. Pinned entries
    // (refcount > 0) are never chosen and are excluded from
    // `unpinned_bytes`, so a full cache never touches a currently-displayed
    // icon — it only stops growing and starts reclaiming the least-recently
    // touched unpinned ones. A `null` (permanently-missing) entry has
    // `bytes == 0` and is skipped: evicting it wouldn't reclaim anything,
    // and it'll just get re-decoded (to the same `null`) on next request.
    fn evictOverBudget(self: *IconService) void {
        while (self.unpinned_bytes > speculative_budget_bytes) {
            var victim: ?[]const u8 = null;
            var victim_last_used: u64 = std.math.maxInt(u64);
            var iterator = self.published.iterator();
            while (iterator.next()) |item| {
                if (item.value_ptr.refcount != 0 or item.value_ptr.bytes == 0) continue;
                if (item.value_ptr.last_used < victim_last_used) {
                    victim_last_used = item.value_ptr.last_used;
                    victim = item.key_ptr.*;
                }
            }
            const key = victim orelse return; // nothing left that's safe to evict
            self.evictKey(key);
        }
    }

    fn evictKey(self: *IconService, key: []const u8) void {
        const removed = self.published.fetchRemove(key) orelse return;
        if (removed.value.entry) |entry| {
            self.pixel_allocator.free(entry.pixels);
            _ = self.ids.remove(entry.id);
        }
        self.unpinned_bytes -= removed.value.bytes;
        self.allocator.free(removed.key);
    }

    fn resolveOne(cfg: icon_theme.Config, io: Io, key: []const u8) Decoded {
        const colon = std.mem.indexOfScalar(u8, key, ':') orelse return .missing;
        const size_px = std.fmt.parseInt(i32, key[0..colon], 10) catch return .missing;
        const name = key[colon + 1 ..];
        const result = icon_cache.lookup(cfg, io, name, size_px) catch |err| {
            log.warn("resolveOne: transient icon lookup failure for '{s}': {}", .{ name, err });
            return .failed;
        };
        return if (result) |entry| .{ .ready = entry } else .missing;
    }

    fn run(self: *IconService) void {
        while (true) {
            self.lock();
            while (self.running and self.job_queue_essential.items.len == 0 and self.job_queue_speculative.items.len == 0) {
                self.wait();
            }
            if (!self.running and self.job_queue_essential.items.len == 0 and self.job_queue_speculative.items.len == 0) {
                self.unlock();
                return;
            }
            // Essential (visible/newly-mapped) work always drains ahead of
            // speculative prefetch (step 5).
            const job = if (self.job_queue_essential.items.len != 0)
                self.job_queue_essential.orderedRemove(0)
            else
                self.job_queue_speculative.orderedRemove(0);
            self.unlock();

            const started = stats.nowNs();
            const decoded = resolveOne(self.cfg, self.io, job.key);
            const decode_ns = stats.nowNs() -% started;

            self.lock();
            self.result_queue.append(self.allocator, .{ .key = job.key, .decoded = decoded, .decode_ns = decode_ns, .epoch = job.epoch }) catch |err| {
                log.err("run: could not queue icon result: {}", .{err});
                if (decoded == .ready) self.pixel_allocator.free(decoded.ready.pixels);
                if (self.in_flight.fetchRemove(job.key)) |entry| self.allocator.free(entry.key);
            };
            self.unlock();

            const val: u64 = 1;
            _ = c.write(self.eventfd, std.mem.asBytes(&val), @sizeOf(u64));
        }
    }
};

test {
    _ = @import("icon_service_tests.zig");
}
