// Desktop entry catalog for the start menu.
//
// Scans XDG application directories in specification-defined precedence order:
// 1. $XDG_DATA_HOME/applications (or ~/.local/share/applications)
// 2. $XDG_DATA_DIRS/applications (or /usr/local/share/applications, /usr/share/applications)
//
// Desktop file IDs are resolved before filtering so that a user entry with
// Hidden=true tombstones that ID and prevents the system entry from being exposed.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const posix = std.posix;
const c = std.posix.system;
const wl = @import("wayland").server.wl;
const platform = @import("platform");

const catalog_cache = @import("catalog_cache.zig");
const startup = @import("../startup.zig");
const key_file = @import("key_file");
const DesktopEntry = key_file.DesktopEntry;
const Locale = key_file.Locale;
const stats = @import("../ipc/stats.zig");

const log = std.log.scoped(.catalog);

pub const AppEntry = struct {
    id: []const u8,
    desktop_file_path: []const u8,
    name: []const u8,
    generic_name: ?[]const u8 = null,
    comment: ?[]const u8 = null,
    icon: ?[]const u8 = null,
    /// Value of the desktop file's StartupWMClass= key, if present.  This is
    /// the string Wayland/X11 clients advertise as their app_id / WM_CLASS,
    /// and it often differs from the Icon= name (e.g. "brave-browser" vs
    /// "brave-desktop").  Stored so the taskbar can resolve the right icon.
    startup_wm_class: ?[]const u8 = null,
    exec: []const u8,
    path: ?[]const u8 = null,
    try_exec: ?[]const u8 = null,
    terminal: bool = false,
    /// Encoded lists, also stored in the catalog cache.
    keywords: []const u8 = "",
    categories: []const u8 = "",
    dbus_activatable: bool = false,

    pub fn fromDesktop(id: []const u8, file_path: []const u8, entry: DesktopEntry) AppEntry {
        return .{
            .id = id,
            .desktop_file_path = file_path,
            .name = entry.name.?,
            .generic_name = entry.generic_name,
            .comment = entry.comment,
            .icon = entry.icon,
            .startup_wm_class = entry.startup_wm_class,
            .exec = entry.exec orelse "",
            .path = entry.path,
            .try_exec = entry.try_exec,
            .terminal = entry.terminal,
            .keywords = entry.keywords.raw,
            .categories = entry.categories.raw,
            .dbus_activatable = entry.dbus_activatable,
        };
    }
};

/// RediWM's bare Portuguese selection follows Brazilian Portuguese. Keep
/// this policy out of the locale parser used to match keys in the file.
pub fn catalogLocale(language: []const u8) Locale {
    var locale = Locale.parse(language);
    if (locale.country.len == 0 and std.ascii.eqlIgnoreCase(locale.lang, "pt")) locale.country = "BR";
    return locale;
}

/// The launcher, provisional cache check and desktop trust check all read
/// application files with the same limit. A present invalid file masks
/// lower-priority installations, so keep it distinct from a read error.
pub fn readLauncher(arena: Allocator, io: Io, path: []const u8, locale: Locale) !?DesktopEntry {
    const content = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(512 * 1024));
    return DesktopEntry.application(arena, content, locale);
}

pub fn checkTryExec(try_exec: []const u8, environ: std.process.Environ) bool {
    if (try_exec.len == 0) return true;
    if (try_exec[0] == '/') {
        var buf: [std.posix.PATH_MAX]u8 = undefined;
        if (try_exec.len >= buf.len) return false;
        @memcpy(buf[0..try_exec.len], try_exec);
        buf[try_exec.len] = 0;
        const zpath: [*:0]const u8 = buf[0..try_exec.len :0];
        return c.access(zpath, c.X_OK) == 0;
    }

    const path_env = environ.getPosix("PATH") orelse "/usr/local/bin:/usr/bin:/bin";
    var parts = std.mem.splitScalar(u8, path_env, ':');
    while (parts.next()) |dir| {
        if (dir.len == 0) continue;
        var buf: [std.posix.PATH_MAX]u8 = undefined;
        const candidate = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ dir, try_exec }, 0) catch continue;
        if (c.access(candidate.ptr, c.X_OK) == 0) return true;
    }
    return false;
}

