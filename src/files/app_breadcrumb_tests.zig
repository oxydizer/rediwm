const std = @import("std");
const App = @import("app.zig").App;
const header = @import("header.zig");
const test_support = @import("app_tests.zig");
const allocator = std.testing.allocator;

fn breadcrumbX(app: *App, path: []const u8) !f64 {
    const field = header.field(app.w, false);
    var x = field.x;
    while (x < field.x + field.w) : (x += 1) {
        const hit = app.breadcrumbs(null, x) orelse continue;
        if (std.mem.eql(u8, hit.path, path)) return x;
    }
    return error.BreadcrumbNotFound;
}

fn pointAt(app: *App, x: f64) void {
    const field = header.field(app.w, false);
    app.mouse_x = x;
    app.mouse_y = field.y + field.h / 2;
}

fn middleClick(app: *App) void {
    app.handleButton(0x112, true);
    app.handleButton(0x112, false);
}

test "middle-clicking either breadcrumb opens one background tab and retains the active view" {
    var app = try test_support.testApp();
    defer app.deinit();
    app.tabs_visible = true;
    app.ensureTabs();
    const original = app.tabs.items[0];
    const ancestor = "/tmp/Projects";
    const current = ancestor ++ "/RediWM";
    try app.history.navigate(ancestor);
    try app.history.navigate(current);
    try app.history.navigate(current ++ "/src");
    _ = try app.history.back();
    try test_support.testItems(&app, 2);
    app.items.items[1].selected = true;
    app.scroll_y = 137;
    app.selection_anchor = 1;
    app.focused_index = 1;
    const original_path = app.history.current;
    const navigation_count = app.navigation_count;
    const back_count = app.history.back_stack.items.len;
    const forward_count = app.history.forward_stack.items.len;

    for ([_][]const u8{ ancestor, current }, 0..) |path, i| {
        pointAt(&app, try breadcrumbX(&app, path));
        app.handleButton(0x112, true);
        try std.testing.expectEqual(i + 2, app.tabs.items.len);
        app.handleButton(0x112, false);
        try std.testing.expectEqual(i + 2, app.tabs.items.len);
        const destination = app.tabs.items[1].history.?;
        try std.testing.expectEqualStrings(path, destination.current);
        try std.testing.expect(destination.current.ptr != original_path.ptr);
        try std.testing.expect(!destination.canBack() and !destination.canForward());
    }

    try std.testing.expectEqual(original, app.tabs.items[app.tab_selected]);
    try std.testing.expect(original.history == null);
    try std.testing.expectEqual(original_path.ptr, app.history.current.ptr);
    try std.testing.expectEqualStrings(current, app.history.current);
    try std.testing.expectEqual(back_count, app.history.back_stack.items.len);
    try std.testing.expectEqual(forward_count, app.history.forward_stack.items.len);
    try std.testing.expectEqual(navigation_count, app.navigation_count);
    try std.testing.expectEqual(@as(i32, 137), app.scroll_y);
    try std.testing.expect(!app.items.items[0].selected and app.items.items[1].selected);
    try std.testing.expectEqual(@as(?usize, 1), app.selection_anchor);
    try std.testing.expectEqual(@as(?usize, 1), app.focused_index);
}

test "middle-click skips breadcrumb gaps, text fields, menus, dialogs and choosers" {
    var app = try test_support.testApp();
    defer app.deinit();
    app.tabs_visible = true;
    app.ensureTabs();
    const current = "/tmp/Projects";
    try app.history.navigate(current);
    const home_x = try breadcrumbX(&app, "/tmp");
    const current_x = try breadcrumbX(&app, current);
    var gap_x = home_x;
    while (gap_x < current_x and app.breadcrumbs(null, gap_x) != null) : (gap_x += 1) {}
    try std.testing.expect(gap_x < current_x);
    pointAt(&app, gap_x);
    middleClick(&app);

    const field = header.field(app.w, false);
    pointAt(&app, field.x + field.w / 2);
    try std.testing.expect(app.breadcrumbs(null, app.mouse_x) == null);
    middleClick(&app);
    pointAt(&app, current_x);
    app.mouse_y = field.y;
    middleClick(&app);

    pointAt(&app, current_x);
    app.focus = .location_bar;
    const revision = app.edit_revision;
    middleClick(&app);
    try std.testing.expectEqual(.location_bar, app.focus);
    try std.testing.expectEqual(revision, app.edit_revision);
    app.focus = .file_view;
    app.search_visible = true;
    middleClick(&app);
    try std.testing.expect(app.search_visible);
    try std.testing.expectEqual(revision, app.edit_revision);
    app.search_visible = false;

    app.menu = .background;
    middleClick(&app);
    try std.testing.expectEqual(.background, app.menu.?);
    app.menu = null;
    app.dialog = .{ .kind = .new_file, .title = "" };
    middleClick(&app);
    try std.testing.expect(app.dialog != null);
    app.dialog = null;
    app.chooser = .{};
    middleClick(&app);
    app.chooser = null;
    try std.testing.expectEqual(@as(usize, 1), app.tabs.items.len);
}

