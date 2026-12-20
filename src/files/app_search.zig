//! Recursive-search lifecycle and progressive result projection for Files.
const std = @import("std");
const fold = @import("ui").fold;
const tr = @import("i18n").tr;
const App = @import("app.zig").App;
const search_worker = @import("search_worker.zig");
const history = @import("history.zig");
const Scope = @import("search_scope.zig").Scope;

pub const initial_result_limit: usize = 512;
pub const additional_result_limit: usize = 512;
pub const max_result_memory_bytes: usize = 64 * 1024 * 1024;

pub fn effectiveScope(self: *const App) Scope {
    if (self.search_visible) {
        if (self.restored_search_scope) |scope| return scope;
    }
    return if (self.search_scope) |store| store.get() else .current_folder;
}

fn matchesIntent(self: *const App, intent: history.Search) bool {
    return self.search_visible and effectiveScope(self) == intent.scope and
        self.search_filters.eql(intent.filters) and
        std.mem.eql(u8, self.search.text.items, intent.query);
}

pub fn captureView(self: *App) !void {
    if (self.restore_view) {
        if (self.history.view.search) |intent| {
            if (matchesIntent(self, intent)) return;
        }
    }
    if (self.loading and !self.search_visible and self.history.view.search == null) return;

    const allocator = self.allocator;
    var view: history.View = .{ .scroll = self.scroll_y };
    errdefer view.deinit(allocator);
    if (self.search_visible) {
        view.search = .{
            .query = try allocator.dupe(u8, self.search.text.items),
            .scope = effectiveScope(self),
            .field_focused = self.focus == .search,
        };
        view.search.?.filters = try self.search_filters.clone(allocator);
    }
    for (self.items.items, 0..) |item, i| {
        if (item.selected) {
            try view.selected.ensureUnusedCapacity(allocator, 1);
            view.selected.appendAssumeCapacity(try allocator.dupe(u8, item.path));
        }
        if (self.focused_index == i) view.focus = try allocator.dupe(u8, item.path);
        if (self.selection_anchor == i) view.anchor = try allocator.dupe(u8, item.path);
    }
    if (view.search == null) {
        view.reveal = self.history.view.reveal;
        self.history.view.reveal = null;
    }
    self.history.view.deinit(allocator);
    self.history.view = view;
}

pub fn restoreField(self: *App) void {
    @import("app_search_filter_ui.zig").dismiss(self);
    self.search_filters.deinit(self.allocator);
    self.search.set(self.allocator, "") catch unreachable;
    self.search_visible = false;
    self.restored_search_scope = null;
    if (self.focus == .search) self.focus = .file_view;
    if (self.history.view.search) |intent| {
        self.search.set(self.allocator, intent.query) catch {
            self.restore_view = false;
            return;
        };
        if (supportsFilters(self)) self.search_filters = intent.filters.clone(self.allocator) catch {
            self.search.set(self.allocator, "") catch unreachable;
            self.restore_view = false;
            self.setStatusNotice(tr("Could not start recursive search"), true);
            return;
        };
        self.search_visible = true;
        self.restored_search_scope = intent.scope;
        self.focus = if (intent.field_focused) .search else .file_view;
    }
}

pub fn restoreView(self: *App) void {
    const view = &self.history.view;
    const search = view.search != null;
    if (view.search) |intent| {
        if (!matchesIntent(self, intent)) {
            self.restore_view = false;
            self.clampScroll();
            return;
        }
    }
    var selected = std.StringHashMap(void).init(self.allocator);
    defer selected.deinit();
    for (view.selected.items) |path| selected.put(path, {}) catch {
        self.clampScroll();
        return;
    };

    if (search and self.menu == .file) self.dismissMenu();
    self.focused_index = null;
    self.selection_anchor = null;
    for (self.items.items, 0..) |*item, i| {
        item.selected = !(search and item.missing) and selected.remove(item.path);
        if (search and item.missing) continue;
        if (view.focus) |path| {
            if (std.mem.eql(u8, path, item.path)) self.focused_index = i;
        }
        if (view.anchor) |path| {
            if (std.mem.eql(u8, path, item.path)) self.selection_anchor = i;
        }
    }
    self.scroll_y = view.scroll;
    self.restore_view = search and self.recursive_search_running and
        (selected.count() != 0 or (view.focus != null and self.focused_index == null) or
            (view.anchor != null and self.selection_anchor == null) or self.maxScroll() < view.scroll);
    self.clampScroll();
}

