const std = @import("std");
const App = @import("app.zig").App;
const c = @import("c_gfx");
const test_support = @import("app_tests.zig");
const worker = @import("worker.zig");
const tr = @import("i18n").tr;

fn invertKey(app: *App) void {
    app.ctrl = true;
    app.shift = true;
    app.handleKey(c.XKB_KEY_I, "\t");
}

test "Invert Selection complements the whole grid or list and preserves focus" {
    for ([_]bool{ false, true }) |list_view| {
        var app = try test_support.testApp();
        defer app.deinit();
        app.list_view = list_view;
        app.dirty = false;
        invertKey(&app);
        try std.testing.expect(!app.hasSelection() and !app.dirty);

        try test_support.testItems(&app, 80);
        invertKey(&app);
        for (app.items.items) |item| try std.testing.expect(item.selected);
        invertKey(&app);
        try std.testing.expect(!app.hasSelection());

        app.items.items[1].selected = true;
        app.items.items[79].selected = true;
        app.selection_anchor = 1;
        app.focused_index = 79;
        app.scroll_y = 120;
        invertKey(&app);
        for (app.items.items, 0..) |item, i| try std.testing.expectEqual(i != 1 and i != 79, item.selected);
        try std.testing.expectEqual(@as(?usize, 1), app.selection_anchor);
        try std.testing.expectEqual(@as(?usize, 79), app.focused_index);
        try std.testing.expectEqual(@as(i32, 120), app.scroll_y);
        app.handleKey(c.XKB_KEY_i, "\t");
        for (app.items.items, 0..) |item, i| try std.testing.expectEqual(i == 1 or i == 79, item.selected);
    }
}

test "Invert Selection menu and keyboard share Select All's eligible rows" {
    var app = try test_support.testApp();
    defer app.deinit();
    try test_support.testItems(&app, 4);
    app.items.items[2].missing = true;
    app.items.items[3].transfer_stub = true;

    app.openMenu(.app, 20, 20);
    try std.testing.expectEqualStrings(tr("Select All"), app.menuLabels()[2]);
    try std.testing.expectEqualStrings(tr("Invert Selection"), app.menuLabels()[3]);
    try std.testing.expectEqualStrings("CTRL+SHIFT+I", app.menuHint(3).?);
    app.runMenu(2);
    for (app.items.items, 0..) |item, i| try std.testing.expectEqual(i < 2, item.selected);
    invertKey(&app);
    try std.testing.expect(!app.hasSelection());

    app.items.items[0].selected = true;
    app.openMenu(.app, 20, 20);
    app.menu_selected = 3;
    app.handleKey(c.XKB_KEY_Return, "");
    try std.testing.expect(app.menu == null);
    for (app.items.items, 0..) |item, i| try std.testing.expectEqual(i == 1, item.selected);
    invertKey(&app);
    for (app.items.items, 0..) |item, i| try std.testing.expectEqual(i == 0, item.selected);
}

test "Invert Selection uses the hidden-file, filter and search projections" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "docs", .default_dir);
    for ([_][]const u8{ ".dotfile", "excluded.txt", "needle.txt", "other.txt" }) |name| {
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "" });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = ".hidden", .data = "excluded.txt\n" });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir);

    var app = try test_support.testApp();
    defer app.deinit();
    var scanner: worker.Worker = undefined;
    scanner.io = io;
    scanner.environ = .empty;
    app.snapshot = @import("worker_scan.zig").scan(&scanner, dir, true, 1);
    app.rebuildView();
    try std.testing.expectEqual(@as(usize, 6), app.items.items.len);
    app.active_request_id = 2;
    invertKey(&app);
    try std.testing.expect(!app.hasSelection());

    const visible = @import("worker_scan.zig").scan(&scanner, dir, false, 2);
    app.snapshot.?.destroy();
    app.snapshot = visible;
    app.rebuildView();
    invertKey(&app);
    try std.testing.expectEqual(@as(usize, 3), app.items.items.len);
    for (app.items.items) |item| try std.testing.expect(item.selected);
    invertKey(&app);

    app.folders_only = true;
    app.rebuildView();
    invertKey(&app);
    try std.testing.expectEqual(@as(usize, 1), app.items.items.len);
    try std.testing.expectEqualStrings("docs", app.items.items[0].name);
    try std.testing.expect(app.items.items[0].selected);

    app.folders_only = false;
    app.search_visible = true;
    try app.search.set(app.allocator, "needle");
    app.rebuildView();
    invertKey(&app);
    try std.testing.expectEqual(@as(usize, 1), app.items.items.len);
    try std.testing.expectEqualStrings("needle.txt", app.items.items[0].name);
    try std.testing.expect(app.items.items[0].selected);
    app.cutSelected();
    try std.testing.expectEqual(@as(usize, 1), app.clipboard_paths.items.len);
    try std.testing.expectEqualStrings("needle.txt", std.fs.path.basename(app.clipboard_paths.items[0]));

    const results = [_]worker.Item{
        .{ .name = "needle.md", .path = "/nested/needle.md", .is_dir = false, .is_symlink = false, .is_broken = false, .bytes = 0, .mtime = 0, .icon_name = "" },
        .{ .name = "unmatched.txt", .path = "/nested/unmatched.txt", .is_dir = false, .is_symlink = false, .is_broken = false, .bytes = 0, .mtime = 0, .icon_name = "" },
    };
    defer app.recursive_results.clearRetainingCapacity(); // Results borrow strings in this fixture.
    try app.recursive_results.appendSlice(app.allocator, &results);
    app.recursive_search_active = true;
    app.rebuildView();
    invertKey(&app);
    try std.testing.expectEqual(@as(usize, 1), app.items.items.len);
    try std.testing.expectEqualStrings("/nested/needle.md", app.items.items[0].path);
    try std.testing.expect(app.items.items[0].selected);
}

