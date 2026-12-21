//! The Git side of a window's listing, on a thread of its own. The listing
//! worker publishes a folder as soon as it is read and hands the Git scan to
//! this thread, so a slow or huge repository never holds the folder back.
//!
//! One job slot, latest wins: a rescan or another folder replaces a waiting
//! job, and a running scan asks between Git processes whether it is still
//! wanted (`git.Limits`), so leaving a folder stops it. A scan has one time
//! budget for all its processes. Results go to `Worker.pending_git`; the
//! window takes them (`Worker.takeGit`) and merges them by name. The paths to
//! watch go to the listing worker, which owns the watcher.

const std = @import("std");
const c = @import("c_gfx");
const git = @import("git.zig");
const collation = @import("collation.zig");
const worker_mod = @import("worker.zig");
const worker_scan = @import("worker_scan.zig");
const Worker = worker_mod.Worker;
const GitResult = worker_mod.GitResult;
const Allocator = std.mem.Allocator;

/// The time a whole scan may take: status, branches, line counts and the
/// rest together.
pub const budget_ms: i64 = 8000;

pub const Job = struct {
    request_id: u64,
    /// As the window spelled it; owned.
    dir: []u8,
    show_hidden: bool,
    /// The listing's collation, so changed-file rows sort with it. Owned.
    collation_name: []u8,

    pub fn deinit(self: *Job, allocator: Allocator) void {
        allocator.free(self.dir);
        allocator.free(self.collation_name);
    }
};

/// What the listing worker publishes with a folder, before Git runs: `none`
/// outside repositories (Git never runs for those), or a provisional
/// `loading` result naming the repository root found by its `.git`, so the
/// window keeps its Git layout until the scan answers. Null for locations
/// that are not folders (archives, Recent).
pub fn initial(mem_dir: []const u8, request_id: u64) ?*GitResult {
    const result = GitResult.create(request_id, mem_dir) catch return null;
    const mem = result.arena.allocator();
    if (!@import("install_paths").git_integration) return result;
    const canonical = canonicalPath(mem, mem_dir) orelse {
        result.state = .none;
        return result;
    };
    const root = (git.markerRoot(mem, canonical) catch null) orelse {
        result.state = .none;
        result.writable_local = worker_scan.writableLocal(mem, mem_dir);
        return result;
    };
    result.state = .loading;
    result.repository = .{ .root = root, .directory = canonical };
    return result;
}

fn canonicalPath(mem: Allocator, path: []const u8) ?[]const u8 {
    const path_z = mem.dupeSentinel(u8, path, 0) catch return null;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (c.realpath(path_z, &buf) == null) return null;
    return mem.dupe(u8, std.mem.sliceTo(&buf, 0)) catch null;
}

/// Replaces the waiting job, if any, and wakes the thread.
pub fn queue(w: *Worker, request_id: u64, dir: []const u8, show_hidden: bool, collation_name: []const u8) void {
    const a = w.allocator;
    const owned_dir = a.dupe(u8, dir) catch return;
    const owned_collation = a.dupe(u8, collation_name) catch {
        a.free(owned_dir);
        return;
    };
    _ = c.pthread_mutex_lock(&w.mutex);
    if (w.git_job) |*old| old.deinit(a);
    w.git_job = .{ .request_id = request_id, .dir = owned_dir, .show_hidden = show_hidden, .collation_name = owned_collation };
    _ = c.pthread_mutex_unlock(&w.mutex);
    Worker.notify(w.git_wake);
}

/// Drops a waiting job: the folder is not in a repository after all.
pub fn cancel(w: *Worker) void {
    _ = c.pthread_mutex_lock(&w.mutex);
    defer _ = c.pthread_mutex_unlock(&w.mutex);
    if (w.git_job) |*old| old.deinit(w.allocator);
    w.git_job = null;
}

pub fn run(w: *Worker) void {
    while (!w.stop.load(.acquire)) {
        var fds = [1]c.struct_pollfd{.{ .fd = w.git_wake, .events = c.POLLIN, .revents = 0 }};
        _ = c.poll(&fds, 1, -1);
        var count: u64 = 0;
        _ = c.read(w.git_wake, &count, @sizeOf(u64));
        while (!w.stop.load(.acquire)) {
            var job = take(w) orelse break;
            defer job.deinit(w.allocator);
            scan(w, &job);
        }
    }
}

