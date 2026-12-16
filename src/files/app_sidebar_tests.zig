//! Files sidebar and list tests: column resizing, Places menus, pins, devices and file context actions.

const std = @import("std");
const App = @import("app.zig").App;
const c = @import("c_gfx");
const recent = @import("recent.zig");
const volumes_mod = @import("../storage/volumes.zig");
const deletion = @import("../delete_dialog.zig");
const pins_mod = @import("pins.zig");
const MenuKind = @import("app_model.zig").MenuKind;
const FileAction = @import("app_model.zig").FileAction;
const Sort = @import("app_model.zig").Sort;
const app_model = @import("app_model.zig");
const app_tests = @import("app_tests.zig");
const testApp = app_tests.testApp;
const testItems = app_tests.testItems;

test "sidebar accordion defaults to Places" {
    var app = try testApp();
    defer app.deinit();

    try std.testing.expect(app.sidebar_expanded[0]);
    try std.testing.expect(!app.sidebar_expanded[1]);
    try std.testing.expect(!app.sidebar_expanded[2]);
}

test "sidebar layout stacks every independently expanded visible body" {
    const body_heights = [_]i32{ 80, 40, 64 };
    const visible = [_]bool{ true, true, true };

    const places_and_disks_expanded = app_model.SidebarLayout.init(
        100,
        body_heights,
        visible,
        .{ true, true, false },
    );
    const places = places_and_disks_expanded.cards[@backingInt(app_model.SidebarSection.places)];
    const disks = places_and_disks_expanded.cards[@backingInt(app_model.SidebarSection.disks)];
    const git = places_and_disks_expanded.cards[@backingInt(app_model.SidebarSection.git)];

    try std.testing.expectEqual(@as(i32, 100), places.y);
    try std.testing.expectEqual(@as(i32, 112), places.height());
    try std.testing.expectEqual(@as(i32, 220), disks.y);
    try std.testing.expectEqual(@as(i32, 72), disks.height());
    try std.testing.expectEqual(@as(i32, 300), git.y);
    try std.testing.expectEqual(@as(i32, 32), git.height());

    const only_git_expanded = app_model.SidebarLayout.init(
        100,
        body_heights,
        visible,
        .{ false, false, true },
    );
    const permanent_places = only_git_expanded.cards[@backingInt(app_model.SidebarSection.places)];
    const collapsed_disks = only_git_expanded.cards[@backingInt(app_model.SidebarSection.disks)];
    const expanded_git = only_git_expanded.cards[@backingInt(app_model.SidebarSection.git)];

    try std.testing.expect(permanent_places.expanded);
    try std.testing.expectEqual(@as(i32, 112), permanent_places.height());
    try std.testing.expectEqual(@as(i32, 220), collapsed_disks.y);
    try std.testing.expectEqual(@as(i32, 260), expanded_git.y);
    try std.testing.expectEqual(@as(i32, 96), expanded_git.height());
}

test "sidebar header clicks independently toggle sections" {
    var app = try testApp();
    defer app.deinit();
    app.w = 800;
    app.h = 1000;
    const volumes = [_]volumes_mod.Volume{
        .{ .id = "/b/sdb1", .label = "STICK", .mount = null, .size = 1 << 30, .kind = .stick },
    };
    app.device_list.items = &volumes;

    try std.testing.expect(app.sidebar_expanded[0]);
    try std.testing.expect(!app.sidebar_expanded[1]);

    const layout = app.sidebarLayout();
    const disks = layout.cards[@backingInt(app_model.SidebarSection.disks)];
    try std.testing.expect(disks.visible);
    const x: f64 = 32;
    const y: f64 = @floatFromInt(disks.y + @divTrunc(disks.header_height, 2));

    try std.testing.expectEqual(app_model.SidebarSection.disks, app.sidebarHeaderAt(x, y).?);
    app.handleMotion(x, y);
    app.handleButton(0x110, true);

    try std.testing.expect(app.sidebar_expanded[0]);
    try std.testing.expect(app.sidebar_expanded[1]);
    try std.testing.expect(app.sidebarLayout().cards[@backingInt(app_model.SidebarSection.places)].expanded);
    try std.testing.expect(app.sidebarLayout().cards[@backingInt(app_model.SidebarSection.disks)].expanded);

    // Clicking Disks again collapses only Disks; Places stays open.
    const selected_disks = app.sidebarLayout().cards[@backingInt(app_model.SidebarSection.disks)];
    const selected_y: f64 = @floatFromInt(selected_disks.y + @divTrunc(selected_disks.header_height, 2));
    app.handleMotion(x, selected_y);
    app.handleButton(0x110, true);
    try std.testing.expect(app.sidebar_expanded[0]);
    try std.testing.expect(!app.sidebar_expanded[1]);
    try std.testing.expect(app.sidebarLayout().cards[@backingInt(app_model.SidebarSection.places)].expanded);

    const body_y: f64 = @floatFromInt(selected_disks.y + selected_disks.header_height + 1);
    try std.testing.expectEqual(@as(?app_model.SidebarSection, null), app.sidebarHeaderAt(x, body_y));
    try std.testing.expectEqual(@as(?app_model.SidebarSection, null), app.sidebarHeaderAt(-1, selected_y));
}

test "sidebar hides the Drives card when it has no content" {
    var app = try testApp();
    defer app.deinit();
    app.w = 800;
    app.h = 1000;

    var layout = app.sidebarLayout();
    try std.testing.expect(layout.cards[@backingInt(app_model.SidebarSection.places)].visible);
    try std.testing.expect(!layout.cards[@backingInt(app_model.SidebarSection.disks)].visible);

    const volumes = [_]volumes_mod.Volume{
        .{ .id = "/b/sdb1", .label = "STICK", .mount = null, .size = 1 << 30, .kind = .stick },
    };
    app.device_list.items = &volumes;
    layout = app.sidebarLayout();
    try std.testing.expect(layout.cards[@backingInt(app_model.SidebarSection.disks)].visible);
}

