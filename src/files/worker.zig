const std = @import("std");
const tr = @import("i18n").tr;
const archive = @import("archive.zig");
const appimage = @import("appimage.zig");
const c = @import("c_gfx");
const platform = @import("platform");
const theme = @import("../icon_theme.zig");
const icon_warmup = @import("icon_warmup.zig");
const icons = @import("../icon_cache.zig");
const git = @import("git.zig");
const recent = @import("recent.zig");
const collation = @import("collation.zig");
const Allocator = std.mem.Allocator;

pub const Item = struct {
    /// lstat identity used to keep selection on the same directory entry.
    entry_key: ?@import("sizetree.zig").Key = null,
    directory_key: ?@import("sizetree.zig").Key = null,
    git_status: git.Status = .clean,
    git_lines: ?git.LineCounts = null,
    missing: bool = false,
    name: []const u8,
    /// Path relative to the listed folder, for the flat list of changed files.
    label: []const u8 = "",
    name_key: ?[]const u8 = null,
    label_key: ?[]const u8 = null,
    path: []const u8,
    is_dir: bool,
    is_symlink: bool,
    is_broken: bool,
    bytes: i64,
    mtime: i64,
    opened: i64 = 0,
    mode: c.mode_t = 0,
    owner_uid: c.uid_t = 0,
    owner: []const u8 = "",
    icon_name: []const u8,
    icon_candidates: []const []const u8 = &.{},
};

/// Git metadata changes also request a listing refresh. Keep these watches
/// separate from the pathname watch: inotify merges watches of one inode.
const GitChanges = struct {
    changed: bool = false,

    fn event(self: *GitChanges, ev: platform.watch.Event) void {
        if (ev.flags.isChange()) self.changed = true;
    }
};

/// What a folder is to Git. `loading`: inside a repository whose scan has not
/// answered yet; its result holds a provisional repository (the root, no
/// branches or changes) so the window keeps its Git layout meanwhile.
pub const GitState = enum { none, loading, repository, unavailable };

/// The Git side of a listed folder. Published apart from the listing
/// (`worker_git.zig` scans it on its own thread), so a slow repository never
/// holds the folder back; the window merges the two by name.
pub const GitResult = struct {
    arena: std.heap.ArenaAllocator,
    request_id: u64,
    /// The listing's directory, spelled as the window asked for it.
    dir: []const u8,
    state: GitState = .none,
    /// Null for `none` and `unavailable`.
    repository: ?git.Repository = null,
    /// For `unavailable`: why, and where the repository starts (found by
    /// its `.git`), so the Git card can name it and say what to do.
    unavailable: ?git.Unavailable = null,
    root: []const u8 = "",
    /// The folder may be written and is on a local disk, not a network or
    /// FUSE mount. Only such folders are offered "Initialize Git repository".
    writable_local: bool = false,
    /// Every changed file below the folder, at any depth: the Git view's flat
    /// list. Empty outside repositories.
    changed: []Item = &.{},
    /// More files changed than `max_changed_rows`; `changed` is cut short.
    changed_truncated: bool = false,
    /// Tracked files gone from the folder itself, one informational row each.
    /// The window drops a row whose name the listing has.
    missing: []Item = &.{},

    pub fn create(request_id: u64, dir: []const u8) !*GitResult {
        const self = try std.heap.c_allocator.create(GitResult);
        self.* = .{ .arena = std.heap.ArenaAllocator.init(std.heap.c_allocator), .request_id = request_id, .dir = "" };
        errdefer self.destroy();
        self.dir = try self.arena.allocator().dupe(u8, dir);
        return self;
    }

    pub fn destroy(self: *GitResult) void {
        self.arena.deinit();
        std.heap.c_allocator.destroy(self);
    }
};

pub const Snapshot = struct {
    hidden_entries: []const u8 = "",
    arena: std.heap.ArenaAllocator,
    request_id: u64,
    dir: []const u8,
    items: []Item,
    err_msg: ?[]const u8 = null,
    /// Published with this listing, when the window should replace its Git
    /// result: entering a folder (`none`, or `loading` inside a repository).
    /// Null on a rescan of the same repository folder, whose result stays
    /// until `worker_git.zig` publishes the next. Owned until applied.
    git: ?*GitResult = null,
    collation_name: []const u8 = "C",

    pub fn destroy(self: *Snapshot) void {
        if (self.git) |git_value| git_value.destroy();
        self.arena.deinit();
        std.heap.c_allocator.destroy(self);
    }
};

