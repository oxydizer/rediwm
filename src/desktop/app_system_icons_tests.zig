const std = @import("std");
const App = @import("app.zig").App;
const grid = @import("grid.zig");
const config = @import("config.zig");
const watcher = @import("watcher.zig");
const c = @import("c_gfx");

const home: watcher.Item = .{ .builtin = .home, .path = "/home/user", .name = "Home", .icon = null, .folder = true };
const trash: watcher.Item = .{ .builtin = .trash, .path = "/data/Trash/files", .name = "Trash", .icon = null, .folder = true };

fn pointAt(app: *App, kind: watcher.Builtin) void {
    for (app.icons.items) |icon| {
        if (icon.item.builtin != kind) continue;
        const box = app.geometry.rect(icon.cell);
        app.x = @floatFromInt(box.x + @divTrunc(box.w, 2));
        app.y = @floatFromInt(box.y + @divTrunc(box.h, 2));
        return;
    }
    unreachable;
}

test "live visibility clears affected selection, drag, and menu references" {
    var app: App = .{ .worker = undefined };
    defer app.deinit();
    _ = app.syncIcons(&.{ home, trash }, 0);
    try std.testing.expectEqual(@as(usize, 2), app.icons.items.len);
    pointAt(&app, .home);
    app.pointerButton(272, true);
    try std.testing.expect(app.icons.items[0].selected and app.pressed == 0);
    app.dragging = true;
    app.hover = 0;
    try std.testing.expect(app.setIconVisibility(false, true));
    try std.testing.expect(app.hit(app.x, app.y) == null);
    try std.testing.expect(app.pressed == null and app.hover == null and app.last_icon == null and !app.dragging);
    app.pointerButton(272, false);
    try std.testing.expect(!app.icons.items[0].selected);
    try std.testing.expectEqual(.trash, app.icons.items[0].item.builtin);

    pointAt(&app, .trash);
    app.pointerButton(273, true);
    try std.testing.expect(app.menu and app.menu_icon == 0);
    try std.testing.expect(app.setIconVisibility(true, true));
    try std.testing.expect(app.menu and app.menu_icon == 1);
    try std.testing.expectEqual(.trash, app.menuBuiltin());
    try std.testing.expect(app.setIconVisibility(true, false));
    try std.testing.expect(!app.menu and app.menu_icon == null);
    try std.testing.expect(app.hit(app.x, app.y) == null);
    try std.testing.expectEqual(@as(usize, 1), app.icons.items.len);
    try std.testing.expectEqual(.home, app.icons.items[0].item.builtin);

    try std.testing.expect(app.setIconVisibility(true, true));
    try std.testing.expect(!app.icons.items[1].selected);
    app.edit = .trash;
    app.deletion.empty_trash = true;
    try std.testing.expect(app.setIconVisibility(true, false));
    try std.testing.expectEqual(.none, app.edit);
}

test "hidden positions survive saving, restart, and occupied-cell recovery" {
    const a = std.heap.c_allocator;
    var app: App = .{ .worker = undefined };
    defer app.deinit();
    _ = app.syncIcons(&.{ home, trash }, 0);
    const chosen: grid.Cell = .{ .col = 2, .row = 2 };
    app.icons.items[0].cell = chosen;
    app.rememberSystemPosition(0);
    try std.testing.expect(app.setIconVisibility(false, true));

    const file: watcher.Item = .{ .path = home.path, .name = "Directory", .icon = null, .folder = true, .cell = chosen };
    // A real entry with the same backing path occupies the hidden icon's cell.
    _ = app.syncIcons(&.{ home, trash, file }, 1);
    const hidden_layout = try app.encodePositions();
    defer a.free(hidden_layout);
    try std.testing.expectEqual(chosen, config.lookupBuiltin(a, hidden_layout, .home, home.path).?);
    try std.testing.expect(app.setIconVisibility(true, true));
    try std.testing.expectEqual(app.defaultCell(.home), app.icons.items[0].cell);
    try std.testing.expectEqual(chosen, app.icons.items[2].cell);
    const collision_layout = try app.encodePositions();
    defer a.free(collision_layout);
    try std.testing.expectEqual(chosen, config.lookupBuiltin(a, collision_layout, .home, home.path).?);
    try std.testing.expectEqual(chosen, config.lookup(a, collision_layout, .{ .file = home.path }).?);

    var restarted: App = .{ .worker = undefined, .show_home = false };
    defer restarted.deinit();
    var restored_home = home;
    restored_home.cell = config.lookupBuiltin(a, collision_layout, .home, home.path);
    _ = restarted.syncIcons(&.{ restored_home, trash }, 2);
    try std.testing.expectEqual(@as(usize, 1), restarted.icons.items.len);
    try std.testing.expect(restarted.setIconVisibility(true, true));
    try std.testing.expectEqual(chosen, restarted.icons.items[0].cell);
}