test "Drives card has symmetric vertical body padding" {
    const volumes = [_]volumes_mod.Volume{
        .{ .id = "/b/sdb1", .label = "STICK", .mount = null, .size = 1 << 30, .kind = .stick },
    };

    for ([_]i32{ 32, 40 }) |step| {
        var app = try testApp();
        defer app.deinit();
        app.w = 800;
        app.h = 1000;
        app.place_px = step;
        app.device_list.items = &volumes;
        app.sidebar_expanded[@backingInt(app_model.SidebarSection.disks)] = true;

        const card = app.sidebarLayout().cards[@backingInt(app_model.SidebarSection.disks)];
        const body_top = card.y + card.header_height;
        const source_top = app.deviceBodyOrigin();
        const row = app.placeRect(app.deviceBase());
        const row_bottom = row.y + row.h + body_top - source_top;
        const card_bottom = body_top + card.body_height;

        const top_inset = row.y - @as(f64, @floatFromInt(source_top));
        try std.testing.expect(top_inset >= 0);
        try std.testing.expectEqual(top_inset, card_bottom - row_bottom);
    }
}

test "Places header remains expanded while scrolled" {
    var app = try testApp();
    defer app.deinit();
    app.w = 800;
    app.h = 400;

    // Scroll Places just enough to keep its header visible at the viewport
    // edge while moving the sidebar away from its initial position.
    const x: f64 = 32;
    app.handleMotion(x, @floatFromInt(app.contentTop() + 10));
    app.handleScroll(8);
    const previous_scroll = app.sidebar_scroll;
    try std.testing.expect(previous_scroll > 0);

    const places = app.sidebarLayout().cards[@backingInt(app_model.SidebarSection.places)];
    const header_y: f64 = @floatFromInt(places.y + @divTrunc(places.header_height, 2));
    try std.testing.expectEqual(app_model.SidebarSection.places, app.sidebarHeaderAt(x, header_y).?);

    // Clicking the static Places title must preserve its body and scroll.
    const previous_extent = app.sidebarExtent();
    app.handleMotion(x, header_y);
    app.handleButton(0x110, true);

    try std.testing.expect(app.sidebarLayout().cards[@backingInt(app_model.SidebarSection.places)].expanded);
    try std.testing.expectEqual(previous_extent, app.sidebarExtent());
    try std.testing.expectEqual(previous_scroll, app.sidebar_scroll);
}

test "sidebar header bounds follow painted width and scrollbar track" {
    var app = try testApp();
    defer app.deinit();
    app.w = 800;
    app.h = 1000;
    app.sidebar_px = 180;

    const places = app.sidebarLayout().cards[@backingInt(app_model.SidebarSection.places)];
    const bounds = app.sidebarHeaderBounds(places).?;
    try std.testing.expectEqual(@as(f64, 8), bounds.x);
    try std.testing.expectEqual(@as(f64, 164), bounds.w);

    const center_y = bounds.y + bounds.h / 2;
    try std.testing.expectEqual(
        app_model.SidebarSection.places,
        app.sidebarHeaderAt(bounds.x + bounds.w - 0.5, center_y).?,
    );
    try std.testing.expectEqual(
        @as(?app_model.SidebarSection, null),
        app.sidebarHeaderAt(bounds.x + bounds.w, center_y),
    );
    try std.testing.expectEqual(bounds, app.hoverBounds(940).?);

    // A short viewport forces a sidebar scrollbar. Header hit bounds must
    // stop at the same track edge used by the painter.
    app.h = 220;
    app.sidebar_expanded[1] = true;
    if (app.sidebarScrollbar()) |bar| {
        const scrolled_places = app.sidebarLayout().cards[@backingInt(app_model.SidebarSection.places)];
        const scrolled_bounds = app.sidebarHeaderBounds(scrolled_places).?;
        try std.testing.expectApproxEqAbs(
            @as(f64, @floatCast(bar.track.x - 16)),
            scrolled_bounds.w,
            0.001,
        );
        try std.testing.expectEqual(
            @as(?app_model.SidebarSection, null),
            app.sidebarHeaderAt(@as(f64, @floatCast(bar.track.x)), scrolled_bounds.y + 10),
        );
    } else {
        return error.TestUnexpectedResult;
    }
}

test "sidebar headers invalidate their transition area" {
    var app = try testApp();
    defer app.deinit();
    app.w = 800;
    app.h = 1000;
    const volumes = [_]volumes_mod.Volume{
        .{ .id = "/b/sdb1", .label = "STICK", .mount = null, .size = 1 << 30, .kind = .stick },
    };
    app.device_list.items = &volumes;
    app.sidebar_expanded[0] = false;

    const first = app.hoverBounds(940).?;
    const second = app.hoverBounds(941).?;
    try std.testing.expect(second.y >= first.y + first.h);

    app.dirty = false;
    app.paint_damage = null;
    app.invalidateHover(940, 941);
    const damage = app.paint_damage.?;
    try std.testing.expect(damage.x <= first.x);
    try std.testing.expect(damage.x + damage.w >= first.x + first.w);
    try std.testing.expect(damage.x <= second.x);
    try std.testing.expect(damage.x + damage.w >= second.x + second.w);
    try std.testing.expect(damage.y <= first.y);
    try std.testing.expect(damage.y + damage.h >= second.y + second.h);
}

