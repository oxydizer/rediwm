//! Folder tabs. The active tab's folder lives in the `App` as always (`history`,
//! the listing); a tab only keeps what it needs to be brought back: its
//! `History` (current folder, back and forward stacks, and the scroll and
//! selection each entry remembers). The sort and grid/list choice belong to
//! the folder (`app_folder_views.zig`), not the tab. Switching parks the active
//! folder in its tab, takes the other tab's, and lists it again. No second
//! listing, worker or watcher exists: only the active tab owns `items`.

const std = @import("std");
const i18n = @import("i18n");
const tr = i18n.tr;
const app_mod = @import("app.zig");
const App = app_mod.App;
const history_mod = @import("history.zig");
const recent = @import("recent.zig");

/// The most tabs the strip carries (the protocol's limit).
pub const max_tabs = 128;

pub const FolderTab = struct {
    id: usize,
    /// Null for the active tab: its history is `App.history`.
    history: ?history_mod.History = null,
};

/// The first tab exists as soon as anything asks about tabs.
pub fn ensureTabs(self: *App) void {
    if (self.tabs.items.len > 0) return;
    const tab = self.allocator.create(FolderTab) catch return;
    tab.* = .{ .id = self.tab_next_id };
    self.tab_next_id += 1;
    self.tabs.append(self.allocator, tab) catch {
        self.allocator.destroy(tab);
        return;
    };
    self.tab_selected = 0;
}

pub fn deinitTabs(self: *App) void {
    for (self.tabs.items) |tab| {
        if (tab.history) |*history| history.deinit();
        self.allocator.destroy(tab);
    }
    self.tabs.deinit(self.allocator);
}

fn folderName(self: *const App, path: []const u8) []const u8 {
    if (recent.isLocation(path)) return tr("Recent");
    if (self.trash_dir) |trash| if (std.mem.eql(u8, path, trash)) return tr("Trash");
    if (std.mem.eql(u8, path, "/")) return "/";
    return std.fs.path.basename(path);
}

/// What tab `i` is called: its folder's name.
pub fn tabTitle(self: *const App, i: usize) []const u8 {
    const tab = self.tabs.items[i];
    if (tab.history) |history| return folderName(self, history.current);
    return folderName(self, self.history.current);
}

pub fn findTab(self: *const App, id: usize) ?usize {
    for (self.tabs.items, 0..) |tab, i| if (tab.id == id) return i;
    return null;
}

/// Parks the active folder in its tab.
fn park(self: *App) void {
    const tab = self.tabs.items[self.tab_selected];
    self.rememberView();
    tab.history = self.history;
}

/// Takes tab `i`'s folder as the active one and lists it.
fn activate(self: *App, i: usize) void {
    const tab = self.tabs.items[i];
    self.history = tab.history.?;
    tab.history = null;
    self.tab_selected = i;
    self.applyHistoryNav(self.history.current);
}

pub fn switchTab(self: *App, i: usize) void {
    ensureTabs(self);
    if (i >= self.tabs.items.len or i == self.tab_selected) return;
    park(self);
    activate(self, i);
}

/// Steps to the next (or previous) tab, wrapping.
pub fn stepTabs(self: *App, forward: bool) void {
    ensureTabs(self);
    const count = self.tabs.items.len;
    if (count < 2) return;
    switchTab(self, if (forward) (self.tab_selected + 1) % count else (self.tab_selected + count - 1) % count);
}

/// A tab beside the active one, showing the same folder. An archive's inside
/// cannot be reopened that way, so a tab made there starts at home.
pub fn newTab(self: *App) void {
    const initial_location = if (self.history.archive_len > 0 or recent.isLocation(self.history.current)) self.home_dir else self.history.current;
    openTab(self, initial_location, true);
}

/// A tab on `path`, beside the active one; `activate` switches to it, else it
/// opens in the background like a browser's middle click.
pub fn openTab(self: *App, path: []const u8, activate_it: bool) void {
    openTabAt(self, path, activate_it, 0, false);
}

/// Opens a path borrowed from the active breadcrumb trail in the background.
pub fn openBreadcrumbTab(self: *App, path: []const u8) void {
    const archive_len = if (path.len >= self.history.archive_len) self.history.archive_len else 0;
    openTabAt(self, path, false, archive_len, archive_len > 0 and self.history.torrent);
}

fn openTabAt(self: *App, path: []const u8, activate_it: bool, archive_len: usize, torrent: bool) void {
    if (self.chooser != null) return;
    ensureTabs(self);
    if (self.tabs.items.len == 0 or self.tabs.items.len >= max_tabs) return;
    var history = history_mod.History.init(self.allocator, path) catch return;
    history.archive_len = archive_len;
    history.torrent = torrent;
    const tab = self.allocator.create(FolderTab) catch {
        history.deinit();
        return;
    };
    tab.* = .{ .id = self.tab_next_id, .history = history };
    const at = self.tab_selected + 1;
    self.tabs.insert(self.allocator, at, tab) catch {
        history.deinit();
        self.allocator.destroy(tab);
        return;
    };
    self.tab_next_id += 1;
    // `at` is after the active tab, so the selection index has not moved.
    if (activate_it) switchTab(self, at) else self.invalidate();
}