pub const Snapshot = struct {
    refs: std.atomic.Value(u32) = std.atomic.Value(u32).init(1),
    arena: std.heap.ArenaAllocator,
    parent_allocator: Allocator,
    entries: []const AppEntry = &.{},
    sources: []const catalog_cache.SourceIdent = &.{},
    generation: u64 = 0,
    epoch: u64 = 0,
    provisional: bool = false,
    loading: bool = false,
    from_cache: bool = false,
    scan_ns: u64 = 0,
    locale_tag: []const u8 = "",

    pub fn create(parent: Allocator) !*Snapshot {
        const snap = try parent.create(Snapshot);
        snap.* = .{
            .arena = std.heap.ArenaAllocator.init(parent),
            .parent_allocator = parent,
        };
        return snap;
    }

    pub fn retain(self: *Snapshot) *Snapshot {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }

    pub fn release(self: *Snapshot) void {
        if (self.refs.fetchSub(1, .release) == 1) {
            _ = self.refs.load(.acquire);
            const parent = self.parent_allocator;
            self.arena.deinit();
            parent.destroy(self);
        }
    }

    pub fn allocator(self: *Snapshot) Allocator {
        return self.arena.allocator();
    }
};

pub const Catalog = struct {
    allocator: Allocator,
    io: Io,
    environ: std.process.Environ,
    mutex: c.pthread_mutex_t = c.PTHREAD_MUTEX_INITIALIZER,
    cond: c.pthread_cond_t = c.PTHREAD_COND_INITIALIZER,
    current: *Snapshot,
    pending: ?*Snapshot = null,
    generation: u64 = 0,
    epoch: u64 = 0,
    refresh_requested: bool = false,
    locale_tag: []u8,
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),
    eventfd: posix.fd_t = -1,
    thread: ?std.Thread = null,
    delay_ns: u64 = 0,

    watcher: ?platform.watch.Watcher = null,
    watch_source: ?*wl.EventSource = null,
    watched_paths: std.StringHashMapUnmanaged(void) = .empty,
    /// Nearest existing ancestors of application directories that do not
    /// exist yet (a fresh home has no ~/.local/share/applications until
    /// something such as arch-run's launcher sync makes it). Watched only for
    /// new directories, so a later `mkdir -p` is noticed without rescanning on
    /// every unrelated file written next to it.
    parent_paths: std.StringHashMapUnmanaged(platform.watch.Watch) = .empty,
    parent_watches: std.AutoHashMapUnmanaged(platform.watch.Watch, void) = .empty,

    /// `scan` false leaves the catalog empty and never touches the cache
    /// (the greeter has no start menu).
    pub fn init(allocator: Allocator, io: Io, environ: std.process.Environ, scan: bool, locale_tag: []const u8) !*Catalog {
        const cat = try allocator.create(Catalog);
        errdefer allocator.destroy(cat);

        const loading = try Snapshot.create(allocator);
        errdefer loading.release();
        loading.loading = scan;

        const efd = platform.wake.create() orelse return error.EventFdFailed;
        errdefer _ = c.close(efd);

        const owned_locale = try allocator.dupe(u8, locale_tag);
        errdefer allocator.free(owned_locale);
        cat.* = .{
            .allocator = allocator,
            .io = io,
            .environ = environ,
            .current = loading,
            .locale_tag = owned_locale,
            .eventfd = efd,
            .delay_ns = startup.envDelayNs(environ, "REDIWM_CATALOG_SCAN_DELAY_MS"),
        };

        if (!scan) {} else if (cat.readCacheSnapshot()) |snap| {
            cat.current.release();
            cat.current = snap;
            cat.generation = 1;
            snap.generation = 1;
            startup.markCatalogCacheRead(snap.scan_ns, @intCast(snap.entries.len));
        } else {
            startup.markCatalogLoading();
        }

        cat.thread = std.Thread.spawn(.{}, worker, .{cat}) catch {
            log.warn("catalog worker failed to start; scanning on the compositor thread", .{});
            if (scan) cat.scanOnThisThread();
            return cat;
        };
        if (scan) cat.requestRefresh();
        return cat;
    }

    pub fn wakeFd(self: *const Catalog) posix.fd_t {
        return self.eventfd;
    }

    pub fn attachWatch(self: *Catalog, loop: *wl.EventLoop) void {
        var watcher = platform.watch.Watcher.init() catch return;
        self.watch_source = loop.addFd(*Catalog, watcher.fd, .{ .readable = true }, handleWatch, self) catch {
            watcher.deinit();
            return;
        };
        self.watcher = watcher;
        _ = self.syncWatches();
    }

    pub fn deinit(self: *Catalog) void {
        self.running.store(false, .seq_cst);
        self.lock();
        self.broadcast();
        self.unlock();
        if (self.thread) |thread| thread.join();

        if (self.watch_source) |src| src.remove();
        if (self.watcher) |*w| w.deinit();
        var iterator = self.watched_paths.keyIterator();
        while (iterator.next()) |k| self.allocator.free(k.*);
        self.watched_paths.deinit(self.allocator);
        var parents = self.parent_paths.keyIterator();
        while (parents.next()) |k| self.allocator.free(k.*);
        self.parent_paths.deinit(self.allocator);
        self.parent_watches.deinit(self.allocator);

        if (self.eventfd >= 0) _ = c.close(self.eventfd);
        if (self.pending) |snap| snap.release();
        self.current.release();
        self.allocator.free(self.locale_tag);
        self.allocator.destroy(self);
    }

    /// Caller must `release` the returned generation.
    pub fn retainSnapshot(self: *Catalog) *Snapshot {
        self.lock();
        defer self.unlock();
        return self.current.retain();
    }

    pub fn requestRefresh(self: *Catalog) void {
        self.lock();
        self.refresh_requested = true;
        self.epoch += 1;
        self.signal();
        self.unlock();
    }

    /// Main thread updates the request; the worker snapshots it under the mutex.
    pub fn setLocale(self: *Catalog, locale_tag: []const u8) !void {
        self.lock();
        defer self.unlock();
        if (std.mem.eql(u8, self.locale_tag, locale_tag)) return;
        const owned = try self.allocator.dupe(u8, locale_tag);
        self.allocator.free(self.locale_tag);
        self.locale_tag = owned;
        self.refresh_requested = true;
        self.epoch += 1;
        self.signal();
    }

    pub fn refreshAsync(self: *Catalog) void {
        self.requestRefresh();
    }

    /// Compositor thread. Returns true if the published generation changed.
    pub fn drainCompletions(self: *Catalog) bool {
        var discard: [8]u8 = undefined;
        _ = c.read(self.eventfd, &discard, discard.len);

        self.lock();
        var incoming = self.pending;
        self.pending = null;
        if (incoming) |candidate| if (!std.mem.eql(u8, candidate.locale_tag, self.locale_tag)) {
            candidate.release();
            incoming = null;
        };
        const old: ?*Snapshot = if (incoming != null) self.current else null;
        if (incoming) |snap| {
            self.generation += 1;
            snap.generation = self.generation;
            self.current = snap;
        }
        self.unlock();

        const published = incoming orelse return false;
        if (old) |prev| prev.release();
        startup.markCatalogPublished(published.scan_ns, @intCast(published.entries.len), published.provisional, published.generation);
        _ = self.syncWatches();
        return true;
    }

    fn scanOnThisThread(self: *Catalog) void {
        const snap = self.buildSnapshot(self.current, self.epoch) orelse return;
        const old = self.current;
        self.generation += 1;
        snap.generation = self.generation;
        self.current = snap;
        old.release();
        startup.markCatalogPublished(snap.scan_ns, @intCast(snap.entries.len), snap.provisional, snap.generation);
    }

    fn worker(self: *Catalog) void {
        while (true) {
            self.lock();
            while (self.running.load(.seq_cst) and !self.refresh_requested) self.wait();
            if (!self.running.load(.seq_cst)) {
                self.unlock();
                break;
            }
            self.refresh_requested = false;
            const epoch = self.epoch;
            const baseline = self.current.retain();
            self.unlock();
            defer baseline.release();

            const snap = self.buildSnapshot(baseline, epoch) orelse continue;
            if (!self.running.load(.seq_cst)) {
                snap.release();
                break;
            }

            self.lock();
            if (!self.running.load(.seq_cst)) {
                self.unlock();
                snap.release();
                break;
            }
            if (self.pending) |old| old.release();
            self.pending = snap;
            self.unlock();
            self.wake();
        }
    }

    fn buildSnapshot(self: *Catalog, baseline: *Snapshot, epoch: u64) ?*Snapshot {
        startup.interruptibleSleep(&self.running, self.delay_ns);
        if (!self.running.load(.seq_cst)) return null;

        const snap = Snapshot.create(self.allocator) catch return null;
        snap.epoch = epoch;
        const a = snap.allocator();
        self.lock();
        snap.locale_tag = a.dupe(u8, self.locale_tag) catch {
            self.unlock();
            snap.release();
            return null;
        };
        self.unlock();
        const started = stats.nowNs();

        if (!baseline.loading and std.mem.eql(u8, baseline.locale_tag, snap.locale_tag)) {
            if (collectSources(a, self.io, self.environ)) |sources| {
                if (catalog_cache.sourcesMatch(baseline.sources, sources)) {
                    if (copyFiltered(a, baseline.entries, self.environ)) |entries| {
                        snap.entries = entries;
                        snap.sources = sources;
                        snap.provisional = false;
                        snap.loading = false;
                        snap.from_cache = baseline.from_cache;
                        snap.scan_ns = stats.nowNs() -% started;
                        return snap;
                    } else |_| {}
                }
            } else |_| {}
        }

        const outcome = scanAllWithLocale(a, self.io, self.environ, snap.locale_tag) catch {
            snap.loading = false;
            snap.provisional = false;
            snap.scan_ns = stats.nowNs() -% started;
            return snap;
        };
        snap.entries = outcome.entries;
        snap.sources = outcome.sources;
        snap.loading = false;
        snap.provisional = false;
        snap.scan_ns = stats.nowNs() -% started;

        const keys = catalog_cache.envKeysWithLocale(a, self.environ, snap.locale_tag) catch {
            return snap;
        };
        catalog_cache.write(self.allocator, self.io, self.environ, .{
            .locale_tag = keys.locale_tag,
            .current_desktop = keys.current_desktop,
            .app_dirs = keys.app_dirs,
            .path_env = keys.path_env,
            .sources = snap.sources,
            .entries = snap.entries,
        });
        return snap;
    }

    fn readCacheSnapshot(self: *Catalog) ?*Snapshot {
        const started = stats.nowNs();
        const snap = Snapshot.create(self.allocator) catch return null;
        const payload = catalog_cache.readWithLocale(snap.allocator(), self.io, self.environ, self.locale_tag) orelse {
            snap.release();
            return null;
        };
        snap.locale_tag = snap.allocator().dupe(u8, self.locale_tag) catch {
            snap.release();
            return null;
        };
        snap.entries = payload.entries;
        snap.sources = payload.sources;
        snap.provisional = true;
        snap.loading = false;
        snap.from_cache = true;
        snap.scan_ns = stats.nowNs() -% started;
        return snap;
    }

    fn wake(self: *Catalog) void {
        const val: u64 = 1;
        _ = c.write(self.eventfd, std.mem.asBytes(&val), @sizeOf(u64));
    }

    fn lock(self: *Catalog) void {
        _ = c.pthread_mutex_lock(&self.mutex);
    }
    fn unlock(self: *Catalog) void {
        _ = c.pthread_mutex_unlock(&self.mutex);
    }
    fn wait(self: *Catalog) void {
        _ = c.pthread_cond_wait(&self.cond, &self.mutex);
    }
    fn signal(self: *Catalog) void {
        _ = c.pthread_cond_signal(&self.cond);
    }
    fn broadcast(self: *Catalog) void {
        _ = c.pthread_cond_broadcast(&self.cond);
    }

    /// Returns true when a directory gained a real watch it lacked before.
    fn syncWatches(self: *Catalog) bool {
        const watcher = self.watcher orelse return false;
        var tmp = std.heap.ArenaAllocator.init(self.allocator);
        defer tmp.deinit();
        const a = tmp.allocator();
        var added = false;

        if (resolveApplicationDirs(a, self.environ)) |dirs| {
            for (dirs) |dir| {
                if (self.addWatch(watcher, dir)) {
                    added = true;
                } else if (!self.watched_paths.contains(dir)) {
                    self.watchParentOf(watcher, dir);
                }
            }
        } else |_| {}

        // Directories already visited by the scan, without walking the tree again
        // on the compositor thread.
        for (self.current.sources) |src| {
            if (std.fs.path.dirname(src.path)) |dir| {
                if (self.addWatch(watcher, dir)) added = true;
            }
        }
        return added;
    }

    /// Returns true only when `dir` was not watched before and now is.
    fn addWatch(self: *Catalog, watcher: platform.watch.Watcher, dir: []const u8) bool {
        if (self.watched_paths.contains(dir)) return false;
        _ = watcher.add(dir, .{ .created = true, .deleted = true, .modified = true, .moved_from = true, .moved_to = true, .attrib = true, .written = true }) orelse return false;
        // inotify keeps one watch per directory, so a former parent watch on
        // this path has just taken the full interest: stop filtering it.
        if (self.parent_paths.fetchRemove(dir)) |removed| {
            _ = self.parent_watches.remove(removed.value);
            self.allocator.free(removed.key);
        }
        const owned = self.allocator.dupe(u8, dir) catch return true;
        self.watched_paths.put(self.allocator, owned, {}) catch self.allocator.free(owned);
        return true;
    }

    /// Watches the nearest existing ancestor of the missing `dir` for new
    /// directories; `syncWatches` moves down once each level appears.
    fn watchParentOf(self: *Catalog, watcher: platform.watch.Watcher, dir: []const u8) void {
        var at = dir;
        while (std.fs.path.dirname(at)) |parent| {
            at = parent;
            // A real watch already resyncs on directory creation.
            if (self.watched_paths.contains(at) or self.parent_paths.contains(at)) return;
            const watch = watcher.add(at, .{ .created = true, .moved_to = true }) orelse continue;
            const owned = self.allocator.dupe(u8, at) catch return;
            self.parent_paths.put(self.allocator, owned, watch) catch {
                self.allocator.free(owned);
                return;
            };
            self.parent_watches.put(self.allocator, watch, {}) catch {};
            return;
        }
    }
};