test "sidebar body geometry rejects hidden areas and translates legacy section coordinates" {
    var app = try testApp();
    defer app.deinit();
    const volumes = [_]volumes_mod.Volume{
        .{ .id = "/b/sdb1", .label = "STICK", .mount = null, .size = 1 << 30, .kind = .stick },
    };
    app.device_list.items = &volumes;

    const places = app.sidebarLayout().cards[@backingInt(app_model.SidebarSection.places)];
    const places_y = @as(f64, @floatFromInt(places.y + places.header_height)) + 5;
    const places_source_top = app.contentTop() - app.sidebar_scroll;
    try std.testing.expectEqual(@as(?f64, @as(f64, @floatFromInt(places_source_top)) + 5), app.sidebarBodyY(.places, 70, places_y));
    try std.testing.expectEqual(@as(?f64, null), app.sidebarBodyY(.places, 7, places_y));
    try std.testing.expectEqual(@as(?f64, @floatFromInt(places_source_top)), app.sidebarBodyY(.places, 70, @floatFromInt(places.y + places.header_height)));
    try std.testing.expectEqual(@as(?f64, null), app.sidebarBodyY(.places, 70, @as(f64, @floatFromInt(places.y + places.header_height + places.body_height))));

    // A collapsed Disks body is not interactive while Places remains open.
    try std.testing.expectEqual(@as(?f64, null), app.sidebarBodyY(.disks, 70, places_y));

    app.sidebar_expanded[@backingInt(app_model.SidebarSection.disks)] = true;
    const disks = app.sidebarLayout().cards[@backingInt(app_model.SidebarSection.disks)];
    const disks_y = @as(f64, @floatFromInt(disks.y + disks.header_height)) + 5;
    const disks_source_top = app.pinRowY(app.pins.items.items.len) + 12;
    try std.testing.expect(disks.expanded);
    try std.testing.expectEqual(@as(?f64, @as(f64, @floatFromInt(disks_source_top)) + 5), app.sidebarBodyY(.disks, 70, disks_y));
    try std.testing.expectEqual(@as(?f64, null), app.sidebarBodyY(.places, 70, disks_y));
}

test "list column resize pushes following columns and scrolls in Files and chooser" {
    for ([_]bool{ false, true }) |chooser| {
        var app = try testApp();
        defer app.deinit();
        if (chooser) try app.configureChooser(.{ .mode = .open });
        app.list_view = true;
        try testItems(&app, 20);
        const original = app.listWidths();
        const last = app.listColumn(4);
        const rect = app.listColumn(3);
        const x = rect.x + rect.w;
        const y = rect.y + 15;
        try std.testing.expectEqualStrings("col-resize", std.mem.span(app.pointerCursor(x, y)));
        app.handleMotion(x, y);
        app.handleButton(0x110, true);
        app.handleMotion(x + 120, y + 100);
        const widths = app.listWidths();
        for (original, 0..) |width, i| {
            try std.testing.expectApproxEqAbs(width + (if (i == 3) @as(f64, 120) else 0), widths[i], 0.001);
        }
        try std.testing.expectApproxEqAbs(last.x + 120, app.listColumn(4).x, 0.001);
        app.handleButton(0x110, false);
        try std.testing.expect(app.column_resize == null);
        try std.testing.expectEqual(Sort.name, app.sort_mode);
        const bar = app.horizontalScrollbar().?;
        try std.testing.expectEqual(@as(?usize, null), app.itemAt(bar.track.x + 40, bar.track.y + 1));
        try std.testing.expectEqual(@as(?[]const u8, null), app.dropDirectoryAt(bar.track.x + 40, bar.track.y + 1));
        const thumb_x = bar.thumb.x + bar.thumb.w / 2;
        const thumb_y = bar.thumb.y + bar.thumb.h / 2;
        app.handleMotion(thumb_x, thumb_y);
        app.handleButton(0x110, true);
        try std.testing.expect(app.horizontal_drag.active);
        app.handleMotion(@floatFromInt(app.w + 100), thumb_y);
        try std.testing.expectApproxEqAbs(@as(f64, 120), app.horizontalOffset(), 0.001);
        try std.testing.expectApproxEqAbs(last.x, app.listColumn(4).x, 0.001);
        app.handleButton(0x110, false);
        try std.testing.expect(!app.horizontal_drag.active);
        app.shift = true;
        app.handleWheel(-60, 1000);
        try std.testing.expectApproxEqAbs(@as(f64, 60), app.horizontalOffset(), 0.001);
        app.shift = false;
        app.handleHorizontalScroll(-1000);
        try std.testing.expectEqual(@as(f64, 0), app.horizontalOffset());
        app.resize(360, 400);
        try std.testing.expectEqualDeep(widths, app.listWidths());
        try std.testing.expect(app.horizontalScrollbar() != null);
        app.resize(1600, 600);
        try std.testing.expect(app.horizontalScrollbar() == null);
        try std.testing.expectEqual(@as(f64, 0), app.horizontalOffset());
        // Shrinking clamps only the dragged column.
        const name = app.listColumn(0);
        app.handleMotion(name.x + name.w, name.y + 15);
        app.handleButton(0x110, true);
        app.handleMotion(-1000, name.y + 15);
        app.handleButton(0x110, false);
        try std.testing.expectEqual(@as(f64, 64), app.listWidths()[0]);
        try std.testing.expectEqualSlices(f64, widths[1..], app.listWidths()[1..]);
        app.list_view = false;
        try std.testing.expect(app.horizontalScrollbar() == null);
    }
}

