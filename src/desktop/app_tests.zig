//! Desktop tests: launch, pointer motion, names, rubber band and icon caches.

const std = @import("std");
const App = @import("app.zig").App;
const c = @import("c_gfx");
const text = @import("ui").text;
const damage_mod = @import("damage.zig");
const Damage = damage_mod.Damage;
const rename = @import("rename.zig");
const deletion = @import("../delete_dialog.zig");
const context_menu = @import("ui").context_menu;
const a = std.heap.c_allocator;
const Icon = @import("app.zig").Icon;
const copyItem = @import("app_draw.zig").copyItem;
const freeItem = @import("app_draw.zig").freeItem;
const nowMs = @import("app_draw.zig").nowMs;
const NameCache = @import("app_draw.zig").NameCache;
const drawName = @import("app_draw.zig").drawName;
const label = @import("app_draw.zig").label;

test "volume Properties results reject closed dialogs and replaced mounts" {
    const target = @import("mounted_volumes.zig").Target{ .mount_id = 41, .revision = 3 };
    var app = App{
        .worker = undefined,
        .edit = .volume_properties,
        .volume_card_target = target,
        .volume_card_token = 77,
    };
    const valid = @import("watcher.zig").VolumeCapacityResult{ .token = 77, .target = target };
    try std.testing.expect(app.acceptsVolumeCapacity(valid));
    try std.testing.expect(!app.acceptsVolumeCapacity(.{ .token = 76, .target = target }));
    try std.testing.expect(!app.acceptsVolumeCapacity(.{ .token = 77, .target = .{ .mount_id = 42, .revision = 3 } }));
    try std.testing.expect(!app.acceptsVolumeCapacity(.{ .token = 77, .target = .{ .mount_id = 41, .revision = 5 } }));
    app.closeVolumeCard();
    try std.testing.expect(!app.acceptsVolumeCapacity(valid));
    try std.testing.expect(app.volume_card_token != 77);
}

test "Open With accepts only current outstanding discovery and launch" {
    var app = App{
        .worker = undefined,
        .edit = .open_with,
        .open_with_token = 23,
        .open_with_pending = true,
    };
    try std.testing.expect(app.acceptsOpenWithDiscovery(23));
    try std.testing.expect(!app.acceptsOpenWithDiscovery(22));
    try std.testing.expect(!app.acceptsOpenWithLaunch(23));

    app.open_with_pending = false;
    app.open_with_launch_pending = true;
    try std.testing.expect(!app.acceptsOpenWithDiscovery(23));
    try std.testing.expect(app.acceptsOpenWithLaunch(23));
    try std.testing.expect(!app.acceptsOpenWithLaunch(24));

    // Dismissing the picker invalidates both kinds of outstanding result.
    app.closePicker();
    try std.testing.expectEqual(@as(u64, 24), app.open_with_token);
    try std.testing.expect(!app.open_with_pending);
    try std.testing.expect(!app.open_with_launch_pending);
    try std.testing.expect(!app.acceptsOpenWithDiscovery(23));
    try std.testing.expect(!app.acceptsOpenWithLaunch(23));

    app.edit = .none;
    app.open_with_pending = true;
    try std.testing.expect(!app.acceptsOpenWithDiscovery(24));
}

test "Desktop launches share a nonzero monotonically advancing token sequence" {
    var app = App{ .worker = undefined, .launch_token = 40 };
    try std.testing.expectEqual(@as(u64, 41), app.nextLaunchToken());
    // Open With reserves from the same counter instead of reusing discovery IDs.
    app.open_with_token = app.nextLaunchToken();
    try std.testing.expectEqual(@as(u64, 42), app.open_with_token);
    try std.testing.expectEqual(@as(u64, 43), app.nextLaunchToken());

    app.launch_token = std.math.maxInt(u64);
    try std.testing.expectEqual(@as(u64, 1), app.nextLaunchToken());
}

test "Open With distinguishes failed launch from failed default persistence" {
    const Result = @import("watcher.zig").OpenWithLaunchResult;
    try std.testing.expect(!(@as(Result, .{ .token = 1 }).opened()));
    try std.testing.expect((@as(Result, .{ .token = 1, .succeeded = true }).opened()));
    try std.testing.expect((@as(Result, .{ .token = 1, .default_failed = true }).opened()));
}

test "desktop Open With search supports keyboard focus and pointer selection" {
    const picker = @import("../files/open_with.zig");
    var app = App{
        .worker = undefined,
        .edit = .open_with,
        .geometry = .{ .w = 360, .h = picker.minimumContentHeight(), .bottom = 0 },
        .picker_scale = 1.5,
        .applications = picker.State.fromApplications(.{ .arena = std.heap.ArenaAllocator.init(a) }),
    };
    defer app.closePicker();
    const state = &app.applications.?;
    try std.testing.expect(state.hasSearchFocus(app.geometry.w, app.geometry.h));
    try std.testing.expect(!state.hasSearchFocus(app.geometry.w, picker.minimumContentHeight() - 1));
    app.key(c.XKB_KEY_a, "a");
    app.key(c.XKB_KEY_b, "b");
    try std.testing.expectEqualStrings("ab", state.search_edit.text.items);
    app.key(c.XKB_KEY_Down, "");
    try std.testing.expectEqual(.list, state.focus);
    try std.testing.expect(!state.hasSearchFocus(app.geometry.w, app.geometry.h));
    app.shift = true;
    app.key(c.XKB_KEY_ISO_Left_Tab, "");
    app.shift = false;
    try std.testing.expectEqual(.search, state.focus);
    app.key(c.XKB_KEY_Down, "");

    const rect = state.searchRect(app.geometry.w, app.geometry.h);
    app.motion(rect.x + 1, rect.y + rect.h / 2);
    try std.testing.expectEqual(.text, app.cursor);
    app.button(272, true);
    try std.testing.expectEqual(.search, state.focus);
    try std.testing.expectEqual(@as(usize, 0), state.search_edit.cursor);
    app.motion(rect.x + rect.w - 1, rect.y + rect.h / 2);
    try std.testing.expectEqual([2]usize{ 0, 2 }, state.search_edit.selection());
    app.button(272, false);
    app.motion(rect.x + 1, rect.y + rect.h / 2);
    try std.testing.expectEqual([2]usize{ 0, 2 }, state.search_edit.selection());
    app.key(c.XKB_KEY_c, "c");
    try std.testing.expectEqualStrings("c", state.search_edit.text.items);
    app.key(c.XKB_KEY_Return, "");
    try std.testing.expectEqual(.open_with, app.edit);
}

