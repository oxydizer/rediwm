const std = @import("std");
const picker = @import("open_with.zig");
const associations = @import("associations.zig");
const c = @import("c.zig").api;
const theme = @import("ui").theme;
const Rect = @import("ui").cairo.Rect;

fn expectLayout(g: picker.Geometry, h: i32) !void {
    try std.testing.expect(g.box.y >= 0 and g.box.y + g.box.h <= @as(f32, @floatFromInt(h)));
    try std.testing.expect(g.rows > 0);
    try std.testing.expect(g.search.y + g.search.h < g.list.y);
    try std.testing.expect(g.list.y + g.list.h <= g.divider);
    try std.testing.expect(g.divider + 1 <= g.more.y);
    try std.testing.expect(g.more.y + g.more.h <= g.remember.y);
    try std.testing.expect(g.remember.y + g.remember.h <= g.cancel.y);
    try std.testing.expect(g.remember.y + g.remember.h <= g.open.y);
    try std.testing.expect(g.cancel.x + g.cancel.w <= g.open.x);
    try std.testing.expect(g.cancel.y + g.cancel.h <= g.box.h);
    try std.testing.expect(g.open.y + g.open.h <= g.box.h);
    try std.testing.expectEqual(@as(f32, 28), g.search.h);
    try std.testing.expect(g.more.h >= 26 and g.remember.h >= 26);
    try std.testing.expect(g.cancel.h >= 32 and g.open.h >= 32);
}

fn hit(state: *const picker.State, w: i32, h: i32, x: f32, y: f32) usize {
    const box = state.geometry(w, h).box;
    return state.hit(w, h, box.x + x, box.y + y);
}

test "Open With geometry keeps normal and compact controls separate" {
    const original = theme.global.chrome_height;
    defer theme.global.chrome_height = original;
    theme.global.chrome_height = 46;
    const normal = picker.Geometry.init(960, 540, 20);
    try expectLayout(normal, 540);
    try std.testing.expectEqual(Rect{ .x = 240, .y = 20, .w = 480, .h = 500 }, normal.box);
    try std.testing.expectEqual(Rect{ .x = 16, .y = 138, .w = 448, .h = 204 }, normal.list);
    try std.testing.expectEqual(@as(f32, 360), normal.more.y);
    try std.testing.expectEqual(@as(f32, 442), normal.open.y);
    try expectLayout(picker.Geometry.init(360, 280, 20), 280);
    try std.testing.expectEqual(@as(i32, 240), picker.minimumContentHeight());
    try expectLayout(picker.Geometry.init(360, 240, 20), 240);

    theme.global.chrome_height = 84;
    const minimum = picker.minimumContentHeight();
    try std.testing.expectEqual(@as(i32, 265), minimum);
    const tight = picker.Geometry.init(360, minimum, 20);
    try expectLayout(tight, minimum);
    try std.testing.expectEqual(@as(usize, 1), tight.rows);
    try std.testing.expectEqual(tight.divider, tight.list.y + tight.list.h);
}

test "Open With desktop can reserve five list rows without changing Files sizing" {
    const original = theme.global.chrome_height;
    defer theme.global.chrome_height = original;
    theme.global.chrome_height = 46;

    const a = std.testing.allocator;
    var entries: [1]associations.Applications.Entry = @splat(.{
        .app = @ptrFromInt(1),
        .name = "Editor",
        .icons = &.{},
        .is_default = true,
    });
    var state: picker.State = .{ .apps = .{ .arena = std.heap.ArenaAllocator.init(a), .recommended = entries.len } };
    defer state.deinit();
    state.apps.entries = .fromOwnedSlice(&entries);
    defer state.apps.entries = .empty;

    const files_size = state.geometry(960, 540);
    try std.testing.expectEqual(@as(usize, 2), files_size.rows);

    state.min_visible_rows = 6;
    const desktop_size = state.geometry(960, 540);
    try std.testing.expectEqual(@as(usize, 5), desktop_size.rows);
    try std.testing.expect(desktop_size.box.h > files_size.box.h);
    try std.testing.expectEqual(@as(f32, 486), desktop_size.box.h);
    try expectLayout(desktop_size, 540);

    // Short outputs still clamp the dialog to the available height.
    const constrained = state.geometry(360, 280);
    try expectLayout(constrained, 280);
    try std.testing.expect(constrained.box.h <= 264);
}