test "sidebar menus unpin only Places and close gaps without changing selection" {
    var app = try testApp();
    defer app.deinit();
    app.bookmarks_locked = false;
    try testItems(&app, 2);
    app.items.items[0].selected = true;
    const y = app.placeY(App.places_start);
    const last_place_y = app.placeY(App.pin_base - 1);
    const places_card = app.sidebarLayout().cards[@backingInt(app_model.SidebarSection.places)];
    const places_body_top = places_card.y + places_card.header_height;
    const places_source_top = app.contentTop() - app.sidebar_scroll;
    const screen_row_y = @as(f64, @floatFromInt(places_body_top)) +
        @as(f64, @floatFromInt(y - places_source_top));
    app.handleMotion(70, screen_row_y + 10);
    app.handleButton(0x111, true);
    try std.testing.expectEqual(MenuKind.sidebar, app.menu.?);
    try std.testing.expectEqualStrings("Open in New Window", app.menuLabels()[1]);
    try std.testing.expectEqualStrings("Unpin", app.menuLabels()[2]);
    try std.testing.expectEqualStrings("Lock Bookmarks", app.menuLabels()[3]);
    try std.testing.expectEqualStrings("Restore Default Bookmarks", app.menuLabels()[4]);
    try std.testing.expectEqualStrings("Properties", app.menuLabels()[5]);
    app.runMenu(5); // Properties must not alter pinned places.
    app.closeDialog();
    try std.testing.expect(app.placeVisible(App.places_start));
    app.openMenu(.sidebar, 70, screen_row_y);
    app.runMenu(2);
    try std.testing.expect(!app.placeVisible(App.places_start));
    try std.testing.expectEqual(y, app.placeY(App.places_start + 1));
    try std.testing.expectEqual(@as(?usize, App.places_start + 1), app.placeAt(70, screen_row_y + 10));
    try std.testing.expectEqual(last_place_y - app.placeStep(), app.placeY(App.pin_base - 1));
    try std.testing.expect(app.items.items[0].selected);
    for ([_]usize{ 0, 1 }) |index| {
        app.menu_place = index;
        app.openMenu(.sidebar, 70, 140);
        try std.testing.expectEqual(@as(usize, if (index == 1) 4 else 6), app.menuLabels().len);
        try std.testing.expectEqualStrings("Properties", app.menuLabels()[app.menuLabels().len - 1]);
        if (index == 1) {
            try std.testing.expectEqualStrings("Empty Trash…", app.menuLabels()[2]);
            app.runMenu(2);
            try std.testing.expect(app.dialog.?.deletion.empty_trash);
            try std.testing.expect(app.dialog.?.deletion.permanent);
            // Enter confirms Empty Trash by default; the
            // first Tab reveals focus on Cancel, the next reaches the action.
            try std.testing.expectEqual(deletion.Action.confirm, app.dialog.?.deletion.key(c.XKB_KEY_Return));
            try std.testing.expectEqual(deletion.Action.none, app.dialog.?.deletion.key(c.XKB_KEY_Tab));
            try std.testing.expectEqual(deletion.Action.none, app.dialog.?.deletion.key(c.XKB_KEY_Tab));
            try std.testing.expectEqual(deletion.Action.confirm, app.dialog.?.deletion.key(c.XKB_KEY_Return));
            app.deleteAction(.toggle);
            try std.testing.expect(app.dialog.?.deletion.permanent);
            app.deleteAction(.cancel);
            try std.testing.expect(app.dialog == null);
            app.openMenu(.sidebar, 70, 140);
        }
        app.runMenu(app.menuLabels().len - 1);
        try std.testing.expect(app.placeVisible(index));
    }
    app.recent_entries_available = true;
    app.menu_place = 2;
    app.openMenu(.sidebar, 70, 210);
    try std.testing.expectEqualStrings("Open", app.menuLabels()[0]);
    try std.testing.expectEqualStrings("Open in New Window", app.menuLabels()[1]);
    try std.testing.expectEqualStrings("Clear History", app.menuLabels()[2]);
    try std.testing.expectEqual(@as(usize, 7), app.menuSeparatorSpace());
    app.menu = null;
    try std.testing.expect(app.placeVisible(2));
    try std.testing.expectEqual(app.placeY(1) + app.placeStep(), app.placeY(2));
    for (App.places_start..App.pin_base) |index| {
        app.menu_place = index;
        app.openMenu(.sidebar, 70, 140);
        app.runMenu(2);
    }
    try std.testing.expectEqual(@as(u8, 0x7f), app.unpinned_places);
    try std.testing.expectEqual(@as(?usize, null), app.placeAt(70, screen_row_y + 10));
    app.closeDialog();
    try app.history.navigate(recent.location);
    try std.testing.expect(!app.history.canUp());
    try std.testing.expect(!app.toolbarButtonEnabled(.new));
    // Recent offers no creation or pasting: its background menu refreshes.
    try std.testing.expect(app.backgroundMenu() == .refresh_only);
    try std.testing.expectEqual(Sort.modified, app.effectiveSort());
    try std.testing.expectEqual(@as(?[]const u8, null), app.dropDirectoryAt(500, 300));
    app.openNewFolderDialog();
    try std.testing.expect(app.dialog == null);
    try std.testing.expect(app.placeActive(2));
}

