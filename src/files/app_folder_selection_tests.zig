const std = @import("std");
const c = @import("c_gfx");
const grouping = @import("app_folder_selection.zig");

test "file menu suggests a selected name and excludes ineligible selections" {
    var app = try @import("app_tests.zig").testApp();
    defer app.deinit();
    app.loading = false;
    const Action = @import("app_model.zig").FileAction;
    for ([_][]const u8{ "Trip - 01.jpg", "Trip - 02.png" }, [_][]const u8{ "/tmp/Trip - 01.jpg", "/tmp/Trip - 02.png" }) |name, path| {
        try app.items.append(app.allocator, .{
            .name = name,
            .path = path,
            .is_dir = false,
            .is_symlink = false,
            .is_broken = false,
            .bytes = 0,
            .mtime = 0,
            .mode = c.S_IFREG,
            .icon_name = "",
            .selected = true,
        });
    }
    app.items.items[1].selected = false;
    try std.testing.expect(std.mem.indexOfScalar(Action, app.fileActions(), .new_folder_from_selection) == null);
    grouping.openDialog(&app);
    try std.testing.expect(app.dialog == null);
    app.items.items[1].selected = true;
    try std.testing.expectEqualSlices(Action, &.{
        .new_folder_from_selection, .open, .open_with, .cut, .copy, .paste, .rename, .create_archive, .trash, .properties,
    }, app.fileActions());
    app.openMenu(.file, 0, 0);
    try std.testing.expectEqual(@as(usize, 0), app.menu_selected);
    app.runMenu(0);
    try std.testing.expectEqualStrings("Trip", app.dialog.?.edit.text.items);
    try std.testing.expect(app.dialog.?.edit.select_all);
    try std.testing.expectEqual(@as(usize, 2), app.dialog.?.folder_selection.?.paths.len);
    app.closeDialog();

    app.items.items[1].transfer_stub = true;
    try std.testing.expect(!grouping.eligible(&app));
    app.items.items[1].transfer_stub = false;
    app.transfer_browse_root = try app.allocator.dupe(u8, "/tmp");
    try std.testing.expect(!grouping.eligible(&app));
}

test "group move completion does not queue selection after a tab or folder change" {
    var app = try @import("app_tests.zig").testApp();
    defer app.deinit();
    const tag = 1;
    app.service.transfers.items[0] = .{
        .tag = tag,
        .move = true,
        .destination = try app.allocator.dupe(u8, "/tmp/old-tab/Trip"),
        .sources = try @import("app_requests.zig").dupeAll(app.allocator, &.{"/tmp/old-tab/Trip 01.jpg"}),
        .cut_revision = null,
        .folder_navigation = app.navigation_count,
    };
    app.service.transfers.len = 1;
    app.navigation_count += 1;
    try std.testing.expect(@import("app_transfers.zig").onRecord(&app, .{
        .submit_tag = tag,
        .state = .completed,
    }));
    try std.testing.expectEqualStrings("/tmp", app.history.current);
    try std.testing.expect(!app.history.canBack());
    try std.testing.expect(app.grouped_folder_selection == null);
}

test "group suggestion skips names from the view and the underlying listing" {
    var app = try @import("app_tests.zig").testApp();
    defer app.deinit();
    app.loading = false;
    const snapshot = try std.heap.c_allocator.create(@import("worker.zig").Snapshot);
    snapshot.* = .{
        .arena = std.heap.ArenaAllocator.init(std.heap.c_allocator),
        .request_id = 0,
        .dir = "/tmp",
        .items = &.{},
    };
    app.snapshot = snapshot;
    const listing = try snapshot.arena.allocator().alloc(@import("worker.zig").Item, 2);
    for (listing, [_][]const u8{ "Trip", "Trip (1)" }) |*item, name| {
        item.* = .{ .name = name, .path = name, .is_dir = true, .is_symlink = false, .is_broken = false, .bytes = 0, .mtime = 0, .icon_name = "" };
    }
    snapshot.items = listing;

    for ([_]struct {
        names: []const []const u8,
        expected: []const u8,
        first_is_dir: bool = false,
    }{
        .{ .names = &.{ "Photos", "Photos 01.jpg" }, .expected = "Photos (1)", .first_is_dir = true },
        .{ .names = &.{ "README", "README copy.txt" }, .expected = "README (1)" },
        .{ .names = &.{ "Trip 01.jpg", "Trip 02.jpg" }, .expected = "Trip (2)" },
    }) |case| {
        app.items.clearRetainingCapacity();
        for (case.names, 0..) |name, i| {
            const is_dir = i == 0 and case.first_is_dir;
            const path = try std.fs.path.join(app.items_arena.allocator(), &.{ "/tmp", name });
            try app.items.append(app.allocator, .{
                .name = name,
                .path = path,
                .mode = if (is_dir) c.S_IFDIR else c.S_IFREG,
                .is_dir = is_dir,
                .is_symlink = false,
                .is_broken = false,
                .bytes = 0,
                .mtime = 0,
                .icon_name = "",
                .selected = true,
            });
        }
        grouping.openDialog(&app);
        try std.testing.expectEqualStrings(case.expected, app.dialog.?.edit.text.items);
        try std.testing.expect(app.dialog.?.edit.select_all);
        app.closeDialog();
    }
}

