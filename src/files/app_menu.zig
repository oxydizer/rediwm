//! Files menus: header actions, context menus and their geometry.

const std = @import("std");
const i18n = @import("i18n");
const tr = i18n.tr;
const App = @import("app.zig").App;
const c = @import("c_gfx");
const header = @import("header.zig");
const context_menu = @import("ui").context_menu;
const IconId = @import("ui").layout.IconId;
const places_start = App.places_start;
const MenuKind = @import("app_model.zig").MenuKind;
const PlaceAction = @import("app_model.zig").PlaceAction;
const FileAction = @import("app_model.zig").FileAction;
const Sort = @import("app_model.zig").Sort;
const nowMs = @import("app_draw.zig").nowMs;
const placePinnable = App.placePinnable;

/// Rows of the application menu, in order. `always_on_top` is last: it shows
/// only while the compositor reports the window's state.
pub const AppAction = enum { new_tab, new_window, select_all, invert_selection, show_hidden, folders_first, auto_sizes, terminal, always_on_top };

/// Rows of the New menu. New Branch appears inside a repository.
const NewAction = enum { folder, file, torrent, branch };

pub fn newActions(self: *App) []const NewAction {
    const torrent = @import("app_torrents.zig").enabled and self.chooser == null;
    const branch = self.chooser == null and self.foundRepository() != null;
    if (torrent and branch) return &.{ .folder, .file, .torrent, .branch };
    if (torrent) return &.{ .folder, .file, .torrent };
    if (branch) return &.{ .folder, .file, .branch };
    return &.{ .folder, .file };
}

/// Rows of the View menu on the Details split button: a repository offers
/// its Git View, an ordinary folder offers to become one.
const DetailsAction = enum { file_view, git_view, init_repository };

pub fn detailsActions(self: *App) []const DetailsAction {
    if (self.foundRepository() != null) return &.{ .file_view, .git_view };
    if (self.gitState() == .ordinary) return &.{ .file_view, .init_repository };
    return &.{.file_view};
}

/// Opens the View menu under the Details button.
pub fn openDetailsMenu(self: *App) void {
    const area = header.rect(self.w, self.trashContext(), .list);
    self.focus = .file_view;
    self.openMenu(.details, area.x, area.y + area.h + 4);
    self.invalidate();
}

/// Opens the scope menu from the Search split button.
pub fn openSearchScopeMenu(self: *App) void {
    const area = header.rect(self.w, self.trashContext(), .search);
    self.focus = .file_view;
    self.openMenu(.search_scope, area.x, area.y + area.h + 4);
    self.invalidate();
}

/// Rows of the overflow chevron: whatever the single row could not keep
/// inline at this width. The View rows appear only when the Details toggle
/// itself folded; Sort and New appear whenever they folded; Empty Trash
/// whenever the Trash context did not gain the inline control. The filter
/// rows live in the Sort menu, and the search scope never folds: its
/// chevron is embedded in the location field at every width.
pub const OverflowAction = enum { file_view, grid_view, git_view, init_repository, sort, new, empty_trash };

pub fn overflowActions(self: *App) []const OverflowAction {
    var count: usize = 0;
    const the_band = header.band(self.w, self.trashContext());
    if (the_band == .split) {
        self.overflow_menu_actions[count] = .file_view;
        count += 1;
        self.overflow_menu_actions[count] = .grid_view;
        count += 1;
        if (self.foundRepository() != null) {
            self.overflow_menu_actions[count] = .git_view;
            count += 1;
        } else if (self.gitState() == .ordinary) {
            self.overflow_menu_actions[count] = .init_repository;
            count += 1;
        }
    } else if (the_band == .toggle) {
        self.overflow_menu_actions[count] = .grid_view;
        count += 1;
    }
    if (the_band != .full) {
        self.overflow_menu_actions[count] = .sort;
        count += 1;
        self.overflow_menu_actions[count] = .new;
        count += 1;
    }
    if (self.trashContext() and !header.trashInline(self.w, true)) {
        self.overflow_menu_actions[count] = .empty_trash;
        count += 1;
    }
    return self.overflow_menu_actions[0..count];
}