test "bookmarks migrate, reorder, rename, paste and remove through the sidebar" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    try tmp.dir.createDirPath(io, ".config");
    try tmp.dir.writeFile(io, .{ .sub_path = ".config/user-dirs.dirs", .data = "XDG_DESKTOP_DIR=\"$HOME/Work\"\n" });
    try tmp.dir.createDirPath(io, "Work");
    try tmp.dir.createDirPath(io, "Custom");
    try tmp.dir.writeFile(io, .{ .sub_path = "Note.txt", .data = "keep me" });
    const custom = try std.fs.path.join(a, &.{ root, "Custom" });
    defer a.free(custom);
    const note = try std.fs.path.join(a, &.{ root, "Note.txt" });
    defer a.free(note);
    const legacy = try std.fmt.allocPrint(a, "{s}\n", .{custom});
    defer a.free(legacy);
    try tmp.dir.writeFile(io, .{ .sub_path = "files-places", .data = legacy });

    var app = try testApp();
    defer app.deinit();
    app.h = 1000;
    app.environ = .empty;
    app.home_dir = root;
    app.unpinned_places = 0x7e;
    app.pins_path = try std.fs.path.join(a, &.{ root, "files-places" });
    app.refreshPins();
    try std.testing.expect(app.bookmarks_locked);
    try std.testing.expectEqual(@as(usize, 2), app.pins.items.items.len);
    try std.testing.expectEqualStrings("Work", app.pins.items.items[0].name());
    try std.testing.expectEqualStrings(custom, app.pins.items.items[1].path);
    try std.testing.expect(app.placeVisible(0) and app.placeVisible(App.trash_place));
    try std.testing.expect(!app.placeVisible(App.places_start));

    const offset: f64 = @floatFromInt(app.sidebarLayout().cards[0].header_height);
    const first = app.pinBoundary(0) + offset + 12;
    const last_gap = app.pinBoundary(2) + offset + 4;
    try std.testing.expect(!app.dropMotion(70, first));
    try std.testing.expectEqualStrings(app.pins.items.items[0].path, app.dropDirectoryAt(70, first).?);
    try std.testing.expect(!app.beginBookmarkPress(App.pin_base, 70, first));

    // An archive is a read-only content view, not a read-only sidebar.
    app.history.archive_len = app.history.current.len;
    try std.testing.expectEqualStrings(app.pins.items.items[0].path, app.dropDirectoryAt(70, first).?);
    try std.testing.expect(app.dropDirectoryAt(@floatFromInt(app.sidebarWidth() + 5), @floatFromInt(app.viewTop() + 5)) == null);
    app.history.archive_len = 0;

    const lock = app.bookmarkLockRect().?;
    app.handleMotion(lock.x + 10, lock.y + 10);
    app.handleButton(0x110, true);
    app.handleButton(0x110, false);
    try std.testing.expect(!app.bookmarks_locked and app.sidebar_expanded[0]);
    try std.testing.expect(app.dropDirectoryAt(70, first) == null);
    app.handleMotion(70, first);
    app.handleButton(0x110, true);
    app.handleMotion(70, last_gap);
    try std.testing.expectEqual(@as(?usize, 2), app.pin_drop);
    app.handleButton(0x110, false);
    try std.testing.expectEqualStrings(custom, app.pins.items.items[0].path);

    app.pinDropped(2, &.{note});
    try std.testing.expectEqual(pins_mod.Kind.file, app.pins.items.items[2].kind);
    app.menu_place = App.pin_base;
    app.openMenu(.sidebar, 70, first);
    const Action = app_model.PlaceAction;
    const rename = std.mem.indexOfScalar(Action, app.placeActions(), .rename_bookmark).?;
    app.runMenu(rename);
    app.dialog.?.edit.text.clearRetainingCapacity();
    try app.dialog.?.edit.text.appendSlice(a, "My workspace");
    app.confirmDialog();
    try std.testing.expectEqualStrings("My workspace", app.pins.items.items[0].name());

    var reopened = try testApp();
    defer reopened.deinit();
    reopened.environ = .empty;
    reopened.home_dir = root;
    reopened.pins_path = try a.dupe(u8, app.pins_path.?);
    reopened.refreshPins();
    try std.testing.expect(reopened.bookmarks_locked);
    try std.testing.expectEqualStrings("My workspace", reopened.pins.items.items[0].name());
    try std.testing.expectEqualStrings(custom, reopened.pins.items.items[0].path);
    try std.testing.expectEqualStrings(note, reopened.pins.items.items[2].path);

    reopened.menu_place = App.pin_base;
    reopened.openMenu(.sidebar, 70, first);
    try std.testing.expect(std.mem.indexOfScalar(Action, reopened.placeActions(), .remove_pin) == null);
    const paste = std.mem.indexOfScalar(Action, reopened.placeActions(), .paste_folder).?;
    try std.testing.expect(reopened.menuDisabled(paste));
    reopened.clipboard_offer_files = true;
    reopened.runMenu(paste);
    try std.testing.expectEqualStrings(custom, reopened.paste_folder_requested.?);
    try std.testing.expect(reopened.paste_bookmark_requested);
    reopened.pins.items.items[0].kind = .missing;
    try std.testing.expect(reopened.bookmarkDirectory(App.pin_base) == null);
    reopened.openMenu(.sidebar, 70, first);
    try std.testing.expect(std.mem.indexOfScalar(Action, reopened.placeActions(), .paste_folder) == null);

    app.menu_place = App.pin_base + 2;
    app.openMenu(.sidebar, 70, first);
    app.runMenu(std.mem.indexOfScalar(Action, app.placeActions(), .remove_pin).?);
    try std.testing.expectEqual(@as(usize, 2), app.pins.items.items.len);
    try tmp.dir.access(io, "Note.txt", .{});

    const store = @import("pins_store.zig");
    const work = try std.fs.path.join(a, &.{ root, "Work" });
    defer a.free(work);
    const params: store.Params = .{ .file = app.pins_path.?, .home = root, .config_home = null, .hidden = 0x7e };
    var stale = try store.run(a, io, params);
    defer stale.list.deinit(a);

    // Both windows act on the same original snapshot. Deliver the old reply
    // after both edits and check that the new state wins.
    app.removePin(app.pins.find(work).?);
    reopened.toggleBookmarksLocked();
    try std.testing.expect(reopened.changeBookmarks(.{ .rename = .{ .path = custom, .label = "New workspace" } }));
    app.applyBookmarks(stale, false);
    try std.testing.expect(app.pins.find(work) == null);
    try std.testing.expectEqualStrings("New workspace", app.pins.items.items[0].name());

    app.menu_place = 0;
    app.openMenu(.sidebar, 70, first);
    app.runMenu(std.mem.indexOfScalar(Action, app.placeActions(), .restore_default_bookmarks).?);
    reopened.syncBookmarkGeneration();
    for ([_]*App{ &app, &reopened }) |window| {
        try std.testing.expectEqual(@as(usize, 8), window.pins.items.items.len);
        try std.testing.expectEqualStrings(custom, window.pins.items.items[0].path);
        try std.testing.expectEqualStrings("New workspace", window.pins.items.items[0].name());
        try std.testing.expectEqualStrings(work, window.pins.items.items[1].path);
        try std.testing.expectEqual(@as(?u8, 3), window.pins.items.items[1].default_id);
    }
    try tmp.dir.access(io, "Work", .{});
}