test "Open With geometry shares compact hit targets with keyboard navigation" {
    const original = theme.global.chrome_height;
    defer theme.global.chrome_height = original;
    theme.global.chrome_height = 84;
    const w = 360;
    const h = picker.minimumContentHeight();
    const a = std.testing.allocator;
    var entries: [6]associations.Applications.Entry = @splat(.{
        .app = @ptrFromInt(1),
        .name = "Editor",
        .icons = &.{},
        .is_default = false,
    });
    var state: picker.State = .{ .apps = .{ .arena = std.heap.ArenaAllocator.init(a), .recommended = entries.len }, .focus = .search };
    defer state.deinit();
    state.apps.entries = .fromOwnedSlice(&entries);
    defer state.apps.entries = .empty;

    const g = state.geometry(w, h);
    try expectLayout(g, h);
    const search = state.searchRect(w, h);
    try std.testing.expect(search.contains(g.box.x + g.search.x, g.box.y + g.search.y));
    try std.testing.expect(!search.contains(g.box.x + g.search.x, g.box.y + g.search.y + g.search.h));
    try std.testing.expectEqual(@as(usize, 0), hit(&state, w, h, g.list.x, g.list.y - 1));
    try std.testing.expectEqual(@as(usize, 10), hit(&state, w, h, g.list.x, g.list.y));
    try std.testing.expectEqual(@as(usize, 10), hit(&state, w, h, g.list.x, g.divider - 1));
    try std.testing.expectEqual(@as(usize, 0), hit(&state, w, h, g.list.x, g.divider));
    for ([_]Rect{ g.more, g.remember, g.cancel, g.open }, [_]usize{ 4, 5, 2, 3 }) |target, id| {
        try std.testing.expectEqual(id, hit(&state, w, h, target.x, target.y));
        try std.testing.expectEqual(id, hit(&state, w, h, target.x + target.w - 1, target.y + target.h - 1));
        try std.testing.expectEqual(@as(usize, 0), hit(&state, w, h, target.x, target.y + target.h));
    }

    try std.testing.expectEqual(@as(?picker.Action, .none), state.searchKey(c.XKB_KEY_Down, false, w, h));
    try std.testing.expectEqual(.list, state.focus);
    _ = state.key(c.XKB_KEY_Page_Down, false, w, h);
    try std.testing.expectEqual(@as(usize, 1), state.selected);
    try std.testing.expectEqual(@as(usize, 11), hit(&state, w, h, g.list.x, g.list.y));
    _ = state.key(c.XKB_KEY_End, false, w, h);
    try std.testing.expectEqual(@as(usize, 5), state.selected);
    try std.testing.expectEqual(@as(usize, 15), hit(&state, w, h, g.list.x, g.list.y));
    try std.testing.expectEqual(picker.Action.open, state.key(c.XKB_KEY_Return, false, w, h));
    _ = state.key(c.XKB_KEY_Tab, false, w, h);
    try std.testing.expectEqual(.more, state.focus);

    const short = state.geometry(w, h - 1);
    try std.testing.expectEqual(@as(f32, 84), short.box.h);
    try std.testing.expectEqual(@as(f32, @floatFromInt(h - 1)) / 2, short.box.y + short.box.h / 2);
    try std.testing.expectEqual(@as(usize, 0), short.rows);
    try std.testing.expectEqual(@as(f32, 0), short.search.h);
    try std.testing.expectEqual(@as(f32, 0), short.list.h);
    try std.testing.expectEqual(@as(f32, 0), short.more.h);
    try std.testing.expectEqual(@as(f32, 0), short.remember.h);
    try std.testing.expectEqual(@as(f32, 0), short.open.h);
    try std.testing.expectEqual(@as(f32, 32), short.cancel.h);
    try std.testing.expectEqual(@as(usize, 2), hit(&state, w, h - 1, short.cancel.x, short.cancel.y));
    try std.testing.expectEqual(picker.Action.cancel, state.click(w, h - 1, short.box.x + short.cancel.x, short.box.y + short.cancel.y));
    try std.testing.expectEqual(@as(?picker.Action, .cancel), state.searchKey(c.XKB_KEY_Return, false, w, h - 1));
    try std.testing.expectEqual(@as(?picker.Action, .cancel), state.searchKey(c.XKB_KEY_Escape, false, w, h - 1));
    _ = state.key(c.XKB_KEY_Home, false, w, h - 1);
    try std.testing.expectEqual(@as(usize, 5), state.selected);

    const very_short = state.geometry(w, 32);
    try std.testing.expectEqual(@as(f32, 0), very_short.cancel.h);
    try std.testing.expectEqual(@as(usize, 0), hit(&state, w, 32, 0, 0));
}