/// Invalidate the generation before a new navigation can accept worker results.
pub fn reset(self: *App) void {
    if (self.search_engine) |engine| {
        if (self.search_session_id != 0 and self.recursive_search_active) engine.cancel(self.search_session_id);
    }
    clearResults(self);
    discardPrevious(self);
    self.recursive_refresh_pending = false;
    clearIdentity(self);
    self.recursive_search_active = false;
    self.recursive_search_running = false;
    self.recursive_search_dirty = false;
    self.recursive_search_truncated = false;
    self.recursive_search_failed = false;
    self.recursive_search_paused = false;
}

/// V1 filters apply to ordinary filesystem browsing, not virtual listings
/// or the chooser. The original recursive search uses the same domain.
pub fn supportsFilters(self: *const App) bool {
    return self.chooser == null and !self.isRecent() and self.history.archive_len == 0 and
        !self.history.torrent and self.transfer_browse_root == null and
        !@import("app_torrent_browse.zig").active(self) and
        std.fs.path.isAbsolute(self.history.current);
}

/// Only committed editor changes call this; draft edits never start a scan.
pub fn filtersChanged(self: *App) void {
    self.restore_view = false;
    self.dismissMenu();
    reset(self);
    sync(self);
    if (!self.recursive_search_active) rebuildCurrentListing(self);
    self.invalidate();
}

fn startRequest(
    self: *App,
    engine: *@import("search_engine.zig").Engine,
    root: []const u8,
    query: []const u8,
    criteria: ?@import("search_filter_predicate.zig").Criteria,
    recursive: bool,
) !u64 {
    if (criteria) |value|
        return engine.startFiltered(self.search_session_id, root, self.show_hidden, recursive, query, value, @import("i18n").isTurkish());
    return engine.startWithHidden(self.search_session_id, root, self.show_hidden);
}

fn startFailed(self: *App, filtered: bool) void {
    self.loading = false;
    self.recursive_search_running = false;
    self.setStatusNotice(tr("Could not start recursive search"), true);
    if (filtered) {
        // A failed filter request must never display the full unfiltered
        // current folder as if those entries matched.
        self.recursive_search_active = true;
        self.recursive_search_failed = true;
        self.rebuildView();
    } else rebuildCurrentListing(self);
}

pub fn sync(self: *App) void {
    if (!self.search_visible) {
        self.restored_search_scope = null;
        if (self.search_filters.hasAny()) self.search_filters.deinit(self.allocator);
    }
    const recursive_scope = effectiveScope(self) == .recursive;
    const supported = supportsFilters(self);
    const filtered = supported and self.search_visible and self.search_filters.hasAny();
    const search_root = if (filtered) self.search_filters.location orelse self.history.current else self.history.current;
    const trimmed_root = std.mem.trimEnd(u8, search_root, "/");
    const root = if (trimmed_root.len == 0 and search_root.len != 0) "/" else trimmed_root;
    const eligible = supported and self.search_visible and
        (filtered or (recursive_scope and self.search.text.items.len != 0)) and
        self.search_engine != null and self.search_session_id != 0;
    if (filtered and !eligible) {
        reset(self);
        startFailed(self, true);
        return;
    }

    if (!eligible) {
        if (self.recursive_search_active or self.recursive_results.items.len != 0) {
            reset(self);
            self.loading = false;
            self.scan_notice_shown = false;
            if (self.snapshot != null or @import("app_torrent_browse.zig").active(self)) {
                self.rebuildView();
            } else {
                self.items.clearRetainingCapacity();
                self.invalidate();
            }
        }
        return;
    }

    if (self.recursive_search_active and
        self.recursive_query != null and self.recursive_root != null and
        std.mem.eql(u8, self.recursive_query.?, self.search.text.items) and
        std.mem.eql(u8, self.recursive_root.?, root) and
        self.recursive_show_hidden == self.show_hidden and
        self.recursive_filter_recursive == recursive_scope and
        (self.recursive_filter_criteria != null) == filtered)
    {
        if ((refreshTimeout(self) orelse 1) == 0) startRefresh(self);
        return;
    }

    const engine = self.search_engine.?;

    // Invalidate the previous generation before allocating replacement
    // state. If either allocation fails, the old query must not continue
    // publishing results for text that is no longer in the search field.
    reset(self);
    self.recursive_result_limit = initial_result_limit;
    self.recursive_result_bytes = 0;
    self.recursive_next_projection_count = 32;
    self.loading = false;
    self.scan_notice_shown = false;

    const criteria = if (filtered) self.search_filters.criteria() catch {
        startFailed(self, true);
        return;
    } else null;
    const query = self.allocator.dupe(u8, self.search.text.items) catch {
        startFailed(self, filtered);
        return;
    };
    const owned_root = self.allocator.dupe(u8, root) catch {
        self.allocator.free(query);
        startFailed(self, filtered);
        return;
    };

    self.recursive_filter_criteria = criteria;
    self.recursive_filter_recursive = recursive_scope;
    const generation = startRequest(self, engine, root, query, criteria, recursive_scope) catch {
        if (filtered) {
            self.recursive_query = query;
            self.recursive_root = owned_root;
            self.recursive_show_hidden = self.show_hidden;
        } else {
            self.allocator.free(query);
            self.allocator.free(owned_root);
        }
        startFailed(self, filtered);
        return;
    };

    self.recursive_show_hidden = self.show_hidden;
    self.recursive_query = query;
    self.recursive_root = owned_root;
    self.recursive_generation = generation;
    self.recursive_search_active = true;
    self.recursive_search_running = true;
    self.loading = true;
    self.loading_since = @import("app_draw.zig").nowMs();
    self.scan_notice_shown = false;
    self.recursive_search_dirty = true;
    if (self.selection_band == null and self.drag_origin == null and
        !self.wheel_glide.active())
    {
        self.recursive_search_dirty = false;
        self.rebuildView();
    }
}