test "Sidebar separates Disks from Places; only mounted volumes eject" {
    var app = try testApp();
    defer app.deinit();
    app.h = 1000;
    const volumes = [_]volumes_mod.Volume{
        .{ .id = "/b/sdb1", .label = "STICK", .mount = "/run/media/user/STICK", .size = 1 << 30, .kind = .stick },
        .{ .id = "/b/sda1", .label = "", .mount = null, .size = 500 << 30, .kind = .drive },
    };
    app.device_list.items = &volumes;
    const extent = app.sidebarExtent();
    const last_place_y = app.placeY(App.pin_base - 1);
    const mounted = app.deviceBase();
    const unmounted = mounted + 1;
    const step = app.placeStep();
    try std.testing.expectEqual(last_place_y + 20 + step, app.placeY(mounted));
    try std.testing.expectEqual(app.placeY(mounted) + step, app.placeY(unmounted));
    // Places is expanded by default; collapsed Disks keeps its compact
    // height when volumes are added.
    try std.testing.expectEqual(extent, app.sidebarExtent());

    const collapsed_disks = app.sidebarLayout().cards[@backingInt(app_model.SidebarSection.disks)];
    const collapsed_body_y: f64 = @floatFromInt(collapsed_disks.y + collapsed_disks.header_height + 1);
    try std.testing.expectEqual(@as(?usize, null), app.placeAt(70, collapsed_body_y));
    try std.testing.expectEqual(@as(?usize, null), app.pinSlotAt(70, collapsed_body_y));

    app.sidebar_expanded[@backingInt(app_model.SidebarSection.disks)] = true;
    const disks = app.sidebarLayout().cards[@backingInt(app_model.SidebarSection.disks)];
    const screen_body_top = disks.y + disks.header_height;
    const source_body_top = app.pinRowY(app.pins.items.items.len) + 12;
    const disks_screen_offset: f64 = @floatFromInt(screen_body_top - source_body_top);
    const row_y: f64 = @as(f64, @floatFromInt(app.placeY(mounted) + 10)) + disks_screen_offset;
    try std.testing.expectEqual(@as(?usize, mounted), app.placeAt(70, row_y));
    const button = app.ejectRect(mounted);
    const button_y = button.y + screen_body_top - source_body_top;
    try std.testing.expectEqual(@as(?usize, 0), app.ejectAt(button.x + 5, button_y + 5));
    try std.testing.expectEqual(@as(?usize, null), app.ejectAt(70, row_y));
    const other = app.ejectRect(unmounted);
    const other_y = other.y + screen_body_top - source_body_top;
    try std.testing.expectEqual(@as(?usize, null), app.ejectAt(other.x + 5, other_y + 5));
    app.handleMotion(button.x + 5, button_y + 5);
    try std.testing.expectEqual(@as(usize, 700), app.hoverKey());
    app.handleMotion(70, row_y);
    try std.testing.expectEqual(@as(usize, 600), app.hoverKey());
    app.handleMotion(70, @as(f64, @floatFromInt(app.placeY(unmounted) + 10)) + disks_screen_offset);
    try std.testing.expectEqual(@as(usize, 601), app.hoverKey());

    app.menu = .device;
    app.menu_place = mounted;
    try std.testing.expectEqualStrings("Open in New Window", app.menuLabels()[1]);
    try std.testing.expectEqualStrings("Eject", app.menuLabels()[2]);
    app.menu_place = unmounted;
    try std.testing.expectEqual(@as(usize, 1), app.menuLabels().len);
    try std.testing.expectEqualStrings("Mount", app.menuLabels()[0]);

    // Results end the operation and say what happened; a mount only opens
    // the volume if the view has not moved on meanwhile.
    var result = std.mem.zeroes(volumes_mod.Result);
    @memcpy(result.object[0..7], "/b/sdb1");
    result.unmount = 1;
    app.device_op = .{ .id = try std.testing.allocator.dupe(u8, "/b/sdb1"), .unmount = true, .open = false, .navigation = app.navigation_count };
    result.ok = 1;
    result.unmount = 0;
    app.deviceResult(&result);
    try std.testing.expect(app.device_op != null);
    result.unmount = 1;
    result.object[3] = 'x';
    app.deviceResult(&result);
    try std.testing.expect(app.device_op != null);
    @memcpy(result.object[0..7], "/b/sdb1");
    app.deviceResult(&result);
    try std.testing.expect(app.device_op == null);
    try std.testing.expectEqualStrings("STICK can be safely removed", app.status_notice.?);
    app.device_op = .{ .id = try std.testing.allocator.dupe(u8, "/b/sdb1"), .unmount = true, .open = false, .navigation = app.navigation_count };
    result.ok = 0;
    @memcpy(result.code[0.."org.freedesktop.UDisks2.Error.DeviceBusy".len], "org.freedesktop.UDisks2.Error.DeviceBusy");
    app.deviceResult(&result);
    try std.testing.expectEqualStrings("STICK is busy", app.status_notice.?);
    result = std.mem.zeroes(volumes_mod.Result);
    @memcpy(result.object[0..7], "/b/sda1");
    @memcpy(result.path[0..6], "/mnt/a");
    result.ok = 1;
    app.device_op = .{ .id = try std.testing.allocator.dupe(u8, "/b/sda1"), .unmount = false, .open = true, .navigation = app.navigation_count -% 1 };
    app.deviceResult(&result);
    try std.testing.expectEqualStrings("500.0 GB Volume mounted", app.status_notice.?);
}

