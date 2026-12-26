//! Files listing: navigation, history moves, snapshot sync and the filtered, sorted view.

const std = @import("std");
const torrent_browse = @import("app_torrent_browse.zig");
const ui_profile = @import("ui_profile.zig");
const i18n = @import("i18n");
const tr = i18n.tr;
const App = @import("app.zig").App;
const app_search = @import("app_search.zig");
const anim = @import("ui").anim;
const c = @import("c_gfx");
const worker_mod = @import("worker.zig");
const recent = @import("recent.zig");
const collation = @import("collation.zig");
const listing_memory = @import("listing_memory.zig");
const fold = @import("ui").fold;
const icons = @import("../icon_cache.zig");
const theme = @import("../icon_theme.zig");
const header = @import("header.zig");
const shell_ui = @import("ui").cairo;
const ui_theme = @import("ui").theme;
const chooser_mod = @import("chooser.zig");
const Sort = @import("app_model.zig").Sort;
const ViewItem = @import("app_model.zig").ViewItem;
const nowMs = @import("app_draw.zig").nowMs;
const setSource = @import("app_draw.zig").setSource;
const withAlpha = @import("app_draw.zig").withAlpha;
const drawEllipsis = @import("app_draw.zig").drawEllipsis;
const measureText = @import("app_draw.zig").measureText;
const formatPermissions = @import("app_draw.zig").formatPermissions;

pub fn navigate(self: *App, new_path: []const u8) void {
    if (!self.recentAvailable() and recent.isLocation(new_path)) return;
    app_search.captureView(self) catch return;
    self.history.navigate(new_path) catch return;
    self.applyHistoryNav(self.history.current);
}

pub fn navigateAndReveal(self: *App, item_path: []const u8) !void {
    const owned = try self.allocator.dupe(u8, item_path);
    errdefer self.allocator.free(owned);
    const parent = std.fs.path.dirname(owned) orelse return error.InvalidSelectionParent;
    try app_search.captureView(self);
    if (self.history.view.search == null) return error.NoSearch;
    try self.history.navigate(parent);
    self.history.view.reveal = owned;
    self.applyHistoryNav(self.history.current);
}

pub fn refresh(self: *App) void {
    // A torrent is not on disk: its rows come from the helper.
    if (torrent_browse.active(self)) {
        self.rebuildView();
        return;
    }
    // A virtual directory cannot be scanned by the filesystem worker.
    // Refresh its manifest projection instead while the transfer is active.
    if (self.transfer_browse_root != null and @import("app_ghosts.zig").active(self)) {
        self.transfer_rows_dirty = true;
        self.rebuildView();
        return;
    }
    clearTransferBrowse(self);
    self.revalidateFolderSizes();
    self.beginLoading();
    self.active_request_id = self.worker.refresh();
    self.invalidate();
}

/// Select the newly grouped folder when this refresh reaches the view.
pub fn refreshAndSelectFolder(self: *App, destination: []const u8) void {
    const name = std.fs.path.basename(destination);
    const path = @import("worker_scan.zig").listingPath(self.allocator, self.history.current, name) catch {
        self.refresh();
        return;
    };
    if (self.grouped_folder_selection) |old| self.allocator.free(old);
    self.grouped_folder_selection = path;
    if (!self.show_hidden and std.mem.startsWith(u8, name, ".")) {
        self.toggleHidden();
    } else {
        self.refresh();
    }
}

pub fn toggleHidden(self: *App) void {
    self.show_hidden = !self.show_hidden;
    self.beginLoading();
    self.active_request_id = self.worker.setShowHidden(self.show_hidden);
    self.invalidate();
}

pub fn selectOnLoad(self: *App, path: []const u8) void {
    const owned = self.allocator.dupe(u8, path) catch return;
    cancelInitialSelection(self);
    self.initial_selection = owned;
    if (!self.show_hidden and std.mem.startsWith(u8, std.fs.path.basename(path), ".")) self.toggleHidden();
}

/// Install one bounded, owned group. An allocation failure preserves the old reveal.
pub fn selectManyOnLoad(self: *App, paths: []const []const u8) !void {
    if (paths.len == 0 or paths.len > 16) return error.InvalidSelectionCount;
    var pending: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (pending.items) |path| self.allocator.free(path);
        pending.deinit(self.allocator);
    }
    var needs_hidden = false;
    for (paths) |path| {
        if (!std.mem.eql(u8, std.fs.path.dirname(path) orelse "/", self.history.current))
            return error.InvalidSelectionParent;
        const owned = try self.allocator.dupe(u8, path);
        pending.append(self.allocator, owned) catch |err| {
            self.allocator.free(owned);
            return err;
        };
        needs_hidden = needs_hidden or std.mem.startsWith(u8, std.fs.path.basename(path), ".");
    }
    cancelInitialSelection(self);
    self.initial_selections = pending;
    if (needs_hidden and !self.show_hidden) self.toggleHidden();
}