pub const Worker = struct {
    allocator: Allocator,
    io: std.Io,
    environ: std.process.Environ,
    theme_cfg: theme.Config,
    /// Accessed only by the directory worker; snapshots own transformed keys.
    collate: collation.Locale,
    mutex: c.pthread_mutex_t = undefined,
    thread: ?std.Thread = null,
    stop: std.atomic.Value(bool) = .init(false),
    rescan_requested: std.atomic.Value(bool) = .init(true),

    scrollbar_width: std.atomic.Value(u32) = .init(@bitCast(@as(f32, 8))),

    animation_settings: @import("ui").anim.Settings = .{},
    /// Latest theme from `Settings.poll`; null once the app has taken it.
    theme: ?@import("app_kit").settings.ThemeUpdate = null,

    // State protected by mutex
    current_dir: []u8,
    archive_len: usize = 0,
    show_hidden: bool = false,
    request_id: u64 = 1,
    pending_snapshot: ?*Snapshot = null,
    icon_request: ?icon_warmup.Request = null,
    /// The Git thread (`worker_git.zig`): its job slot, latest wins, and
    /// what it publishes. Under `mutex`.
    git_thread: ?std.Thread = null,
    git_job: ?@import("worker_git.zig").Job = null,
    git_wake: c_int = -1,
    pending_git: ?*GitResult = null,
    /// Paths the Git thread asks the worker to watch for its repository; the
    /// worker owns the watcher. Null when nothing changed.
    git_watch_request: ?[][]u8 = null,
    history_actions: std.ArrayList(HistoryAction) = .empty,
    theme_installs: std.ArrayList([]u8) = .empty,
    theme_notice: ?[]u8 = null,
    application_pending: ?[]u8 = null,
    application_busy: bool = false,
    application_notice: ?appimage.Notice = null,
    history_notice: ?HistoryNotice = null,
    /// Whether the shared Recent history contains any entries.
    recent_entries_available: std.atomic.Value(bool) = .init(true),
    pending_auto_sizes: ?bool = null,
    auto_sizes_saved: ?bool = null,
    /// Signaled after each request so the worker sleeps between them
    /// instead of polling on an 80 ms clock.
    wake: c_int = -1,
    /// Signaled when a snapshot or setting is published, so the Wayland
    /// thread can block instead of polling for them.
    wake_main: c_int = -1,

    const HistoryAction = union(enum) {
        record: []u8,
        forget: []u8,
        clear,
    };

    pub const HistoryNotice = struct {
        failed: bool,
        clear: bool,
    };

    pub fn init(allocator: Allocator, io: std.Io, environ: std.process.Environ, initial_dir: []const u8) !*Worker {
        const self = try allocator.create(Worker);
        errdefer allocator.destroy(self);

        const theme_cfg = try theme.resolveConfig(allocator, environ);
        errdefer {
            for (theme_cfg.base_dirs) |dir| allocator.free(dir);
            allocator.free(theme_cfg.base_dirs);
        }

        self.* = .{
            .allocator = allocator,
            .io = io,
            .environ = environ,
            .theme_cfg = theme_cfg,
            .current_dir = try allocator.dupe(u8, initial_dir),
            .collate = collation.Locale.fromPreferences("", environ),
        };
        errdefer self.collate.deinit();

        if (c.pthread_mutex_init(&self.mutex, null) != 0) return error.MutexInitFailed;
        errdefer _ = c.pthread_mutex_destroy(&self.mutex);
        self.wake = c.eventfd(0, c.EFD_CLOEXEC | c.EFD_NONBLOCK);
        if (self.wake < 0) return error.EventFdFailed;
        errdefer _ = c.close(self.wake);
        self.wake_main = c.eventfd(0, c.EFD_CLOEXEC | c.EFD_NONBLOCK);
        if (self.wake_main < 0) return error.EventFdFailed;
        errdefer _ = c.close(self.wake_main);
        self.git_wake = c.eventfd(0, c.EFD_CLOEXEC | c.EFD_NONBLOCK);
        if (self.git_wake < 0) return error.EventFdFailed;
        errdefer _ = c.close(self.git_wake);

        if (@import("install_paths").git_integration) {
            self.git_thread = try std.Thread.spawn(.{}, @import("worker_git.zig").run, .{self});
        }
        errdefer if (self.git_thread) |git_thread| {
            self.stop.store(true, .release);
            notify(self.git_wake);
            git_thread.join();
        };
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }

    /// Asks the thread to stop and returns at once (`reaper.retire`).
    pub fn requestStop(self: *Worker) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        self.stop.store(true, .release);
        _ = c.pthread_mutex_unlock(&self.mutex);
        self.signal();
        notify(self.git_wake);
    }

    pub fn deinit(self: *Worker) void {
        self.requestStop();
        if (self.thread) |thread| thread.join();
        if (self.git_thread) |git_thread| git_thread.join();
        self.collate.deinit();
        _ = c.close(self.wake);
        _ = c.close(self.wake_main);
        _ = c.close(self.git_wake);
        if (self.pending_snapshot) |pending_snapshot| pending_snapshot.destroy();
        if (self.icon_request) |request| request.deinit(self.allocator);
        if (self.pending_git) |pending_git| pending_git.destroy();
        if (self.git_job) |*job| job.deinit(self.allocator);
        if (self.git_watch_request) |paths| freePaths(self.allocator, paths);
        if (self.theme) |theme_value| theme_value.deinit();
        for (self.history_actions.items) |action| switch (action) {
            .record, .forget => |path| self.allocator.free(path),
            .clear => {},
        };
        self.history_actions.deinit(self.allocator);
        for (self.theme_installs.items) |install| self.allocator.free(install);
        self.theme_installs.deinit(self.allocator);
        if (self.theme_notice) |notice| self.allocator.free(notice);
        if (self.application_pending) |pending| self.allocator.free(pending);

        for (self.theme_cfg.base_dirs) |dir| self.allocator.free(dir);
        self.allocator.free(self.theme_cfg.base_dirs);
        self.allocator.free(self.current_dir);
        _ = c.pthread_mutex_destroy(&self.mutex);
        self.allocator.destroy(self);
    }

    /// Called for every frame, so it only copies when something changed.
    pub fn requestIcons(self: *Worker, cfg: theme.Config, size: i32) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        if (self.icon_request) |request| {
            if (request.eql(cfg, size)) return;
            request.deinit(self.allocator);
        }
        self.icon_request = icon_warmup.Request.init(self.allocator, cfg, size) catch null;
    }

    fn loadIcons(self: *Worker, items: []const Item) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        const request: ?icon_warmup.Request = if (self.icon_request) |current|
            icon_warmup.Request.init(self.allocator, current.cfg, current.size) catch null
        else
            null;
        _ = c.pthread_mutex_unlock(&self.mutex);
        const wanted = request orelse return;
        defer wanted.deinit(self.allocator);
        wanted.load(self.io, items);
    }

    pub fn navigateTo(self: *Worker, new_dir: []const u8, show_hidden: bool) u64 {
        return self.navigateLocation(new_dir, show_hidden, 0);
    }

    pub fn installTheme(self: *Worker, path: []const u8) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        const owned = self.allocator.dupe(u8, path) catch return;
        self.theme_installs.append(self.allocator, owned) catch {
            self.allocator.free(owned);
            return;
        };
        self.signal();
    }
    pub fn takeThemeNotice(self: *Worker) ?[]u8 {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        const notice = self.theme_notice;
        self.theme_notice = null;
        return notice;
    }
    fn processTheme(self: *Worker, path: []const u8) void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const mem = arena.allocator();
        const exe_dir = std.process.executableDirPathAlloc(self.io, mem) catch return;
        const helper = std.fs.path.join(mem, &.{ exe_dir, "rediwm-theme" }) catch return;
        const result = std.process.run(mem, self.io, .{ .argv = &.{ helper, "install", path }, .stdout_limit = .limited(4096), .stderr_limit = .limited(16384), .timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } } }) catch return;
        const success = result.term == .exited and result.term.exited == 0;
        const message = self.allocator.dupe(u8, if (success) tr("Theme installed. Choose it in Settings → Appearance.") else result.stderr) catch return;
        _ = c.pthread_mutex_lock(&self.mutex);
        if (self.theme_notice) |old| self.allocator.free(old);
        self.theme_notice = message;
        _ = c.pthread_mutex_unlock(&self.mutex);
        notify(self.wake_main);
    }

    pub fn saveAutoFolderSizes(self: *Worker, on: bool) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        self.pending_auto_sizes = on;
        _ = c.pthread_mutex_unlock(&self.mutex);
        self.signal();
    }

    fn writeAutoFolderSizes(self: *Worker, path: ?[]const u8) ?bool {
        _ = c.pthread_mutex_lock(&self.mutex);
        const pending = self.pending_auto_sizes;
        self.pending_auto_sizes = null;
        _ = c.pthread_mutex_unlock(&self.mutex);
        const on = pending orelse return null;
        @import("config").setting_save.saveFilesAutoFolderSizes(self.allocator, self.io, path orelse "", on) catch |err| {
            std.log.warn("could not save Files automatic folder sizes: {}", .{err});
            return false;
        };
        return true;
    }

    pub fn recordOpened(self: *Worker, path: []const u8) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        if (self.stop.load(.acquire)) return;
        const owned = self.allocator.dupe(u8, path) catch return;
        self.history_actions.append(self.allocator, .{ .record = owned }) catch {
            self.allocator.free(owned);
            return;
        };
        self.signal();
    }

    /// The caller retains its selection; the worker owns this copy.
    pub fn forgetRecent(self: *Worker, target: []const u8) !void {
        if (!std.fs.path.isAbsolute(target)) return error.InvalidPath;
        const owned = try self.allocator.dupe(u8, target);
        errdefer self.allocator.free(owned);
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        if (self.stop.load(.acquire)) return error.WorkerStopping;
        try self.history_actions.append(self.allocator, .{ .forget = owned });
        self.signal();
    }

    pub fn clearRecent(self: *Worker) !void {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        if (self.stop.load(.acquire)) return error.WorkerStopping;
        try self.history_actions.append(self.allocator, .clear);
        self.signal();
    }

    pub fn takeHistoryNotice(self: *Worker) ?HistoryNotice {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        const notice = self.history_notice;
        self.history_notice = null;
        return notice;
    }

    pub fn recentEntriesAvailable(self: *Worker) bool {
        return self.recent_entries_available.load(.acquire);
    }

    fn refreshRecentAvailability(self: *Worker) void {
        const entries = recent.read(self.allocator, self.io, self.environ) catch return;
        defer {
            for (entries) |entry| self.allocator.free(entry.path);
            self.allocator.free(entries);
        }
        self.recent_entries_available.store(entries.len != 0, .release);
        notify(self.wake_main);
    }

    fn finishHistory(self: *Worker, action: HistoryAction, failed: bool) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        mergeHistoryNotice(&self.history_notice, .{
            .failed = failed,
            .clear = action == .clear,
        });
        if (!failed) {
            self.request_id += 1;
            self.rescan_requested.store(true, .release);
        }
        _ = c.pthread_mutex_unlock(&self.mutex);
        if (!failed) self.signal();
        notify(self.wake_main);
    }

    pub fn addApplication(self: *Worker, path: []const u8) !void {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        if (self.application_busy) return error.Busy;
        self.application_pending = try self.allocator.dupe(u8, path);
        self.application_busy = true;
        self.signal();
    }

    pub fn takeApplicationNotice(self: *Worker) ?appimage.Notice {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        const notice = self.application_notice;
        self.application_notice = null;
        if (notice != null) self.application_busy = false;
        return notice;
    }

    fn processApplication(self: *Worker, path: []const u8) void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const notice: appimage.Notice = if (appimage.install(arena.allocator(), self.io, self.environ, path))
            .{ .message = tr("Added to applications. Keep the AppImage in its current location.") }
        else |err|
            .{ .message = appimage.message(err), .failed = true };
        _ = c.pthread_mutex_lock(&self.mutex);
        self.application_notice = notice;
        _ = c.pthread_mutex_unlock(&self.mutex);
        notify(self.wake_main);
    }

    pub fn navigateLocation(self: *Worker, new_dir: []const u8, show_hidden: bool, archive_len: usize) u64 {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        const owned = self.allocator.dupe(u8, new_dir) catch return self.request_id;
        self.allocator.free(self.current_dir);
        self.current_dir = owned;
        self.archive_len = archive_len;
        self.show_hidden = show_hidden;
        self.request_id += 1;
        self.rescan_requested.store(true, .release);
        self.signal();
        return self.request_id;
    }

    pub fn refresh(self: *Worker) u64 {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);

        self.request_id += 1;
        self.rescan_requested.store(true, .release);
        self.signal();
        return self.request_id;
    }

    pub fn setShowHidden(self: *Worker, show: bool) u64 {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);

        self.show_hidden = show;
        self.request_id += 1;
        self.rescan_requested.store(true, .release);
        self.signal();
        return self.request_id;
    }

    pub fn signal(self: *Worker) void {
        notify(self.wake);
    }

    pub fn notify(fd: c_int) void {
        const one: u64 = 1;
        _ = c.write(fd, &one, @sizeOf(u64));
    }

    /// Clears `wake_main` after the Wayland thread's poll saw it readable.
    pub fn drainMain(self: *Worker) void {
        var count: u64 = 0;
        _ = c.read(self.wake_main, &count, @sizeOf(u64));
    }

    /// The Git thread's latest result, for the window to merge.
    pub fn takeGit(self: *Worker) ?*GitResult {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        const result = self.pending_git;
        self.pending_git = null;
        return result;
    }

    pub fn freePaths(allocator: Allocator, paths: [][]u8) void {
        for (paths) |path| allocator.free(path);
        allocator.free(paths);
    }

    pub fn takeSnapshot(self: *Worker) ?*Snapshot {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);

        const snap = self.pending_snapshot;
        self.pending_snapshot = null;
        return snap;
    }

    fn run(self: *Worker) void {
        self.refreshRecentAvailability();
        var settings: @import("app_kit").settings.Settings = @import("app_kit").settings.Settings.init(self.allocator, self.environ) catch .{};
        defer settings.deinit(self.allocator);
        // Without file watching the watchers keep fd -1 and the loop polls.
        var dir_watcher = platform.watch.Watcher.init() catch platform.watch.Watcher{};
        defer dir_watcher.deinit();
        var git_watcher = if (@import("install_paths").git_integration)
            platform.watch.Watcher.init() catch platform.watch.Watcher{}
        else
            platform.watch.Watcher{};
        defer git_watcher.deinit();
        // Its own watcher: the browsed folder can be the config directory,
        // and leaving it must not drop the theme watch.
        var theme_watcher = platform.watch.Watcher.init() catch platform.watch.Watcher{};
        defer theme_watcher.deinit();
        if (theme_watcher.fd >= 0) settings.watch(theme_watcher);
        var theme_changed = true;

        var watched_dir: ?[]u8 = null;
        defer if (watched_dir) |dir| self.allocator.free(dir);

        var archive_cache: ArchiveCache = .{};
        defer archive_cache.clear(self.allocator);
        var dir_watch: platform.watch.PathWatch = .{};
        var rearm_listing = false;
        var listing_retry = false;
        var git_watches: [4]platform.watch.Watch = @splat(platform.watch.none);
        // The folder the window's Git result belongs to.
        var git_dir: ?[]u8 = null;
        defer if (git_dir) |dir| self.allocator.free(dir);

        while (true) {
            self.runQueued();
            const stopping = self.stop.load(.acquire);
            const saved = self.writeAutoFolderSizes(settings.config_path);
            if (stopping) {
                // Admission is closed. Drain any history commands accepted
                // after the previous batch was detached.
                self.runHistoryQueued();
                break;
            }
            const update = if (theme_changed or saved == true)
                settings.reload(self.allocator, self.io)
            else if (theme_watcher.fd < 0)
                settings.poll(self.allocator, self.io)
            else
                null;
            theme_changed = false;
            if (update) |theme_update| self.applyTheme(theme_update, settings.animations);
            if (saved) |ok| {
                _ = c.pthread_mutex_lock(&self.mutex);
                self.auto_sizes_saved = ok;
                _ = c.pthread_mutex_unlock(&self.mutex);
                notify(self.wake_main);
            }
            // Check if directory to watch changed
            var cur_dir: []u8 = undefined;
            var cur_show_hidden: bool = false;
            var cur_req_id: u64 = 0;
            var cur_archive_len: usize = 0;
            var scan_requested: bool = undefined;

            {
                _ = c.pthread_mutex_lock(&self.mutex);
                cur_dir = self.allocator.dupe(u8, self.current_dir) catch {
                    _ = c.pthread_mutex_unlock(&self.mutex);
                    _ = c.usleep(50 * 1000);
                    continue;
                };
                cur_show_hidden = self.show_hidden;
                cur_req_id = self.request_id;
                cur_archive_len = self.archive_len;
                // Consume the flag with the request it belongs to.
                scan_requested = self.rescan_requested.swap(false, .acq_rel);
                _ = c.pthread_mutex_unlock(&self.mutex);
            }
            defer self.allocator.free(cur_dir);

            const dir_changed = watched_dir == null or !std.mem.eql(u8, watched_dir.?, cur_dir);
            if (dir_changed) {
                dir_watch.reset(dir_watcher);
                if (watched_dir) |dir| self.allocator.free(dir);
                watched_dir = self.allocator.dupe(u8, cur_dir) catch null;
            }
            if (dir_changed or rearm_listing or (scan_requested and dir_watch.handle == platform.watch.none)) {
                rearm_listing = false;
                listing_retry = false;
                if (dir_watcher.fd >= 0 and watched_dir != null) {
                    const recent_path = if (recent.isLocation(cur_dir)) recent.path(self.allocator, self.environ) catch null else null;
                    defer if (recent_path) |path| self.allocator.free(path);
                    const watch_path = if (recent_path) |path| std.fs.path.dirname(path).? else if (cur_archive_len > 0) std.fs.path.dirname(cur_dir[0..cur_archive_len]) orelse "/" else watched_dir.?;
                    // Missing ordinary folders and first-run Recent data both
                    // follow the nearest existing ancestor until they return.
                    listing_retry = !dir_watch.arm(dir_watcher, watch_path);
                }
            }

            if (dir_changed or scan_requested) {
                self.publishScan(cur_dir, cur_show_hidden, cur_req_id, cur_archive_len, &archive_cache, &git_watcher, &git_watches, &git_dir);
            }
            self.takeGitWatches(&git_watcher, &git_watches);

            if (dir_watcher.fd >= 0 or git_watcher.fd >= 0) {
                var fds = [4]c.struct_pollfd{
                    .{ .fd = self.wake, .events = c.POLLIN, .revents = 0 },
                    .{ .fd = dir_watcher.fd, .events = c.POLLIN, .revents = 0 },
                    .{ .fd = theme_watcher.fd, .events = c.POLLIN, .revents = 0 },
                    .{ .fd = git_watcher.fd, .events = c.POLLIN, .revents = 0 },
                };
                // Normal directory recovery blocks on ancestor events. Only
                // repeated changes during bounded registration need a retry.
                // Without a theme watch, pace Settings.poll's stat.
                const timeout: c_int = if (listing_retry) 250 else if (theme_watcher.fd >= 0) -1 else 1000;
                const poll_res = c.poll(&fds, fds.len, timeout);
                if (poll_res == 0 and listing_retry) {
                    rearm_listing = true;
                    self.rescan_requested.store(true, .release);
                }
                if (poll_res > 0 and (fds[2].revents & c.POLLIN != 0)) {
                    _ = theme_watcher.flush();
                    settings.watch(theme_watcher);
                    theme_changed = true;
                }
                if (poll_res > 0 and (fds[0].revents & c.POLLIN != 0)) {
                    var count: u64 = 0;
                    _ = c.read(self.wake, &count, @sizeOf(u64));
                }
                if (poll_res > 0 and (fds[1].revents & c.POLLIN != 0)) {
                    const listing_update = dir_watch.drain(dir_watcher) catch blk: {
                        dir_watcher.deinit();
                        dir_watcher = platform.watch.Watcher.init() catch platform.watch.Watcher{};
                        dir_watch = .{};
                        break :blk platform.watch.PathWatch.Update{ .changed = true, .rearm = true };
                    };
                    if (listing_update.changed) self.rescan_requested.store(true, .release);
                    if (listing_update.rearm) rearm_listing = true;
                }
                if (poll_res > 0 and (fds[3].revents & c.POLLIN != 0)) {
                    var events: GitChanges = .{};
                    git_watcher.drain(&events, GitChanges.event) catch {};
                    if (events.changed) self.rescan_requested.store(true, .release);
                }
            } else {
                _ = c.usleep(80 * 1000);
            }
        }
    }

    /// Work other threads queued: an AppImage to register, themes to
    /// install, opened files for Recent.
    fn runQueued(self: *Worker) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        const installs = self.theme_installs;
        self.theme_installs = .empty;
        const application = self.application_pending;
        self.application_pending = null;
        _ = c.pthread_mutex_unlock(&self.mutex);
        if (application) |path| {
            defer self.allocator.free(path);
            if (!self.stop.load(.acquire)) self.processApplication(path);
        }
        for (installs.items) |install| {
            self.processTheme(install);
            self.allocator.free(install);
        }
        var install_storage = installs;
        install_storage.deinit(self.allocator);
        self.runHistoryQueued();
    }

    /// Execute accepted history commands in submission order, even during
    /// shutdown. Only this worker consumes the queue.
    fn runHistoryQueued(self: *Worker) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        const history_actions = self.history_actions;
        self.history_actions = .empty;
        _ = c.pthread_mutex_unlock(&self.mutex);

        for (history_actions.items) |action| {
            const result = switch (action) {
                .record => |path| recent.record(self.allocator, self.io, self.environ, path),
                .forget => |path| recent.forgetPath(self.allocator, self.io, self.environ, path),
                .clear => recent.clear(self.allocator, self.io, self.environ),
            };
            if (result) |_| {
                self.refreshRecentAvailability();
            } else |_| {}
            if (action != .record) {
                self.finishHistory(action, if (result) |_| false else |_| true);
            }
            switch (action) {
                .record, .forget => |path| self.allocator.free(path),
                .clear => {},
            }
        }
        var history_storage = history_actions;
        history_storage.deinit(self.allocator);
    }

    /// A changed theme: the collation follows its formats locale.
    fn applyTheme(self: *Worker, update: @import("app_kit").settings.ThemeUpdate, animations: @import("ui").anim.Settings) void {
        const requested = collation.Locale.requested(update.region.formats, self.environ);
        if (!std.mem.eql(u8, requested, self.collate.name())) {
            self.collate.deinit();
            self.collate = collation.Locale.fromPreferences(update.region.formats, self.environ);
            self.rescan_requested.store(true, .release);
        }
        _ = c.pthread_mutex_lock(&self.mutex);
        self.animation_settings = animations;
        if (self.theme) |old| old.deinit();
        self.theme = update;
        _ = c.pthread_mutex_unlock(&self.mutex);
        self.scrollbar_width.store(@bitCast(update.value.scrollbar_width), .release);
        notify(self.wake_main);
    }

    /// Scans the folder (or archive) and publishes the snapshot at once. A
    /// folder in a repository goes to the Git thread after it
    /// (`worker_git.zig`); the window keeps its Git result on a rescan of the
    /// same folder and gets a provisional one on entering it.
    fn publishScan(
        self: *Worker,
        cur_dir: []const u8,
        cur_show_hidden: bool,
        cur_req_id: u64,
        cur_archive_len: usize,
        cache: *ArchiveCache,
        dir_watcher: *platform.watch.Watcher,
        git_watches: *[4]platform.watch.Watch,
        git_dir: *?[]u8,
    ) void {
        const snap = if (cur_archive_len > 0) self.scanArchive(cur_dir, cur_archive_len, cur_show_hidden, cur_req_id, cache) else self.scan(cur_dir, cur_show_hidden, cur_req_id);
        self.prepareCollation(snap) catch {
            snap.items = &.{};
            snap.err_msg = tr("Could not sort folder names");
        };
        const folder = cur_archive_len == 0 and !recent.isLocation(cur_dir);
        const entering = git_dir.* == null or !std.mem.eql(u8, git_dir.*.?, cur_dir);
        var scan_git = false;
        if (!folder) {
            // Archives and Recent have no Git; a fresh `none` clears the window's.
            snap.git = GitResult.create(cur_req_id, cur_dir) catch null;
        } else if (worker_git.initial(cur_dir, cur_req_id)) |first| {
            scan_git = first.state == .loading;
            if (!scan_git or entering) snap.git = first else first.destroy();
        }
        if (!scan_git) {
            worker_git.cancel(self);
            self.watchGit(dir_watcher, git_watches, &.{});
        }
        if (git_dir.*) |dir| self.allocator.free(dir);
        git_dir.* = self.allocator.dupe(u8, cur_dir) catch null;
        self.loadIcons(snap.items);
        _ = c.pthread_mutex_lock(&self.mutex);
        const old = self.pending_snapshot;
        // A rescan that replaces a listing the window has not taken keeps
        // that listing's Git result: it is the window's first for the folder.
        if (old) |previous| if (snap.git == null and previous.git != null and std.mem.eql(u8, previous.dir, snap.dir)) {
            snap.git = previous.git;
            previous.git = null;
        };
        self.pending_snapshot = snap;
        _ = c.pthread_mutex_unlock(&self.mutex);
        notify(self.wake_main);
        if (old) |previous| previous.destroy();
        if (scan_git) worker_git.queue(self, cur_req_id, cur_dir, cur_show_hidden, snap.collation_name);
    }

    /// Moves the Git watches to `paths`: a repository's metadata, or nothing.
    /// New watches are added before old ones go; re-adding a path returns its
    /// descriptor and creates no events.
    fn watchGit(self: *Worker, dir_watcher: *platform.watch.Watcher, git_watches: *[4]platform.watch.Watch, paths: []const []const u8) void {
        _ = self;
        var next_watches: [4]platform.watch.Watch = @splat(platform.watch.none);
        if (dir_watcher.fd >= 0) {
            for (paths[0..@min(paths.len, next_watches.len)], 0..) |path, i| {
                next_watches[i] = dir_watcher.add(path, .{ .created = true, .deleted = true, .moved_from = true, .moved_to = true, .written = true }) orelse platform.watch.none;
            }
            for (git_watches.*) |watch| {
                if (watch >= 0 and std.mem.indexOfScalar(platform.watch.Watch, &next_watches, watch) == null) dir_watcher.remove(watch);
            }
        }
        git_watches.* = next_watches;
    }

    /// Watches the Git thread asked for since the last pass.
    fn takeGitWatches(self: *Worker, dir_watcher: *platform.watch.Watcher, git_watches: *[4]platform.watch.Watch) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        const request = self.git_watch_request;
        self.git_watch_request = null;
        _ = c.pthread_mutex_unlock(&self.mutex);
        const paths = request orelse return;
        defer freePaths(self.allocator, paths);
        self.watchGit(dir_watcher, git_watches, paths);
    }

    const worker_git = @import("worker_git.zig");
    const worker_scan = @import("worker_scan.zig");
    const ArchiveCache = worker_scan.ArchiveCache;
    const scanArchive = worker_scan.scanArchive;
    const scan = worker_scan.scan;
    const prepareCollation = worker_scan.prepareCollation;
};