fn take(w: *Worker) ?Job {
    _ = c.pthread_mutex_lock(&w.mutex);
    defer _ = c.pthread_mutex_unlock(&w.mutex);
    const job = w.git_job;
    w.git_job = null;
    return job;
}

/// Whether `job` still describes what the window shows: the same request and
/// folder, no newer job waiting (when `newer_cancels`), not stopping.
fn current(w: *Worker, job: *const Job, newer_cancels: bool) bool {
    if (w.stop.load(.acquire)) return false;
    _ = c.pthread_mutex_lock(&w.mutex);
    defer _ = c.pthread_mutex_unlock(&w.mutex);
    if (newer_cancels and w.git_job != null) return false;
    return w.request_id == job.request_id and std.mem.eql(u8, w.current_dir, job.dir);
}

const Check = struct {
    worker: *Worker,
    job: *const Job,

    fn canceled(context: *anyopaque) bool {
        const self: *Check = @ptrCast(@alignCast(context));
        return !current(self.worker, self.job, true);
    }
};

fn scan(w: *Worker, job: *const Job) void {
    const result = GitResult.create(job.request_id, job.dir) catch return;
    var published = false;
    defer if (!published) result.destroy();
    const mem = result.arena.allocator();

    var check: Check = .{ .worker = w, .job = job };
    const limits: git.Limits = .{ .deadline_ms = git.nowMs() + budget_ms, .context = &check, .canceled = Check.canceled };
    const found = git.detectWithin(mem, w.io, w.environ, job.dir, &limits) catch return;
    switch (found) {
        .none => {
            result.state = .none;
            result.writable_local = worker_scan.writableLocal(mem, job.dir);
        },
        .unavailable => |why| {
            result.state = .unavailable;
            result.unavailable = why;
            if (canonicalPath(mem, job.dir)) |canonical| {
                result.root = (git.markerRoot(mem, canonical) catch null) orelse canonical;
            }
        },
        .repository => |repo| {
            result.state = .repository;
            result.repository = repo;
            var owners: std.AutoHashMapUnmanaged(c.uid_t, []const u8) = .empty;
            var associations = @import("associations.zig").Resolver.init(mem, w.io, w.environ);
            defer associations.deinit();
            result.changed = worker_scan.changedItems(mem, repo, job.dir, job.show_hidden, &owners, &associations, &result.changed_truncated);
            result.missing = worker_scan.missingItems(mem, repo, job.dir, job.show_hidden);
            var locale = collation.Locale.init(job.collation_name) orelse collation.Locale.init("C").?;
            defer locale.deinit();
            worker_scan.addKeys(&locale, mem, result.changed) catch {
                result.changed = &.{};
                result.changed_truncated = false;
            };
            worker_scan.addKeys(&locale, mem, result.missing) catch {
                result.missing = &.{};
            };
        },
    }

    // What the listing worker should watch: the repository's metadata, or
    // nothing. Copied, since the window may free the result at any time.
    const watch = watchPaths(w.allocator, if (result.repository) |repo| repo.watch_paths else &.{}) orelse return;
    _ = c.pthread_mutex_lock(&w.mutex);
    // A finished scan of the folder the window shows is worth publishing
    // even when a rescan has been queued behind it.
    const wanted = !w.stop.load(.acquire) and w.request_id == job.request_id and std.mem.eql(u8, w.current_dir, job.dir);
    const old = if (wanted) w.pending_git else null;
    const old_watch = if (wanted) w.git_watch_request else null;
    if (wanted) {
        w.pending_git = result;
        w.git_watch_request = watch;
        published = true;
    }
    _ = c.pthread_mutex_unlock(&w.mutex);
    if (!wanted) {
        Worker.freePaths(w.allocator, watch);
        return;
    }
    if (old) |previous| previous.destroy();
    if (old_watch) |paths| Worker.freePaths(w.allocator, paths);
    Worker.notify(w.wake_main);
    w.signal();
}

fn watchPaths(a: Allocator, paths: []const []const u8) ?[][]u8 {
    const list = a.alloc([]u8, paths.len) catch return null;
    for (paths, 0..) |path, i| {
        list[i] = a.dupe(u8, path) catch {
            for (list[0..i]) |done| a.free(done);
            a.free(list);
            return null;
        };
    }
    return list;
}

test {
    _ = @import("worker_git_tests.zig");
}