pub fn cancelInitialSelection(self: *App) void {
    if (self.initial_selection) |path| self.allocator.free(path);
    self.initial_selection = null;
    for (self.initial_selections.items) |path| self.allocator.free(path);
    self.initial_selections.deinit(self.allocator);
    self.initial_selections = .empty;
}

pub fn back(self: *App) void {
    if (!self.history.canBack()) return;
    app_search.captureView(self) catch return;
    if (self.history.back() catch null) |path| {
        self.applyHistoryNav(path);
    }
}

pub fn forward(self: *App) void {
    if (!self.history.canForward()) return;
    app_search.captureView(self) catch return;
    if (self.history.forward() catch null) |path| {
        self.applyHistoryNav(path);
    }
}

pub fn up(self: *App) void {
    app_search.captureView(self) catch return;
    if (self.history.up() catch null) |path| {
        self.applyHistoryNav(path);
    }
}

pub fn home(self: *App) void {
    app_search.captureView(self) catch return;
    if (self.history.home(self.home_dir) catch null) |path| {
        self.applyHistoryNav(path);
    }
}

fn pathWithinTransferBrowse(path: []const u8, root: []const u8) bool {
    if (std.mem.eql(u8, path, root)) return true;
    if (root.len == 1 and root[0] == '/') return std.mem.startsWith(u8, path, "/");
    return path.len > root.len and
        std.mem.startsWith(u8, path, root) and
        path[root.len] == '/';
}

fn clearTransferBrowse(self: *App) void {
    if (self.transfer_browse_root) |root| self.allocator.free(root);
    self.transfer_browse_root = null;
}

/// A virtual browse starts only from a genuinely missing transfer directory.
/// A directory that already exists on disk must retain normal navigation.
fn isMissingTransferDirectory(self: *App, path: []const u8) bool {
    for (self.items.items) |item| {
        if (!std.mem.eql(u8, item.path, path)) continue;
        return item.is_dir and item.transfer_ghost and item.missing;
    }
    return false;
}

pub fn listingAllocator(self: *const App) std.mem.Allocator {
    return listing_memory.forAllocator(self.allocator);
}

pub fn applyHistoryNav(self: *App, path: []const u8) void {
    cancelInitialSelection(self);
    app_search.reset(self);
    // Keep browsing virtually while the target remains inside the original
    // missing directory. This also makes Back/Forward work for nested ghosts.
    var transfer_browse = false;
    if (self.transfer_browse_root) |root| {
        if (pathWithinTransferBrowse(path, root)) {
            transfer_browse = true;
        } else {
            clearTransferBrowse(self);
        }
    }
    // Entering a missing ghost directory from a real listing establishes a
    // new virtual root. Existing directories continue through normal scanning.
    if (!transfer_browse and isMissingTransferDirectory(self, path)) {
        self.transfer_browse_root = self.allocator.dupe(u8, path) catch null;
        transfer_browse = self.transfer_browse_root != null;
    }
    // Inside a torrent, nothing is scanned either.
    const torrent = torrent_browse.active(self);
    if (torrent) {
        clearTransferBrowse(self);
        transfer_browse = true;
    }

    self.navigation_count +%= 1;
    if (self.paste_folder_requested) |destination| self.allocator.free(destination);
    self.paste_folder_requested = null;
    if (self.grouped_folder_selection) |pending| self.allocator.free(pending);
    self.grouped_folder_selection = null;
    if (self.chooser != null) {
        self.invalidateChooserSubmission();
        @import("app_chooser_completion.zig").dismiss(self);
    }
    if (@import("app_chooser_multiple.zig").enabled(self)) {
        @import("app_chooser_multiple.zig").showAfterNavigation(self);
    } else if (self.chooser != null and self.chooser.?.mode == .open) self.setChooserName("");
    self.cancelWheel();
    self.cancelDrag();
    self.cancelRunningFolderSizes();
    self.restore_view = true;
    self.edit_revision += 1;
    self.text_dragging = false;
    self.updateTitle();
    self.menu = null;
    app_search.restoreField(self);
    // Drop the previous rows before starting a scan that may take a while.
    self.items.deinit(self.listingAllocator());
    self.items = .empty;
    _ = self.items_arena.reset(.free_all);
    if (!transfer_browse) {
        if (self.snapshot) |snap| snap.destroy();
        self.snapshot = null;
    }
    self.scroll_y = 0;
    self.selection_anchor = null;
    self.focused_index = null;
    self.applyFolderView();
    if (transfer_browse) {
        self.loading = false;
        self.scan_notice_shown = false;
    } else {
        self.beginLoading();
    }
    self.error_message = null;

    self.location.text.clearRetainingCapacity();
    self.location.text.appendSlice(self.allocator, path) catch {};
    self.location.cursor = self.location.text.items.len;
    self.location.select_all = false;
    self.location.anchor = self.location.cursor;
    self.location.scroll = 0;

    torrent_browse.leave(self);
    if (torrent) torrent_browse.enter(self);
    if (transfer_browse) {
        self.rebuildView();
        if (self.restore_view) self.restoreView();
    } else {
        if (self.history.view.reveal) |item_path| {
            if (std.mem.startsWith(u8, std.fs.path.basename(item_path), ".")) self.show_hidden = true;
        }
        self.active_request_id = self.worker.navigateLocation(path, self.show_hidden, self.history.archive_len);
        self.syncRecursiveSearch();
    }
    self.invalidate();
}