/// Coalesce listing changes while a replacement scan is in flight.
pub fn requestRefresh(self: *App) void {
    if (!self.recursive_search_active) return;
    if (!self.recursive_refresh_pending) self.recursive_refresh_due_ms = @import("app_draw.zig").nowMs() + 150;
    self.recursive_refresh_pending = true;
}

fn startRefresh(self: *App) void {
    self.recursive_refresh_pending = false;
    const engine = self.search_engine orelse return;
    const root = self.recursive_root orelse return;
    const query = self.recursive_query orelse return;
    var previous_watch = engine.retainWatchLease(self.search_session_id);
    const generation = startRequest(self, engine, root, query, self.recursive_filter_criteria, self.recursive_filter_recursive) catch {
        if (previous_watch) |*lease| lease.release();
        self.recursive_search_running = false;
        self.recursive_search_paused = false;
        self.setStatusNotice(tr("Could not start recursive search"), true);
        return;
    };
    self.recursive_previous_watch = previous_watch;
    self.recursive_previous_results = self.recursive_results;
    self.recursive_previous_bytes = self.recursive_result_bytes;
    self.recursive_results = .empty;
    self.recursive_result_bytes = 0;
    self.recursive_generation = generation;
    self.recursive_search_running = true;
    self.recursive_search_paused = false;
    self.recursive_search_failed = false;
    self.recursive_search_truncated = false;
    self.recursive_search_dirty = false;
    self.loading = false;
    self.scan_notice_shown = false;
}

pub fn refreshTimeout(self: *const App) ?i32 {
    // Keep the existing page and coalesce changes until the user asks for more.
    // A replacement scan traverses to completion, so starting one here would
    // bypass the pause. An expired timer must not wake the loop while paused.
    if (!self.recursive_refresh_pending or self.recursive_search_paused or
        self.recursive_previous_results != null) return null;
    return @intCast(@max(0, self.recursive_refresh_due_ms - @import("app_draw.zig").nowMs()));
}

pub fn watchFd(self: *const App, previous: bool) i32 {
    if (previous) {
        const lease = self.recursive_previous_watch orelse return -1;
        return lease.watcher().fd;
    }
    const engine = self.search_engine orelse return -1;
    return engine.watchFd(self.search_session_id);
}

fn watchEvent(changed: *bool, event: @import("platform").watch.Event) void {
    if (event.flags.isChange()) changed.* = true;
}

pub fn drainWatch(self: *App, previous: bool) void {
    const fd = watchFd(self, previous);
    if (fd < 0) return;
    const watcher: @import("platform").watch.Watcher = .{ .fd = fd };
    var changed = false;
    watcher.drainBounded(&changed, watchEvent, 4) catch {
        self.setStatusNotice(tr("Some folders could not be searched"), true);
        return;
    };
    if (changed) requestRefresh(self);
}

pub fn displayedResults(self: *const App) []const @import("worker.zig").Item {
    if (self.recursive_previous_results) |previous| return previous.items;
    return self.recursive_results.items;
}