test "File context actions distinguish files, folders and symlinks" {
    var app = try testApp();
    defer app.deinit();
    try testItems(&app, 2);
    app.items.items[0].selected = true;
    app.items.items[0].is_dir = false;
    app.menu = .file;
    try std.testing.expectEqual(@as(usize, 8), app.menuLabels().len);
    try std.testing.expectEqualStrings("Open With…", app.menuLabels()[1]);
    try std.testing.expectEqualStrings("Cut", app.menuLabels()[2]);
    try std.testing.expectEqualStrings("Properties", app.menuLabels()[7]);
    try std.testing.expectEqualStrings("F2", app.menuHint(5).?);
    try std.testing.expectEqual(@as(usize, 14), app.menuSeparatorSpace());
    app.items.items[0].is_symlink = true;
    try std.testing.expect(app.canOpenWith());
    app.items.items[0].is_broken = true;
    try std.testing.expect(!app.canOpenWith());
    app.items.items[0].is_broken = false;
    app.items.items[1].selected = true;
    app.items.items[1].is_dir = true;
    try std.testing.expectEqualStrings("Calculate size", app.menuLabels()[6]);
    try std.testing.expectEqualStrings("Cut", app.menuLabels()[1]);
    app.items.items[1].is_symlink = true;
    try std.testing.expectEqual(@as(usize, 7), app.menuLabels().len);
    app.items.items[1].selected = false;
    app.items.items[0].name = "Hub.AppImage";
    app.items.items[0].path = "/Hub.AppImage";
    try std.testing.expectEqualStrings("/Hub.AppImage", app.selectedAppImage().?);
    try std.testing.expectEqualStrings("Add to applications", app.menuLabels()[2]);
    app.items.items[1].selected = true;
    try std.testing.expect(app.selectedAppImage() == null);
    app.items.items[1].selected = false;
    app.items.items[0].missing = true;
    try std.testing.expect(app.selectedAppImage() == null);
    app.items.items[0].missing = false;
    app.chooser = .{ .mode = .open };
    try std.testing.expect(app.selectedAppImage() == null);
    app.chooser = null;
    app.items.items[0].name = "example.ZIP";
    app.items.items[0].path = "/example.ZIP";
    try std.testing.expectEqualStrings("Extract", app.menuLabels()[2]);
    try std.testing.expectEqualStrings("Extract to…", app.menuLabels()[3]);
    try std.testing.expectEqual(FileAction.rename, app.fileActions()[7]);
    app.items.items[1].selected = true;
    try std.testing.expect(app.selectedArchive() == null);
    app.items.items[1].selected = false;
    try app.history.navigateLocation("/example.ZIP", "/example.ZIP".len);
    app.menu = .file;
    try std.testing.expectEqualSlices(FileAction, &.{.open}, app.fileActions());
    app.openNewFolderDialog();
    app.openRenameDialog();
    try std.testing.expect(app.dialog == null);
    try std.testing.expect(!app.executePaste(.copy, &.{"/tmp/a"}));
}

test "Recent offers targeted removal only for a single selected entry" {
    var app = try testApp();
    defer app.deinit();
    try testItems(&app, 2);
    try app.history.navigate(recent.location);
    app.items.items[0].path = "/tmp/recent-a.txt";
    app.items.items[1].path = "/tmp/recent-b.txt";
    app.items.items[0].selected = true;
    app.menu = .file;

    try std.testing.expect(std.mem.indexOfScalar(
        FileAction,
        app.fileActions(),
        .remove_from_history,
    ) != null);
    try std.testing.expectEqualStrings(
        "Remove from History",
        app.menuLabels()[app.menuLabels().len - 2],
    );

    app.items.items[1].selected = true;
    try std.testing.expect(std.mem.indexOfScalar(
        FileAction,
        app.fileActions(),
        .remove_from_history,
    ) == null);

    app.items.items[1].selected = false;
    try app.history.navigate("/tmp");
    try std.testing.expect(std.mem.indexOfScalar(
        FileAction,
        app.fileActions(),
        .remove_from_history,
    ) == null);
}

test "Recent sidebar clear action is available outside Recent" {
    var app = try testApp();
    defer app.deinit();
    app.menu_place = 2;
    app.menu = .sidebar;

    app.recent_entries_available = false;
    try std.testing.expectEqualSlices(
        app_model.PlaceAction,
        &.{ .open, .open_window },
        app.placeActions(),
    );
    try std.testing.expect(!app.menuSeparatorBefore(1));
    try std.testing.expectEqual(@as(usize, 0), app.menuSeparatorSpace());

    app.recent_entries_available = true;
    try std.testing.expectEqualSlices(
        app_model.PlaceAction,
        &.{ .open, .open_window, .clear_history },
        app.placeActions(),
    );
    try std.testing.expect(app.menuSeparatorBefore(2));
}