test "desktop picker damages buttons on approach and clears their glow on leave" {
    const picker = @import("../files/open_with.zig");
    const theme = @import("ui").theme;
    const saved_theme = theme.global;
    defer theme.global = saved_theme;
    theme.global = .{ .button_relief = .flat, .border_glow_reach = 16, .border_glow = .{ 1, 0, 0, 1 } };
    var app = App{
        .worker = undefined,
        .geometry = .{ .w = 940, .h = 540, .bottom = 0 },
        .edit = .add_app,
        .applications = picker.State.initShortcuts(a, &.{}),
    };
    defer app.closePicker();
    const geo = app.applications.?.geometry(940, 540);
    const x = geo.box.x + geo.cancel.x + geo.cancel.w / 2;
    const y = geo.box.y + geo.cancel.y + geo.cancel.h + 2;
    app.motion(10, 10);
    app.presented();
    app.motion(x, y);
    const cancel = &app.applications.?.cancel_button;
    try std.testing.expectEqual(.idle, cancel.state.pointer);
    try std.testing.expectEqual(@as(f32, 2), cancel.state.proximity_distance);
    try std.testing.expect(app.dirty and !app.damage.full);
    app.presented();
    app.motion(x, y);
    try std.testing.expect(!app.dirty);
    app.leave();
    try std.testing.expect(app.dirty and std.math.isInf(cancel.state.proximity_distance));
    app.presented();
    app.leave();
    try std.testing.expect(!app.dirty);
}

test "button release does not cancel the launch triggered by its press" {
    var app = App{ .worker = undefined, .launching_until = 30000 };
    app.button(272, false);
    try std.testing.expectEqual(@as(i64, 30000), app.launching_until);
}

fn openShortcutPicker(app: *App) !void {
    const IconId = @import("ui").layout.IconId;
    @import("app_actions.zig").openMenuAt(app, .background, app.geometry.w - 4, app.geometry.h - 4);
    const rows = app.menu_layout.root.children;
    var icons = std.EnumSet(IconId).empty;
    var shortcut_row: ?*const @import("ui").layout.Widget = null;
    for (rows, 0..) |*row, index| {
        const icon = app.menuIcon(index) orelse return error.MissingMenuIcon;
        try std.testing.expect(!icons.contains(icon));
        icons.insert(icon);
        if (icon == .grid) shortcut_row = row;
        if (icon == .paste) try std.testing.expectEqualStrings("CTRL+V", app.menuHint(index) orelse "");
    }
    try std.testing.expect(icons.contains(.sticky_note));
    try std.testing.expect(icons.contains(.paste));
    try std.testing.expect(!icons.contains(.refresh));
    const row = shortcut_row orelse return error.MissingAddApplication;
    app.motion(row.computed_x + row.computed_width / 2, row.computed_y + row.computed_height / 2);
    app.button(272, true);
    app.button(272, false);
    try std.testing.expectEqual(.add_app, app.edit);
    try std.testing.expect(app.applications != null);
}

test "desktop shortcut picker searches, confirms separately and cancels without work" {
    const entries = [_]@import("../start_menu/applications.zig").AppEntry{
        .{ .id = "first.desktop", .desktop_file_path = "/apps/first.desktop", .name = "First App", .exec = "true" },
        .{ .id = "second.desktop", .desktop_file_path = "/apps/second.desktop", .name = "Second App", .exec = "true" },
    };
    var worker = @import("watcher.zig").Worker{
        .io = std.testing.io,
        .environ = undefined,
        .child_env = .init(a),
        .dir = "/test-desktop",
        .layout = "",
        .theme_cfg = undefined,
    };
    try std.testing.expectEqual(@as(c_int, 0), c.pthread_mutex_init(&worker.mutex, null));
    defer _ = c.pthread_mutex_destroy(&worker.mutex);
    defer {
        for (worker.commands.items) |command| {
            a.free(command.path);
            a.free(command.value);
        }
        worker.commands.deinit(a);
    }

    var app = App{ .worker = &worker, .geometry = .{ .w = 940, .h = 540 }, .catalog = &entries };
    defer app.deinit();
    try openShortcutPicker(&app);
    try std.testing.expectEqual(@as(usize, 1), worker.commands.items.len);
    try std.testing.expectEqual(.catalog, worker.commands.items[0].kind);
    app.key(c.XKB_KEY_s, "S");
    app.key(c.XKB_KEY_e, "e");
    try std.testing.expectEqualStrings("second.desktop", app.applications.?.shortcut().?.id);
    app.key(c.XKB_KEY_space, " ");
    try std.testing.expect(app.applications.?.shortcut() == null);
    app.key(c.XKB_KEY_Return, "");
    try std.testing.expectEqual(.add_app, app.edit);
    try std.testing.expectEqual(@as(usize, 1), worker.commands.items.len);

    app.ctrl = true;
    app.key(c.XKB_KEY_a, "");
    app.ctrl = false;
    try std.testing.expectEqualStrings("first.desktop", app.applications.?.shortcut().?.id);
    const entry_index = for (entries, 0..) |entry, index| {
        if (std.mem.eql(u8, entry.id, "second.desktop")) break index;
    } else return error.MissingShortcutFixture;
    const geo = app.applications.?.geometry(app.geometry.w, app.geometry.h - app.geometry.bottom);
    try std.testing.expect(entry_index < geo.rows);
    const row_height = geo.list.h / @as(f32, @floatFromInt(geo.rows));
    app.motion(geo.box.x + geo.list.x + geo.list.w / 2, geo.box.y + geo.list.y + row_height * (@as(f32, @floatFromInt(entry_index)) + 0.5));
    app.button(272, true);
    app.button(272, false);
    try std.testing.expectEqualStrings("second.desktop", app.applications.?.shortcut().?.id);
    try std.testing.expectEqual(@as(usize, 1), worker.commands.items.len);
    app.key(c.XKB_KEY_Return, "");
    try std.testing.expectEqual(.none, app.edit);
    try std.testing.expect(app.applications == null);
    try std.testing.expectEqual(@as(usize, 2), worker.commands.items.len);
    const command = worker.commands.items[1];
    try std.testing.expectEqual(.copy, command.kind);
    try std.testing.expectEqualStrings("/apps/second.desktop", command.path);
    try std.testing.expectEqualStrings("/test-desktop/second.desktop", command.value);

    app.geometry.w = 480;
    app.geometry.h = 360;
    try openShortcutPicker(&app);
    app.key(c.XKB_KEY_Down, "");
    try std.testing.expectEqualStrings("second.desktop", app.applications.?.shortcut().?.id);
    app.key(c.XKB_KEY_Escape, "");
    try std.testing.expectEqual(.none, app.edit);
    try std.testing.expect(app.applications == null);
    try std.testing.expectEqual(@as(usize, 3), worker.commands.items.len);
    try std.testing.expectEqual(.catalog, worker.commands.items[2].kind);
}

