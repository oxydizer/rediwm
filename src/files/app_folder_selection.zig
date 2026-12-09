//! Group the selected children of a real folder in a new subfolder.
const std = @import("std");
const tr = @import("i18n").tr;
const App = @import("app.zig").App;
const Dialog = @import("app_model.zig").Dialog;
const c = @import("c_gfx");
const search = @import("app_search.zig");
const dialogs = @import("app_dialogs.zig");
const ops = @import("ops.zig");
const selection_name = @import("selection_name.zig");

pub const Selection = struct {
    paths: [][]u8,
    navigation: u32,

    pub fn deinit(self: Selection, allocator: std.mem.Allocator) void {
        for (self.paths) |path| allocator.free(path);
        allocator.free(self.paths);
    }
};

pub fn eligible(self: *App) bool {
    if (self.chooser != null or self.isRecent() or self.trashReadOnly() or
        self.history.archive_len != 0 or self.history.torrent or self.transfer_browse_root != null or
        self.changedOnly() or self.loading) return false;
    const dir = std.mem.trimEnd(u8, self.history.current, "/");
    var selected: usize = 0;
    for (self.items.items) |item| {
        if (!item.selected) continue;
        if (item.missing or item.transfer_ghost or item.transfer_stub or item.is_broken) return false;
        switch (item.mode & c.S_IFMT) {
            c.S_IFREG, c.S_IFDIR, c.S_IFLNK => {},
            else => return false,
        }
        const parent = std.fs.path.dirname(item.path) orelse return false;
        if (!std.mem.eql(u8, std.mem.trimEnd(u8, parent, "/"), dir)) return false;
        selected += 1;
    }
    return selected >= 2 and search.selectedRowsCurrent(self);
}

fn uniqueSuggestion(self: *App, base: []const u8) ![]u8 {
    var names: std.StringHashMapUnmanaged(void) = .empty;
    defer names.deinit(self.allocator);
    if (self.snapshot) |snapshot| {
        for (snapshot.items) |item| try names.put(self.allocator, item.name, {});
    }
    for (self.items.items) |item| try names.put(self.allocator, item.name, {});

    if (!names.contains(base)) return self.allocator.dupe(u8, base);
    var suffix: usize = 1;
    while (true) : (suffix += 1) {
        const candidate = try ops.duplicateName(self.allocator, base, suffix, "");
        if (!names.contains(candidate)) return candidate;
        self.allocator.free(candidate);
    }
}

pub fn openDialog(self: *App) void {
    if (!eligible(self)) return;
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(self.allocator);
    var naming: selection_name.Builder = .{};
    for (self.items.items) |item| {
        if (!item.selected) continue;
        paths.append(self.allocator, item.path) catch return;
        const stem = if (item.is_dir and !item.is_symlink) item.name else std.fs.path.stem(item.name);
        naming.add(stem);
    }
    const base = naming.name(tr("New Folder"));
    const name = uniqueSuggestion(self, base) catch return;
    defer self.allocator.free(name);
    const selection: Selection = .{
        .paths = @import("app_requests.zig").dupeAll(self.allocator, paths.items) catch return,
        .navigation = self.navigation_count,
    };
    const targets = dialogs.allocSearchTargets(self, paths.items.len) catch {
        selection.deinit(self.allocator);
        return;
    };
    if (targets) |captured| {
        var index: usize = 0;
        for (self.items.items) |item| {
            if (!item.selected) continue;
            captured.incarnations[index] = item.search_incarnation.?;
            index += 1;
        }
    }
    var dialog: Dialog = .{
        .kind = .new_folder_from_selection,
        .title = tr("Group in New Folder"),
        .folder_selection = selection,
        .search_targets = targets,
    };
    dialog.edit.text.appendSlice(self.allocator, name) catch {
        selection.deinit(self.allocator);
        if (targets) |captured| self.allocator.free(captured.incarnations);
        return;
    };
    dialog.edit.cursor = dialog.edit.text.items.len;
    dialog.edit.select_all = true;
    self.closeDialog();
    self.dialog = dialog;
    self.invalidate();
}

pub fn confirm(self: *App, dialog: *const Dialog) void {
    const selection = dialog.folder_selection orelse return;
    if (self.navigation_count != selection.navigation) {
        self.closeDialog();
        return;
    }
    if (self.recursive_search_active != (dialog.search_targets != null)) {
        self.closeDialog();
        return search.interactionChanged(self);
    }
    if (!dialogs.dialogTargetsCurrent(self, dialog.search_targets, selection.paths)) return;
    const name = std.mem.trim(u8, dialog.edit.text.items, " \t\r\n");
    ops.validateFilename(name) catch {
        self.setStatusNotice(tr("Enter a valid folder name"), true);
        return;
    };
    const destination = std.fs.path.join(self.allocator, &.{ self.history.current, name }) catch return;
    defer self.allocator.free(destination);
    if (@import("app_transfers.zig").submitFolderMove(self, selection.paths, destination, selection.navigation, if (dialog.search_targets) |targets| targets.incarnations else &.{}))
        self.closeDialog();
}

test "group name trims separators and never splits a UTF-8 character" {
    try std.testing.expectEqualStrings("Trip", selection_name.suggestion(selection_name.commonPrefix("Trip - 01", "Trip - 02"), 9, tr("New Folder")));
    try std.testing.expectEqualStrings("Caf", selection_name.suggestion(selection_name.commonPrefix("Café", "Cafè"), 5, tr("New Folder")));
    try std.testing.expectEqualStrings("New Folder", selection_name.suggestion(selection_name.commonPrefix("a", "b"), 1, tr("New Folder")));
}

test {
    _ = @import("app_folder_selection_tests.zig");
}