// A navigate()/refresh()/toggleHidden() call bumps active_request_id and
// tags the worker request with it; the worker may still be finishing a
// scan for an earlier request when the new one lands. Applying that
// snapshot anyway would flash the previous directory's listing (or an
// empty/error state from a request that's since been superseded).
pub fn isStaleSnapshot(snapshot_request_id: u64, active_request_id: u64) bool {
    return snapshot_request_id < active_request_id;
}

/// Damage only the surfaces that display file-operation byte progress.
/// Structural changes still use invalidate(), because they can change layout.
pub fn sync(self: *App) void {
    const profile_started = ui_profile.start();
    defer ui_profile.finish(profile_started, "sync", self.items.items.len);
    defer self.syncVisibleFolderSizes();

    self.recent_entries_available = self.worker.recentEntriesAvailable();

    if (self.worker.takeApplicationNotice()) |notice| self.setStatusNotice(notice.message, notice.failed);
    if (self.worker.takeHistoryNotice()) |notice| {
        if (notice.failed) {
            self.setStatusNotice(
                if (notice.clear) tr("Could not clear recent history") else tr("Could not remove recent entry"),
                true,
            );
        } else if (self.isRecent()) {
            self.beginLoading();
            self.active_request_id = self.worker.refresh();
        }
    }
    if (self.worker.takeThemeNotice()) |notice| {
        defer self.worker.allocator.free(notice);
        self.setStatusNotice(notice, false);
    }
    self.syncFolderSizes();
    self.syncFolderView();
    if (self.search_scope) |store| {
        if (store.generation != self.search_scope_seen) {
            self.search_scope_seen = store.generation;
            self.invalidate();
        }
    }
    self.syncRecursiveSearch();
    if (self.recursive_search_dirty and self.selection_band == null and
        self.drag_origin == null and !self.wheel_glide.active())
    {
        self.recursive_search_dirty = false;
        self.rebuildView();
    }
    if (self.dialog) |*dlg| if (dlg.trash_properties) |*props| if (props.poll()) self.invalidate();
    _ = c.pthread_mutex_lock(&self.worker.mutex);
    const animation_settings = self.worker.animation_settings;
    const new_theme = self.worker.theme;
    self.worker.theme = null;
    const auto_sizes_saved = self.worker.auto_sizes_saved;
    self.worker.auto_sizes_saved = null;
    _ = c.pthread_mutex_unlock(&self.worker.mutex);
    if (auto_sizes_saved) |ok| {
        self.auto_sizes_save_pending = false;
        if (!ok) self.setStatusNotice(tr("Could not save the Files setting."), true);
        self.invalidate();
    }
    if (new_theme) |theme_update| {
        self.single_click_open = theme_update.single_click_open;
        self.audio_player = theme_update.audio_player;
        self.setDefaultFoldersFirst(theme_update.folders_first);
        self.setAutoFolderSizes(theme_update.auto_folder_sizes);
        self.open_on_release = null;
        theme_update.apply();
        self.theme_cfg.override_root = @import("app_kit").settings.iconRoot();
        const base = @import("app_kit").settings.iconTheme();
        self.theme_cfg.theme_name = if (base.len > 0) base else if (std.c.getenv("REDIWM_ICON_THEME")) |name| std.mem.span(name) else "Adwaita";
        const warmup = @import("icon_warmup.zig");
        self.theme_cfg.generation = if (self.theme_reported) warmup.renew() else warmup.adopt(self.theme_cfg);
        self.theme_reported = true;
        self.requestIcons();
        self.invalidate();
    }
    if (!anim.currentSettings().eql(animation_settings)) {
        self.cancelWheel();
        anim.applySettings(animation_settings);
    }
    const width: f32 = @bitCast(self.worker.scrollbar_width.load(.acquire));
    if (width != self.scrollbar_width) {
        self.scrollbar_width = width;
        self.clampScroll();
        self.invalidate();
    }
    if (self.status_notice != null and nowMs() >= self.status_notice_until) {
        self.allocator.free(self.status_notice.?);
        self.status_notice = null;
        self.invalidate();
    }

    // A background refresh must not reorder items or cancel a gesture
    // while the button is held. The worker retains its latest snapshot;
    // the first loop after release applies it.
    if (self.selection_band != null or self.drag_origin != null or
        self.wheel_glide.active())
    {
        return;
    }
    const snap = self.worker.takeSnapshot() orelse {
        if (self.worker.takeGit()) |result| return applyGit(self, result);
        if (self.torrents.rows_changed or self.transfer_rows_dirty) {
            self.transfer_rows_dirty = false;
            self.rebuildView();
        }
        return;
    };
    applySnapshot(self, snap);
    if (self.worker.takeGit()) |result| applyGit(self, result);
}