pub fn acceptResult(self: *App, result: search_worker.Result) void {
    var owned = result;
    defer owned.deinit();

    if (!self.recursive_search_active or
        owned.lease.id != self.search_session_id or
        owned.lease.generation != self.recursive_generation)
        return;

    if (owned.failed) self.recursive_search_failed = true;
    if (owned.truncated) self.recursive_search_truncated = true;
    const directory = owned.directory_path orelse return;
    const root = self.recursive_root orelse return;
    const query = self.recursive_query orelse return;

    var added = false;
    for (owned.batch.entries.items) |entry| {
        if (!result.lease.includesName(entry.name)) continue;
        if (entry.kind == .unavailable) {
            // Metadata lookup can race with deletion or fail because of
            // permissions. The entry cannot be matched or traversed safely,
            // so report a partial search instead of silently claiming success.
            self.recursive_search_failed = true;
            continue;
        }
        const relative_dir = if (std.mem.eql(u8, directory, root))
            ""
        else if (std.mem.eql(u8, root, "/"))
            directory[1..]
        else if (directory.len > root.len and
            std.mem.startsWith(u8, directory, root) and
            directory[root.len] == '/')
            directory[root.len + 1 ..]
        else
            continue;

        if (query.len != 0 and !fold.contains(entry.name, query, .{ .turkish = @import("i18n").isTurkish() }))
            continue;

        const label = if (relative_dir.len == 0)
            self.allocator.dupe(u8, entry.name) catch {
                self.recursive_search_failed = true;
                continue;
            }
        else
            std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ relative_dir, entry.name }) catch {
                self.recursive_search_failed = true;
                continue;
            };

        const separator: []const u8 = if (std.mem.endsWith(u8, directory, "/")) "" else "/";
        const result_bytes = @sizeOf(@import("worker.zig").Item) +
            entry.name.len + label.len + directory.len + separator.len + entry.name.len + 3;
        if (result_bytes > max_result_memory_bytes -| self.recursive_result_bytes) {
            self.allocator.free(label);
            self.recursive_search_truncated = true;
            self.search_engine.?.cancel(self.search_session_id);
            self.recursive_search_running = false;
            self.recursive_search_paused = false;
            self.loading = false;
            break;
        }
        const path = std.fmt.allocPrintSentinel(
            self.allocator,
            "{s}{s}{s}",
            .{ directory, separator, entry.name },
            0,
        ) catch {
            self.allocator.free(label);
            self.recursive_search_failed = true;
            continue;
        };
        const name = self.allocator.dupe(u8, entry.name) catch {
            self.allocator.free(label);
            freeSentinel(self.allocator, path);
            self.recursive_search_failed = true;
            continue;
        };

        // Use the identity from the discovery stat; do not stat again on the UI thread.
        const entry_key = if (entry.metadata.device_id != null and entry.metadata.inode_id != null)
            @import("sizetree.zig").Key.fromDeviceInode(entry.metadata.device_id.?, entry.metadata.inode_id.?)
        else
            null;
        self.recursive_results.append(self.allocator, .{
            .entry_key = entry_key,
            .name = name,
            .label = label,
            .path = path,
            .is_dir = entry.kind == .directory,
            .is_symlink = entry.is_symlink,
            .is_broken = false,
            .bytes = @intCast(@min(
                entry.metadata.size,
                @as(u64, @intCast(std.math.maxInt(i64))),
            )),
            .mtime = entry.metadata.mtime_sec,
            .mode = @intCast(entry.metadata.mode),
            .icon_name = @import("worker_scan.zig").mimeIcon(entry.name, entry.kind == .directory, entry.is_symlink, false),
        }) catch {
            self.allocator.free(name);
            self.allocator.free(label);
            freeSentinel(self.allocator, path);
            self.recursive_search_failed = true;
            continue;
        };
        self.recursive_result_bytes += result_bytes;
        added = true;
    }

    if (added and self.recursive_previous_results == null) {
        if (self.recursive_results.items.len >= self.recursive_next_projection_count) {
            self.loading = false;
            self.scan_notice_shown = false;
            self.recursive_search_dirty = true;
        }
        if (!self.recursive_search_paused and self.recursive_search_running and
            self.recursive_results.items.len >= self.recursive_result_limit)
        {
            self.search_engine.?.pauseSession(self.search_session_id) catch return;
            self.recursive_search_paused = true;
            if (self.restore_view) self.recursive_search_dirty = true;
        }
    }
}