test "group selection rejects recursive rows without original identity" {
    var app = try @import("app_tests.zig").testApp();
    defer app.deinit();
    app.loading = false;
    for ([_][]const u8{ "first", "second" }, [_][]const u8{ "/tmp/first", "/tmp/second" }) |name, path| {
        try app.items.append(app.allocator, .{
            .name = name, .path = path, .is_dir = false, .is_symlink = false,
            .is_broken = false, .bytes = 0, .mtime = 0, .mode = c.S_IFREG,
            .icon_name = "", .selected = true,
        });
    }
    try std.testing.expect(grouping.eligible(&app));
    grouping.openDialog(&app);
    try std.testing.expect(app.dialog != null);
    app.recursive_search_active = true;
    grouping.confirm(&app, &app.dialog.?);
    try std.testing.expect(app.dialog == null);
    try std.testing.expect(!grouping.eligible(&app));
    grouping.openDialog(&app);
    try std.testing.expect(app.dialog == null);
}


fn addCurrentSearchRow(app: *@import("app.zig").App, name: []const u8, path: []const u8, inode: u64) !void {
    const allocator = app.allocator;
    const owned_name = try allocator.dupe(u8, name);
    errdefer allocator.free(owned_name);
    const label = try allocator.dupe(u8, name);
    errdefer allocator.free(label);
    const owned_path = try allocator.dupeSentinel(u8, path, 0);
    errdefer allocator.free(owned_path);
    try app.recursive_results.ensureUnusedCapacity(allocator, 1);
    try app.recursive_result_index.ensureUnusedCapacity(allocator, 1);
    try app.items.ensureUnusedCapacity(allocator, 1);
    const position = app.recursive_results.items.len;
    app.recursive_results.appendAssumeCapacity(.{
        .name = owned_name, .label = label, .path = owned_path,
        .is_dir = false, .is_symlink = false, .is_broken = false,
        .bytes = 1, .mtime = 1, .icon_name = "",
        .device_id = 4, .inode_id = inode, .ctime_sec = 1, .ctime_nsec = 2,
    });
    app.recursive_result_index.putAssumeCapacity(owned_path, .{
        .position = position, .device = 4, .inode = inode,
        .ctime_sec = 1, .ctime_nsec = 2, .parent_identity_valid = true,
    });
    app.items.appendAssumeCapacity(.{
        .name = name, .path = path, .is_dir = false, .is_symlink = false,
        .is_broken = false, .bytes = 1, .mtime = 1, .mode = c.S_IFREG,
        .icon_name = "", .selected = true,
        .search_session = app.search_session_id,
        .search_generation = app.recursive_generation,
        .search_incarnation = @import("app_model.zig").SearchIncarnation.fromResult(app.recursive_results.items[position]),
    });
}

test "group dialog captures ordered search identities and rejects changed generation or replacement" {
    var app = try @import("app_tests.zig").testApp();
    defer app.deinit();
    app.loading = false;
    app.recursive_search_active = true;
    app.search_session_id = 7;
    app.recursive_generation = 9;
    try addCurrentSearchRow(&app, "first", "/tmp/first", 10);
    try addCurrentSearchRow(&app, "second", "/tmp/second", 11);
    try std.testing.expect(grouping.eligible(&app));
    grouping.openDialog(&app);
    const captured = app.dialog.?.search_targets.?;
    try std.testing.expectEqual(@as(u64, 7), captured.session);
    try std.testing.expectEqual(@as(u64, 9), captured.generation);
    try std.testing.expectEqual(@as(usize, 2), captured.incarnations.len);
    for (app.items.items, captured.incarnations, app.dialog.?.folder_selection.?.paths) |row, identity, path| {
        try std.testing.expectEqual(row.search_incarnation.?, identity);
        try std.testing.expectEqualStrings(row.path, path);
    }
    // No service handle: a valid confirmation must leave the dialog open.
    grouping.confirm(&app, &app.dialog.?);
    try std.testing.expect(app.dialog != null);
    app.recursive_generation += 1;
    grouping.confirm(&app, &app.dialog.?);
    try std.testing.expect(app.dialog == null);
    app.recursive_generation = 9;
    grouping.openDialog(&app);
    try std.testing.expect(app.dialog != null);
    app.recursive_results.items[1].inode_id = 99;
    app.recursive_result_index.getPtr("/tmp/second").?.inode = 99;
    grouping.confirm(&app, &app.dialog.?);
    try std.testing.expect(app.dialog == null);
    try std.testing.expectEqual(@as(usize, 0), app.service.transfers.len);
}