/// A Git result for the folder on screen replaces the window's; one for an
/// earlier request or another folder is dropped.
pub fn applyGit(self: *App, result: *worker_mod.GitResult) void {
    const snap = self.snapshot orelse return result.destroy();
    if (isStaleSnapshot(result.request_id, self.active_request_id) or !std.mem.eql(u8, result.dir, snap.dir)) {
        result.destroy();
        return;
    }
    replaceGit(self, result);
    self.rebuildView();
}

fn replaceGit(self: *App, result: ?*worker_mod.GitResult) void {
    if (self.git_result) |old| old.destroy();
    self.git_result = result;
}

pub fn applySnapshot(self: *App, snap: *worker_mod.Snapshot) void {
    if (isStaleSnapshot(snap.request_id, self.active_request_id) or
        !std.mem.eql(u8, snap.dir, self.history.current))
    {
        snap.destroy();
        return;
    }
    // A worker result from before virtual navigation must never replace the
    // manifest-backed listing with a snapshot of another directory.
    if (self.transfer_browse_root != null or torrent_browse.active(self)) {
        snap.destroy();
        if (self.torrents.rows_changed or self.transfer_rows_dirty) {
            self.transfer_rows_dirty = false;
            self.rebuildView();
        }
        return;
    }
    @import("app_chooser_completion.zig").invalidateSnapshot(self);
    if (self.snapshot) |old| {
        if (std.mem.eql(u8, old.dir, snap.dir)) app_search.requestRefresh(self);
        old.destroy();
    }
    self.snapshot = snap;
    // A listing carries a Git result on entering a folder; a rescan keeps
    // the window's until the Git thread publishes the next.
    if (snap.git) |git| {
        snap.git = null;
        replaceGit(self, git);
    } else if (self.git_result) |git_result| {
        if (!std.mem.eql(u8, git_result.dir, snap.dir)) replaceGit(self, null);
    }
    self.column_resize = null;
    self.clampSidebarScroll();
    if (!self.recursive_search_active) self.loading = false;
    if (self.restore_view) {
        if (self.history.view.reveal) |path| {
            if (!self.show_hidden and @import("worker_scan.zig").isHiddenEntry(snap.hidden_entries, std.fs.path.basename(path))) {
                self.toggleHidden();
                return;
            }
            // A search can find a file inside a repository while Git View is
            // showing only changed files. Show the filesystem row on entry.
            for (snap.items) |item| {
                if (!std.mem.eql(u8, item.path, path) or item.missing) continue;
                if (self.changedOnly()) self.changed_only = false;
                if (!item.is_dir) self.folders_only = false;
                break;
            }
        }
    }
    // The new folder may have a different name from the items a search matched.
    if (self.grouped_folder_selection) |path| {
        if (!self.changedOnly() and self.search.text.items.len > 0) {
            for (snap.items) |item| {
                if (!item.is_dir or !std.mem.eql(u8, item.path, path)) continue;
                if (!self.matches(item)) {
                    self.search.text.clearRetainingCapacity();
                    self.search.cursor = 0;
                    self.search_visible = false;
                }
                break;
            }
        }
    }
    self.revalidateFolderSizes();
    self.rebuildView();
    self.transfer_rows_dirty = false;
    if (self.restore_view and !self.recursive_search_active and self.history.view.reveal == null) {
        if (self.menu == .file) self.dismissMenu();
        self.restoreView();
    }
    applyInitialSelection(self, snap.dir, snap.request_id);
    if (self.archive_selection) |path| {
        self.archive_selection = null;
        defer self.allocator.free(path);
        for (self.items.items, 0..) |*item, i| {
            if (!std.mem.eql(u8, item.path, path)) continue;
            if (self.menu == .file) self.dismissMenu();
            for (self.items.items) |*row| row.selected = false;
            item.selected = true;
            self.focus = .file_view;
            self.focused_index = i;
            self.selection_anchor = i;
            self.revealIndex(i);
            break;
        }
    }
    if (self.grouped_folder_selection) |path| {
        self.grouped_folder_selection = null;
        defer self.allocator.free(path);
        for (self.items.items, 0..) |item, i| {
            if (!item.is_dir or item.missing or !std.mem.eql(u8, item.path, path)) continue;
            if (self.menu == .file) self.dismissMenu();
            for (self.items.items, 0..) |*row, index| row.selected = index == i;
            self.focus = .file_view;
            self.focused_index = i;
            self.selection_anchor = i;
            self.revealIndex(i);
            break;
        }
    }
}

