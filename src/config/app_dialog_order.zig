//! The dialog button order for other toolkits' apps
//! (docs/plans/dialog-button-order.md, "Other toolkits").
//!
//! * Qt: qt5ct/qt6ct read `[Interface] buttonbox_layout`, a
//!   QDialogButtonBox::ButtonLayout, and reload on a change in their config
//!   directory. Written only while RediWM themes Qt apps (`qtEnabled`): then
//!   their platform theme is qt5ct/qt6ct and RediWM already owns these files.
//! * GTK 3: `gtk-alternative-button-order` in `gtk-3.0/settings.ini` swaps
//!   dialogs that still call the deprecated
//!   `gtk_dialog_set_alternative_button_order` (GTK's message dialogs do), at
//!   the app's next start. Written only for `leading`, recorded in
//!   `rediwm/app-colors.conf`, and removed only if RediWM wrote it.
//! * GTK 4 and libadwaita have no setting: their order is `trailing`.
const std = @import("std");
const ini = @import("key_file");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const app = @import("app_theme.zig");
const Order = @import("ui").widgets.dialog_footer.Order;

/// QDialogButtonBox::GnomeLayout (3) puts the accepting action last, as
/// `trailing` does; KdeLayout (2) puts it first, as `leading` does.
pub fn qtLayout(order: Order) []const u8 {
    return switch (order) {
        .trailing => "3",
        .leading => "2",
    };
}

const gtk_key = "gtk-alternative-button-order";
const state_section = "Dialogs";
const state_key = "gtk_alternative_button_order";

/// Writes the order for Qt and GTK 3 apps; touches no file whose content
/// would not change.
pub fn apply(a: Allocator, io: Io, home: []const u8, order: Order) !void {
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    var transaction = app.Transaction{ .a = alloc, .io = io };
    if (try app.qtEnabled(alloc, io, home)) for ([_][]const u8{ "qt5ct", "qt6ct" }) |tool| {
        const path = try std.fmt.allocPrint(alloc, "{s}/{s}/{s}.conf", .{ home, tool, tool });
        const content = try app.readOptional(alloc, io, path) orelse continue;
        const patched = try ini.set(alloc, content, "Interface", "buttonbox_layout", .{ .raw = qtLayout(order) });
        if (!std.mem.eql(u8, content, patched)) try transaction.add(path, patched, true);
    };
    const state_path = try std.fs.path.join(alloc, &.{ home, "rediwm/app-colors.conf" });
    const state = try app.readOptional(alloc, io, state_path) orelse "";
    const ours = std.mem.eql(u8, ini.get(state, state_section, state_key) orelse "false", "true");
    const settings_path = try std.fs.path.join(alloc, &.{ home, "gtk-3.0/settings.ini" });
    const settings = try app.readOptional(alloc, io, settings_path);
    switch (order) {
        .leading => {
            const content = settings orelse "";
            const patched = try ini.set(alloc, content, "Settings", gtk_key, .{ .raw = "true" });
            if (!std.mem.eql(u8, content, patched)) try transaction.add(settings_path, patched, true);
            if (!ours) try transaction.add(state_path, try ini.set(alloc, state, state_section, state_key, .{ .raw = "true" }), false);
        },
        .trailing => if (ours) {
            if (settings) |content| {
                const removed = try ini.set(alloc, content, "Settings", gtk_key, null);
                if (!std.mem.eql(u8, content, removed)) try transaction.add(settings_path, removed, true);
            }
            try transaction.add(state_path, try ini.set(alloc, state, state_section, state_key, .{ .raw = "false" }), false);
        },
    }
    if (transaction.changes.items.len == 0) return;
    try transaction.commit();
}

test "Qt layouts put the accepting action where the order says" {
    try std.testing.expectEqualStrings("3", qtLayout(.trailing));
    try std.testing.expectEqualStrings("2", qtLayout(.leading));
}

test "removing a key keeps other keys, sections and the final newline" {
    const a = std.testing.allocator;
    const content = "[Settings]\ngtk-theme-name=Adwaita\ngtk-alternative-button-order=true\n[Other]\ngtk-alternative-button-order=keep\n";
    const removed = try ini.set(a, content, "Settings", gtk_key, null);
    defer a.free(removed);
    try std.testing.expectEqualStrings("[Settings]\ngtk-theme-name=Adwaita\n[Other]\ngtk-alternative-button-order=keep\n", removed);
}

test "the order reaches qt5ct, qt6ct and GTK 3, and switching back removes only RediWM's key" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(home);
    try tmp.dir.createDirPath(io, "qt5ct");
    try tmp.dir.createDirPath(io, "qt6ct");
    try tmp.dir.createDirPath(io, "rediwm");
    try tmp.dir.createDirPath(io, "gtk-3.0");
    try tmp.dir.writeFile(io, .{ .sub_path = "qt5ct/qt5ct.conf", .data = "[Appearance]\nstyle=Fusion\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "qt6ct/qt6ct.conf", .data = "[Interface]\nbuttonbox_layout=0\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "gtk-3.0/settings.ini", .data = "[Settings]\ngtk-theme-name=Adwaita\n" });

    // Qt files are left alone until RediWM themes Qt apps.
    try apply(a, io, home, .leading);
    const untouched = try tmp.dir.readFileAlloc(io, "qt6ct/qt6ct.conf", a, .limited(4096));
    defer a.free(untouched);
    try std.testing.expectEqualStrings("[Interface]\nbuttonbox_layout=0\n", untouched);

    try tmp.dir.writeFile(io, .{ .sub_path = "rediwm/app-colors.conf", .data = "[Applications]\nqt=true\n" });
    try apply(a, io, home, .leading);
    for ([_][]const u8{ "qt5ct/qt5ct.conf", "qt6ct/qt6ct.conf" }) |path| {
        const bytes = try tmp.dir.readFileAlloc(io, path, a, .limited(4096));
        defer a.free(bytes);
        try std.testing.expectEqualStrings("2", ini.get(bytes, "Interface", "buttonbox_layout").?);
    }
    const gtk = try tmp.dir.readFileAlloc(io, "gtk-3.0/settings.ini", a, .limited(4096));
    defer a.free(gtk);
    try std.testing.expectEqualStrings("true", ini.get(gtk, "Settings", gtk_key).?);
    try std.testing.expectEqualStrings("Adwaita", ini.get(gtk, "Settings", "gtk-theme-name").?);

    try apply(a, io, home, .trailing);
    const qt = try tmp.dir.readFileAlloc(io, "qt5ct/qt5ct.conf", a, .limited(4096));
    defer a.free(qt);
    try std.testing.expectEqualStrings("3", ini.get(qt, "Interface", "buttonbox_layout").?);
    try std.testing.expectEqualStrings("Fusion", ini.get(qt, "Appearance", "style").?);
    const restored = try tmp.dir.readFileAlloc(io, "gtk-3.0/settings.ini", a, .limited(4096));
    defer a.free(restored);
    try std.testing.expect(ini.get(restored, "Settings", gtk_key) == null);

    // A user's own GTK 3 setting is not RediWM's to remove.
    try tmp.dir.writeFile(io, .{ .sub_path = "gtk-3.0/settings.ini", .data = "[Settings]\ngtk-alternative-button-order=true\n" });
    try apply(a, io, home, .trailing);
    const kept = try tmp.dir.readFileAlloc(io, "gtk-3.0/settings.ini", a, .limited(4096));
    defer a.free(kept);
    try std.testing.expectEqualStrings("true", ini.get(kept, "Settings", gtk_key).?);
}
