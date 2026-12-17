//! Client inspection snapshot tests: every rect the snapshot publishes is
//! the region the production hit functions resolve. Two layouts prove the
//! agreement survives geometry changes — the whole point of issue #338.

const std = @import("std");
const app_tests = @import("app_tests.zig");
const App = @import("app.zig").App;
const header = @import("header.zig");
const app_model = @import("app_model.zig");
const app_audio_bar = @import("app_audio_bar.zig");
const snapshot_mod = @import("app_snapshot.zig");
const inspection = @import("ui").client_inspection;

/// A snapshot owns its strings through the arena it was built into; keep
/// both alive together, as the client's answer path does.
const Built = struct {
    arena: std.heap.ArenaAllocator,
    snapshot: inspection.Snapshot,

    fn deinit(self: *Built) void {
        self.arena.deinit();
    }
};

fn build(app: *App, entry_offset: u32, entry_count: u32) !Built {
    var arena = std.heap.ArenaAllocator.init(app.allocator);
    errdefer arena.deinit();
    const snapshot = snapshot_mod.build(app, arena.allocator(), entry_offset, entry_count) orelse return error.OutOfMemory;
    return .{ .arena = arena, .snapshot = snapshot };
}

fn center(area: inspection.Rect) struct { x: f64, y: f64 } {
    return .{ .x = area.x + area.w / 2, .y = area.y + area.h / 2 };
}

test "snapshot toolbar controls hit-test back" {
    var app = try app_tests.testApp();
    defer app.deinit();
    // Both layout bands and the trash context.
    for ([_]struct { w: i32, trash: bool }{
        .{ .w = 960, .trash = false },
        .{ .w = 1200, .trash = false },
        .{ .w = 560, .trash = false },
        .{ .w = 360, .trash = false },
        .{ .w = 960, .trash = true },
    }) |case| {
        app.w = case.w;
        app.h = 540;
        var built = try build(&app, 0, 0);
        defer built.deinit();
        const snap = built.snapshot;
        var seen: usize = 0;
        for (snap.toolbar) |control| {
            const at = center(control.rect);
            seen += 1;
            if (std.mem.eql(u8, control.id, "details_chevron")) {
                try std.testing.expect(header.chevronHit(app.w, app.trashContext(), at.x, at.y));
                continue;
            }
            if (std.mem.eql(u8, control.id, "search_chevron")) {
                try std.testing.expect(header.searchChevronHit(app.w, app.trashContext(), at.x, at.y));
                continue;
            }
            const action = std.meta.stringToEnum(header.Action, control.id) orelse return error.TestFailed;
            try std.testing.expectEqual(action, header.hit(app.w, app.trashContext(), at.x, at.y).?);
            // The split buttons' bodies end where their chevron targets
            // begin: the chevron zones open menus, not the body's action.
            if (std.mem.eql(u8, control.id, "search") or (header.split_details and std.mem.eql(u8, control.id, "list"))) {
                const area = header.rect(app.w, app.trashContext(), action);
                try std.testing.expectEqual(area.x + area.w - header.chevron_w, control.rect.x + control.rect.w);
                try std.testing.expect(!header.chevronHit(app.w, app.trashContext(), at.x, at.y));
                try std.testing.expect(!header.searchChevronHit(app.w, app.trashContext(), at.x, at.y));
            }
        }
        // The chevron sub-controls are always published beside the buttons.
        try std.testing.expect(seen >= 5);
        // The location field is the shared editing/hit rectangle.
        const field = header.field(app.w, app.trashContext());
        try std.testing.expectEqual(field.x, snap.location_field.x);
        try std.testing.expectEqual(field.w, snap.location_field.w);
    }
}