test "desktop pointer motion repaints only when visible state changes" {
    var icons = [_]Icon{.{ .item = .{ .path = "", .name = "", .icon = null }, .cell = .{}, .born = 0 }};
    var app = App{ .worker = undefined, .icons = .fromOwnedSlice(&icons), .dirty = false };
    app.motion(200, 200);
    app.motion(300, 250);
    try std.testing.expect(!app.dirty);
    try std.testing.expectEqual(@as(f64, 300), app.x);
    const r = app.geometry.rect(.{});
    app.motion(@floatFromInt(r.x + 20), @floatFromInt(r.y + 20));
    try std.testing.expect(app.dirty);
    try std.testing.expectEqual(@as(?usize, 0), app.hover);
    app.dirty = false;
    app.motion(@floatFromInt(r.x + 21), @floatFromInt(r.y + 21));
    try std.testing.expect(!app.dirty);
    app.leave();
    try std.testing.expect(app.dirty);
    app.dirty = false;
    app.leave();
    try std.testing.expect(!app.dirty);
    app.dirty = true; // Motion must retain invalidation from other sources.
    app.motion(300, 250);
    try std.testing.expect(app.dirty);
}

test "desktop icon-card proximity damages only nearby cards and clears on leave" {
    var icons = [_]Icon{
        .{ .item = .{ .path = "", .name = "Alpha", .icon = null }, .cell = .{}, .born = 0 },
    };
    var app = App{
        .worker = undefined,
        .geometry = .{ .w = 400, .h = 240 },
        .icons = .fromOwnedSlice(&icons),
        .dirty = false,
    };

    // Outside the card's hit box, but within its proximity reach.
    app.motion(250, 50);
    try std.testing.expect(app.dirty);
    try std.testing.expectEqual(@as(?usize, null), app.hover);
    try std.testing.expect(app.pointer_present);

    app.presented();
    app.motion(249, 50);
    try std.testing.expect(app.dirty);

    app.presented();
    app.leave();
    try std.testing.expect(app.dirty);
    try std.testing.expect(!app.pointer_present);

    app.presented();
    app.leave();
    try std.testing.expect(!app.dirty);
}

test "desktop proximity damage stays live over desktop overlays" {
    const picker = @import("../files/open_with.zig");
    var icons = [_]Icon{
        .{ .item = .{ .path = "", .name = "Near", .icon = null }, .cell = .{}, .born = 0 },
        .{ .item = .{ .path = "", .name = "Distant", .icon = null }, .cell = .{ .col = 2 }, .born = 0 },
    };
    var app = App{
        .worker = undefined,
        .geometry = .{ .w = 400, .h = 240 },
        .icons = .fromOwnedSlice(&icons),
        .dirty = false,
    };
    defer app.closePicker();
    defer app.closeTrashCard();

    // Establish a visible pointer near the first card, then clear its damage.
    app.motion(250, 50);
    app.presented();
    const near = app.iconRect(0);
    const distant = app.iconRect(1);

    // The shortcut picker handles motion without changing its hover target.
    app.applications = picker.State.initShortcuts(a, &.{});
    app.edit = .add_app;
    app.motion(249, 50);
    try std.testing.expect(!app.damage.full);
    try std.testing.expect(app.damage.intersects(near));
    try std.testing.expect(!app.damage.intersects(distant));

    // Trash properties must keep the desktop glow current too.
    app.presented();
    app.trash_card = .{ .path = try a.dupe(u8, "/tmp/Trash/files") };
    app.edit = .trash_properties;
    app.motion(248, 50);
    try std.testing.expect(!app.damage.full);
    try std.testing.expect(app.damage.intersects(near));
    try std.testing.expect(!app.damage.intersects(distant));

    // The delete dialog's target tracking must not bypass glow invalidation.
    app.presented();
    app.edit = .trash;
    app.motion(247, 50);
    try std.testing.expect(!app.damage.full);
    try std.testing.expect(app.damage.intersects(near));
    try std.testing.expect(!app.damage.intersects(distant));
}

