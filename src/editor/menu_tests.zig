//! The Editor menu is described once (`app.menu_rows`): the rows shown, where
//! they are drawn and hit, the menu's height and the action each one runs
//! must agree, with and without the compositor's Always on Top row.

const std = @import("std");
const app_mod = @import("app.zig");
const App = app_mod.App;
const menu = @import("ui").context_menu;

const io = std.testing.io;

fn expectConsistent(app: *App, shown: usize) !void {
    try std.testing.expectEqual(shown, app.menuCount());
    const box = app.menuBox();
    var bottom = box.y + menu.padding;
    for (0..shown) |i| {
        const row = app.menuRow(i);
        // Rows follow each other, with the separator gap where a row asks for one.
        const gap: f64 = if (app_mod.menu_rows[i].separator) menu.separator_space else 0;
        try std.testing.expectEqual(bottom + gap, row.y);
        bottom = row.y + row.h;
        try std.testing.expectEqual(@as(?usize, i), app.menuHit(row.x + row.w / 2, row.y + row.h / 2));
        try std.testing.expectEqual(app_mod.menu_rows[i].action, @import("app_paint.zig").menuAction(i));
    }
    // The box ends one padding below the last row; nothing below it is hit.
    try std.testing.expectEqual(box.y + box.h, bottom + menu.padding);
    try std.testing.expectEqual(@as(?usize, null), app.menuHit(box.x + box.w / 2, bottom + 1));
}

test "menu rows, geometry, hits and actions come from one table" {
    var app = try App.init(io);
    defer app.deinit();
    app.w = 900;
    app.h = 900;
    app.menu_anchor = 400;
    try std.testing.expectEqual(app_mod.Action.open_recent, app_mod.menu_rows[app_mod.recent_row].action);

    // No report from the compositor: no Always on Top row.
    app.window_on_top = null;
    try expectConsistent(&app, app_mod.menu_rows.len - 1);
    // Reported, off or on: the row is there, last, after a separator.
    for ([_]bool{ false, true }) |on_top| {
        app.window_on_top = on_top;
        try expectConsistent(&app, app_mod.menu_rows.len);
        const last = app_mod.menu_rows[app_mod.menu_rows.len - 1];
        try std.testing.expectEqual(app_mod.Action.always_on_top, last.action);
        try std.testing.expect(last.separator);
    }
}
