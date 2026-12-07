//! Files clipboard and file operations: copy, cut, paste, size and delete.

const std = @import("std");
const i18n = @import("i18n");
const tr = i18n.tr;
const App = @import("app.zig").App;
const recent = @import("recent.zig");
const ops_mod = @import("ops.zig");
const clipboard_mod = @import("clipboard.zig");
const deletion = @import("../delete_dialog.zig");
const trash = @import("trash.zig");
const c = @import("c_gfx");

fn startArchiveExport(self: *App, purpose: App.ArchiveExportPurpose) !void {
    _ = try @import("app_archives.zig").startExport(self, purpose);
}

/// The export's tag, for the drag to wait on.
pub fn startArchiveDragExport(self: *App) !u64 {
    return @import("app_archives.zig").startExport(self, .drag);
}

pub fn startArchiveOpenWith(self: *App) !void {
    try startArchiveExport(self, .open_with);
}

/// Allocate the complete selection before replacing the previous clipboard.
fn captureClipboardPaths(self: *App) bool {
    var paths: std.ArrayList([]const u8) = .empty;
    var incarnations: std.ArrayList(@import("app_model.zig").SearchIncarnation) = .empty;
    var committed = false;
    defer if (!committed) {
        for (paths.items) |path| self.allocator.free(path);
        paths.deinit(self.allocator);
        incarnations.deinit(self.allocator);
    };
    for (self.items.items) |item| {
        if (!item.selected) continue;
        if (item.missing) {
            if (self.recursive_search_active) return false;
            continue;
        }
        if (self.recursive_search_active) {
            incarnations.append(self.allocator, item.search_incarnation orelse return false) catch return false;
        }
        const owned = self.allocator.dupe(u8, item.path) catch return false;
        paths.append(self.allocator, owned) catch {
            self.allocator.free(owned);
            return false;
        };
    }
    if (paths.items.len == 0) return false;
    self.clearClipboard();
    self.clipboard_paths.deinit(self.allocator);
    self.clipboard_paths = paths;
    self.clipboard_incarnations = incarnations;
    self.clipboard_is_text = false;
    committed = true;
    return true;
}

pub fn copySelected(self: *App) void {
    if (!@import("app_search.zig").selectedRowsCurrent(self)) return;
    // A torrent's files are not here to copy (an arrived one opens).
    if (self.history.torrent) return;
    if (self.history.archive_len > 0) {
        startArchiveExport(self, .clipboard) catch {
            self.setStatusNotice(
                tr("Could not copy archive members"),
                true,
            );
        };
        return;
    }
    if (!self.hasSelection()) return;
    if (!captureClipboardPaths(self)) return;
    if (self.clipboard_paths.items.len > 0) {
        self.clipboard_cut = false;
        self.clipboard_revision += 1;
        var buf: [128]u8 = undefined;
        const count = self.clipboard_paths.items.len;
        const msg = i18n.fmt(&buf, i18n.trn("Copied {count} item", "Copied {count} items", count), .{ .count = count }) catch tr("Copied");
        self.setStatusNotice(msg, false);
        self.invalidate();
    }
}

pub fn cutSelected(self: *App) void {
    if (!@import("app_search.zig").selectedRowsCurrent(self)) return;
    if (self.history.archive_len > 0 or self.trashReadOnly()) return;
    if (!self.hasSelection()) return;
    if (!captureClipboardPaths(self)) return;
    if (self.clipboard_paths.items.len > 0) {
        self.clipboard_cut = true;
        self.clipboard_revision += 1;
        var buf: [128]u8 = undefined;
        const count = self.clipboard_paths.items.len;
        const msg = i18n.fmt(&buf, i18n.trn("Cut {count} item", "Cut {count} items", count), .{ .count = count }) catch tr("Cut");
        self.setStatusNotice(msg, false);
        self.invalidate();
    }
}

pub fn calculateSizeSelected(self: *App) void {
    if (!@import("app_search.zig").selectedRowsCurrent(self)) return;
    if (self.history.archive_len > 0) return;
    var any = false;
    for (self.items.items, 0..) |item, idx| {
        if (item.selected and item.is_dir and !item.is_symlink) {
            self.startFolderSize(idx);
            any = true;
        }
    }
    if (!any) {
        if (self.focused_index) |idx| {
            if (idx < self.items.items.len) {
                const item = self.items.items[idx];
                if (item.is_dir and !item.is_symlink) {
                    self.startFolderSize(idx);
                }
            }
        }
    }
}

pub fn executePaste(self: *App, kind: ops_mod.OpKind, paths: []const []const u8) bool {
    if (self.isRecent()) return false;
    return self.executeTransfer(kind, paths, self.history.current, true);
}

pub fn executeTransfer(self: *App, kind: ops_mod.OpKind, paths: []const []const u8, directory: []const u8, clipboard: bool) bool {
    return transferTo(self, kind, paths, directory, clipboard, null, null);
}