/// Only a current listing of the requested parent may consume the reveal.
pub fn applyInitialSelection(self: *App, dir: []const u8, request_id: u64) void {
    if (isStaleSnapshot(request_id, self.active_request_id)) return;
    if (!std.mem.eql(u8, dir, self.history.current)) return;
    const history_reveal = if (self.restore_view) self.history.view.reveal else null;
    const one = self.initial_selection orelse history_reveal;
    if (one == null and self.initial_selections.items.len == 0) return;
    const paths: []const []const u8 = if (self.initial_selections.items.len > 0)
        self.initial_selections.items
    else
        &.{one.?};
    for (paths) |path| {
        if (!std.mem.eql(u8, std.fs.path.dirname(path) orelse "/", dir)) return;
    }
    defer {
        if (history_reveal != null) self.restore_view = false;
        cancelInitialSelection(self);
    }
    // Give keyboard focus to the first requested item that is actually shown.
    var first: ?usize = null;
    for (paths) |path| {
        for (self.items.items, 0..) |item, i| {
            if (item.missing or (history_reveal != null and (item.transfer_stub or item.transfer_ghost)) or
                !std.mem.eql(u8, item.path, path)) continue;
            first = i;
            break;
        }
        if (first != null) break;
    }
    const reveal = first orelse return;
    if (self.menu == .file) self.dismissMenu();
    for (self.items.items) |*row| row.selected = false;
    for (self.items.items) |*row| {
        if (row.missing or (history_reveal != null and (row.transfer_stub or row.transfer_ghost))) continue;
        for (paths) |path| {
            if (std.mem.eql(u8, row.path, path)) {
                row.selected = true;
                break;
            }
        }
    }
    self.focus = .file_view;
    self.focused_index = reveal;
    self.selection_anchor = reveal;
    self.revealIndex(reveal);
}

/// Switches Details between File View and a repository's Git View. Either
/// choice shows Details: Git View exists only there.
pub fn setGitView(self: *App, on: bool) void {
    const was_list = self.list_view;
    if (self.git_view == on and was_list) return;
    if (self.git_view != on) {
        self.git_view = on;
        self.savePreferences();
    }
    if (!was_list and self.chooser == null) {
        self.list_view = true;
        self.recordFolderView();
    }
    self.column_resize = null;
    self.scroll_y = 0;
    self.nav_hover = .{};
    self.rebuildView();
    self.clampSidebarScroll();
    self.last_click_index = null;
}

/// The Git view with only changed files lists them flat, from any depth.
pub fn shownName(self: *App, item: worker_mod.Item) []const u8 {
    return if (self.changedOnly() and self.full_paths and item.label.len > 0) item.label else item.name;
}

pub fn matches(self: *App, item: worker_mod.Item) bool {
    // Deleted tracked files are rows of the Git view only.
    if (item.missing and self.repository() == null) return false;
    if (self.chooser) |opts| {
        if (!item.is_dir) {
            if (opts.mode == .folder) return false;
            if (opts.filters.len > 0 and !chooser_mod.matches(opts.filters[@min(opts.filter_index, opts.filters.len - 1)], item.name, .live)) return false;
        }
    }
    if (self.folders_only and !item.is_dir) return false;
    const searchable = if (self.recursive_search_active and item.label.len > 0)
        item.label
    else
        self.shownName(item);
    return fold.contains(searchable, self.search.text.items, .{ .turkish = @import("i18n").isTurkish() });
}

pub fn lessThan(mode: Sort, left: ViewItem, right: ViewItem) bool {
    return ordered(.{ .mode = mode, .folders_first = true }, left, right);
}

pub const Order = struct { mode: Sort, folders_first: bool };

pub fn ordered(order_by: Order, left: ViewItem, right: ViewItem) bool {
    const mode = order_by.mode;
    // Directories ahead of files for every sort mode, unless turned off.
    if (order_by.folders_first and left.is_dir != right.is_dir) return left.is_dir;
    if (mode == .size or mode == .size_asc) {
        if (left.is_dir and right.is_dir) {
            const a_calc = left.bytes >= 0;
            const b_calc = right.bytes >= 0;
            if (a_calc != b_calc) return a_calc;
            if (a_calc and b_calc and left.bytes != right.bytes) {
                return if (mode == .size) left.bytes > right.bytes else left.bytes < right.bytes;
            }
        } else if (left.bytes != right.bytes) {
            return if (mode == .size) left.bytes > right.bytes else left.bytes < right.bytes;
        }
    }
    const a_date = if (left.opened != 0) left.opened else left.mtime;
    const b_date = if (right.opened != 0) right.opened else right.mtime;
    if (mode == .modified and a_date != b_date) return a_date > b_date;
    if (mode == .modified_asc and a_date != b_date) return a_date < b_date;
    if (mode == .type or mode == .type_desc) {
        const order = std.mem.order(u8, itemType(left), itemType(right));
        if (order != .eq) return if (mode == .type) order == .lt else order == .gt;
    }
    const order = collation.order(left.sort_key orelse left.text(), right.sort_key orelse right.text(), left.text(), right.text(), left.path, right.path);
    return if (mode == .name_desc) order == .gt else order == .lt;
}

fn oldItem(items: []const ViewItem, index: ?usize) ?*const ViewItem {
    const i = index orelse return null;
    return if (i < items.len) &items[i] else null;
}