test "middle-clicking an active mounted drive opens its root in a background tab" {
    var app = try testApp();
    defer app.deinit();
    app.h = 1000;
    app.tabs_visible = true;
    const mount = "/run/media/user/STICK";
    const current = mount ++ "/subdir";
    try app.history.navigate(current);
    app.ensureTabs();

    const volumes = [_]volumes_mod.Volume{
        .{ .id = "/b/sdb1", .label = "STICK", .mount = mount, .size = 1 << 30, .kind = .stick },
        .{ .id = "/b/sda1", .label = "OFFLINE", .mount = null, .size = 2 << 30, .kind = .drive },
    };
    app.device_list.items = &volumes;
    app.sidebar_expanded[@backingInt(app_model.SidebarSection.disks)] = true;
    const disks = app.sidebarLayout().cards[@backingInt(app_model.SidebarSection.disks)];
    const offset = disks.y + disks.header_height - app.pinRowY(app.pins.items.items.len) - 12;
    const mounted = app.deviceBase();

    try std.testing.expect(app.placeActive(mounted));
    app.handleMotion(70, @floatFromInt(app.placeY(mounted) + 10 + offset));
    app.handleButton(0x112, true);
    app.handleButton(0x112, false);
    try std.testing.expectEqual(@as(usize, 2), app.tabs.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.tab_selected);
    try std.testing.expectEqualStrings(current, app.history.current);
    try std.testing.expectEqualStrings(mount, app.tabs.items[1].history.?.current);

    app.handleMotion(70, @floatFromInt(app.placeY(mounted + 1) + 10 + offset));
    app.handleButton(0x112, true);
    app.handleButton(0x112, false);
    try std.testing.expectEqual(@as(usize, 2), app.tabs.items.len);

    const eject = app.ejectRect(mounted);
    app.handleMotion(eject.x + 5, eject.y + offset + 5);
    app.handleButton(0x112, true);
    app.handleButton(0x112, false);
    try std.testing.expectEqual(@as(usize, 2), app.tabs.items.len);
}

test "sidebar rows sit where files_controls.py clicks them" {
    // tests/files_controls.py drives Files by pixel at the default 960 px
    // width and scale 1. When this fails, the layout moved: update the
    // numbers there (place_y, GIT_HEADER, git_row_y, GRID_X, LIST_X) too.
    var app = try app_tests.testApp();
    defer app.deinit();
    app.w = 960;
    app.h = 540;
    const place_y = struct {
        fn at(row: usize) f64 {
            return @floatFromInt(81 + 32 * row + @as(usize, if (row >= 3) 8 else 0) + 16);
        }
    }.at;
    for ([_]usize{ 0, 1, 2, 4 }) |row| try std.testing.expectEqual(@as(?usize, row), app.placeAt(70, place_y(row)));

    // Documents removed, as the script does before its Git section.
    app.unpinned_places = 0b10;
    try std.testing.expectEqual(@as(?usize, 5), app.placeAt(70, place_y(4)));
    const sets = [_][]const []const u8{ &.{ "main", "upstream" }, &.{ "feature", "linked", "main", "upstream" }, &.{ "feature", "linked", "main", "topic", "upstream" } };
    // Where the Git card lands for each set at the clamped scroll: the
    // small set fits above the section (the taller viewport since Batch D),
    // the larger ones bottom out against it. tests/files_controls.py drives
    // the same rows by pixel: update its git numbers with these.
    const git_card_ys = [_]i32{ 426, 364, 332 };
    for (sets, git_card_ys) |branches, card_y| {
        var snap: @import("worker.zig").Snapshot = .{ .arena = undefined, .request_id = 1, .dir = "/repo", .items = &.{} };
        app.snapshot = &snap;
        defer app.snapshot = null;
        var git_result: @import("worker.zig").GitResult = .{ .arena = undefined, .request_id = 1, .dir = "/repo", .state = .repository, .repository = .{ .root = "/repo", .directory = "/repo", .branch = branches[0], .branches = branches } };
        app.git_result = &git_result;
        defer app.git_result = null;
        app.sidebar_expanded[@backingInt(app_model.SidebarSection.git)] = false;
        app.sidebar_scroll = 0;
        try std.testing.expectEqual(@as(?app_model.SidebarSection, .git), app.sidebarHeaderAt(70, 410));
        app.sidebar_expanded[@backingInt(app_model.SidebarSection.git)] = true;
        app.sidebar_scroll = 1 << 20;
        app.clampSidebarScroll();
        const rows = app.gitRowCount();
        for (0..rows) |row| {
            const y: f64 = @floatFromInt(card_y + 4 + 32 * @as(i32, @intCast(row)));
            try std.testing.expectEqual(@as(?usize, row), app.gitRowAt(75, y));
        }
    }

    const header = @import("header.zig");
    try std.testing.expect(header.rect(960, false, .grid).contains(if (header.split_details) 884 else 904, 20));
    try std.testing.expect(header.rect(960, false, .list).contains(if (header.split_details) 910 else 934, 20));
    // The split button's left half switches; only its chevron end opens the
    // View menu.
    try std.testing.expect(!header.chevronHit(960, false, if (header.split_details) 910 else 934, 20));
    if (header.split_details) {
        try std.testing.expect(header.chevronHit(960, false, 940, 20));
    } else try std.testing.expect(!header.chevronHit(960, false, 946, 20));
}