/// Closes tab `i`; the last tab closes the window.
pub fn closeTab(self: *App, i: usize) void {
    ensureTabs(self);
    if (i >= self.tabs.items.len) return;
    if (self.tabs.items.len == 1) {
        self.closed = true;
        return;
    }
    const tab = self.tabs.items[i];
    if (i != self.tab_selected) {
        if (tab.history) |*history| history.deinit();
        self.allocator.destroy(tab);
        _ = self.tabs.orderedRemove(i);
        if (i < self.tab_selected) self.tab_selected -= 1;
        self.invalidate();
        return;
    }
    // The active tab goes: its neighbour takes over.
    const next = if (i + 1 < self.tabs.items.len) i + 1 else i - 1;
    self.history.deinit();
    self.allocator.destroy(tab);
    _ = self.tabs.orderedRemove(i);
    const at = if (next > i) next - 1 else next;
    const heir = self.tabs.items[at];
    self.history = heir.history.?;
    heir.history = null;
    self.tab_selected = at;
    self.applyHistoryNav(self.history.current);
}

/// Whether this window can give a tab away or take one: nothing waiting on an
/// answer that may name a folder of the tab.
pub fn movable(self: *const App) bool {
    return self.dialog == null and self.chooser == null;
}

/// A real folder to open a window on, for tab `i`: its own, or home where the
/// tab is inside an archive or the Recent view, which a new window cannot start in.
pub fn start(self: *const App, i: usize) []const u8 {
    const history = if (i < self.tabs.items.len) (if (self.tabs.items[i].history) |*h| h else &self.history) else &self.history;
    if (history.archive_len > 0 or recent.isLocation(history.current)) return self.home_dir;
    return history.current;
}

/// Frees a tab that was taken and will not be adopted.
pub fn discard(self: *App, tab: *FolderTab) void {
    if (tab.history) |*history| history.deinit();
    self.allocator.destroy(tab);
}

/// Removes the tab with `id` without freeing it; it carries its folder, its
/// back and forward history. A window left with no tabs closes.
pub fn take(self: *App, id: usize) ?*FolderTab {
    ensureTabs(self);
    const i = findTab(self, id) orelse return null;
    const tab = self.tabs.items[i];
    if (i != self.tab_selected) {
        _ = self.tabs.orderedRemove(i);
        if (i < self.tab_selected) self.tab_selected -= 1;
        self.invalidate();
        return tab;
    }
    if (self.tabs.items.len == 1) {
        // The window keeps a stand-in for its own `deinit`: the real folder
        // goes with the tab.
        const stand_in = history_mod.History.init(self.allocator, self.history.current) catch return null;
        park(self);
        self.history = stand_in;
        _ = self.tabs.orderedRemove(0);
        self.closed = true;
        return tab;
    }
    park(self);
    _ = self.tabs.orderedRemove(i);
    // The neighbour takes over, as when the active tab is closed.
    const at = if (i < self.tabs.items.len) i else i - 1;
    activate(self, at);
    return tab;
}

/// Puts a tab taken from another window at `index` (the end if beyond it) and
/// makes it the active one. The tab gets this window's next id.
pub fn adopt(self: *App, tab: *FolderTab, index: usize) !void {
    ensureTabs(self);
    if (self.tabs.items.len >= max_tabs or tab.history == null) return error.TooManyTabs;
    const at = @min(index, self.tabs.items.len);
    try self.tabs.insert(self.allocator, at, tab);
    tab.id = self.tab_next_id;
    self.tab_next_id += 1;
    if (at <= self.tab_selected) self.tab_selected += 1;
    park(self);
    activate(self, at);
}

/// A window that starts with one tab swaps it for the one it was made for.
pub fn replaceBlank(self: *App, tab: *FolderTab) !void {
    ensureTabs(self);
    if (self.tabs.items.len != 1) return error.NotBlank;
    try adopt(self, tab, 1);
    const blank = self.tabs.orderedRemove(0);
    if (blank.history) |*history| history.deinit();
    self.allocator.destroy(blank);
    self.tab_selected -= 1;
    self.invalidate();
}

/// Moves tab `from` so it ends at `to`; the active tab stays active.
pub fn moveTab(self: *App, from: usize, to: usize) void {
    ensureTabs(self);
    if (from >= self.tabs.items.len or self.tabs.items.len == 0) return;
    const target = @min(to, self.tabs.items.len - 1);
    if (from == target) return;
    const active = self.tabs.items[self.tab_selected];
    const tab = self.tabs.orderedRemove(from);
    self.tabs.insertAssumeCapacity(target, tab);
    for (self.tabs.items, 0..) |item, i| if (item == active) {
        self.tab_selected = i;
    };
    self.invalidate();
}