const Changes = struct {
    catalog: *Catalog,
    saw: bool = false,

    fn event(self: *Changes, ev: platform.watch.Event) void {
        if (!ev.flags.isChange()) return;
        if (self.catalog.parent_watches.contains(ev.watch)) {
            // Only waiting for a missing application directory to appear. Its
            // first files may land before the new watch exists, so rescan when
            // one does.
            if (ev.flags.is_dir and (ev.flags.created or ev.flags.moved_to)) {
                if (self.catalog.syncWatches()) self.saw = true;
            }
            return;
        }
        self.saw = true;
        // A new directory may hold applications of its own.
        if (ev.flags.created and ev.flags.is_dir) _ = self.catalog.syncWatches();
    }
};

fn handleWatch(_: c_int, _: wl.EventMask, catalog: *Catalog) c_int {
    const watcher = catalog.watcher orelse return 0;
    var changes: Changes = .{ .catalog = catalog };
    watcher.drain(&changes, Changes.event) catch {};
    if (changes.saw) catalog.requestRefresh();
    return 0;
}

const applications_scan = @import("scan.zig");
const copyFiltered = applications_scan.copyFiltered;
pub const resolveApplicationDirs = applications_scan.resolveApplicationDirs;
pub const ScanOutcome = applications_scan.ScanOutcome;
pub const scanAll = applications_scan.scanAll;
pub const scanAllWithLocale = applications_scan.scanAllWithLocale;
const collectSources = applications_scan.collectSources;