test "Open With search Escape and wheel behavior stay host-neutral" {
    const a = std.testing.allocator;
    var entries: [12]associations.Applications.Entry = @splat(.{
        .app = @ptrFromInt(1),
        .name = "Browser",
        .id = "browser.desktop",
        .icons = &.{},
        .is_default = false,
    });
    var state: picker.State = .{ .apps = .{ .arena = std.heap.ArenaAllocator.init(a), .recommended = entries.len }, .focus = .search };
    defer state.deinit();
    state.apps.entries = .fromOwnedSlice(&entries);
    defer state.apps.entries = .empty;

    const w = 960;
    const h = 540;
    const allocator = state.apps.arena.child_allocator;
    const revision = state.search_edit.text_revision;
    try state.search_edit.insert(allocator, "Browser");
    state.queryChanged(revision);
    try std.testing.expectEqual(@as(usize, 0), state.selected);
    try std.testing.expectEqual(@as(usize, 0), state.offset);
    try std.testing.expectEqual(@as(?picker.Action, .none), state.searchKey(c.XKB_KEY_Escape, false, w, h));
    try std.testing.expectEqualStrings("", state.search_edit.text.items);
    try std.testing.expectEqual(@as(?picker.Action, .cancel), state.searchKey(c.XKB_KEY_Escape, false, w, h));

    state.wheel(1, w, h);
    try std.testing.expectEqual(@as(usize, 1), state.offset);
    state.wheel(-1, w, h);
    try std.testing.expectEqual(@as(usize, 0), state.offset);
}

test "Open With geometry preserves the short desktop shortcut picker" {
    const original = theme.global.chrome_height;
    defer theme.global.chrome_height = original;
    theme.global.chrome_height = 46;
    const entry: @import("../start_menu/applications.zig").AppEntry = .{ .id = "editor.desktop", .desktop_file_path = "/apps/editor.desktop", .name = "Editor", .exec = "true" };
    const catalog: [20]@TypeOf(entry) = @splat(entry);
    var state = picker.State.initShortcuts(std.testing.allocator, &catalog);
    defer state.deinit();
    const compact = state.geometry(360, 240);
    try std.testing.expectEqual(Rect{ .x = 12, .y = 8, .w = 336, .h = 224 }, compact.box);
    try std.testing.expectEqual(Rect{ .x = 16, .y = 80, .w = 304, .h = 68 }, compact.list);
    try std.testing.expectEqual(@as(usize, 2), compact.rows);
    try std.testing.expectEqual(@as(usize, 11), hit(&state, 360, 240, compact.list.x, compact.list.y + 34));
    const short = state.geometry(360, 130);
    try std.testing.expectEqual(@as(usize, 1), short.rows);
    try std.testing.expectEqual(picker.Action.open, state.key(c.XKB_KEY_Return, false, 360, 130));
}
