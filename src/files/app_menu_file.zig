//! Which file operations are available for the current selection.

const std = @import("std");
const tr = @import("i18n").tr;
const App = @import("app.zig").App;
const archive = @import("archive.zig");
const FileAction = @import("app_model.zig").FileAction;
const app_menu = @import("app_menu.zig");
const hasFileClipboard = app_menu.hasFileClipboard;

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
    const share = actions.len > 0 and @import("app_opening.zig").canShare(self);
    const run_first = self.menu == .file and self.menu_run_first and actions.len != 0 and actions[0] == .open;
    if (!group and paste == null and !run_first and !create_archive and !containing_folder and !share) return actions;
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
    if (share) {
        const entries = self.file_menu_actions[0..end];
        const after = std.mem.indexOfScalar(FileAction, entries, .open_with) orelse
            std.mem.indexOfScalar(FileAction, entries, .open) orelse offset;
        insertFileAction(&self.file_menu_actions, &end, after + 1, .send_to_device);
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

pub fn queueFolderPaste(self: *App, path: []const u8, bookmark: bool) void {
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

pub fn run(self: *App, action: FileAction) void {
    switch (action) {
        .open => self.activateSelected(),
        .run => self.runSelected(),
        .open_with => self.openWithDialog(),
        .send_to_device => @import("app_opening.zig").sendToDevice(self) catch {
            self.setStatusNotice(tr("Could not open this selection in RediDrop"), true);
        },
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
    }
}