test "left-clicking an ancestor still navigates the active Files tab" {
    var app = try test_support.testApp();
    defer app.deinit();
    app.tabs_visible = true;
    app.ensureTabs();
    const ancestor = "/tmp";
    const current = ancestor ++ "/Projects";
    app.worker = try @import("worker.zig").Worker.init(allocator, std.testing.io, std.process.Environ.empty, current);
    defer app.worker.deinit();
    try app.history.navigate(current);
    pointAt(&app, try breadcrumbX(&app, ancestor));
    app.handleButton(0x111, true);
    app.handleButton(0x111, false);
    try std.testing.expectEqualStrings(current, app.history.current);
    try std.testing.expectEqual(@as(usize, 1), app.tabs.items.len);
    app.handleButton(0x110, true);
    app.handleButton(0x110, false);
    try std.testing.expectEqualStrings(ancestor, app.history.current);
    try std.testing.expectEqual(@as(usize, 1), app.tabs.items.len);
    try std.testing.expect(app.history.canBack());
}

test "breadcrumb tab allocation failure leaves the active path owned and tab count unchanged" {
    var app = try test_support.testApp();
    defer app.deinit();
    app.tabs_visible = true;
    const path = app.history.current;
    pointAt(&app, try breadcrumbX(&app, path));
    {
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
        app.allocator = failing.allocator();
        defer app.allocator = allocator;
        middleClick(&app);
        try std.testing.expectEqual(@as(usize, 0), app.tabs.items.len);
    }
    app.ensureTabs();
    while (app.tabs.items.len < app.tabs.capacity) app.openTab(path, false);
    const count = app.tabs.items.len;
    const next_id = app.tab_next_id;
    for (0..3) |fail_index| {
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_index, .resize_fail_index = 0 });
        app.allocator = failing.allocator();
        defer app.allocator = allocator;
        middleClick(&app);
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        try std.testing.expectEqual(count, app.tabs.items.len);
        try std.testing.expectEqual(next_id, app.tab_next_id);
        try std.testing.expectEqual(path.ptr, app.history.current.ptr);
    }
    const max_tabs = @import("app_tabs.zig").max_tabs;
    while (app.tabs.items.len < max_tabs) app.openTab(path, false);
    middleClick(&app);
    try std.testing.expectEqual(max_tabs, app.tabs.items.len);
}

test "breadcrumb tabs preserve Recent, Trash and virtual folder locations" {
    var app = try test_support.testApp();
    defer app.deinit();
    app.tabs_visible = true;
    const recent = @import("recent.zig").location;
    const trash = "/tmp/Trash/files";
    app.trash_dir = try allocator.dupe(u8, trash);
    for ([_][]const u8{ recent, trash }) |path| {
        try app.history.navigate(path);
        pointAt(&app, try breadcrumbX(&app, path));
        middleClick(&app);
        try std.testing.expectEqualStrings(path, app.tabs.items[1].history.?.current);
    }

    const archive = "/tmp/example.zip";
    try app.history.navigateLocation(archive, archive.len);
    try app.history.navigate(archive ++ "/folder");
    pointAt(&app, try breadcrumbX(&app, app.history.current));
    middleClick(&app);
    try std.testing.expectEqualStrings(archive ++ "/folder", app.tabs.items[1].history.?.current);
    try std.testing.expectEqual(archive.len, app.tabs.items[1].history.?.archive_len);
    try std.testing.expect(!app.tabs.items[1].history.?.torrent);

    const torrent = "/tmp/example.torrent";
    try app.history.navigateTorrent(torrent);
    try app.history.navigate(torrent ++ "/folder");
    pointAt(&app, try breadcrumbX(&app, torrent));
    middleClick(&app);
    try std.testing.expectEqualStrings(torrent, app.tabs.items[1].history.?.current);
    try std.testing.expectEqual(torrent.len, app.tabs.items[1].history.?.archive_len);
    try std.testing.expect(app.tabs.items[1].history.?.torrent);
    pointAt(&app, try breadcrumbX(&app, "/tmp"));
    middleClick(&app);
    try std.testing.expectEqualStrings("/tmp", app.tabs.items[1].history.?.current);
    try std.testing.expectEqual(@as(usize, 0), app.tabs.items[1].history.?.archive_len);
    try std.testing.expect(!app.tabs.items[1].history.?.torrent);
}