test "desktop motion keeps menu highlights and moving selections live" {
    var app = App{ .worker = undefined, .menu = true, .dirty = false };
    app.menu_x = 100;
    app.menu_y = 100;
    app.menu_layout.layout(app.menu_x, app.menu_y, app.menuLabels().len, .background);
    // Check the hit geometry of every arranged row, including rows after
    // separators. Crossing a boundary should only damage the menu.
    try std.testing.expect(app.menu_layout.root.children.len > 1);
    for (app.menu_layout.root.children, 0..) |row, i| {
        const x = row.computed_x + row.computed_width / 2;
        const y = row.computed_y + row.computed_height / 2;
        const changed = app.menu_selected != i;
        app.presented();
        app.motion(x, y);
        try std.testing.expectEqual(i, app.menu_selected);
        try std.testing.expectEqual(changed, app.dirty);
        try std.testing.expect(!app.damage.full);
        if (changed) try std.testing.expect(app.damage.intersects(app.overlayRect().?));
        app.presented();
        app.motion(x + 1, y);
        try std.testing.expect(!app.dirty);
    }
    app.menu_layout.layout(100, 100, 7, .icon);
    try std.testing.expectEqual(@as(?usize, null), app.menu_layout.hit(120, 103));
    try std.testing.expectEqual(@as(?usize, null), app.menu_layout.hit(120, 173));
    try std.testing.expectEqual(@as(?usize, 2), app.menu_layout.hit(120, 178));
    try std.testing.expectEqual(@as(f32, context_menu.row_height), app.menu_layout.rows[2].computed_height);
    var builtin_icons = [_]Icon{
        .{ .item = .{ .path = "/home/test", .name = "Home", .icon = null, .builtin = .home }, .cell = .{}, .born = 0 },
        .{ .item = .{ .path = "/home/test/.local/share/Trash/files", .name = "Trash", .icon = null, .builtin = .trash }, .cell = .{ .row = 1 }, .born = 0 },
    };
    app.icons.items = &builtin_icons;
    app.menu_icon = 0;
    try std.testing.expectEqual(@as(usize, 2), app.menuLabels().len);
    try std.testing.expectEqualStrings("Open", app.menuLabels()[0]);
    try std.testing.expectEqualStrings("Properties", app.menuLabels()[1]);
    try std.testing.expectEqual(@import("ui").layout.IconId.view_list, app.menuIcon(1));
    app.menu_icon = 1;
    try std.testing.expectEqual(@as(usize, 3), app.menuLabels().len);
    try std.testing.expectEqualStrings("Open", app.menuLabels()[0]);
    try std.testing.expectEqualStrings("Empty Trash…", app.menuLabels()[1]);
    try std.testing.expectEqual(@import("ui").layout.IconId.trash, app.menuIcon(1));
    try std.testing.expectEqual(@as(?[]const u8, null), app.menuHint(1));
    try std.testing.expectEqualStrings("Properties", app.menuLabels()[2]);
    try std.testing.expectEqual(@import("ui").layout.IconId.view_list, app.menuIcon(2));
    // Opening and canceling must not enqueue work (the worker is undefined).
    app.menuAction(1);
    try std.testing.expect(app.edit == .trash);
    try std.testing.expect(app.deletion.empty_trash and app.deletion.permanent);
    app.deleteAction(.toggle);
    try std.testing.expect(app.deletion.permanent);
    app.deleteAction(.cancel);
    try std.testing.expect(app.edit == .none);
    try std.testing.expect(!app.deletion.empty_trash);
    app.icons.items = &.{};
    app.menu_icon = null;
    app.menu = false;
    app.rubber = true;
    app.motion(200, 200);
    try std.testing.expect(app.dirty);
    app.dirty = false;
    app.motion(200, 200);
    try std.testing.expect(!app.dirty);
    app.rubber = false;
    app.pressed = 0;
    app.down_at = nowMs() - 200;
    app.motion(210, 210);
    try std.testing.expect(app.dragging and app.dirty);
    app.dirty = false;
    app.motion(220, 220);
    try std.testing.expect(app.dirty);
}

test "cached desktop names preserve raw label pixels across text and scale changes" {
    var cache = NameCache{};
    defer cache.deinit();
    for (1..5) |factor| {
        const scale: i32 = @intCast(factor);
        const w = 104 * scale;
        const h = 52 * scale;
        for ([_][]const u8{ "Short", "A long file name that wraps.txt", "日本語.desktop", "" }) |name| {
            const expected = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, w, h).?;
            defer c.cairo_surface_destroy(expected);
            const actual = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, w, h).?;
            defer c.cairo_surface_destroy(actual);
            const raw_cr = c.cairo_create(expected).?;
            defer c.cairo_destroy(raw_cr);
            const cached_cr = c.cairo_create(actual).?;
            defer c.cairo_destroy(cached_cr);
            for ([_]*c.cairo_t{ raw_cr, cached_cr }) |cr| {
                c.cairo_set_source_rgba(cr, 0.07, 0.13, 0.21, 0.7);
                c.cairo_paint(cr);
                c.cairo_scale(cr, @floatFromInt(scale), @floatFromInt(scale));
            }
            drawName(raw_cr, name, 7, 9);
            cache.draw(cached_cr, name, 7, 9);
            c.cairo_surface_flush(expected);
            c.cairo_surface_flush(actual);
            const len: usize = @intCast(w * h * 4);
            try std.testing.expectEqualSlices(u8, c.cairo_image_surface_get_data(expected)[0..len], c.cairo_image_surface_get_data(actual)[0..len]);
            const saved = cache.surface;
            cache.draw(cached_cr, name, 3, 5);
            try std.testing.expectEqual(saved, cache.surface);
        }
    }
}

test "rubberband damage coalesces motion before presentation" {
    var app = App{ .worker = undefined, .rubber = true, .down_x = 100, .down_y = 100, .x = 200, .y = 200 };
    app.presented();
    for (0..1000) |i| app.motion(@floatFromInt(200 + i), @floatFromInt(200 + i));
    try std.testing.expect(app.dirty);
    try std.testing.expectEqual(@as(usize, 0), app.damage.len);
    app.prepareDamage();
    try std.testing.expect(!app.damage.full);
    // Up to four edge strips per band, plus both bands' rounded corners.
    try std.testing.expect(app.damage.len <= 16);
    try std.testing.expect(!app.damage.intersects(.{ .x = 130, .y = 130, .w = 20, .h = 20 }));
    app.presented();
    app.rubber = false;
    app.prepareDamage();
    try std.testing.expect(app.damage.intersects(.{ .x = 130, .y = 130, .w = 20, .h = 20 }));
}