pub const sort_options = [_]Sort{
    .name,
    .name_desc,
    .size,
    .size_asc,
    .modified,
    .modified_asc,
    .type,
    .type_desc,
};

pub fn runHeader(self: *App, action: header.Action) void {
    if (!self.toolbarButtonEnabled(action)) return;
    if (self.chooser != null and action == .trash) return;
    self.focus = .file_view;
    switch (action) {
        .back => self.back(),
        .forward => self.forward(),
        .up => self.up(),
        // The context-sensitive Trash control empties; moving the selection
        // to the Trash stays on Delete and the file menu.
        .trash => self.openEmptyTrashDialog(),
        .grid, .list => {
            // A repository's Git View exists only in Details: switching
            // modes can change the rows and columns, not just their layout.
            const git_before = self.repository() != null;
            self.list_view = action == .list;
            self.recordFolderView();
            self.last_click_index = null;
            if ((self.repository() != null) != git_before) {
                self.column_resize = null;
                self.scroll_y = 0;
                self.rebuildView();
            }
            self.clampScroll();
            if (self.focused_index) |idx| self.revealIndex(idx);
        },
        .overflow => {
            const area = header.rect(self.w, self.trashContext(), .overflow);
            self.openMenu(.overflow, area.x, area.y + area.h + 4);
        },
        .new => if (self.chooser != null) {
            self.openNewFolderDialog();
        } else {
            const area = header.rect(self.w, self.trashContext(), .new);
            self.openMenu(.new, area.x, area.y + area.h + 4);
        },
        .sort => {
            const area = header.rect(self.w, self.trashContext(), .sort);
            self.openMenu(.sort, area.x, area.y + area.h + 4);
        },
        .search => {
            self.search_visible = !self.search_visible;
            if (self.search_visible) {
                self.focus = .search;
                self.search.select_all = true;
            } else {
                @import("app_search_filter_ui.zig").clear(self);
                self.restored_search_scope = null;
                self.search.text.clearRetainingCapacity();
                self.search.cursor = 0;
                self.rebuildView();
            }
        },
    }
    self.invalidate();
}

const geometry = @import("app_menu_geometry.zig");
pub const menuRowHeight = geometry.menuRowHeight;
pub const isContextMenu = geometry.isContextMenu;
pub const menuWidth = geometry.menuWidth;
const preferredMenuWidth = geometry.preferredMenuWidth;
pub const menuPadding = geometry.menuPadding;
pub const menuSeparatorBefore = geometry.menuSeparatorBefore;
pub const menuSeparatorSpace = geometry.menuSeparatorSpace;
pub const menuHeight = geometry.menuHeight;
pub const menuGlideRect = geometry.menuGlideRect;
pub const menuRowRect = geometry.menuRowRect;
pub const menuIcon = geometry.menuIcon;
pub const backgroundMenu = geometry.backgroundMenu;
pub const menuDisabled = geometry.menuDisabled;
pub const menuHint = geometry.menuHint;
const menuHintFor = geometry.menuHintFor;

const file_menu = @import("app_menu_file.zig");
pub const hasSizeSelection = file_menu.hasSizeSelection;
pub const selectedArchive = file_menu.selectedArchive;
pub const hasSelectedArchiveMembers = file_menu.hasSelectedArchiveMembers;
pub const selectedAppImage = file_menu.selectedAppImage;
pub const fileActions = file_menu.fileActions;
const queueFolderPaste = file_menu.queueFolderPaste;