test "snapshot sidebar rows hit-test back in both coordinate spaces" {
    var app = try app_tests.testApp();
    defer app.deinit();
    app.w = 960;
    app.h = 540;
    var built = try build(&app, 0, 0);
    defer built.deinit();
    const snap = built.snapshot;

    var checked: usize = 0;
    for (snap.sidebar_rows) |row| {
        const at = center(row.rect);
        switch (row.kind) {
            .builtin, .pin, .device => {
                if (!row.visible) continue;
                const index = app.placeAt(at.x, at.y) orelse {
                    std.debug.print("row '{s}' center missed placeAt\n", .{row.id});
                    return error.TestFailed;
                };
                checked += 1;
                // Identity: the id is the place's own name or path.
                switch (app.rowKind(index)) {
                    .builtin => try std.testing.expectEqualStrings(App.places[index], row.id),
                    .pin => |j| try std.testing.expectEqualStrings(app.pins.items.items[j].path, row.id),
                    .device => |k| try std.testing.expectEqualStrings(app.device_list.items[k].id, row.id),
                }
            },
            .eject => {
                if (!row.visible) continue;
                const at_row = app.placeAt(at.x, at.y) orelse return error.TestFailed;
                const eject_index = app.ejectAt(at.x, at.y) orelse return error.TestFailed;
                try std.testing.expectEqual(at_row - app.deviceBase(), eject_index);
                checked += 1;
            },
            .section_header => {
                const section = app.sidebarHeaderAt(at.x, at.y) orelse return error.TestFailed;
                try std.testing.expect(row.kind == .section_header);
                const names = [_][]const u8{ "places", "disks", "git" };
                try std.testing.expectEqualStrings(names[@backingInt(section)], row.id);
                checked += 1;
            },
            else => {},
        }
    }
    // Home, Trash and the section headers are always among the described rows.
    try std.testing.expect(checked >= 4);
}

test "snapshot entries hit-test back in grid and list" {
    var app = try app_tests.testApp();
    defer app.deinit();
    for ([_]struct { w: i32, h: i32, list: bool }{
        .{ .w = 960, .h = 540, .list = false },
        .{ .w = 560, .h = 500, .list = true },
    }) |case| {
        app.w = case.w;
        app.h = case.h;
        app.list_view = case.list;
        app.items.clearRetainingCapacity();
        try app_tests.testItems(&app, 12);
        var built = try build(&app, 0, 0);
        defer built.deinit();
        const snap = built.snapshot;
        try std.testing.expect(snap.entries.len > 0);
        try std.testing.expectEqual(@as(u32, 12), snap.entries_total);
        // A fully visible entry's centre always resolves through the real hit
        // function; a partially visible one may hold its non-hit sliver at
        // the viewport's edge, which is exactly when a strict helper scrolls.
        var fully_visible: usize = 0;
        for (snap.entries) |entry| {
            const inside = entry.rect.y >= snap.viewport.y and entry.rect.y + entry.rect.h <= snap.viewport.y + snap.viewport.h;
            if (!inside) continue;
            fully_visible += 1;
            const at = center(entry.rect);
            const hit_index = app.itemAt(at.x, at.y) orelse {
                std.debug.print("entry '{s}' center missed itemAt ({d}, {d})\n", .{ entry.name, at.x, at.y });
                return error.TestFailed;
            };
            const item = app.items.items[hit_index];
            // Identity is name and path, never the position alone.
            try std.testing.expectEqualStrings(item.text(), entry.name);
            try std.testing.expectEqualStrings(item.path, entry.path);
        }
        try std.testing.expect(fully_visible > 0);
    }
}