/// A window's app ID without per-instance parts. Transmission's GTK
/// application ID carries a numeric per-instance suffix.
pub fn appIdentity(raw: []const u8) []const u8 {
    const base = "com.transmissionbt.transmission";
    if (std.mem.startsWith(u8, raw, base ++ "_")) {
        var parts = std.mem.splitScalar(u8, raw[base.len + 1 ..], '_');
        const first = parts.next() orelse return raw;
        const second = parts.next() orelse return raw;
        if (first.len == 0 or second.len == 0 or parts.next() != null) return raw;
        for (first) |char| if (!std.ascii.isDigit(char)) return raw;
        for (second) |char| if (!std.ascii.isDigit(char)) return raw;
        return base;
    }
    return raw;
}

/// Both Start hosts group windows by this exact policy, independently of
/// title or process identity. Normalize per-instance IDs before matching.
pub fn matchesWindowApp(raw: []const u8, desktop_id: []const u8, startup_wm_class: ?[]const u8) bool {
    return @import("../placeholder_match.zig").matchesAppId(appIdentity(raw), startup_wm_class, desktop_id);
}

test "running window app matching uses the shared normalized identity" {
    const t = std.testing;
    try t.expect(matchesWindowApp("Firefox", "org.mozilla.firefox.desktop", null));
    try t.expect(matchesWindowApp("brave-browser", "brave-desktop.desktop", "Brave-browser"));
    try t.expect(matchesWindowApp("org.example.App.desktop", "org.example.App.desktop", null));
    try t.expect(matchesWindowApp("com.transmissionbt.transmission_123_456", "com.transmissionbt.transmission.desktop", null));
    try t.expect(!matchesWindowApp("com.transmissionbt.transmission_abc_456", "com.transmissionbt.transmission.desktop", null));
    try t.expect(!matchesWindowApp("org.example.Other", "org.example.App.desktop", null));
    try t.expect(!matchesWindowApp("", "org.example.App.desktop", null));
}