pub fn placeActions(self: *App) []const PlaceAction {
    const new_window = self.chooser == null;
    const row = self.rowKind(self.menu_place);
    if ((self.menu == .device and row != .device) or (self.menu == .sidebar and row == .device)) return &.{};
    switch (row) {
        .builtin => |index| switch (index) {
            1 => return if (new_window) &.{ .open, .open_window, .empty_trash, .properties } else &.{ .open, .empty_trash, .properties },
            2 => {
                if (!self.recent_entries_available) {
                    return if (new_window) &.{ .open, .open_window } else &.{.open};
                }
                return if (new_window) &.{ .open, .open_window, .clear_history } else &.{ .open, .clear_history };
            },
            else => {},
        },
        .device => return if (self.deviceAt(self.menu_place)) |volume|
            (if (volume.mount == null) &.{.mount} else if (new_window) &.{ .open, .open_window, .eject } else &.{ .open, .eject })
        else
            &.{},
        .pin => {},
    }

    if (!self.placeVisible(self.menu_place)) return &.{};
    const actions = &self.place_menu_actions;
    actions[0] = .open;
    var count: usize = 1;
    const folder = self.bookmarkDirectory(self.menu_place) != null;
    if (new_window and (folder or row == .builtin)) {
        actions[count] = .open_window;
        count += 1;
    }
    if (new_window and folder) {
        actions[count] = .paste_folder;
        count += 1;
    }
    if (new_window and !self.bookmarks_locked) {
        if (row == .pin) {
            actions[count..][0..2].* = .{ .rename_bookmark, .remove_pin };
            count += 2;
        } else if (placePinnable(self.menu_place)) {
            actions[count] = .unpin;
            count += 1;
        }
    }
    if (new_window) {
        actions[count] = if (self.bookmarks_locked) .unlock_bookmarks else .lock_bookmarks;
        count += 1;
        if (!self.bookmarks_locked) {
            actions[count] = .restore_default_bookmarks;
            count += 1;
        }
    }
    actions[count] = .properties;
    return actions[0 .. count + 1];
}

pub fn hasFileClipboard(self: *App) bool {
    return self.clipboard_offer_files or (!self.clipboard_is_text and self.clipboard_paths.items.len != 0);
}

pub fn menuLabels(self: *App) []const []const u8 {
    const messages: []const i18n.Message = switch (self.menu orelse return &.{}) {
        .new => {
            const actions = newActions(self);
            for (actions, 0..) |action, i| self.new_menu_labels[i] = switch (action) {
                .folder => tr("New Folder"),
                .file => tr("New File"),
                .torrent => tr("New Torrent…"),
                .branch => tr("New Branch…"),
            };
            return self.new_menu_labels[0..actions.len];
        },
        .details => {
            const actions = detailsActions(self);
            for (actions, 0..) |action, i| self.new_menu_labels[i] = switch (action) {
                .file_view => tr("File View"),
                .git_view => tr("Git View"),
                .init_repository => tr("Initialize Git repository"),
            };
            return self.new_menu_labels[0..actions.len];
        },
        .search_scope => &.{ i18n.msg("This folder only"), i18n.msg("All subfolders") },
        .overflow => {
            const actions = overflowActions(self);
            for (actions, 0..) |action, i| self.overflow_menu_labels[i] = switch (action) {
                .file_view => tr("File View"),
                .grid_view => tr("Grid View"),
                .git_view => tr("Git View"),
                .init_repository => tr("Initialize Git repository"),
                .sort => tr("Sort…"),
                .new => tr("New…"),
                .empty_trash => tr("Empty Trash…"),
            };
            return self.overflow_menu_labels[0..actions.len];
        },
        // The retired Filter button's rows live here: the sort options and
        // Reset Folder View, then the folder's filters under a separator.
        .sort => blk: {
            const sort_rows = [_]i18n.Message{
                i18n.msg("Name: A to Z"),
                i18n.msg("Name: Z to A"),
                i18n.msg("Largest first"),
                i18n.msg("Smallest first"),
                i18n.msg("Newest first"),
                i18n.msg("Oldest first"),
                i18n.msg("Type: A to Z"),
                i18n.msg("Type: Z to A"),
                i18n.msg("Reset Folder View"),
            };
            var rows: [sort_rows.len + 4]i18n.Message = undefined;
            @memcpy(rows[0..sort_rows.len], &sort_rows);
            var count = sort_rows.len;
            rows[count] = i18n.msg("Folders only");
            count += 1;
            rows[count] = i18n.msg("Show hidden files");
            count += 1;
            if (self.repository() != null) {
                rows[count] = i18n.msg("Show changed files");
                count += 1;
                rows[count] = i18n.msg("Show full paths");
                count += 1;
            }
            break :blk rows[0..count];
        },
        .file => {
            const actions = self.fileActions();
            for (actions, 0..) |action, i| self.file_menu_labels[i] = action.label();
            return self.file_menu_labels[0..actions.len];
        },
        .sidebar, .device => {
            const actions = self.placeActions();
            for (actions, 0..) |action, i| self.place_menu_labels[i] = action.label();
            return self.place_menu_labels[0..actions.len];
        },
        .background => switch (self.backgroundMenu()) {
            .refresh_only => &.{i18n.msg("Refresh")},
            .trash => &.{ i18n.msg("Empty Trash…"), i18n.msg("Restore All"), i18n.msg("Refresh") },
            .normal => &.{ i18n.msg("New Folder"), i18n.msg("New File"), i18n.msg("Paste"), i18n.msg("Refresh") },
        },
        .chooser_filter => return if (self.chooser != null) self.chooser_filter_labels.items else &.{},
        .app => blk: {
            const rows: []const i18n.Message = &.{
                i18n.msg("New Tab"),
                i18n.msg("New Window"),
                i18n.msg("Select All"),
                i18n.msg("Invert Selection"),
                i18n.msg("Show hidden files"),
                i18n.msg("Folders first"),
                i18n.msg("Automatic folder sizes"),
                i18n.msg("Terminal"),
                i18n.msg("Always on Top"),
            };
            break :blk if (self.window_on_top == null) rows[0 .. rows.len - 1] else rows;
        },
    };
    for (messages, 0..) |message, i| self.menu_label_text[i] = message.get();
    return self.menu_label_text[0..messages.len];
}

