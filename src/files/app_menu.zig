//! Files menus: header actions, context menus and their geometry.

const std = @import("std");
const i18n = @import("i18n");
const tr = i18n.tr;
const App = @import("app.zig").App;
const archive = @import("archive.zig");
const c = @import("c_gfx");
const header = @import("header.zig");
const context_menu = @import("ui").context_menu;
const IconId = @import("ui").layout.IconId;
const open_with = @import("open_with.zig");
const properties = @import("properties.zig");
const places_start = App.places_start;
const MenuKind = @import("app_model.zig").MenuKind;
const PlaceAction = @import("app_model.zig").PlaceAction;
const FileAction = @import("app_model.zig").FileAction;
const Sort = @import("app_model.zig").Sort;
const nowMs = @import("app_draw.zig").nowMs;
const placePinnable = App.placePinnable;

/// Rows of the application menu, in order. `always_on_top` is last: it shows
/// only while the compositor reports the window's state.
const AppAction = enum { new_tab, new_window, select_all, invert_selection, show_hidden, folders_first, auto_sizes, terminal, always_on_top };

/// Rows of the New menu. New Branch appears inside a repository.
const NewAction = enum { folder, file, torrent, branch };

fn newActions(self: *App) []const NewAction {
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

const sort_options = [_]Sort{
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

pub fn menuRowHeight(self: *App) usize {
    const count = self.menuLabels().len;
    if (count == 0) return 0;
    const context = self.isContextMenu();
    if (context or self.menu == .app) {
        // Keep all actions reachable at the client's minimum height.
        const available: usize = @intCast(@max(0, self.h - 8));
        const spacing = 2 * self.menuPadding() + self.menuSeparatorSpace();
        const maximum: usize = if (context) context_menu.row_height else 30;
        return @min(maximum, (available -| spacing) / count);
    }
    return if (self.menu == .sort) 24 else 30;
}

pub fn isContextMenu(self: *App) bool {
    return self.menu == .file or self.menu == .background or self.menu == .sidebar or self.menu == .device;
}

fn minimumMenuWidth(self: *App) f64 {
    if (self.menu == .file and @import("app_folder_selection.zig").eligible(self))
        return 300;
    if (self.menu == .app) return 252;
    return if (self.isContextMenu()) context_menu.width else 220;
}

pub fn menuWidth(self: *App) f64 {
    const requested = if (self.menu_preferred_width > 0) self.menu_preferred_width else minimumMenuWidth(self);
    return @min(requested, @as(f64, @floatFromInt(@max(1, self.w - 8))));
}

fn preferredMenuWidth(self: *App) f64 {
    var width = minimumMenuWidth(self);
    const context = self.isContextMenu();
    if (context or self.menu == .app) {
        const scale: f32 = @floatFromInt(@max(1, self.scale));
        for (self.menuLabels(), 0..) |label, i|
            width = @max(width, context_menu.preferredRowWidth(label, menuHintFor(self, i, label), false, context, scale));
    }
    return width;
}

pub fn menuPadding(_: *App) usize {
    return context_menu.padding;
}

pub fn menuSeparatorBefore(self: *App, row: usize) bool {
    return switch (self.menu orelse return false) {
        .file => switch (self.fileActions()[row]) {
            .cut, .extract, .extract_to, .restore, .remove_from_history, .properties => true,
            // Git View: the Git actions, then the opening ones.
            .open, .open_containing_folder => row > 0 and switch (self.fileActions()[row - 1]) {
                .commit_selected, .view_changes => true,
                else => false,
            },
            else => false,
        },
        .background => row == 2,
        .sidebar => switch (self.placeActions()[row]) {
            .clear_history, .properties => true,
            else => false,
        },
        .sort => row == 2 or row == 4 or row == 6 or row == sort_options.len or row == sort_options.len + 1,
        .new => newActions(self)[row] == .branch,
        .details => detailsActions(self)[row] == .init_repository,
        .overflow => switch (overflowActions(self)[row]) {
            .sort => row > 0,
            .empty_trash => row > 0,
            else => false,
        },
        .app => row == @backingInt(AppAction.select_all) or row == @backingInt(AppAction.show_hidden) or row == @backingInt(AppAction.terminal) or
            row == @backingInt(AppAction.always_on_top),
        else => false,
    };
}

pub fn menuSeparatorSpace(self: *App) usize {
    var count: usize = 0;
    for (0..self.menuLabels().len) |row| {
        if (self.menuSeparatorBefore(row)) count += 7;
    }
    return count;
}

pub fn menuHeight(self: *App) f64 {
    const count = self.menuLabels().len;
    if (count == 0) return 0;
    return @floatFromInt(count * self.menuRowHeight() +
        2 * self.menuPadding() + self.menuSeparatorSpace());
}

/// The highlight's box at fractional row `pos`, separator gaps included.
pub fn menuGlideRect(self: *App, pos: f32) ?header.Rect {
    const count = self.menuLabels().len;
    if (self.menu == null or count == 0) return null;
    const span = @import("ui").menu_glide.ends(count, pos);
    const low = self.menuRowRect(span.index);
    const high = self.menuRowRect(span.next);
    const box = context_menu.glideBox(.{ .x = low.x, .y = low.y, .w = low.w, .h = low.h }, .{ .x = high.x, .y = high.y, .w = high.w, .h = high.h }, span.fraction);
    return .{ .x = box.x, .y = box.y, .w = box.w, .h = box.h };
}

// Painting and hit testing share the row geometry, including separator gaps.
pub fn menuRowRect(self: *App, row: usize) header.Rect {
    const row_height = self.menuRowHeight();
    if (row_height == 0) return .{ .x = self.menu_x, .y = self.menu_y, .w = 0, .h = 0 };
    var offset = self.menuPadding() + row * row_height;
    for (0..row + 1) |i| {
        if (self.menuSeparatorBefore(i)) offset += 7;
    }
    const pad: f64 = @floatFromInt(self.menuPadding());
    return .{
        .x = self.menu_x + pad,
        .y = self.menu_y + @as(f64, @floatFromInt(offset)),
        .w = self.menuWidth() - 2 * pad,
        .h = @floatFromInt(row_height),
    };
}

pub fn menuIcon(self: *App, row: usize) ?IconId {
    // Reuse the shell glyphs until dedicated file-action artwork is available.
    return switch (self.menu orelse return null) {
        .file => self.fileActions()[row].icon(),
        .background => switch (self.backgroundMenu()) {
            .refresh_only => .refresh,
            .trash => ([_]IconId{ .trash, .undo, .refresh })[row],
            .normal => ([_]IconId{ .plus, .edit, .paste, .refresh })[row],
        },
        .overflow => switch (overflowActions(self)[row]) {
            .file_view => IconId.view_list,
            .grid_view => IconId.view_grid,
            .git_view, .init_repository => IconId.git_branch,
            .sort => IconId.sort,
            .new => IconId.plus,
            .empty_trash => IconId.trash,
        },
        else => null,
    };
}

/// What the empty-space menu offers: Recent and archives only refresh, the
/// Trash view manages its contents, other folders create and paste.
pub fn backgroundMenu(self: *App) enum { normal, refresh_only, trash } {
    if (self.history.archive_len > 0 or self.isRecent()) return .refresh_only;
    return switch (self.trashRelation()) {
        .none => .normal,
        .root => .trash,
        .inside => .refresh_only,
    };
}

/// Restore stays visible but faded when no selected entry has the metadata
/// to say where it belongs.
pub fn menuDisabled(self: *App, row: usize) bool {
    return switch (self.menu orelse return false) {
        .file => row < self.fileActions().len and self.fileActions()[row] == .restore and !self.trash_restorable,
        .sidebar => row < self.placeActions().len and self.placeActions()[row] == .paste_folder and !hasFileClipboard(self),
        // Grid or list, sort and folders-first back to the defaults.
        .sort => row == sort_options.len and self.folderViewIsDefault(),
        // One Git operation at a time.
        .details => detailsActions(self)[row] == .init_repository and @import("app_requests.zig").waiting(self, .git),
        .overflow => overflowActions(self)[row] == .init_repository and @import("app_requests.zig").waiting(self, .git),
        .app => switch (@as(AppAction, @fromBackingInt(@intCast(row)))) {
            .select_all, .invert_selection => self.items.items.len == 0 or !self.canBulkSelect(),
            .auto_sizes => self.auto_sizes_save_pending,
            else => false,
        },
        else => false,
    };
}

// Faint shortcut text shown on the right of a menu row.
pub fn menuHint(self: *App, row: usize) ?[]const u8 {
    return menuHintFor(self, row, self.menuLabels()[row]);
}

fn menuHintFor(self: *App, row: usize, label: []const u8) ?[]const u8 {
    if (self.menu == .app) return switch (@as(AppAction, @fromBackingInt(@intCast(row)))) {
        .select_all => "CTRL+A",
        .invert_selection => "CTRL+SHIFT+I",
        else => null,
    };
    if (std.mem.eql(u8, label, tr("Properties"))) return "ALT+ENTER";
    if (self.menu != .file and self.menu != .background) return null;
    const hints = [_][2][]const u8{
        .{ tr("Open"), "CTRL+O" },
        .{ tr("Cut"), "CTRL+X" },
        .{ tr("Copy"), "CTRL+C" },
        .{ tr("Paste"), "CTRL+V" },
        .{ tr("Rename"), "F2" },
        .{ tr("Move to Trash"), "DELETE" },
        .{ tr("Refresh"), "F5" },
    };
    for (hints) |hint| {
        if (std.mem.eql(u8, label, hint[0])) return hint[1];
    }
    return null;
}

pub fn hasSizeSelection(self: *App) bool {
    for (self.items.items) |item| {
        if (item.selected and !item.transfer_ghost and item.is_dir and !item.is_symlink and !item.transfer_stub) return true;
    }
    return false;
}

pub fn selectedArchive(self: *App) ?[]const u8 {
    if (self.chooser != null or self.history.archive_len > 0) return null;
    var selected: ?[]const u8 = null;
    for (self.items.items) |item| {
        if (!item.selected or item.transfer_ghost) continue;
        if (selected != null or item.is_dir or item.is_broken or item.missing or !archive.candidate(item.name)) return null;
        selected = item.path;
    }
    return selected;
}

/// Archive members use virtual paths. Regular files and directories can be
/// exported after materializing them through the selected-member extractor.
pub fn hasSelectedArchiveMembers(self: *const App) bool {
    const archive_len = self.history.archive_len;
    if (self.chooser != null or archive_len == 0 or self.history.torrent or self.history.current.len < archive_len)
        return false;

    var count: usize = 0;
    for (self.items.items) |item| {
        if (!item.selected or item.transfer_ghost) continue;
        if (item.transfer_stub or item.is_symlink or item.is_broken or item.missing)
            return false;
        if (item.path.len <= archive_len + 1 or item.path[archive_len] != '/' or
            !std.mem.eql(u8, item.path[0..archive_len], self.history.current[0..archive_len]))
            return false;
        count += 1;
    }
    return count != 0;
}

pub fn selectedAppImage(self: *App) ?[]const u8 {
    if (self.chooser != null or self.history.archive_len > 0) return null;
    var selected: ?[]const u8 = null;
    for (self.items.items) |item| {
        if (!item.selected or item.transfer_ghost) continue;
        if (selected != null or item.is_dir or item.is_broken or item.missing or item.transfer_stub or !@import("appimage.zig").candidate(item.name)) return null;
        selected = item.path;
    }
    return selected;
}

pub fn fileActions(self: *App) []const FileAction {
    const actions = baseFileActions(self);
    const containing_folder = actions.len > 0 and selectedSearchResult(self) != null and
        std.mem.indexOfScalar(FileAction, actions, .open_containing_folder) == null;
    const group = @import("app_folder_selection.zig").eligible(self);
    const create_archive = @import("app_archive_create.zig").eligible(self);
    const paste = if (pasteFolder(self) != null) std.mem.indexOfScalar(FileAction, actions, .paste) else null;
    const run_first = self.menu == .file and self.menu_run_first and actions.len != 0 and actions[0] == .open;
    if (!group and paste == null and !run_first and !create_archive and !containing_folder) return actions;
    const offset: usize = @intFromBool(group);
    if (group) self.file_menu_actions[0] = .new_folder_from_selection;
    @memcpy(self.file_menu_actions[offset .. actions.len + offset], actions);
    if (run_first) self.file_menu_actions[offset] = .run;
    if (paste) |index| self.file_menu_actions[index + offset] = .paste_into_folder;
    var end = actions.len + offset;
    if (create_archive) {
        // Keep Properties last, with Create Archive before Trash when present.
        const entries = self.file_menu_actions[0..end];
        const insert_at = std.mem.indexOfScalar(FileAction, entries, .trash) orelse
            std.mem.indexOfScalar(FileAction, entries, .properties) orelse end;
        insertFileAction(&self.file_menu_actions, &end, insert_at, .create_archive);
    }
    if (containing_folder) insertFileAction(&self.file_menu_actions, &end, 1, .open_containing_folder);
    return self.file_menu_actions[0..end];
}

fn insertFileAction(actions: []FileAction, end: *usize, index: usize, action: FileAction) void {
    std.mem.copyBackwards(FileAction, actions[index + 1 .. end.* + 1], actions[index..end.*]);
    actions[index] = action;
    end.* += 1;
}

fn selectedSearchResult(self: *App) ?[]const u8 {
    if (!self.search_visible or self.search.text.items.len == 0 or self.chooser != null or
        self.history.archive_len != 0 or self.history.torrent or self.transfer_browse_root != null or
        self.repository() != null) return null;
    var selected: ?[]const u8 = null;
    for (self.items.items) |item| {
        if (!item.selected) continue;
        if (selected != null or item.missing or item.transfer_ghost or item.transfer_stub or
            !std.fs.path.isAbsolute(item.path) or std.fs.path.dirname(item.path) == null) return null;
        selected = item.path;
    }
    return selected;
}

fn selectedRecentPath(self: *App) ?[]const u8 {
    if (!self.isRecent() or self.chooser != null) return null;
    var selected: ?[]const u8 = null;
    for (self.items.items) |item| {
        if (!item.selected) continue;
        if (selected != null or item.transfer_ghost or item.transfer_stub or
            item.path.len == 0 or !std.fs.path.isAbsolute(item.path)) return null;
        selected = item.path;
    }
    return selected;
}

fn queueFolderPaste(self: *App, path: []const u8, bookmark: bool) void {
    const destination = self.allocator.dupe(u8, path) catch return;
    if (self.paste_folder_requested) |old| self.allocator.free(old);
    self.paste_folder_requested = destination;
    self.paste_bookmark_requested = bookmark;
}

fn pasteFolder(self: *App) ?[]const u8 {
    if (self.chooser != null or self.loading or self.transfer_browse_root != null or
        self.history.archive_len != 0 or self.history.torrent or self.isRecent() or self.trashReadOnly()) return null;
    if (!hasFileClipboard(self)) return null;

    var directory: ?[]const u8 = null;
    for (self.items.items) |item| {
        if (!item.selected) continue;
        if (directory != null or !item.is_dir or item.is_broken or item.missing or
            item.transfer_ghost or item.transfer_stub) return null;
        directory = item.path;
    }
    return directory;
}

fn baseFileActions(self: *App) []const FileAction {
    var has_actionable_selection = false;
    var only_transfers = true;
    for (self.items.items) |item| {
        if (!item.selected or item.transfer_ghost) continue;
        has_actionable_selection = true;
        if (!item.transfer_stub) only_transfers = false;
    }
    if (!has_actionable_selection) return &.{};
    if (only_transfers) return &.{.open};
    // Git View is for Git: version control first, then opening. Cut, copy,
    // paste, rename and trash belong to File View.
    if (self.repository() != null and self.chooser == null) return @import("app_git.zig").fileActions(self);
    if (self.history.archive_len > 0) {
        if (!self.hasSelectedArchiveMembers()) return &.{.open};
        for (self.items.items) |item| {
            if (item.selected and !item.transfer_ghost and item.is_dir)
                return &.{ .open, .copy, .extract_to };
        }
        return &.{ .open, .open_with, .copy, .extract_to };
    }
    // Entries here are already deleted: put back or remove for good, but never
    // cut, rename, paste or trash again. Folders inside a trashed folder have
    // no metadata, so they only open, copy and show properties.
    switch (self.trashRelation()) {
        .root => return &.{ .open, .copy, .restore, .delete_permanently, .properties },
        .inside => return &.{ .open, .copy, .properties },
        .none => {},
    }
    if (self.isRecent()) {
        // Remove from History stays just above Properties, the last entry:
        // tests/files_controls.py reaches it with Up, Up.
        const forget = selectedRecentPath(self) != null;
        if (self.selectedAppImage() != null) return if (forget)
            &.{ .open, .open_with, .add_application, .cut, .copy, .rename, .trash, .remove_from_history, .properties }
        else
            &.{ .open, .open_with, .add_application, .cut, .copy, .rename, .trash, .properties };
        if (self.selectedArchive() != null) return if (forget)
            &.{ .open, .open_with, .extract, .extract_to, .cut, .copy, .rename, .trash, .remove_from_history, .properties }
        else
            &.{ .open, .open_with, .extract, .extract_to, .cut, .copy, .rename, .trash, .properties };
        if (self.canOpenWith()) return if (forget)
            &.{ .open, .open_with, .cut, .copy, .rename, .trash, .remove_from_history, .properties }
        else
            &.{ .open, .open_with, .cut, .copy, .rename, .trash, .properties };
        return if (forget)
            &.{ .open, .cut, .copy, .rename, .trash, .remove_from_history, .properties }
        else
            &.{ .open, .cut, .copy, .rename, .trash, .properties };
    }
    if (self.selectedAppImage() != null) return &.{ .open, .open_with, .add_application, .cut, .copy, .paste, .rename, .trash, .properties };
    if (self.selectedArchive() != null) return &.{ .open, .open_with, .extract, .extract_to, .cut, .copy, .paste, .rename, .trash, .properties };
    if (self.canOpenWith()) return &.{ .open, .open_with, .cut, .copy, .paste, .rename, .trash, .properties };
    if (self.hasSizeSelection()) return &.{ .open, .cut, .copy, .paste, .rename, .trash, .size, .properties };
    return &.{ .open, .cut, .copy, .paste, .rename, .trash, .properties };
}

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

fn hasFileClipboard(self: *App) bool {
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
        .file => if (file_action) |action| switch (action) {
            .open => self.activateSelected(),
            .run => self.runSelected(),
            .open_with => self.openWithDialog(),
            .add_application => self.addApplication(),
            .extract => if (self.selectedArchive()) |path| self.startExtraction(path, std.fs.path.dirname(path) orelse "/"),
            .extract_to => self.chooseExtractionFolder(),
            .cut => self.cutSelected(),
            .copy => self.copySelected(),
            .paste => self.paste_requested = true,
            .paste_into_folder => if (pasteFolder(self)) |path| {
                queueFolderPaste(self, path, false);
                self.paste_requested = false;
            },
            .rename => self.openRenameDialog(),
            .new_folder_from_selection => @import("app_folder_selection.zig").openDialog(self),
            .trash, .delete_permanently => self.openTrashConfirmDialog(),
            .restore => self.restoreSelected(),
            .remove_from_history => if (selectedRecentPath(self)) |path| {
                self.worker.forgetRecent(path) catch
                    self.setStatusNotice(tr("Could not queue history removal"), true);
            },
            .size => self.calculateSizeSelected(),
            .properties => self.openSelectedProperties(),
            .commit_selected => @import("app_git.zig").openCommitDialog(self),
            .view_changes => @import("app_git.zig").viewChanges(self),
            .open_containing_folder => if (selectedSearchResult(self)) |path| {
                self.navigateAndReveal(path) catch {};
            } else if (self.repository() != null) {
                @import("app_git.zig").openContainingFolder(self);
            },
            .create_archive => self.openCreateArchiveDialog(),
        },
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