/// The desktop entry for a window's app ID: an exact ID match first, then a
/// unique StartupWMClass. Null when that is ambiguous.
pub fn entryForAppId(entries: []const AppEntry, raw: []const u8) ?*const AppEntry {
    const id = appIdentity(raw);
    for (entries) |*candidate| {
        const stem = if (std.mem.endsWith(u8, candidate.id, ".desktop")) candidate.id[0 .. candidate.id.len - 8] else candidate.id;
        if (std.mem.eql(u8, id, candidate.id) or std.mem.eql(u8, id, stem)) return candidate;
    }
    if (std.mem.eql(u8, id, "com.transmissionbt.transmission")) {
        for (entries) |*candidate| if (std.mem.eql(u8, candidate.id, "transmission-gtk.desktop")) return candidate;
    }
    var found: ?*const AppEntry = null;
    for (entries) |*candidate| if (candidate.startup_wm_class) |startup_wm_class| {
        if (std.mem.eql(u8, startup_wm_class, id)) {
            if (found != null) return null;
            found = candidate;
        }
    };
    return found;
}

test "desktop file parsing and localization" {
    const fixture =
        \\[Desktop Entry]
        \\Type=Application
        \\Name=Files
        \\Name[de]=Dateien
        \\GenericName=File Manager
        \\Comment=Manage your files
        \\Icon=system-file-manager
        \\Exec=nautilus %U
        \\Categories=Utility;FileManager;
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const loc_de = Locale{ .lang = "de", .country = "DE" };
    const parsed_de = try DesktopEntry.application(arena.allocator(), fixture, loc_de) orelse return error.TestFailed;
    try std.testing.expectEqualStrings("Dateien", parsed_de.name.?);
    try std.testing.expectEqualStrings("File Manager", parsed_de.generic_name.?);
    try std.testing.expectEqualStrings("nautilus %U", parsed_de.exec.?);

    const loc_en = Locale{ .lang = "en" };
    const parsed_en = try DesktopEntry.application(arena.allocator(), fixture, loc_en) orelse return error.TestFailed;
    try std.testing.expectEqualStrings("Files", parsed_en.name.?);
}

test "snapshot retain releases once" {
    const snap = try Snapshot.create(std.testing.allocator);
    _ = snap.retain();
    snap.release();
    snap.release();
}

test "desktop file hidden override" {
    const fixture =
        \\[Desktop Entry]
        \\Type=Application
        \\Name=HiddenApp
        \\Hidden=true
        \\Exec=hidden
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const parsed = try DesktopEntry.application(arena.allocator(), fixture, .{}) orelse return error.TestFailed;
    try std.testing.expect(parsed.hidden);
    try std.testing.expect(!parsed.visibleIn(null));
}

test "bare Portuguese requests Brazil without promoting generic desktop keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const entry = (try DesktopEntry.application(arena.allocator(),
        \\[Desktop Entry]
        \\Type=Application
        \\Name=Files
        \\Name[pt_BR]=Arquivos
        \\Name[pt]=Ficheiros
        \\Exec=/bin/true
    , catalogLocale("pt.UTF-8"))).?;
    try std.testing.expectEqualStrings("Arquivos", entry.name.?);
    try std.testing.expectEqualStrings("", Locale.parse("pt").country);
    try std.testing.expectEqualStrings("PT", catalogLocale("pt_PT.UTF-8").country);
}