test "a scrolled snapshot still hit-tests back and stays bounded" {
    var app = try app_tests.testApp();
    defer app.deinit();
    app.w = 960;
    app.h = 540;
    try app_tests.testItems(&app, 2000);
    app.scroll_y = 40 * app.rowHeight();

    var built = try build(&app, 0, 0);
    defer built.deinit();
    const snap = built.snapshot;
    // A large folder is a windowed view, never an unbounded enumeration.
    try std.testing.expect(snap.entries.len <= inspection.max_entries);
    try std.testing.expectEqual(@as(u32, 2000), snap.entries_total);
    try std.testing.expect(snap.entries.len > 0);
    // The window starts near the viewport, not at the top.
    try std.testing.expect(snap.entries_offset > 0);
    for (snap.entries) |entry| {
        const inside = entry.rect.y >= snap.viewport.y and entry.rect.y + entry.rect.h <= snap.viewport.y + snap.viewport.h;
        if (!inside) continue;
        const at = center(entry.rect);
        const hit_index = app.itemAt(at.x, at.y) orelse return error.TestFailed;
        try std.testing.expectEqualStrings(app.items.items[hit_index].text(), entry.name);
    }

    // An explicit range describes rows off screen as not visible.
    var ranged_built = try build(&app, 0, 8);
    defer ranged_built.deinit();
    const ranged = ranged_built.snapshot;
    try std.testing.expectEqual(@as(u32, 0), ranged.entries_offset);
    try std.testing.expectEqual(@as(usize, 8), ranged.entries.len);
    for (ranged.entries[0..4]) |entry| try std.testing.expect(!entry.visible);
}

test "snapshot player controls hit-test back" {
    var app = @import("app_audio_bar_tests.zig").geometryApp(true);
    app.w = 960;
    app.h = 640;
    var built = try build(&app, 0, 0);
    defer built.deinit();
    const snap = built.snapshot;
    try std.testing.expect(snap.player_section != null);
    var seen: usize = 0;
    for (snap.player_controls) |control| {
        const at = center(control.rect);
        const hit_index = app_audio_bar.hit(&app, at.x, at.y) orelse return error.TestFailed;
        const id: app_audio_bar.Id = @fromBackingInt(hit_index);
        try std.testing.expectEqualStrings(@tagName(id), control.id);
        // Enabled follows the player's own capability gates.
        try std.testing.expectEqual(app_audio_bar.enabled(&app, id), control.enabled);
        seen += 1;
    }
    try std.testing.expect(seen >= 6);
    // Collapsed keeps its own smaller control set.
    app.audio_bar.expanded = false;
    var collapsed_built = try build(&app, 0, 0);
    defer collapsed_built.deinit();
    const collapsed = collapsed_built.snapshot;
    try std.testing.expect(collapsed.player_controls.len >= 3);
    for (collapsed.player_controls) |control| {
        const at = center(control.rect);
        const hit_index = app_audio_bar.hit(&app, at.x, at.y) orelse return error.TestFailed;
        const id: app_audio_bar.Id = @fromBackingInt(hit_index);
        try std.testing.expectEqualStrings(@tagName(id), control.id);
    }
}