pub fn openMenu(self: *App, kind: MenuKind, x: f64, y: f64) void {
    @import("app_chooser_completion.zig").dismiss(self);
    if (kind == .file and self.search_visible) self.restore_view = false;
    self.menu = kind;
    self.menu_run_first = kind == .file and self.selectedExecutable() != null;
    self.opened_file_action_count = null;
    self.opened_place_action_count = null;
    if (self.menuLabels().len == 0) {
        self.dismissMenu();
        return;
    }
    if (kind == .file) {
        const actions = self.fileActions();
        @memcpy(self.opened_file_actions[0..actions.len], actions);
        self.opened_file_action_count = actions.len;
        self.refreshTrashRestorable();
    } else if (kind == .sidebar or kind == .device) {
        const actions = self.placeActions();
        @memcpy(self.opened_place_actions[0..actions.len], actions);
        self.opened_place_action_count = actions.len;
    }
    self.menu_preferred_width = preferredMenuWidth(self);
    const height = self.menuHeight();
    self.menu_x = std.math.clamp(x, 4, @max(4, @as(f64, @floatFromInt(self.w)) - self.menuWidth() - 4));
    self.menu_y = std.math.clamp(y, 4, @max(4, @as(f64, @floatFromInt(self.h)) - height - 4));
    self.menu_selected = 0;
    self.last_click_index = null;
    // A new menu fades in on its first row instead of gliding from the last one.
    self.menu_glide.reset();
    self.invalidate();
}

pub fn dismissMenu(self: *App) void {
    if (self.menu == null) return;
    self.menu = null;
    self.menu_preferred_width = 0;
    self.menu_selected = 0;
    self.opened_file_action_count = null;
    self.opened_place_action_count = null;
    self.menu_glide.reset();
    // A full repaint covers the old bounds even when the rows have vanished.
    self.invalidate();
}

pub fn validatedMenuCount(self: *App) usize {
    const kind = self.menu orelse return 0;
    const count = if (kind == .file) file: {
        const actions = self.fileActions();
        if (self.opened_file_action_count) |opened_count| {
            if (!std.mem.eql(FileAction, self.opened_file_actions[0..opened_count], actions)) {
                self.dismissMenu();
                return 0;
            }
        }
        break :file actions.len;
    } else if (kind == .sidebar or kind == .device) place: {
        const actions = self.placeActions();
        if (self.opened_place_action_count) |opened_count| {
            if (!std.mem.eql(PlaceAction, self.opened_place_actions[0..opened_count], actions)) {
                self.dismissMenu();
                return 0;
            }
        }
        break :place actions.len;
    } else self.menuLabels().len;
    if (self.menu_selected >= count) {
        self.dismissMenu();
        return 0;
    }
    return count;
}