pub fn finish(self: *App) void {
    if (!self.recursive_search_active) return;
    if (!self.recursive_search_running and !self.recursive_search_truncated) return;
    if (self.recursive_previous_watch) |*lease| lease.release();
    self.recursive_previous_watch = null;
    if (self.recursive_previous_results) |previous| {
        if (self.recursive_search_failed or self.recursive_search_truncated) {
            clearResults(self);
            self.recursive_results.deinit(self.allocator);
            self.recursive_results = previous;
            self.recursive_result_bytes = self.recursive_previous_bytes;
            self.recursive_previous_results = null;
        } else {
            discardPrevious(self);
        }
    }
    self.recursive_search_running = false;
    self.recursive_search_paused = false;
    self.loading = false;
    self.scan_notice_shown = false;
    if (self.recursive_search_truncated) {
        self.setStatusNotice(tr("Search reached a safety limit; results may be incomplete"), true);
    } else if (self.recursive_search_failed) {
        self.setStatusNotice(tr("Some folders could not be searched"), true);
    }
    if (self.search_engine) |engine| {
        if (engine.retainWatchLease(self.search_session_id)) |retained| {
            var lease = retained;
            defer lease.release();
            if (lease.watchIncomplete()) self.setStatusNotice(tr("Some folders could not be searched"), true);
        }
    }
    self.recursive_search_dirty = true;
    self.invalidate();
}

pub fn deinit(self: *App) void {
    if (self.search_engine) |engine| {
        if (self.search_session_id != 0) engine.closeSession(self.search_session_id);
    }
    clearResults(self);
    self.recursive_results.deinit(self.allocator);
    discardPrevious(self);
    clearIdentity(self);
    self.recursive_search_active = false;
    self.recursive_search_running = false;
    self.recursive_search_paused = false;
}

/// Resume recursive traversal when the user approaches the end of the
/// currently projected results. The engine retains queued directories and
/// open worker continuations while paused.
pub fn requestMoreIfNearEnd(self: *App) void {
    if (!self.recursive_search_active or !self.recursive_search_running or
        !self.recursive_search_paused)
        return;

    const viewport = @max(1, self.contentBottom() - self.viewTop());
    const lookahead = @max(viewport * 2, self.rowHeight() * 32);
    if (!self.restore_view and self.maxScroll() - self.scroll_y > lookahead) return;

    self.recursive_result_limit = self.recursive_results.items.len + additional_result_limit;
    self.recursive_search_paused = false;
    if (self.search_engine) |engine| engine.resumeSession(self.search_session_id);
}

fn rebuildCurrentListing(self: *App) void {
    if (self.snapshot != null) {
        self.rebuildView();
    } else {
        self.items.clearRetainingCapacity();
        self.invalidate();
    }
}

fn discardPrevious(self: *App) void {
    if (self.recursive_previous_watch) |*lease| lease.release();
    self.recursive_previous_watch = null;
    if (self.recursive_previous_results) |previous| {
        var owned = previous;
        freeItems(self, &owned);
        owned.deinit(self.allocator);
        self.recursive_previous_results = null;
    }
    self.recursive_previous_bytes = 0;
}

fn clearResults(self: *App) void {
    freeItems(self, &self.recursive_results);
    self.recursive_result_bytes = 0;
}

fn freeItems(self: *App, items: *std.ArrayList(@import("worker.zig").Item)) void {
    for (items.items) |item| {
        self.allocator.free(item.name);
        self.allocator.free(item.label);
        freeSentinel(self.allocator, item.path);
    }
    items.clearRetainingCapacity();
}

/// allocPrintSentinel allocates one byte beyond the visible slice length.
/// Preserve that allocation size when freeing paths stored as []const u8.
fn freeSentinel(allocator: std.mem.Allocator, value: []const u8) void {
    allocator.free(value.ptr[0 .. value.len + 1]);
}

fn clearIdentity(self: *App) void {
    if (self.recursive_query) |query| self.allocator.free(query);
    if (self.recursive_root) |root| self.allocator.free(root);
    self.recursive_query = null;
    self.recursive_root = null;
    self.recursive_filter_criteria = null;
    self.recursive_filter_recursive = true;
    self.recursive_generation = 0;
}

