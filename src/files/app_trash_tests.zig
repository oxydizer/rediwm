//! Files Trash view tests: which actions each location offers, and that the
//! Trash stays read-only apart from Restore and permanent deletion.

const std = @import("std");
const App = @import("app.zig").App;
const c = @import("c_gfx");
const FileAction = @import("app_model.zig").FileAction;
const app_tests = @import("app_tests.zig");
const testApp = app_tests.testApp;
const testItems = app_tests.testItems;

const trash_files = "/xdg/Trash/files";

fn backgroundLabels(app: *App) []const []const u8 {
    app.menu = .background;
    return app.menuLabels();
}

fn trashApp() !App {
    var app = try testApp();
    errdefer app.deinit();
    app.trash_dir = try std.testing.allocator.dupe(u8, trash_files);
    try testItems(&app, 2);
    app.items.items[0].selected = true;
    return app;
}

test "the item menu is Trash-specific only in the Trash" {
    var app = try trashApp();
    defer app.deinit();

    try std.testing.expect(std.mem.indexOfScalar(FileAction, app.fileActions(), .trash) != null);
    try std.testing.expect(std.mem.indexOfScalar(FileAction, app.fileActions(), .restore) == null);

    try app.history.navigate(trash_files);
    try std.testing.expectEqualSlices(FileAction, &.{ .open, .copy, .restore, .delete_permanently, .properties }, app.fileActions());

    try app.history.navigate(trash_files ++ "/Old Folder");
    try std.testing.expectEqualSlices(FileAction, &.{ .open, .copy, .properties }, app.fileActions());
}

test "Restore is faded when no selected entry has metadata" {
    var app = try trashApp();
    defer app.deinit();
    try app.history.navigate(trash_files);

    app.openMenu(.file, 100, 100);
    try std.testing.expect(!app.trash_restorable);
    const restore_row = std.mem.indexOfScalar(FileAction, app.fileActions(), .restore).?;
    try std.testing.expect(app.menuDisabled(restore_row));
    try std.testing.expect(!app.menuDisabled(restore_row + 1));
    // Activating it explains itself and leaves the menu open.
    app.runMenu(restore_row);
    try std.testing.expect(app.menu != null);
    try std.testing.expect(app.status_is_error);
}

test "the empty-space menu manages the Trash and only refreshes inside it" {
    var app = try trashApp();
    defer app.deinit();

    try std.testing.expectEqual(@as(usize, 4), backgroundLabels(&app).len);
    try app.history.navigate(trash_files);
    const labels = backgroundLabels(&app);
    try std.testing.expectEqual(@as(usize, 3), labels.len);
    try std.testing.expectEqualStrings("Empty Trash…", labels[0]);
    try std.testing.expectEqualStrings("Restore All", labels[1]);
    try std.testing.expectEqualStrings("Refresh", labels[2]);

    try app.history.navigate(trash_files ++ "/Old Folder");
    try std.testing.expectEqual(@as(usize, 1), backgroundLabels(&app).len);
}

test "the row's create control and the Trash menus agree on the Trash view" {
    var app = try trashApp();
    defer app.deinit();

    // Outside the Trash everything the old buttons did is available.
    try std.testing.expect(app.toolbarButtonEnabled(.new));
    try std.testing.expect(app.backgroundMenu() == .normal);
    try app.history.navigate(trash_files);
    // The row's New control is off in the Trash, and the menus that took
    // over Cut, Copy and Paste offer exactly what the Trash allows: the
    // file menu keeps Copy, never Cut or Paste; the background manages the
    // Trash instead of creating or pasting.
    try std.testing.expect(!app.toolbarButtonEnabled(.new));
    var has_copy = false;
    var has_cut = false;
    var has_paste = false;
    for (app.fileActions()) |action| switch (action) {
        .copy => has_copy = true,
        .cut => has_cut = true,
        .paste, .paste_into_folder => has_paste = true,
        else => {},
    };
    try std.testing.expect(has_copy);
    try std.testing.expect(!has_cut);
    try std.testing.expect(!has_paste);
    try std.testing.expectEqual(@as(usize, 3), backgroundLabels(&app).len);
    try app.history.navigate(trash_files ++ "/Old Folder");
    // Inside a trashed folder there is nothing to restore or delete either.
    var has_delete = false;
    for (app.fileActions()) |action| switch (action) {
        .delete_permanently, .restore, .trash => has_delete = true,
        else => {},
    };
    try std.testing.expect(!has_delete);
    try std.testing.expectEqual(@as(usize, 1), backgroundLabels(&app).len);
}

test "Delete in the Trash asks for permanent deletion with no choice to make" {
    var app = try trashApp();
    defer app.deinit();
    try app.history.navigate(trash_files);

    for ([_]bool{ false, true }) |shift| {
        app.shift = shift;
        app.handleKey(c.XKB_KEY_Delete, "");
        try std.testing.expect(app.dialog != null);
        const state = app.dialog.?.deletion;
        try std.testing.expect(state.in_trash and state.permanent and state.fixedChoice());
        // The toggle has no area, so the dialog cannot be flipped to "Move to Trash".
        try std.testing.expectEqual(@as(f32, 0), state.geometry(800, 600).toggle.w);
        app.deleteAction(.toggle);
        try std.testing.expect(app.dialog.?.deletion.permanent);
        app.closeDialog();
    }

    // Inside a trashed folder the key explains instead of deleting.
    try app.history.navigate(trash_files ++ "/Old Folder");
    app.handleKey(c.XKB_KEY_Delete, "");
    try std.testing.expect(app.dialog == null);
}

test "the Trash refuses new, renamed, cut and pasted items" {
    var app = try trashApp();
    defer app.deinit();
    try app.history.navigate(trash_files);
    app.focused_index = 0;

    app.openNewFolderDialog();
    app.openNewFileDialog();
    app.openRenameDialog();
    try std.testing.expect(app.dialog == null);
    app.cutSelected();
    try std.testing.expectEqual(@as(usize, 0), app.clipboard_paths.items.len);
    // Copy still works, so items can be duplicated out of the Trash.
    app.copySelected();
    try std.testing.expectEqual(@as(usize, 1), app.clipboard_paths.items.len);

    // Neither a paste nor a drop lands in the Trash or in a folder inside it.
    try std.testing.expect(!app.executeTransfer(.copy, &.{"/tmp/a"}, trash_files, false));
    try std.testing.expect(!app.executeTransfer(.move, &.{"/tmp/a"}, trash_files ++ "/Old Folder", true));
    try std.testing.expect(app.status_is_error);
}