test "snapshot audio buttons hit-test back in grid and list" {
    var app = try app_tests.testApp();
    // The link handle is never touched (geometry only, `geometryApp`'s
    // pattern); drop it before deinit so `stopAudio` has nothing to stop.
    defer {
        app.audio_link = null;
        app.deinit();
    }
    const mem = app.items_arena.allocator();
    try app.items.append(app.allocator, .{
        .name = try mem.dupe(u8, "song.wav"),
        .path = try mem.dupe(u8, "/tmp/song.wav"),
        .is_dir = false,
        .is_symlink = false,
        .is_broken = false,
        .bytes = 0,
        .mtime = 0,
        .icon_name = "",
    });
    try app.items.append(app.allocator, .{
        .name = try mem.dupe(u8, "notes.txt"),
        .path = try mem.dupe(u8, "/tmp/notes.txt"),
        .is_dir = false,
        .is_symlink = false,
        .is_broken = false,
        .bytes = 0,
        .mtime = 0,
        .icon_name = "",
    });
    for ([_]struct { w: i32, h: i32, list: bool }{
        .{ .w = 960, .h = 540, .list = false },
        // List view keeps the button only while the name column is wide
        // enough (`buttonRect`'s own 120 px floor), so use a width that has
        // one; the narrow-window behaviour is the layout suite's subject.
        .{ .w = 960, .h = 500, .list = true },
    }) |case| {
        app.w = case.w;
        app.h = case.h;
        app.list_view = case.list;
        app.audio_link = .{ .handle = undefined };
        var built = try build(&app, 0, 0);
        defer built.deinit();
        const snap = built.snapshot;
        // Only the audio row carries a button.
        try std.testing.expectEqual(@as(usize, 1), snap.audio_buttons.len);
        const button = snap.audio_buttons[0];
        try std.testing.expectEqualStrings("song.wav", button.name);
        const at = center(button.rect);
        // The overlay's centre resolves through the row hit and the button
        // hit to the same entry, and the rect is the hit function's own.
        const hit_index = app.audioButtonHit(at.x, at.y) orelse return error.TestFailed;
        try std.testing.expectEqualStrings(app.items.items[hit_index].text(), button.name);
        const row_index = app.itemAt(at.x, at.y) orelse return error.TestFailed;
        try std.testing.expectEqual(hit_index, row_index);
        const rect = app.audioButtonRect(hit_index).?;
        try std.testing.expectEqual(rect.x, button.rect.x);
        try std.testing.expectEqual(rect.y, button.rect.y);
        try std.testing.expectEqual(rect.w, button.rect.w);
        try std.testing.expectEqual(rect.h, button.rect.h);
        // A point on the row but left of the overlay is the row's own click
        // target, never the button's.
        const outside_x = button.rect.x - 6;
        try std.testing.expect(app.itemAt(outside_x, at.y) != null);
        try std.testing.expect(app.audioButtonHit(outside_x, at.y) == null);
        app.audio_link = null;
    }
}

test "snapshot properties dialog controls hit-test back" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var app = try app_tests.testApp();
    defer app.deinit();
    app.w = 960;
    app.h = 540;
    app.openProperties("/proc/version", null);
    try std.testing.expect(app.dialog != null and app.dialog.?.kind == .properties);
    const state = &app.dialog.?.properties.?;
    var built = try build(&app, 0, 0);
    defer built.deinit();
    const snap = built.snapshot;
    try std.testing.expect(snap.dialog != null);
    try std.testing.expectEqualStrings("properties", snap.dialog.?.kind);
    // The published ids, in the dialog's own cell order (read, write, execute
    // across owner, group, others).
    const permission_cells = [_][]const u8{
        "owner_read",    "group_read",    "others_read",
        "owner_write",   "group_write",   "others_write",
        "owner_execute", "group_execute", "others_execute",
    };
    var seen_title = false;
    var seen_close = false;
    var seen_permissions: usize = 0;
    for (snap.dialog.?.buttons) |button| {
        const at = center(button.rect);
        if (std.mem.eql(u8, button.id, "title")) {
            // The drag band is the placement's, not the hit function's; its
            // bounds are the card's top strip without the close button.
            seen_title = true;
            const geo = state.geometry(app.w, app.h);
            try std.testing.expect(button.rect.y == geo.box.y);
            try std.testing.expect(button.rect.x + button.rect.w <= geo.box.x + geo.close.x);
            continue;
        }
        if (std.mem.eql(u8, button.id, "close")) {
            seen_close = true;
            try std.testing.expect(state.hit(app.w, app.h, at.x, at.y) == .close);
            continue;
        }
        if (std.mem.eql(u8, button.id, "open")) {
            try std.testing.expect(state.hit(app.w, app.h, at.x, at.y) == .open);
            continue;
        }
        var cell: ?usize = null;
        for (permission_cells, 0..) |id, index| {
            if (std.mem.eql(u8, id, button.id)) cell = index;
        }
        seen_permissions += 1;
        const target = state.hit(app.w, app.h, at.x, at.y);
        try std.testing.expect(target == .permission and target.permission == cell.?);
        try std.testing.expectEqual(state.permissionActionEnabled(), button.enabled);
    }
    try std.testing.expect(seen_title and seen_close);
    try std.testing.expect(seen_permissions == 9);
}