test "Invert Selection affects only the active tab and file pane" {
    var app = try test_support.testApp();
    defer app.deinit();
    try test_support.testItems(&app, 2);
    app.openTab("/elsewhere", false);
    try std.testing.expectEqual(@as(usize, 2), app.tabs.items.len);
    const parked = &app.tabs.items[1].history.?.view.selected;
    const name = try app.allocator.dupe(u8, app.items.items[0].path);
    parked.append(app.allocator, name) catch |err| {
        app.allocator.free(name);
        return err;
    };

    var other = try test_support.testApp();
    defer other.deinit();
    try test_support.testItems(&other, 2);
    other.items.items[0].selected = true;
    app.items.items[0].selected = true;
    invertKey(&app);
    try std.testing.expectEqual(@as(usize, 0), app.tab_selected);
    try std.testing.expect(!app.items.items[0].selected and app.items.items[1].selected);
    try std.testing.expectEqual(@as(usize, 1), parked.items.len);
    try std.testing.expectEqualStrings(name, parked.items[0]);
    try std.testing.expect(other.items.items[0].selected and !other.items.items[1].selected);
}

test "Invert Selection shortcut respects modifiers, editors, dialogs and the terminal" {
    const tc = @import("terminal/model.zig").c;
    var app = try test_support.testApp();
    defer app.deinit();
    try test_support.testItems(&app, 1);

    app.handleKey(c.XKB_KEY_i, "");
    app.ctrl = true;
    app.handleKey(c.XKB_KEY_i, "");
    app.alt = true;
    invertKey(&app);
    try std.testing.expect(!app.hasSelection());
    app.alt = false;

    app.chooser = .{ .mode = .save };
    for ([_]@import("app_model.zig").Focus{ .location_bar, .search, .filename }) |focus| {
        app.focus = focus;
        const editor = app.activeEditor().?;
        try editor.set(app.allocator, "sample");
        invertKey(&app);
        try std.testing.expectEqualStrings("sample", editor.text.items);
        try std.testing.expect(!app.hasSelection());
    }
    app.chooser = null;

    app.openNewFileDialog();
    try app.dialog.?.edit.set(app.allocator, "draft");
    invertKey(&app);
    try std.testing.expectEqualStrings("draft", app.dialog.?.edit.text.items);
    try std.testing.expect(!app.hasSelection());
    app.closeDialog();

    const session = tc.ft_new(4, 20) orelse return error.OutOfMemory;
    app.terminal.session = session;
    app.terminal.visible = true;
    app.focus = .terminal;
    invertKey(&app);
    var bytes: [16]u8 = undefined;
    try std.testing.expectEqualStrings("\t", bytes[0..tc.ft_take_output(session, &bytes, bytes.len)]);
    try std.testing.expect(!app.hasSelection());
}

test "recursive refresh retains selection and focus only for the same identified row" {
    var app = try test_support.testApp();
    defer app.deinit();
    app.recursive_search_active = true;
    defer app.recursive_results.clearRetainingCapacity(); // Fixture strings are borrowed.
    try app.recursive_results.append(app.allocator, .{
        .entry_key = .{ .dev = 1, .ino = 2 },
        .name = "needle.txt",
        .path = "/nested/needle.txt",
        .is_dir = false,
        .is_symlink = false,
        .is_broken = false,
        .bytes = 5,
        .mtime = 0,
        .icon_name = "",
    });

    app.rebuildView();
    try std.testing.expectEqual(@as(usize, 1), app.items.items.len);
    app.items.items[0].selected = true;
    app.focused_index = 0;
    app.selection_anchor = 0;
    app.last_click_index = 0;

    // A metadata refresh of the same row keeps the active selection.
    app.recursive_results.items[0].bytes = 9;
    app.rebuildView();
    try std.testing.expect(app.items.items[0].selected);
    try std.testing.expectEqual(@as(?usize, 0), app.focused_index);
    try std.testing.expectEqual(@as(?usize, 0), app.selection_anchor);
    try std.testing.expectEqual(@as(?usize, 0), app.last_click_index);

    // A new row with the same displayed path is not the old selection.
    app.recursive_results.items[0].entry_key = .{ .dev = 1, .ino = 3 };
    app.rebuildView();
    try std.testing.expectEqual(@as(usize, 1), app.items.items.len);
    try std.testing.expect(!app.items.items[0].selected);
    try std.testing.expectEqual(@as(?usize, null), app.focused_index);
    try std.testing.expectEqual(@as(?usize, null), app.selection_anchor);
    try std.testing.expectEqual(@as(?usize, null), app.last_click_index);
}