fn sameEntry(left: ViewItem, right: ViewItem) bool {
    return std.mem.eql(u8, left.path, right.path) and std.meta.eql(left.entry_key, right.entry_key);
}

pub fn rebuildView(self: *App) void {
    const torrent = torrent_browse.active(self);
    // A torrent's rows need no listing; a window opened straight into one
    // may have none yet.
    if (self.snapshot == null and !torrent and !self.recursive_search_active) return;
    const snap_opt = self.snapshot;
    const profile_started = ui_profile.start();
    defer ui_profile.finish(profile_started, "listing_rebuild", self.items.items.len);
    defer @import("app_chooser_multiple.zig").projectRows(self);

    self.torrents.rows_changed = false;
    // Keep old storage alive until names, selection and focus have been copied.
    // Both a worker refresh and a local filter can rebuild this view.
    self.cancelWheel();
    self.cancelDrag();
    self.view_revision +%= 1;
    const allocator = self.listingAllocator();
    var old_arena = self.items_arena;
    defer old_arena.deinit();
    var old_items = self.items;
    defer old_items.deinit(allocator);
    const old_focus = oldItem(old_items.items, self.focused_index);
    const old_anchor = oldItem(old_items.items, self.selection_anchor);
    const old_click = oldItem(old_items.items, self.last_click_index);
    const file_menu_open = self.menu == .file;
    var old_selection_count: usize = 0;
    var selected_paths = std.StringHashMap(ViewItem).init(allocator);
    defer selected_paths.deinit();
    for (old_items.items) |item| {
        if (file_menu_open and item.selected) old_selection_count += 1;
        if (item.selected or item.selection_fill.alpha > 0 or item.selection_border.alpha > 0) selected_paths.put(item.path, item) catch {};
    }
    var new_selection_count: usize = 0;
    var menu_targets_changed = false;
    self.items_arena = std.heap.ArenaAllocator.init(allocator);
    const mem = self.items_arena.allocator();
    self.items = .empty;
    self.error_message = if (self.recursive_search_active or self.transfer_browse_root != null or torrent) null else snap_opt.?.err_msg;
    self.focused_index = null;
    self.selection_anchor = null;
    self.last_click_index = null;
    if (self.error_message == null) {
        if (self.recursive_search_active) {
            for (app_search.displayedResults(self)) |result| {
                if (!self.matches(result)) continue;
                const previous = if (selected_paths.get(result.path)) |item| prev: {
                    break :prev if (std.meta.eql(item.entry_key, result.entry_key)) item else null;
                } else null;
                self.items.append(allocator, .{
                    .entry_key = result.entry_key,
                    .name = mem.dupe(u8, result.name) catch continue,
                    .label = mem.dupe(u8, result.label) catch continue,
                    .path = mem.dupe(u8, result.path) catch continue,
                    .is_dir = result.is_dir,
                    .is_symlink = result.is_symlink,
                    .is_broken = result.is_broken,
                    .bytes = result.bytes,
                    .mtime = result.mtime,
                    .mode = result.mode,
                    .owner_uid = result.owner_uid,
                    .permissions_text = mem.dupe(u8, "") catch continue,
                    .icon_name = mem.dupe(u8, result.icon_name) catch continue,
                    .selected = if (previous) |item| item.selected else false,
                    .selection_fill = if (previous) |item| item.selection_fill else .{},
                    .selection_border = if (previous) |item| item.selection_border else .{},
                }) catch continue;
            }
        } else if (torrent) {
            torrent_browse.appendRows(self, mem, &selected_paths);
        } else if (self.transfer_browse_root == null) {
            const snap = snap_opt.?;
            // Git comes apart from the listing (`worker_git.zig`): statuses
            // by name, deleted files as extra rows, the flat changed list.
            const git_result = self.git_result;
            const repo: ?@import("git.zig").Repository = if (git_result) |found| found.repository else null;
            const missing: []const worker_mod.Item = if (git_result) |found| found.missing else &.{};
            var listed: std.StringHashMapUnmanaged(void) = .empty;
            defer listed.deinit(self.allocator);
            if (missing.len > 0) for (snap.items) |present| listed.put(self.allocator, present.name, {}) catch {};
            const changed_only = self.changedOnly();
            const sources: [2][]const worker_mod.Item = if (changed_only)
                .{ if (git_result) |found| found.changed else &.{}, &.{} }
            else
                .{ snap.items, missing };
            for (sources, 0..) |source, part| for (source) |candidate| {
                // A file deleted in Git but present again on disk is a listing row.
                if (part == 1 and listed.contains(candidate.name)) continue;
                if (!self.matches(candidate)) continue;
                const from_listing = part == 0 and !changed_only;
                const previous = if (selected_paths.get(candidate.path)) |item| prev: {
                    break :prev if (std.meta.eql(item.entry_key, candidate.entry_key)) item else null;
                } else null;
                const selected = if (previous) |item| item.selected else false;
                var bytes = candidate.bytes;
                if (candidate.is_dir and !candidate.is_symlink) {
                    // Folders sort by what is known of their size, unknown last.
                    bytes = -1;
                    if (self.size_service orelse @import("app_folder_size.zig").sharedService()) |svc| {
                        const info = svc.lookupIdentity(null, candidate.path, candidate.directory_key);
                        if (info.known()) bytes = info.bytes;
                    }
                }
                self.items.append(allocator, .{
                    .name = mem.dupe(u8, candidate.name) catch continue,
                    .label = mem.dupe(u8, if (self.changedOnly() and self.full_paths) candidate.label else "") catch continue,
                    .sort_key = if (if (self.changedOnly() and self.full_paths and candidate.label.len > 0) candidate.label_key else candidate.name_key) |key| mem.dupe(u8, key) catch continue else null,
                    .path = mem.dupe(u8, candidate.path) catch continue,
                    .is_dir = candidate.is_dir,
                    .is_symlink = candidate.is_symlink,
                    .is_broken = candidate.is_broken,
                    .entry_key = candidate.entry_key,
                    .directory_key = candidate.directory_key,
                    .git_status = if (from_listing) (if (repo) |repository| repository.status(candidate.name) else candidate.git_status) else candidate.git_status,
                    .git_lines = if (from_listing) (if (repo) |repository| repository.lines(candidate.name) else candidate.git_lines) else candidate.git_lines,
                    .missing = candidate.missing,
                    .bytes = bytes,
                    .mtime = candidate.mtime,
                    .opened = candidate.opened,
                    .mode = candidate.mode,
                    .owner_uid = candidate.owner_uid,
                    .permissions_text = std.fmt.allocPrint(mem, "{s} ({s})", .{ formatPermissions(candidate.mode), candidate.owner }) catch continue,
                    .icon_name = mem.dupe(u8, candidate.icon_name) catch continue,
                    .icon_candidates = @import("associations.zig").dupeCandidates(mem, candidate.icon_candidates) catch continue,
                    .selected = selected,
                    .selection_fill = if (previous) |item| item.selection_fill else .{},
                    .selection_border = if (previous) |item| item.selection_border else .{},
                }) catch continue;
            };
            self.appendTorrentRows(mem, &selected_paths);
        }
        if (!torrent and !self.recursive_search_active) @import("app_ghosts.zig").appendRows(self, mem, &selected_paths);
        // Transfer placeholders and synthetic snapshots have no worker key.
        // Give those rows keys from the same locale before sorting so every
        // comparison uses one collation, including mixed real/stub folders.
        var fallback_locale: ?collation.Locale = null;
        defer if (fallback_locale) |*locale| locale.deinit();
        var missing_key = false;
        for (self.items.items) |*item| {
            if (item.sort_key != null) continue;
            if (fallback_locale == null) fallback_locale = (if (snap_opt) |snap| collation.Locale.init(snap.collation_name) else null) orelse collation.Locale.init("C").?;
            item.sort_key = fallback_locale.?.key(mem, item.text()) catch null;
            missing_key = missing_key or item.sort_key == null;
        }
        // Allocation failure must not mix byte and locale comparisons: that
        // could make the comparator non-transitive.
        if (missing_key) for (self.items.items) |*item| {
            item.sort_key = null;
        };
        std.mem.sort(ViewItem, self.items.items, Order{ .mode = self.effectiveSort(), .folders_first = self.folders_first }, ordered);
        for (self.items.items, 0..) |item, i| {
            if (old_focus) |previous| {
                if (sameEntry(previous.*, item)) self.focused_index = i;
            }
            if (old_anchor) |previous| {
                if (sameEntry(previous.*, item)) self.selection_anchor = i;
            }
            if (old_click) |previous| {
                if (sameEntry(previous.*, item)) self.last_click_index = i;
            }
            if (file_menu_open and item.selected) {
                new_selection_count += 1;
                const previous = selected_paths.get(item.path) orelse {
                    menu_targets_changed = true;
                    continue;
                };
                if (!previous.selected or !sameEntry(previous, item) or
                    previous.missing != item.missing or previous.transfer_stub != item.transfer_stub or
                    previous.transfer_ghost != item.transfer_ghost)
                    menu_targets_changed = true;
            }
        }
    }
    if (file_menu_open and (menu_targets_changed or old_selection_count != new_selection_count or
        (old_focus != null and self.focused_index == null))) self.dismissMenu();
    _ = self.validatedMenuCount();
    if (self.recursive_search_active) {
        const projected = app_search.displayedResults(self).len;
        self.recursive_next_projection_count = @max(32, projected * 2);
    }
    if (self.recursive_search_active and self.restore_view) self.restoreView() else self.clampScroll();
    self.invalidate();
}