/// Preserve an unread failure until the UI consumes it.
fn mergeHistoryNotice(
    pending: *?Worker.HistoryNotice,
    next: Worker.HistoryNotice,
) void {
    if (pending.* == null or next.failed or !pending.*.?.failed) {
        pending.* = next;
    }
}

test "history notice preserves unread failures" {
    var pending: ?Worker.HistoryNotice = null;

    mergeHistoryNotice(&pending, .{ .failed = false, .clear = false });
    mergeHistoryNotice(&pending, .{ .failed = false, .clear = true });
    try std.testing.expectEqual(
        Worker.HistoryNotice{ .failed = false, .clear = true },
        pending.?,
    );

    mergeHistoryNotice(&pending, .{ .failed = true, .clear = false });
    try std.testing.expectEqual(
        Worker.HistoryNotice{ .failed = true, .clear = false },
        pending.?,
    );

    mergeHistoryNotice(&pending, .{ .failed = false, .clear = true });
    try std.testing.expectEqual(
        Worker.HistoryNotice{ .failed = true, .clear = false },
        pending.?,
    );

    mergeHistoryNotice(&pending, .{ .failed = true, .clear = true });
    try std.testing.expectEqual(
        Worker.HistoryNotice{ .failed = true, .clear = true },
        pending.?,
    );
}