test "icon group cache matches fresh pixels after visual and content changes" {
    var icons = [_]Icon{.{ .item = try copyItem(.{ .path = "", .name = "Alpha icon", .icon = null }), .cell = .{}, .born = 0 }};
    defer {
        freeItem(icons[0].item);
        icons[0].name_cache.deinit();
        icons[0].raster.deinit();
    }
    var app = App{ .worker = undefined, .geometry = .{ .w = 200, .h = 240 }, .icons = .fromOwnedSlice(&icons) };
    defer app.edit_text.deinit(a);
    defer app.rename_editor.deinit();
    const ic = &icons[0];
    // Populate the cache through a small clip first, then reuse it on another
    // target's full clip. Damage must not affect the cached icon's raster bounds.
    const small = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, 200, 240).?;
    defer c.cairo_surface_destroy(small);
    const small_cr = c.cairo_create(small).?;
    defer c.cairo_destroy(small_cr);
    var part = Damage{};
    part.clear();
    part.add(.{ .x = 150, .y = 30, .w = 20, .h = 60 });
    app.paintAt(small_cr, &part, 1000, true);
    const initial = ic.raster.pattern;
    try expectFreshIconPixels(&app, 200, 240, 1, 0, 1, 0, 1000);
    try std.testing.expectEqual(initial, ic.raster.pattern);

    for ([_][2]f64{ .{ 0.3, 0 }, .{ 1, 0 }, .{ 1, 0.4 }, .{ 0, 1 }, .{ 0, 0.2 }, .{ 0, 0 } }) |amount| {
        ic.hover_amount = amount[0];
        ic.selection_amount = amount[1];
        try expectFreshIconPixels(&app, 200, 240, 1, 0, 1, 0, 1000);
    }
    ic.selected = true;
    app.edit = .rename;
    try app.rename_editor.begin("Alpha icon", false);
    try expectFreshIconPixels(&app, 200, 240, 1, 0, 1, 0, 1000);
    app.rename_editor.key(c.XKB_KEY_End, "", false, false);
    app.rename_editor.key(0, " renamed", false, false);
    try expectFreshIconPixels(&app, 200, 240, 1, 0, 1, 0, 1000);
    ic.replaceItem(try copyItem(.{ .path = "", .name = "Beta icon", .icon = null }));
    try expectFreshIconPixels(&app, 200, 240, 1, 0, 1, 0, 1000);
    const blue = @as([4]u32, @splat(0xff2040e0));
    const red = @as([4]u32, @splat(0xffe04020));
    for ([_]?@import("../icon_cache.zig").Entry{ .{ .pixels = &blue, .size = 2 }, .{ .pixels = &red, .size = 2 }, null }) |icon| {
        ic.replaceItem(try copyItem(.{ .path = "", .name = "Beta icon", .icon = icon }));
        try expectFreshIconPixels(&app, 200, 240, 1, 0, 1, 0, 1000);
    }
    app.edit = .none;
    app.launching_until = 2000;
    try expectFreshIconPixels(&app, 200, 240, 1, 0, 1, 0, 1000);
    try expectFreshIconPixels(&app, 200, 240, 1, 0, 1, 0, 1200);
    try expectFreshIconPixels(&app, 200, 240, 1, 0, 1, 0, 1250);
    app.launching_until = 0;
    try expectFreshIconPixels(&app, 200, 240, 1, 0, 1, 0, 1200);
    const opaque_pattern = ic.raster.pattern;
    ic.born = 1150;
    try expectFreshIconPixels(&app, 200, 240, 1, 0, 1, 0, 1200);
    try std.testing.expectEqual(opaque_pattern, ic.raster.pattern);
    ic.born = 0;
    ic.removed = 1150;
    try expectFreshIconPixels(&app, 200, 240, 1, 0, 1, 0, 1200);
    try std.testing.expectEqual(opaque_pattern, ic.raster.pattern);
    ic.removed = null;
    app.dragging = true;
    app.pressed = 0;
    // The dragged icon is centered on the pointer: this puts it exactly on its cell.
    const cell = app.geometry.rect(.{});
    app.x = @floatFromInt(cell.x + @divTrunc(cell.w, 2));
    app.y = @floatFromInt(cell.y + 40);
    try expectFreshIconPixels(&app, 200, 240, 1, 0, 1, 0, 1200);
    try std.testing.expectEqual(opaque_pattern, ic.raster.pattern);
    app.dragging = false;
    app.pressed = null;
    for ([_]i32{ 2, 3, 1 }) |scale| try expectFreshIconPixels(&app, 200 * scale, 240 * scale, @floatFromInt(scale), 0, 1, 0, 1200);
    // Actual target dimensions can clip a group even with unchanged app geometry.
    try expectFreshIconPixels(&app, 110, 90, 1, 0, 1, 0, 1200);
    try expectFreshIconPixels(&app, 200, 240, 1, 0, 1, 0, 1200);
    try expectFreshIconPixels(&app, 200, 240, 1, -37, 1, 0, 1200);
    try expectFreshIconPixels(&app, 400, 480, 1, 0, 2, 0, 1200);
    try expectFreshIconPixels(&app, 200, 240, 1, 0, 1, -19, 1200);
    ic.cell.row = 1;
    try expectFreshIconPixels(&app, 200, 240, 1, 0, 1, 0, 1200);
}

fn expectFreshIconPixels(app: *App, w: i32, h: i32, scale: f64, translate: f64, device_scale: f64, device_offset: f64, now: i64) !void {
    const actual = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, w, h).?;
    defer c.cairo_surface_destroy(actual);
    const expected = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, w, h).?;
    defer c.cairo_surface_destroy(expected);
    for ([_]*c.cairo_surface_t{ actual, expected }) |surface| {
        c.cairo_surface_set_device_scale(surface, device_scale, device_scale);
        c.cairo_surface_set_device_offset(surface, device_offset, device_offset);
    }
    const actual_cr = c.cairo_create(actual).?;
    defer c.cairo_destroy(actual_cr);
    const expected_cr = c.cairo_create(expected).?;
    defer c.cairo_destroy(expected_cr);
    for ([_]*c.cairo_t{ actual_cr, expected_cr }) |cr| {
        c.cairo_scale(cr, scale, scale);
        c.cairo_translate(cr, translate, translate);
    }
    const full = Damage{};
    app.paintAt(actual_cr, &full, now, true);
    // Always rebuild the reference group, even if the same App has a cache.
    app.paintAt(expected_cr, &full, now, false);
    c.cairo_surface_flush(actual);
    c.cairo_surface_flush(expected);
    const len: usize = @intCast(w * h * 4);
    try std.testing.expectEqualSlices(u8, c.cairo_image_surface_get_data(expected)[0..len], c.cairo_image_surface_get_data(actual)[0..len]);
}

test "desktop selection uses the modifier at mouse down" {
    var icons = [_]Icon{
        .{ .item = .{ .path = "a", .name = "A", .icon = null }, .cell = .{}, .born = 0, .selected = true },
        .{ .item = .{ .path = "b", .name = "B", .icon = null }, .cell = .{ .col = 1 }, .born = 0 },
    };
    var app = App{ .worker = undefined, .icons = .fromOwnedSlice(&icons) };
    const r = app.geometry.rect(icons[1].cell);
    app.x = @floatFromInt(r.x + 20);
    app.y = @floatFromInt(r.y + 20);
    app.ctrl = true;
    app.pointerButton(272, true);
    app.ctrl = false;
    app.pointerButton(272, false);
    try std.testing.expect(icons[0].selected and icons[1].selected);
    app.last_icon = null;
    app.pointerButton(272, true);
    app.ctrl = true;
    app.pointerButton(272, false);
    try std.testing.expect(!icons[0].selected and icons[1].selected);
}