pub fn sortColumn(self: *App) usize {
    return switch (self.effectiveSort()) {
        .name, .name_desc => 0,
        .size, .size_asc => 1,
        .type, .type_desc => 2,
        .modified, .modified_asc => 3,
    };
}

pub fn sortDescending(self: *App) bool {
    return switch (self.effectiveSort()) {
        .name_desc, .size, .modified, .type_desc => true,
        else => false,
    };
}

pub fn startSortFeedback(self: *App, now: i64) void {
    if (!self.list_view) return;
    self.sort_feedback.animation.pulse(now, 1, 0, 220);
    _ = self.sort_feedback.step(now, false);
    self.invalidate();
}

pub fn paintSortFeedback(self: *App, cr: *c.cairo_t, rect: header.Rect) void {
    if (self.sort_feedback.alpha <= 0) return;
    setSource(cr, withAlpha(ui_theme.shellPalette().accent, 0.10 * self.sort_feedback.alpha));
    c.cairo_rectangle(cr, rect.x, rect.y, rect.w, rect.h);
    c.cairo_fill(cr);
}

pub fn sortByColumn(self: *App, column: usize) void {
    if (column >= 4 or (self.repository() != null and column != 0)) return;
    const reverse = self.sortColumn() == column and !self.sortDescending();
    const mode: Sort = switch (column) {
        0 => if (reverse) .name_desc else .name,
        1 => if (reverse) .size else .size_asc,
        2 => if (reverse) .type_desc else .type,
        else => if (reverse) .modified else .modified_asc,
    };
    self.setSort(mode);
    self.rebuildView();
    self.recordFolderView();
    self.startSortFeedback(nowMs());
}