pub fn executeAuthorizedDrop(self: *App, kind: ops_mod.OpKind, paths: []const []const u8, directory: []const u8, expected: @import("app_model.zig").SearchIncarnation) bool {
    return transferTo(self, kind, paths, directory, false, null, expected);
}

fn transferTo(self: *App, kind: ops_mod.OpKind, paths: []const []const u8, directory: []const u8, clipboard: bool, folder_paste: ?FolderPaste, expected_destination: ?@import("app_model.zig").SearchIncarnation) bool {
    if ((folder_paste == null and self.history.archive_len > 0) or recent.isLocation(directory)) return false;
    if (paths.len == 0) return false;
    // Nothing is pasted or dropped into the Trash: Move to Trash is how items get there.
    if (self.trash_dir) |dir| if (trash.relation(dir, directory) != .none) {
        self.setStatusNotice(tr("Use Move to Trash to put items in Trash"), true);
        return false;
    };
    // The service checks sources and destination off this thread and runs
    // the job; the window learns the end from the job's record.
    if (folder_paste) |paste| {
        if (paste.local) return @import("app_transfers.zig").submitLocalPaste(self, kind, directory, paste.resolve_destination);
        return @import("app_transfers.zig").submitPasteIntoFolder(self, kind, paths, directory, paste.cut_revision);
    }
    if (expected_destination) |expected| return @import("app_transfers.zig").submitAuthorizedDrop(self, kind, paths, directory, expected);
    return self.submitTransfer(kind, paths, directory, clipboard);
}

const FolderPaste = struct { cut_revision: ?usize, local: bool = false, resolve_destination: bool = true };

fn pasteTo(self: *App, kind: ops_mod.OpKind, paths: []const []const u8, folder: ?[]const u8, cut_revision: ?usize) bool {
    if (folder) |destination| return transferTo(self, kind, paths, destination, true, .{ .cut_revision = cut_revision }, null);
    return self.executePaste(kind, paths);
}

pub fn executePasteLocal(self: *App, folder: ?[]const u8) void {
    if (self.clipboard_paths.items.len == 0) return;
    const kind: ops_mod.OpKind = if (self.clipboard_cut) .move else .copy;
    if (folder == null and (self.isRecent() or self.history.archive_len > 0)) return;
    _ = transferTo(self, kind, self.clipboard_paths.items, folder orelse self.history.current, true, .{
        .cut_revision = if (self.clipboard_cut) self.clipboard_revision else null,
        .local = true,
        .resolve_destination = folder != null,
    }, null);
}

pub fn executePasteExternal(self: *App, mode: clipboard_mod.ClipboardMode, paths: []const []const u8, folder: ?[]const u8) void {
    const kind: ops_mod.OpKind = if (mode == .cut) .move else .copy;
    // A folder paste of an external cut will own the clipboard revision below.
    const cut_revision = if (mode == .cut) self.clipboard_revision + 1 else null;
    if (!pasteTo(self, kind, paths, folder, cut_revision)) return;
    // Retain external cut entries too; completion republishes only remaining items.
    if (mode == .cut) {
        self.clearClipboard();
        for (paths) |path| {
            const owned = self.allocator.dupe(u8, path) catch continue;
            self.clipboard_paths.append(self.allocator, owned) catch self.allocator.free(owned);
        }
        self.clipboard_cut = true;
        self.clipboard_is_text = false;
        self.clipboard_revision += 1;
    }
}

pub fn deleteAction(self: *App, action: deletion.Action) void {
    switch (action) {
        .cancel => self.closeDialog(),
        .confirm => self.confirmDialog(),
        .toggle => {
            if (self.dialog.?.deletion.fixedChoice()) return;
            self.dialog.?.deletion.permanent = !self.dialog.?.deletion.permanent;
            self.dialog.?.deletion.focus = .toggle;
        },
        .none => {},
    }
    self.invalidate();
}

/// Starts the confirmed deletion as a service job; its end is reported
/// when the job's record says so (`app_service.zig`).
pub fn executeDeletion(self: *App) void {
    const state = &self.dialog.?.deletion;
    if (state.in_trash) {
        // Trash metadata deletion has no protected operand contract yet.
        if (self.dialog.?.search_targets != null) return @import("app_search.zig").interactionChanged(self);
        return self.deleteFromTrash(state.paths.items);
    }
    if (state.empty_trash) return self.submitDeletion(.empty_trash, &.{}, self.trash_dir);
    @import("app_service.zig").submitAuthorizedDeletion(self, if (state.permanent) .delete else .trash, state.paths.items, null,
        if (self.dialog.?.search_targets) |targets| targets.incarnations else null);
}

/// Permanently deletes entries of the Trash view with their metadata.
pub fn deleteFromTrash(self: *App, paths: []const []const u8) void {
    const dir = self.trash_dir orelse return;
    self.submitDeletion(.delete_from_trash, paths, dir);
}