test "recursive search respects hidden names and uses the regular MIME icon" {
    const allocator = std.testing.allocator;
    var service = @import("search_sessions.zig").Service.init(allocator);
    defer service.deinit();
    const session_id = try service.createSession();
    var lease = try service.begin(session_id);
    defer lease.release();
    lease.setShowHidden(false);

    var app: App = undefined;
    app.allocator = allocator;
    app.search_session_id = session_id;
    app.recursive_generation = lease.generation;
    app.recursive_search_active = true;
    app.recursive_search_running = true;
    app.recursive_search_paused = false;
    app.recursive_search_failed = false;
    app.recursive_search_truncated = false;
    app.recursive_search_dirty = false;
    app.recursive_result_limit = initial_result_limit;
    app.recursive_result_bytes = 0;
    app.recursive_next_projection_count = 2;
    app.loading = true;
    app.scan_notice_shown = true;
    app.show_hidden = false;
    app.recursive_results = .empty;
    app.recursive_previous_results = null;
    app.recursive_query = try allocator.dupe(u8, "needle");
    app.recursive_root = try allocator.dupe(u8, "/root");
    defer {
        clearResults(&app);
        app.recursive_results.deinit(allocator);
        clearIdentity(&app);
    }

    const discovery = @import("io_discovery.zig");
    var batch: discovery.SearchBatch = .{ .allocator = allocator };
    try batch.entries.append(allocator, .{
        .name = try allocator.dupe(u8, ".needle-file"),
        .kind = .other,
    });
    try batch.entries.append(allocator, .{
        .name = try allocator.dupe(u8, "needle-child"),
        .kind = .other,
        .metadata = .{ .device_id = 0, .inode_id = 42 },
    });
    try batch.entries.append(allocator, .{
        .name = try allocator.dupe(u8, "needle-unavailable"),
        .kind = .unavailable,
    });

    acceptResult(&app, .{
        .allocator = allocator,
        .lease = lease.retain(),
        .batch = batch,
        .directory_path = try allocator.dupeSentinel(u8, "/root", 0),
    });

    try std.testing.expectEqual(@as(usize, 1), app.recursive_results.items.len);
    try std.testing.expectEqualStrings("needle-child", app.recursive_results.items[0].label);
    try std.testing.expectEqual(@as(?@import("sizetree.zig").Key, .{ .dev = 0, .ino = 42 }), app.recursive_results.items[0].entry_key);
    try std.testing.expectEqualStrings("text-x-generic", app.recursive_results.items[0].icon_name);
    try std.testing.expect(app.recursive_search_failed);
    try std.testing.expect(!app.recursive_search_truncated);
}

test "recursive search matches entry names, not containing directory names" {
    const allocator = std.testing.allocator;
    var service = @import("search_sessions.zig").Service.init(allocator);
    defer service.deinit();
    const session_id = try service.createSession();
    var lease = try service.begin(session_id);
    defer lease.release();

    var app: App = undefined;
    app.allocator = allocator;
    app.search_session_id = session_id;
    app.recursive_generation = lease.generation;
    app.recursive_search_active = true;
    app.recursive_search_running = true;
    app.recursive_search_paused = false;
    app.recursive_search_failed = false;
    app.recursive_search_truncated = false;
    app.recursive_search_dirty = false;
    app.recursive_result_limit = initial_result_limit;
    app.recursive_result_bytes = 0;
    app.recursive_next_projection_count = 32;
    app.recursive_results = .empty;
    app.recursive_previous_results = null;
    app.recursive_query = try allocator.dupe(u8, "needle");
    app.recursive_root = try allocator.dupe(u8, "/root");

    defer {
        clearResults(&app);
        app.recursive_results.deinit(allocator);
        clearIdentity(&app);
    }

    const discovery = @import("io_discovery.zig");
    var batch: discovery.SearchBatch = .{ .allocator = allocator };
    try batch.entries.append(allocator, .{
        .name = try allocator.dupe(u8, "ordinary-file.txt"),
        .kind = .other,
    });

    acceptResult(&app, .{
        .allocator = allocator,
        .lease = lease.retain(),
        .batch = batch,
        .directory_path = try allocator.dupeSentinel(u8, "/root/needle-folder", 0),
    });

    try std.testing.expectEqual(@as(usize, 0), app.recursive_results.items.len);
    try std.testing.expect(!app.recursive_search_dirty);
    try std.testing.expect(!app.recursive_search_failed);
}

test "recursive search retains more than five thousand matches within its memory budget" {
    const allocator = std.testing.allocator;
    var service = @import("search_sessions.zig").Service.init(allocator);
    defer service.deinit();
    const session_id = try service.createSession();
    var lease = try service.begin(session_id);
    defer lease.release();

    var app: App = undefined;
    app.allocator = allocator;
    app.search_session_id = session_id;
    app.recursive_generation = lease.generation;
    app.recursive_search_active = true;
    app.recursive_search_running = false;
    app.recursive_search_paused = false;
    app.recursive_search_failed = false;
    app.recursive_search_truncated = false;
    app.recursive_search_dirty = false;
    app.recursive_result_limit = initial_result_limit;
    app.recursive_result_bytes = 0;
    app.recursive_next_projection_count = 32;
    app.loading = true;
    app.scan_notice_shown = true;
    app.recursive_results = .empty;
    app.recursive_previous_results = null;
    app.recursive_query = try allocator.dupe(u8, "needle");
    app.recursive_root = try allocator.dupe(u8, "/root");

    defer {
        clearResults(&app);
        app.recursive_results.deinit(allocator);
        clearIdentity(&app);
    }

    var batch: @import("io_discovery.zig").SearchBatch = .{ .allocator = allocator };
    errdefer batch.deinit();
    for (0..5001) |index| {
        const name = try std.fmt.allocPrint(allocator, "needle-{d}.txt", .{index});
        batch.entries.append(allocator, .{
            .name = name,
            .kind = .other,
        }) catch |err| {
            allocator.free(name);
            return err;
        };
    }

    acceptResult(&app, .{
        .allocator = allocator,
        .lease = lease.retain(),
        .batch = batch,
        .directory_path = try allocator.dupeSentinel(u8, "/root", 0),
    });

    try std.testing.expectEqual(@as(usize, 5001), app.recursive_results.items.len);
    try std.testing.expect(app.recursive_result_bytes < max_result_memory_bytes);
    try std.testing.expect(!app.recursive_search_truncated);
    try std.testing.expect(app.recursive_search_dirty);
}