/// The application menu, opened from the titlebar's leading button at `x`; a
/// second press on the button closes it.
pub fn toggleAppMenu(self: *App, x: f64) void {
    if (self.menu == .app) {
        self.dismissMenu();
        return;
    }
    self.openMenu(.app, x, 4);
}

pub fn menuHit(self: *App, x: f64, y: f64) ?usize {
    for (0..self.validatedMenuCount()) |row| {
        if (self.menuRowRect(row).contains(x, y)) return row;
    }
    return null;
}

/// A menu row's stable semantic id, whatever its translated label: the same
/// action `runMenu` dispatches on, named. The client inspection snapshot
/// publishes it, so tests target rows by action ("rename", "empty_trash"),
/// never by label or position. Keep it beside `runMenu` when a kind gains
/// or reorders rows.
pub fn menuActionId(self: *App, row: usize) ?[]const u8 {
    switch (self.menu orelse return null) {
        .sidebar, .device => {
            const actions = self.placeActions();
            if (row >= actions.len) return null;
            return @tagName(actions[row]);
        },
        .file => {
            const actions = self.fileActions();
            if (row >= actions.len) return null;
            return @tagName(actions[row]);
        },
        .new => {
            const actions = newActions(self);
            if (row >= actions.len) return null;
            return @tagName(actions[row]);
        },
        .details => {
            const actions = detailsActions(self);
            if (row >= actions.len) return null;
            return @tagName(actions[row]);
        },
        .overflow => {
            const actions = overflowActions(self);
            if (row >= actions.len) return null;
            return @tagName(actions[row]);
        },
        .app => {
            if (row > @backingInt(AppAction.always_on_top)) return null;
            return @tagName(@as(AppAction, @fromBackingInt(@intCast(row))));
        },
        .sort => {
            if (row < sort_options.len) return @tagName(sort_options[row]);
            if (row == sort_options.len) return "reset_folder_view";
            return switch (row - sort_options.len - 1) {
                0 => "folders_only",
                1 => "show_hidden_files",
                2 => if (self.repository() != null) "show_changed_files" else null,
                3 => if (self.repository() != null) "show_full_paths" else null,
                else => null,
            };
        },
        .search_scope => return switch (row) {
            0 => "current_folder",
            1 => "recursive",
            else => null,
        },
        .background => return switch (self.backgroundMenu()) {
            .refresh_only => if (row == 0) "refresh" else null,
            .trash => switch (row) {
                0 => "empty_trash",
                1 => "restore_all",
                2 => "refresh",
                else => null,
            },
            .normal => switch (row) {
                0 => "new_folder",
                1 => "new_file",
                2 => "paste",
                3 => "refresh",
                else => null,
            },
        },
        .chooser_filter => {
            const opts = self.chooser orelse return null;
            if (row >= opts.filters.len) return null;
            return opts.filters[row].name;
        },
    }
}