test "visibility changes end a held rubber band and erase its pixels" {
    var app: App = .{ .worker = undefined, .geometry = .{ .w = 640, .h = 360 } };
    defer app.deinit();
    const first: watcher.Item = .{ .path = "/desktop/first", .name = "First", .icon = null, .cell = .{ .col = 3 } };
    const second: watcher.Item = .{ .path = "/desktop/second", .name = "Second", .icon = null, .cell = .{ .col = 1 } };
    _ = app.syncIcons(&.{ home, trash, first, second }, 0);
    const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, 640, 360).?;
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface).?;
    defer c.cairo_destroy(cr);
    const stride: usize = @intCast(c.cairo_image_surface_get_stride(surface));
    const sample = 30 * stride + 140 * 4;
    const clear = [_]u8{ 0, 0, 0, 0 };

    app.pointerMotion(120, 8);
    app.ctrl = true;
    app.pointerButton(272, true);
    app.pointerMotion(300, 100);
    try std.testing.expect(app.rubber and app.down_ctrl and app.icons.items[2].selected and !app.icons.items[3].selected);
    app.prepareDamage();
    app.paintAt(cr, &app.damage, 1000, false);
    app.presented();
    c.cairo_surface_flush(surface);
    try std.testing.expect(!std.mem.eql(u8, &clear, c.cairo_image_surface_get_data(surface)[sample..][0..4]));

    try std.testing.expect(app.setIconVisibility(false, true));
    app.prepareDamage();
    app.paintAt(cr, &app.damage, 1000, false);
    app.presented();
    c.cairo_surface_flush(surface);
    try std.testing.expectEqualSlices(u8, &clear, c.cairo_image_surface_get_data(surface)[sample..][0..4]);
    try std.testing.expect(!app.rubber and !app.down_ctrl and app.presented_selection == null);

    app.pointerMotion(590, 100);
    app.pointerButton(272, false);
    try std.testing.expect(app.icons.items[1].selected and !app.icons.items[2].selected);

    app.ctrl = false;
    app.pointerMotion(120, 8);
    app.pointerButton(272, true);
    app.pointerMotion(590, 100);
    app.pointerButton(272, false);
    try std.testing.expect(!app.rubber and app.icons.items[1].selected and app.icons.items[2].selected);
}

test "late snapshots respect the latest visibility and keep hidden artwork current" {
    var app: App = .{ .worker = undefined };
    defer app.deinit();
    try std.testing.expect(app.setIconVisibility(false, true));
    try std.testing.expect(app.setIconVisibility(true, false));
    try std.testing.expect(app.setIconVisibility(false, false));
    _ = app.syncIcons(&.{ home, trash }, 0);
    try std.testing.expectEqual(@as(usize, 0), app.icons.items.len);

    var themed_home = home;
    themed_home.icon = .{ .size = 1, .pixels = &.{0xff00ff00} };
    var full_trash = trash;
    full_trash.icon = .{ .size = 1, .pixels = &.{0xff112233} };
    _ = app.syncIcons(&.{ themed_home, full_trash }, 1);
    try std.testing.expectEqual(@as(usize, 0), app.icons.items.len);
    try std.testing.expect(app.setIconVisibility(true, false));
    try std.testing.expectEqual(@as(u32, 0xff00ff00), app.icons.items[0].item.icon.?.pixels[0]);
    try std.testing.expect(app.setIconVisibility(false, true));
    try std.testing.expectEqual(@as(usize, 1), app.icons.items.len);
    try std.testing.expectEqual(.trash, app.icons.items[0].item.builtin);
    try std.testing.expectEqual(@as(u32, 0xff112233), app.icons.items[0].item.icon.?.pixels[0]);
}