test "Ctrl+drag carries the whole selection; Ctrl+click still unselects" {
    var icons = [_]Icon{
        .{ .item = .{ .path = "a", .name = "A", .icon = null }, .cell = .{}, .born = 0, .selected = true },
        .{ .item = .{ .path = "b", .name = "B", .icon = null }, .cell = .{ .col = 1 }, .born = 0, .selected = true },
        .{ .item = .{ .path = "c", .name = "C", .icon = null }, .cell = .{ .col = 2 }, .born = 0, .selected = true },
    };
    var app = App{ .worker = undefined, .icons = .fromOwnedSlice(&icons) };
    const r = app.geometry.rect(icons[1].cell);
    app.x = @floatFromInt(r.x + 20);
    app.y = @floatFromInt(r.y + 20);
    app.ctrl = true;
    app.pointerButton(272, true);
    // The grabbed icon stays selected, so the drag is the group of three.
    app.dragging = true;
    for (0..3) |i| try std.testing.expect(app.dragMember(i));
    app.dragging = false;
    // No drag: the Ctrl+click takes it out of the selection at release.
    app.pointerButton(272, false);
    app.ctrl = false;
    try std.testing.expect(icons[0].selected and !icons[1].selected and icons[2].selected);
}

test "desktop group preview and Trash membership exclude built-ins and removed entries" {
    var icons = [_]Icon{
        .{ .item = .{ .path = "a", .name = "A", .icon = null }, .cell = .{}, .born = 0, .selected = true },
        .{ .item = .{ .path = "b", .name = "B", .icon = null }, .cell = .{ .col = 1 }, .born = 0, .selected = true },
        .{ .item = .{ .path = "c", .name = "C", .icon = null }, .cell = .{ .col = 2 }, .born = 0, .selected = true },
        .{ .item = .{ .path = "", .name = "Trash", .icon = null, .builtin = .trash }, .cell = .{ .col = 3 }, .born = 0, .selected = true },
        .{ .item = .{ .path = "d", .name = "D", .icon = null }, .cell = .{ .col = 4 }, .born = 0, .selected = true, .removed = 950 },
    };
    var app = App{ .worker = undefined, .geometry = .{ .w = 640, .h = 360 }, .icons = .fromOwnedSlice(&icons), .pressed = 0, .dragging = true, .x = 320, .y = 150 };
    defer for (&icons) |*ic| {
        ic.name_cache.deinit();
        ic.raster.deinit();
    };
    for (0..3) |i| try std.testing.expect(app.dragMember(i));
    try std.testing.expect(!app.dragMember(3));
    try std.testing.expect(!app.dragMember(4));
    try expectFreshIconPixels(&app, 640, 360, 1, 0, 1, 0, 1000);
    try expectFreshIconPixels(&app, 1280, 720, 2, 0, 1, 0, 1000);
    app.pressed = 3;
    try std.testing.expect(!app.dragMember(0));
    app.pressed = 4;
    try std.testing.expect(!app.dragMember(0));
    app.pressed = 0;
    icons[0].selected = false;
    try std.testing.expect(app.dragMember(0));
    try std.testing.expect(!app.dragMember(1));
}

test "new file preview uses the snapshot raster and disappears on cancel" {
    const size = 56;
    const pixels: [size * size]u32 = @splat(0xff2779c0);
    var app = App{
        .worker = undefined,
        .geometry = .{ .w = 320, .h = 240 },
        .edit = .file,
        .new_file_icon = .{ .pixels = &pixels, .size = size },
    };
    defer app.rename_editor.deinit();
    try app.rename_editor.begin("New file", true);
    const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, 320, 240).?;
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface).?;
    defer c.cairo_destroy(cr);
    app.paintAt(cr, &Damage{}, 1000, false);
    c.cairo_surface_flush(surface);
    const cell = app.geometry.rect(app.newFileCell());
    const x: usize = @intCast(cell.x + @divTrunc(cell.w - size, 2) + 28);
    const y: usize = @intCast(cell.y + 8 + 28);
    const stride: usize = @intCast(c.cairo_image_surface_get_stride(surface));
    const data = c.cairo_image_surface_get_data(surface);
    try std.testing.expectEqual(@as(u32, 0xff2779c0), std.mem.readInt(u32, data[y * stride + x * 4 ..][0..4], .little));
    app.edit = .none;
    app.paintAt(cr, &Damage{}, 1000, false);
    c.cairo_surface_flush(surface);
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, data[y * stride + x * 4 ..][0..4], .little));
}

test "sticky notes overlap in stacking order and cancel an edge drag without changing the saved position" {
    const notes = @import("notes.zig");
    const Card = @import("note_card.zig").Card;
    var app = App{ .worker = undefined, .icon_only = true };
    defer app.deinit();
    const back = @import("grid.zig").Rect{ .x = 63, .y = 52, .w = 260, .h = 165 };
    const front = @import("grid.zig").Rect{ .x = 111, .y = 100, .w = 310, .h = 201 };
    for ([_]@import("grid.zig").Rect{ back, front }, 1..) |rect, id| {
        try app.notes.items.append(a, .{
            .id = id,
            .card = Card.init(),
            .output = try a.dupe(u8, "offline"),
            .rect = rect,
            .preferred = rect,
        });
    }
    try std.testing.expectEqual(@as(?usize, 1), app.notes.hit(150, 135));
    app.motion(65, 54);
    app.button(272, true);
    app.motion(-200, -150);
    try std.testing.expectEqual(@as(u64, 1), app.notes.front().id);
    try std.testing.expect(!app.dragging and !app.rubber);
    try std.testing.expectEqual(@as(i32, 0), app.notes.front().rect.x);
    try std.testing.expectEqual(@as(i32, 0), app.notes.front().rect.y);
    try std.testing.expectEqual(back.w + back.x, app.notes.front().rect.w);
    try std.testing.expectEqual(back.h + back.y, app.notes.front().rect.h);
    app.key(c.XKB_KEY_Escape, "");
    app.button(272, false);
    try std.testing.expectEqual(back, app.notes.front().rect);
    try std.testing.expectEqualStrings("offline", app.notes.front().output);
    try std.testing.expectEqual(back, app.notes.front().preferred);
    const tiny = @import("grid.zig").Rect{ .x = -128, .y = 32, .w = 120, .h = 80 };
    try std.testing.expectEqual(tiny, notes.fitted(front, tiny));
}