test "recursive history waits for full paths and ignores a superseded generation" {
    const tests = @import("app_tests.zig");
    var app = try tests.testApp();
    defer app.deinit();
    const allocator = app.allocator;
    var scope: @import("search_scope.zig").Store = .{ .scope = .recursive };
    app.search_scope = &scope;
    try app.search.set(allocator, "needle");
    app.search_visible = true;
    try tests.testItems(&app, 2);
    const same_name = &.{ "/tmp/first/needle", "/tmp/second/needle" };
    app.items.items[0].path = same_name[0];
    app.items.items[1].path = same_name[1];
    app.items.items[1].selected = true;
    app.focused_index = 1;
    app.selection_anchor = 1;
    try captureView(&app);

    scope.set(.current_folder);
    app.restore_view = true;
    restoreField(&app);
    try std.testing.expectEqual(.recursive, effectiveScope(&app));
    try std.testing.expectEqual(.current_folder, scope.get());
    app.recursive_search_running = true;
    const target = app.items.pop().?;
    restoreView(&app);
    try std.testing.expect(app.restore_view);
    try std.testing.expect(!app.items.items[0].selected);
    try std.testing.expect(app.focused_index == null);

    var service = @import("search_sessions.zig").Service.init(allocator);
    defer service.deinit();
    app.search_session_id = try service.createSession();
    var old = try service.begin(app.search_session_id);
    defer old.release();
    var current = try service.begin(app.search_session_id);
    defer current.release();
    app.recursive_search_active = true;
    app.recursive_generation = current.generation;
    acceptResult(&app, .{
        .allocator = allocator,
        .lease = old.retain(),
        .batch = .{ .allocator = allocator },
        .failed = true,
    });
    try std.testing.expect(!app.recursive_search_failed);

    try app.items.append(allocator, target);
    restoreView(&app);
    try std.testing.expect(!app.restore_view);
    try std.testing.expect(!app.items.items[0].selected);
    try std.testing.expect(app.items.items[1].selected);
    try std.testing.expectEqual(@as(?usize, 1), app.focused_index);
    try std.testing.expectEqual(@as(?usize, 1), app.selection_anchor);

    _ = app.items.pop();
    app.restore_view = true;
    app.recursive_search_running = false;
    restoreView(&app);
    try std.testing.expect(!app.restore_view);
    try std.testing.expect(!app.items.items[0].selected);
    app.restore_view = true;
    try app.search.set(allocator, "different");
    restoreView(&app);
    try std.testing.expect(!app.restore_view);
}