test "snapshot Open With controls agree with picker hit tests and enabled state" {
    var app = try app_tests.testApp();
    defer app.deinit();
    for ([_]struct { w: i32, h: i32 }{
        .{ .w = 960, .h = 540 },
        .{ .w = 360, .h = 280 },
    }) |size| {
        app.w = size.w;
        app.h = size.h;
        app.dialog = .{ .kind = .open_with, .title = "Open With", .applications = .{
            .apps = .{ .arena = std.heap.ArenaAllocator.init(app.allocator) },
        } };
        var built = try build(&app, 0, 0);
        defer built.deinit();
        const snapshot = built.snapshot;
        try std.testing.expect(snapshot.dialog != null);
        try std.testing.expectEqualStrings("open_with", snapshot.dialog.?.kind);
        const state = &app.dialog.?.applications.?;
        var found_cancel = false;
        var found_open = false;
        var found_remember = false;
        var found_more = false;
        for (snapshot.dialog.?.buttons) |button| {
            if (std.mem.eql(u8, button.id, "title")) continue;
            const at = center(button.rect);
            const hit = state.hit(app.w, app.h, at.x, at.y);
            if (std.mem.eql(u8, button.id, "close")) {
                try std.testing.expect(hit == .close);
            } else if (std.mem.eql(u8, button.id, "cancel")) {
                found_cancel = true;
                try std.testing.expect(hit == .cancel);
            } else if (std.mem.eql(u8, button.id, "open")) {
                found_open = true;
                try std.testing.expect(hit == .open);
                try std.testing.expectEqual(state.hasSelection(), button.enabled);
            } else if (std.mem.eql(u8, button.id, "more")) {
                found_more = true;
                try std.testing.expect(hit == .more);
            } else if (std.mem.eql(u8, button.id, "remember")) {
                found_remember = true;
                try std.testing.expect(hit == .remember);
                try std.testing.expectEqual(state.canRemember(), button.enabled);
            } else return error.TestFailed;
        }
        try std.testing.expect(found_cancel and found_open and found_remember and found_more);
    }
}

test "snapshot menu rows hit-test back with action identity" {
    var app = try app_tests.testApp();
    defer app.deinit();
    app.w = 960;
    app.h = 540;
    app.openMenu(.app, 200, 8);
    var built = try build(&app, 0, 0);
    defer built.deinit();
    const snap = built.snapshot;
    try std.testing.expect(snap.menu != null);
    try std.testing.expectEqualStrings("app", snap.menu.?.kind);
    try std.testing.expect(snap.menu.?.rows.len >= 8);
    for (snap.menu.?.rows) |row| {
        const at = center(row.rect);
        const hit_row = app.menuHit(at.x, at.y) orelse return error.TestFailed;
        const id = @import("app_menu.zig").menuActionId(&app, hit_row) orelse return error.TestFailed;
        try std.testing.expectEqualStrings(id, row.id);
    }
    // The ids are actions, never translated labels.
    try std.testing.expectEqualStrings("new_tab", snap.menu.?.rows[0].id);
    try std.testing.expectEqualStrings("select_all", snap.menu.?.rows[2].id);

    app.dismissMenu();
    var closed_built = try build(&app, 0, 0);
    defer closed_built.deinit();
    try std.testing.expect(closed_built.snapshot.menu == null);
}

test "snapshot dialog footer buttons hit-test back" {
    var app = try app_tests.testApp();
    defer app.deinit();
    app.w = 960;
    app.h = 540;
    try app_tests.testItems(&app, 1);
    app.focused_index = 0;
    app.openRenameDialog();
    try std.testing.expect(app.dialog != null);
    var built = try build(&app, 0, 0);
    defer built.deinit();
    const snap = built.snapshot;
    try std.testing.expect(snap.dialog != null);
    const footer = @import("app_dialog_buttons.zig").Footer.init(&app);
    for (snap.dialog.?.buttons) |button| {
        const at = center(button.rect);
        const action = footer.hit(at.x, at.y) orelse return error.TestFailed;
        try std.testing.expectEqualStrings(@tagName(action), button.id);
    }
}