test "sticky notes focus dot runs on the outer rail for title and body" {
    const note = @import("note_card.zig");
    const width = 200;
    const height = 120;
    const Sample = enum { spot, top, right, bottom, left, inside };
    const Capture = struct {
        fn paint(focus: ?note.Field, phase: ?f32) !std.EnumArray(Sample, u32) {
            var card = note.Card.init();
            defer card.deinit();
            const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, width, height).?;
            defer c.cairo_surface_destroy(surface);
            const cr = c.cairo_create(surface).?;
            defer c.cairo_destroy(cr);
            card.paint(cr, width, height, 1, focus, .none, .none, false, phase, null);
            c.cairo_surface_flush(surface);
            const stride: usize = @intCast(c.cairo_image_surface_get_stride(surface));
            const data = c.cairo_image_surface_get_data(surface);
            const points = [_][2]usize{ .{ @intFromFloat(@import("ui").theme.global.radius_lg), 1 }, .{ 100, 1 }, .{ 199, 80 }, .{ 100, 119 }, .{ 0, 80 }, .{ 100, 80 } };
            var result: std.EnumArray(Sample, u32) = undefined;
            for (points, &result.values) |point, *pixel| {
                pixel.* = std.mem.readInt(u32, data[point[1] * stride + point[0] * 4 ..][0..4], .little);
            }
            return result;
        }
    };
    const unfocused = try Capture.paint(null, 0);
    const title = try Capture.paint(.title, 0);
    const body = try Capture.paint(.body, 0);
    const half_lap = try Capture.paint(.body, 0.5);
    const disabled = try Capture.paint(.body, null);
    for ([_]Sample{ .top, .right, .bottom, .left }) |edge| {
        try std.testing.expectEqual(title.get(edge), body.get(edge));
        try std.testing.expectEqual(body.get(edge), half_lap.get(edge));
        try std.testing.expectEqual(unfocused.get(edge), disabled.get(edge));
        try std.testing.expect(body.get(edge) != disabled.get(edge));
    }
    try std.testing.expectEqual(title.get(.spot), body.get(.spot));
    try std.testing.expect(body.get(.spot) != half_lap.get(.spot));
    try std.testing.expectEqual(half_lap.get(.inside), disabled.get(.inside));
}

/// A note under the keyboard, saved, with `selected` selected in `field`.
fn noteWith(app: *App, field: @import("note_card.zig").Field, value: []const u8, selected: [2]usize) !*@import("notes.zig").Note {
    const rect = @import("grid.zig").Rect{ .x = 20, .y = 20, .w = 360, .h = 180 };
    try app.notes.items.append(a, .{ .id = 1, .card = @import("note_card.zig").Card.init(), .output = try a.dupe(u8, ""), .rect = rect, .preferred = rect });
    app.notes.focus = field;
    const note = app.notes.front();
    const edit = note.card.editor(field);
    try edit.set(a, value);
    edit.anchor = selected[0];
    edit.cursor = selected[1];
    app.notes.needs_snapshot = false;
    app.notes.save_at = null;
    return note;
}

fn noteText(note: *@import("notes.zig").Note, field: @import("note_card.zig").Field) []const u8 {
    const record = note.record();
    return if (field == .title) record.title else record.body;
}

test "composing over a note's selection changes and saves nothing until it is committed" {
    const Field = @import("note_card.zig").Field;
    for ([_]Field{ .title, .body }) |field| {
        var app = App{ .worker = undefined, .icon_only = true };
        defer app.deinit();
        const note = try noteWith(&app, field, "keep this text", .{ 5, 9 });
        const edit = note.card.editor(field);
        const revision = edit.text_revision;

        // Canceled: the selection is back, and nothing asks for a save.
        try std.testing.expect(app.setPreedit("zh", 2));
        try std.testing.expect(app.setPreedit("zhe", 3));
        try std.testing.expectEqualStrings("keep this text", noteText(note, field));
        try std.testing.expect(app.setPreedit("", 0));
        try std.testing.expectEqual([2]usize{ 5, 9 }, edit.selection());
        try std.testing.expectEqualStrings("keep this text", noteText(note, field));
        try std.testing.expectEqual(revision, edit.text_revision);
        try std.testing.expect(!app.notes.needs_snapshot and app.notes.save_at == null);

        // Committed: the text replaces the selection in one edit, and is saved.
        try std.testing.expect(app.setPreedit("zhe", 3));
        app.insertComposed("这");
        _ = app.setPreedit("", 0);
        try std.testing.expectEqualStrings("keep 这 text", noteText(note, field));
        try std.testing.expectEqual(revision + 1, edit.text_revision);
        try std.testing.expect(app.notes.needs_snapshot and app.notes.save_at != null);
        app.notes.needs_snapshot = false;
        app.notes.save_at = null;

        // Focus loss mid-composition keeps the selected text too.
        edit.anchor = 0;
        edit.cursor = 4;
        try std.testing.expect(app.setPreedit("bao", 3));
        @import("note_input.zig").blur(&app);
        _ = app.setPreedit("", 0);
        try std.testing.expectEqualStrings("keep 这 text", noteText(note, field));
        try std.testing.expect(!app.notes.needs_snapshot and app.notes.save_at == null);
        try std.testing.expect(!app.setPreedit("bao", 3));
    }
}

test "a press in a note's composition lands on the text shown and drags nothing" {
    const Field = @import("note_card.zig").Field;
    const Card = @import("note_card.zig").Card;
    const w = 360;
    const h = 180;
    for ([_]Field{ .title, .body }) |field| {
        var app = App{ .worker = undefined, .icon_only = true };
        defer app.deinit();
        const note = try noteWith(&app, field, "ab cd", .{ 2, 2 });
        const edit = note.card.editor(field);
        // The same spot in a card that really holds the composed text.
        var plain = Card.init();
        defer plain.deinit();
        try plain.editor(field).set(a, "abcompose cd");
        plain.editor(field).cursor = 10;
        const spot = plain.caretRect(field, w, h, note.scale, null);
        const x = spot.x + 20;
        const y = spot.y + 20 + spot.h / 2;

        try std.testing.expect(app.setPreedit("compose", 7));
        app.motion(x, y);
        app.button(272, true);
        try std.testing.expectEqual([2]usize{ 3, 3 }, edit.selection());
        try std.testing.expect(app.preedit.interrupted and app.preedit.len == 0);
        app.motion(21, y);
        try std.testing.expectEqual([2]usize{ 3, 3 }, edit.selection());
        app.button(272, false);
        try std.testing.expectEqualStrings("ab cd", noteText(note, field));

        // The next press drags as usual.
        _ = app.setPreedit("", 0);
        app.motion(x, y);
        app.button(272, true);
        app.motion(21, y);
        try std.testing.expect(edit.selection()[0] != edit.selection()[1]);
        app.button(272, false);
    }
}