pub const max_changed_rows = @import("worker_scan.zig").max_changed_rows;
pub const mimeIcon = @import("worker_scan.zig").mimeIcon;

fn waitForRecreatedListing(worker: *Worker, missing: bool, name: ?[]const u8) !void {
    for (0..250) |_| {
        if (worker.takeSnapshot()) |snapshot| {
            defer snapshot.destroy();
            if (missing and snapshot.err_msg != null) return;
            if (!missing and snapshot.err_msg == null) {
                if (name) |wanted| {
                    for (snapshot.items) |item| {
                        if (std.mem.eql(u8, item.name, wanted)) return;
                    }
                } else return;
            }
        }
        _ = c.usleep(20_000);
    }
    return error.ExpectedListingNotPublished;
}

test "listing worker recovers a deleted and recreated browsed folder without navigation" {
    const t = std.testing;
    var template = "/tmp/rediwm-listing-recreate-XXXXXX".*;
    const made = c.mkdtemp(&template) orelse return error.SkipZigTest;
    const root = std.mem.span(made);
    defer std.Io.Dir.cwd().deleteTree(t.io, root) catch {};
    var dir = try std.Io.Dir.cwd().openDir(t.io, root, .{});
    defer dir.close(t.io);
    const path = try std.fs.path.join(t.allocator, &.{ root, "browsed" });
    defer t.allocator.free(path);
    try dir.createDir(t.io, "browsed", .default_dir);
    const worker = try Worker.init(std.heap.c_allocator, t.io, t.environ, path);
    defer worker.deinit();
    try waitForRecreatedListing(worker, false, null);

    try dir.deleteDir(t.io, "browsed");
    try waitForRecreatedListing(worker, true, null);
    try dir.createDir(t.io, "browsed", .default_dir);
    try dir.writeFile(t.io, .{ .sub_path = "browsed/new.txt", .data = "a" });
    try waitForRecreatedListing(worker, false, "new.txt");

    try dir.rename("browsed", dir, "old", t.io);
    try dir.createDir(t.io, "browsed", .default_dir);
    try dir.writeFile(t.io, .{ .sub_path = "browsed/replacement.txt", .data = "b" });
    try waitForRecreatedListing(worker, false, "replacement.txt");
    try dir.writeFile(t.io, .{ .sub_path = "browsed/later.txt", .data = "c" });
    try waitForRecreatedListing(worker, false, "later.txt");
}