pub fn runMenu(self: *App, row: usize) void {
    if (row >= self.validatedMenuCount()) return;
    if ((self.menu == .sidebar or self.menu == .details or self.menu == .app) and self.menuDisabled(row)) return;
    const kind = self.menu orelse return;
    const place_action: ?PlaceAction = if (kind == .sidebar or kind == .device) self.placeActions()[row] else null;
    const file_action: ?FileAction = if (kind == .file) self.fileActions()[row] else null;
    if (file_action == .restore and !self.trash_restorable) {
        self.setStatusNotice(tr("Original location unknown: these items have no Trash information"), true);
        return;
    }
    self.dismissMenu();
    switch (kind) {
        .sidebar, .device => if (place_action) |action| switch (action) {
            .open => self.openPlace(self.menu_place),
            .open_window => self.openPlaceWindow(self.menu_place),
            .empty_trash => self.openEmptyTrashDialog(),
            .clear_history => self.worker.clearRecent() catch
                self.setStatusNotice(tr("Could not queue history clearing"), true),
            .unpin => {
                self.unpinned_places |= @as(u8, 1) << @as(u3, @intCast(self.menu_place - places_start));
                self.sidebar_scroll = std.math.clamp(self.sidebar_scroll, 0, self.sidebarScrollMax());
                self.nav_hover = .{};
                self.savePreferences();
            },
            .remove_pin => {
                self.removePin(self.pinIndex(self.menu_place).?);
            },
            .rename_bookmark => {
                const pin = self.pins.items.items[self.pinIndex(self.menu_place).?];
                self.openBookmarkRename(pin.path, @import("app_sidebar_paint.zig").bookmarkLabel(pin));
            },
            .lock_bookmarks, .unlock_bookmarks => self.toggleBookmarksLocked(),
            .restore_default_bookmarks => _ = self.changeBookmarks(.restore_defaults),
            .paste_folder => if (self.bookmarkDirectory(self.menu_place)) |path| queueFolderPaste(self, path, true),
            .properties => {
                var buf: [4096]u8 = undefined;
                // The Trash (built-in row 1) is not a folder with permissions: it has its own window.
                const trash_row = switch (self.rowKind(self.menu_place)) {
                    .builtin => |index| index == 1,
                    else => false,
                };
                if (trash_row) self.openTrashProperties() else if (self.placePath(self.menu_place, &buf)) |path| self.openProperties(path, null);
            },
            .mount => self.activateDevice(self.menu_place - self.deviceBase()),
            .eject => self.ejectDevice(self.menu_place - self.deviceBase()),
        },
        .app => switch (@as(AppAction, @fromBackingInt(@intCast(row)))) {
            .new_tab => self.newTab(),
            .new_window => self.openWindowAt(self.tabStart(self.tab_selected)),
            .select_all => self.applyBulkSelection(.all),
            .invert_selection => self.applyBulkSelection(.invert),
            .show_hidden => self.toggleHidden(),
            .folders_first => {
                self.folders_first = !self.folders_first;
                self.rebuildView();
                self.recordFolderView();
            },
            .auto_sizes => self.toggleAutoFolderSizes(),
            .terminal => self.terminalToggle(),
            .always_on_top => if (self.window_on_top) |on_top| {
                self.window_on_top_request = !on_top;
            },
        },
        .chooser_filter => {
            if (row < self.chooser.?.filters.len) {
                if (self.chooser.?.filter_index != row) self.invalidateChooserSubmission();
                self.chooser.?.filter_index = row;
            }
            self.rebuildView();
        },
        .new => if (row < newActions(self).len) switch (newActions(self)[row]) {
            .folder => self.openNewFolderDialog(),
            .file => self.openNewFileDialog(),
            .torrent => @import("app_torrents.zig").newTorrent(self),
            .branch => self.openNewBranchDialog(),
        },
        .details => if (row < detailsActions(self).len) switch (detailsActions(self)[row]) {
            .file_view => self.setGitView(false),
            .git_view => self.setGitView(true),
            .init_repository => @import("app_git.zig").initRepository(self),
        },
        .overflow => if (row < overflowActions(self).len) switch (overflowActions(self)[row]) {
            .file_view => {
                self.runHeader(.list);
                self.setGitView(false);
            },
            .grid_view => self.runHeader(.grid),
            .git_view => self.setGitView(true),
            .init_repository => @import("app_git.zig").initRepository(self),
            // The folded controls reopen from the overflow chevron; a
            // chooser keeps its direct New Folder dialog.
            .sort, .new => {
                const area = header.rect(self.w, self.trashContext(), .overflow);
                if (overflowActions(self)[row] == .new and self.chooser != null) {
                    self.openNewFolderDialog();
                    return;
                }
                self.openMenu(switch (overflowActions(self)[row]) {
                    .sort => .sort,
                    else => .new,
                }, area.x, area.y + area.h + 4);
            },
            .empty_trash => self.openEmptyTrashDialog(),
        },
        .search_scope => {
            if (self.search_scope) |store| {
                self.restored_search_scope = null;
                if (row == 0) {
                    store.set(.current_folder);
                } else if (row == 1) {
                    store.set(.recursive);
                }
                self.search_scope_seen = store.generation;
                self.savePreferences();
            }
        },
        .sort => {
            if (row < sort_options.len) {
                self.setSort(sort_options[row]);
                self.rebuildView();
                self.recordFolderView();
                self.scroll_y = 0;
                if (self.focused_index) |idx| self.revealIndex(idx);
                self.startSortFeedback(nowMs());
            } else if (row == sort_options.len) {
                self.resetFolderView();
                return;
            } else switch (row - sort_options.len - 1) {
                // The filter rows, moved in from the retired Filter menu.
                0 => {
                    self.folders_only = !self.folders_only;
                    self.scroll_y = 0;
                    self.rebuildView();
                },
                1 => self.toggleHidden(),
                2 => if (self.repository() != null) {
                    self.changed_only = !self.changed_only;
                    self.scroll_y = 0;
                    self.rebuildView();
                },
                3 => if (self.repository() != null) {
                    self.full_paths = !self.full_paths;
                    self.rebuildView();
                },
                else => {},
            }
        },
        .file => if (file_action) |action| file_menu.run(self, action),
        .background => switch (self.backgroundMenu()) {
            .refresh_only => self.refresh(),
            .trash => switch (row) {
                0 => self.openEmptyTrashDialog(),
                1 => self.restoreAll(),
                2 => self.refresh(),
                else => {},
            },
            .normal => switch (row) {
                0 => self.openNewFolderDialog(),
                1 => self.openNewFileDialog(),
                2 => self.paste_requested = true,
                3 => self.refresh(),
                else => {},
            },
        },
    }
    self.invalidate();
}