pub fn renderColumns(self: *App, cr: *c.cairo_t) void {
    if (!self.list_view or self.awaitingGitView()) return;
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_rectangle(cr, @floatFromInt(self.sidebarWidth()), @floatFromInt(self.contentTop()), @floatFromInt(self.w - self.sidebarWidth() - self.scrollbarGutter()), 30);
    c.cairo_clip(cr);
    setSource(cr, ui_theme.global.app_bar);
    c.cairo_rectangle(cr, @floatFromInt(self.sidebarWidth()), @floatFromInt(self.contentTop()), @floatFromInt(self.w - self.sidebarWidth()), 30);
    c.cairo_fill(cr);
    for (self.columnLabels(), 0..) |label, i| {
        const rect = self.listColumn(i);
        if (i + 1 < self.columnLabels().len) {
            setSource(cr, withAlpha(ui_theme.global.window_fg, 0.2));
            c.cairo_rectangle(cr, rect.x + rect.w - 0.5, rect.y + 6, 1, rect.h - 12);
            c.cairo_fill(cr);
        }
        const sorted = self.sortColumn() == i and (self.repository() == null or i == 0);
        const hovered = self.hoverKey() == 400 + i;
        if (sorted) {
            setSource(cr, ui_theme.global.surface);
            c.cairo_rectangle(cr, rect.x, rect.y, rect.w, rect.h);
            c.cairo_fill(cr);
        }
        if (hovered) {
            setSource(cr, ui_theme.global.surface_hover);
            c.cairo_rectangle(cr, rect.x, rect.y, rect.w, rect.h);
            c.cairo_fill(cr);
        }
        if (sorted) self.paintSortFeedback(cr, rect);
        // Narrow columns step down one more, so "Modified" still fits.
        const size: f64 = if (rect.w < 75) shell_ui.headingSize() - 1 else shell_ui.headingSize();
        const label_width = @max(0, rect.w - (if (sorted) @as(f64, 20) else 8));
        setSource(cr, ui_theme.global.window_fg);
        drawEllipsis(cr, label, rect.x + 4, rect.y + 20, label_width, size, true);
        if (sorted) {
            // Six pixels between the label's advance and the triangle.
            const x = rect.x + 4 + @min(measureText(cr, label, size, true), label_width) + 9;
            const y = rect.y + 15;
            const direction: f64 = if (self.sortDescending()) 1 else -1;
            c.cairo_move_to(cr, x - 3, y - 2 * direction);
            c.cairo_line_to(cr, x + 3, y - 2 * direction);
            c.cairo_line_to(cr, x, y + 2 * direction);
            c.cairo_close_path(cr);
            c.cairo_fill(cr);
        }
    }
}

pub fn itemType(item: ViewItem) []const u8 {
    if (item.is_broken) return tr("Broken link");
    if (item.is_symlink) return tr("Link");
    if (item.is_dir) return tr("Folder");
    const ext = std.fs.path.extension(item.name);
    return if (ext.len > 1) ext[1..] else tr("File");
}

pub fn isRecent(self: *const App) bool {
    return recent.isLocation(self.history.current);
}

pub fn recentAvailable(self: *const App) bool {
    return if (self.chooser) |opts| opts.mode == .open else true;
}

pub fn effectiveSort(self: *const App) Sort {
    return if (self.isRecent()) self.recent_sort_mode else self.sort_mode;
}

pub fn setSort(self: *App, mode: Sort) void {
    if (self.isRecent()) self.recent_sort_mode = mode else self.sort_mode = mode;
}