test "composing over the selected name keeps it until it is committed" {
    const Preedit = @import("ui").input.Preedit;
    var editor = rename.Editor{};
    defer editor.deinit();
    try editor.begin("Report.txt", false);
    const icon = @import("grid.zig").Rect{ .x = 100, .y = 40, .w = 90, .h = 100 };
    const geometry = rename.Geometry.init(icon, .{ .w = 400, .h = 300 });
    const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, 400, 300).?;
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface).?;
    defer c.cairo_destroy(cr);
    var preedit: Preedit = .{};
    _ = preedit.set("baogao", 6);
    editor.draw(cr, geometry, false, &preedit);
    try std.testing.expectEqualStrings("Report", editor.field.kind.text_input.selectedText());

    // The dot now follows the composition, not the hidden "Report".
    const start = editor.caretRect(geometry, &preedit).x;
    const width = try text.measureWidthF("baogao.", .manrope, 13, 1);
    const y: f64 = @floatFromInt(geometry.field.y + 10);
    editor.press(geometry, start + width, y, 0, false, &preedit);
    try std.testing.expectEqual(@as(usize, 7), editor.field.kind.text_input.cursor_pos);
    try std.testing.expect(!editor.selecting);
    try std.testing.expectEqualStrings("Report.txt", editor.value());

    editor.field.kind.text_input.selection_anchor = 0;
    editor.field.kind.text_input.cursor_pos = 6;
    editor.key(0, "报告", false, false);
    try std.testing.expectEqualStrings("报告.txt", editor.value());
}

test "Open With search keeps its selection while composing and maps a press" {
    const picker = @import("../files/open_with.zig");
    const editor_field = @import("../files/editor_field.zig");
    var app = App{
        .worker = undefined,
        .edit = .open_with,
        .geometry = .{ .w = 360, .h = picker.minimumContentHeight(), .bottom = 0 },
        .applications = picker.State.fromApplications(.{ .arena = std.heap.ArenaAllocator.init(a) }),
    };
    defer app.closePicker();
    const edit = &app.applications.?.search_edit;
    app.key(0, "abcd");
    edit.anchor = 1;
    edit.cursor = 3;
    try std.testing.expect(app.setPreedit("xyz", 3));
    try std.testing.expectEqualStrings("abcd", edit.text.items);
    try std.testing.expect(app.setPreedit("", 0));
    try std.testing.expectEqual([2]usize{ 1, 3 }, edit.selection());

    try std.testing.expect(app.setPreedit("xyz", 3));
    const rect = app.applications.?.searchRect(app.geometry.w, app.geometry.h);
    const area = editor_field.textArea(rect, true, false);
    app.motion(area.x + area.w - 2, rect.y + rect.h / 2);
    app.button(272, true);
    try std.testing.expectEqual([2]usize{ 4, 4 }, edit.selection());
    app.motion(area.x + 1, rect.y + rect.h / 2);
    try std.testing.expectEqual([2]usize{ 4, 4 }, edit.selection());
    app.button(272, false);

    edit.anchor = 1;
    edit.cursor = 3;
    app.insertComposed("字");
    try std.testing.expectEqualStrings("a字d", edit.text.items);
}

test "sticky note cut deletes selected text only after clipboard publication succeeds" {
    const host = @import("host.zig");
    const Copy = struct {
        accepted: bool = false,
        calls: usize = 0,
        fn publish(context: ?*anyopaque, bytes: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
            return self.accepted and std.mem.eql(u8, bytes, "this");
        }
    };
    var copy: Copy = .{};
    var table = host.Host.none.vtable.*;
    table.copyText = Copy.publish;
    var app = App{ .worker = undefined, .icon_only = true, .host = .{ .ctx = &copy, .vtable = &table } };
    defer app.deinit();
    const note = try noteWith(&app, .body, "keep this text", .{ 5, 9 });
    const edit = note.card.editor(.body);
    const revision = edit.text_revision;
    app.ctrl = true;
    try std.testing.expect(@import("note_input.zig").key(&app, c.XKB_KEY_x, ""));
    try std.testing.expectEqualStrings("keep this text", noteText(note, .body));
    try std.testing.expectEqual(revision, edit.text_revision);
    try std.testing.expect(!app.notes.needs_snapshot);
    copy.accepted = true;
    try std.testing.expect(@import("note_input.zig").key(&app, c.XKB_KEY_x, ""));
    try std.testing.expectEqualStrings("keep  text", noteText(note, .body));
    try std.testing.expectEqual(@as(usize, 2), copy.calls);
    try std.testing.expect(app.notes.needs_snapshot);
    app.notes.needs_snapshot = false;
    app.notes.save_at = null;
}

test "native read IPC wallpaper stays when nothing decodes and is only replaced whole" {
    const t = std.testing;
    const Image = @import("wallpaper.zig").Image;
    const Status = @import("native_wallpaper.zig").Status;
    var app: App = .{ .worker = undefined };
    defer if (app.wallpaper) |image| std.heap.c_allocator.free(image.pixels);
    defer app.wallpaper_status.free(std.heap.c_allocator);
    var red: [4]u32 = @splat(0xffff0000);
    const picture: Image = .{ .pixels = &red, .w = 2, .h = 2, .mode = .fill };
    // Nothing yet, and nothing decodes: no picture, and it says so.
    app.takeWallpaper(null, .{ .request = 1, .configured = "x", .resolved = "/x", .failed = true });
    try t.expect(app.wallpaper == null and app.wallpaper_revision == 0 and app.wallpaper_status.failed and app.wallpaper_status.loaded == null);

    app.takeWallpaper(picture, .{ .request = 2, .configured = "red", .resolved = "/red", .loaded = "/red" });
    try t.expect(app.wallpaper_revision == 1 and !app.wallpaper_status.failed and !app.wallpaper_status.kept);
    for (3..5) |request| {
        app.takeWallpaper(null, .{ .request = request, .configured = "gone", .resolved = "/gone", .failed = true });
        try t.expectEqualSlices(u32, &red, app.wallpaper.?.pixels);
        try t.expect(app.wallpaper_revision == 1);
        const status: Status = app.wallpaper_status;
        try t.expect(status.failed and status.kept and status.request == request);
        try t.expectEqualStrings("/gone", status.resolved.?);
        try t.expectEqualStrings("/red", status.loaded.?);
    }
    // The desktop's local wallpaper has no status, and an empty setting clears it.
    app.takeWallpaper(null, null);
    try t.expect(app.wallpaper == null and app.wallpaper_revision == 2);
}