test "filter-only search replaces queued work and projects the pinned folder without navigating" {
    const c = @import("c_gfx");
    const allocator = std.testing.allocator;
    var folder = std.testing.tmpDir(.{});
    defer folder.cleanup();
    const root = try folder.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    try folder.dir.writeFile(std.testing.io, .{ .sub_path = "small.txt", .data = "x" });
    try folder.dir.writeFile(std.testing.io, .{ .sub_path = "large.txt", .data = "size" });

    var engine = try @import("search_engine.zig").Engine.init(allocator);
    defer engine.deinit();
    var app = try @import("app_tests.zig").testApp();
    defer app.deinit();
    app.search_engine = &engine;
    app.search_session_id = try engine.createSession();
    app.search_visible = true;
    try app.search_filters.putLocation(allocator, root);

    app.search_filters.putSize(.{ .max_bytes = 1 });
    filtersChanged(&app);
    const old_generation = app.recursive_generation;
    app.search_filters.putSize(.{ .min_bytes = 4 });
    filtersChanged(&app);
    try std.testing.expect(app.recursive_generation != old_generation);

    const receive = struct {
        fn call(context: ?*anyopaque, result: search_worker.Result) void {
            acceptResult(@ptrCast(@alignCast(context.?)), result);
        }
    }.call;
    const started = @import("app_draw.zig").nowMs();
    while (true) {
        _ = engine.drainResults(32, &app, receive);
        if (engine.isIdle()) break;
        if (@import("app_draw.zig").nowMs() - started > 5000) return error.SearchTimedOut;
        const delay: c.struct_timespec = .{ .tv_sec = 0, .tv_nsec = 1_000_000 };
        _ = c.nanosleep(&delay, null);
    }
    finish(&app);
    app.rebuildView();
    try std.testing.expect(!app.recursive_search_failed);
    try std.testing.expectEqualStrings("/tmp", app.history.current);
    try std.testing.expectEqual(@as(usize, 1), app.items.items.len);
    try std.testing.expectEqualStrings("large.txt", app.items.items[0].name);

    app.search_filters.deinit(allocator);
    filtersChanged(&app);
    try std.testing.expect(!app.recursive_search_active);
    try std.testing.expectEqual(@as(usize, 0), app.items.items.len);
}

test "live refresh waits for recursive pagination to resume" {
    var app = try @import("app_tests.zig").testApp();
    defer app.deinit();
    app.recursive_search_active = true;
    app.recursive_search_running = true;
    app.recursive_search_paused = true;

    requestRefresh(&app);
    app.recursive_refresh_due_ms = 0;
    requestRefresh(&app);

    try std.testing.expectEqual(@as(?i32, null), refreshTimeout(&app));
    try std.testing.expect(app.recursive_refresh_pending);
    try std.testing.expectEqual(@as(i64, 0), app.recursive_refresh_due_ms);

    app.restore_view = true; // The history-reveal path asks for more results.
    requestMoreIfNearEnd(&app);
    try std.testing.expect(!app.recursive_search_paused);
    try std.testing.expectEqual(@as(?i32, 0), refreshTimeout(&app));
}

test "an unreadable folder in a refresh keeps the previous search results" {
    const allocator = std.testing.allocator;
    var service = @import("search_sessions.zig").Service.init(allocator);
    defer service.deinit();
    var app = try @import("app_tests.zig").testApp();
    defer app.deinit();
    app.search_session_id = try service.createSession();
    var lease = try service.begin(app.search_session_id);
    defer lease.release();
    app.recursive_search_active = true;
    app.recursive_search_running = true;
    app.recursive_generation = lease.generation;
    app.recursive_result_limit = initial_result_limit;
    app.recursive_next_projection_count = initial_result_limit;
    app.recursive_query = try allocator.dupe(u8, "needle");
    app.recursive_root = try allocator.dupe(u8, "/root");

    for ([_][]const u8{ "needle-keep", "needle-new" }, 0..) |name, i| {
        {
            var batch: @import("io_discovery.zig").SearchBatch = .{ .allocator = allocator };
            errdefer batch.deinit();
            const owned_name = try allocator.dupe(u8, name);
            batch.entries.append(allocator, .{ .name = owned_name, .kind = .other }) catch |err| {
                allocator.free(owned_name);
                return err;
            };
            const directory = try allocator.dupeSentinel(u8, "/root", 0);
            acceptResult(&app, .{
                .allocator = allocator,
                .lease = lease.retain(),
                .batch = batch,
                .directory_path = directory,
            });
        }

        if (i == 0) {
            try std.testing.expectEqual(@as(usize, 1), app.recursive_results.items.len);
            app.recursive_previous_results = app.recursive_results;
            app.recursive_previous_bytes = app.recursive_result_bytes;
            app.recursive_results = .empty;
            app.recursive_result_bytes = 0;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), app.recursive_results.items.len);
    try std.testing.expectEqualStrings("needle-new", app.recursive_results.items[0].name);
    const previous_bytes = app.recursive_previous_bytes;
    // Model the normal worker failure result, independent of the test user's uid.
    acceptResult(&app, .{
        .allocator = allocator,
        .lease = lease.retain(),
        .batch = .{ .allocator = allocator },
        .failed = true,
    });
    finish(&app);

    try std.testing.expect(app.recursive_search_failed);
    try std.testing.expect(!app.recursive_search_running);
    try std.testing.expect(app.recursive_previous_results == null);
    try std.testing.expectEqual(previous_bytes, app.recursive_result_bytes);
    try std.testing.expectEqual(@as(usize, 1), app.recursive_results.items.len);
    try std.testing.expectEqualStrings("needle-keep", app.recursive_results.items[0].name);
}