pub fn renderMenu(self: *App, cr: *c.cairo_t) void {
    if (self.validatedMenuCount() == 0) return;
    const labels = self.menuLabels();
    const context = self.isContextMenu();
    const width = self.menuWidth();
    const height = self.menuHeight();
    context_menu.frame(cr, .{ .x = self.menu_x, .y = self.menu_y, .w = width, .h = height }, context);
    if (self.menu_glide.frame.alpha > 0) if (menuGlideRect(self, self.menu_glide.frame.pos)) |box| {
        context_menu.highlight(cr, .{ .x = box.x, .y = box.y, .w = box.w, .h = box.h }, self.menu_glide.frame.alpha, context);
    };
    for (labels, 0..) |label, i| {
        const row = self.menuRowRect(i);
        const checked = (self.menu == .sort and switch (i) {
            0...sort_options.len - 1 => sort_options[i] == self.effectiveSort(),
            sort_options.len + 1 => self.folders_only,
            sort_options.len + 2 => self.show_hidden,
            sort_options.len + 3 => self.changed_only,
            sort_options.len + 4 => self.full_paths,
            else => false,
        }) or
            (self.menu == .app and switch (@as(AppAction, @fromBackingInt(@intCast(i)))) {
                .show_hidden => self.show_hidden,
                .folders_first => self.folders_first,
                .auto_sizes => self.auto_folder_sizes,
                .always_on_top => self.window_on_top orelse false,
                else => false,
            }) or
            (self.menu == .details and self.list_view and switch (detailsActions(self)[i]) {
                .file_view => self.repository() == null,
                .git_view => self.repository() != null,
                .init_repository => false,
            }) or
            (self.menu == .overflow and switch (overflowActions(self)[i]) {
                .file_view => self.list_view and self.repository() == null,
                .grid_view => !self.list_view,
                .git_view => self.repository() != null,
                else => false,
            }) or
            (self.menu == .search_scope and self.search_scope != null and
                ((i == 0 and @import("app_search.zig").effectiveScope(self) == .current_folder) or
                    (i == 1 and @import("app_search.zig").effectiveScope(self) == .recursive)));
        context_menu.row(cr, .{ .x = row.x, .y = row.y, .w = row.w, .h = row.h }, .{
            .label = label,
            .icon = self.menuIcon(i) orelse if (checked) @as(?IconId, .checkmark) else null,
            .shortcut = if (context or self.menu == .app) menuHintFor(self, i, label) else null,
            .selected = false,
            .separator = self.menuSeparatorBefore(i),
            .disabled = self.menuDisabled(i),
        }, context);
    }
}
