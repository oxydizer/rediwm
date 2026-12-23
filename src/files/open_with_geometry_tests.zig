const std = @import("std");
const picker = @import("open_with.zig");
const associations = @import("associations.zig");
const c = @import("c_gfx");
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

fn hit(state: *const picker.State, w: i32, h: i32, x: f32, y: f32) picker.Target {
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

test "Open With reserves five list rows in both hosts" {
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

    const size = state.geometry(960, 540);
    try std.testing.expectEqual(@as(usize, 5), size.rows);
    try std.testing.expectEqual(@as(f32, 486), size.box.h);
    try expectLayout(size, 540);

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
    try std.testing.expectEqual(picker.Target.none, hit(&state, w, h, g.list.x, g.list.y - 1));
    try std.testing.expectEqual(picker.Target{ .row = 0 }, hit(&state, w, h, g.list.x, g.list.y));
    try std.testing.expectEqual(picker.Target{ .row = 0 }, hit(&state, w, h, g.list.x, g.divider - 1));
    try std.testing.expectEqual(picker.Target.none, hit(&state, w, h, g.list.x, g.divider));
    for ([_]Rect{ g.more, g.remember, g.cancel, g.open }, [_]picker.Target{ .more, .remember, .cancel, .open }) |target, expected| {
        try std.testing.expectEqual(expected, hit(&state, w, h, target.x, target.y));
        try std.testing.expectEqual(expected, hit(&state, w, h, target.x + target.w - 1, target.y + target.h - 1));
        try std.testing.expectEqual(picker.Target.none, hit(&state, w, h, target.x, target.y + target.h));
    }

    try std.testing.expectEqual(@as(?picker.Action, .none), state.searchKey(c.XKB_KEY_Down, false, w, h));
    try std.testing.expectEqual(.list, state.focus);
    _ = state.key(c.XKB_KEY_Page_Down, false, w, h);
    try std.testing.expectEqual(@as(usize, 1), state.selected);
    try std.testing.expectEqual(picker.Target{ .row = 1 }, hit(&state, w, h, g.list.x, g.list.y));
    _ = state.key(c.XKB_KEY_End, false, w, h);
    try std.testing.expectEqual(@as(usize, 5), state.selected);
    try std.testing.expectEqual(picker.Target{ .row = 5 }, hit(&state, w, h, g.list.x, g.list.y));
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
    try std.testing.expectEqual(picker.Target.cancel, hit(&state, w, h - 1, short.cancel.x, short.cancel.y));
    try std.testing.expectEqual(picker.Action.cancel, state.click(w, h - 1, short.box.x + short.cancel.x, short.box.y + short.cancel.y));
    try std.testing.expectEqual(@as(?picker.Action, .cancel), state.searchKey(c.XKB_KEY_Return, false, w, h - 1));
    try std.testing.expectEqual(@as(?picker.Action, .cancel), state.searchKey(c.XKB_KEY_Escape, false, w, h - 1));
    _ = state.key(c.XKB_KEY_Home, false, w, h - 1);
    try std.testing.expectEqual(@as(usize, 5), state.selected);

    const very_short = state.geometry(w, 32);
    try std.testing.expectEqual(@as(f32, 0), very_short.cancel.h);
    try std.testing.expectEqual(picker.Target.none, hit(&state, w, 32, 0, 0));
}

test "Open With clicks act on the control under the pointer" {
    const a = std.testing.allocator;
    var entries: [3]associations.Applications.Entry = @splat(.{
        .app = @ptrFromInt(1),
        .name = "Editor",
        .icons = &.{},
        .is_default = false,
    });
    var state: picker.State = .{ .apps = .{ .arena = std.heap.ArenaAllocator.init(a), .recommended = entries.len }, .focus = .search };
    defer state.deinit();
    state.apps.entries = .fromOwnedSlice(&entries);
    defer state.apps.entries = .empty;

    const w = 960;
    const h = 540;
    const g = state.geometry(w, h);
    const click = struct {
        fn at(target: *picker.State, rect: Rect, down: f32) picker.Action {
            const box = target.geometry(w, h).box;
            return target.click(w, h, box.x + rect.x, box.y + rect.y + down);
        }
    }.at;

    try std.testing.expectEqual(picker.Action.none, click(&state, g.list, 34));
    try std.testing.expectEqual(@as(usize, 1), state.selected);
    try std.testing.expectEqual(.list, state.focus);
    try std.testing.expectEqual(picker.Action.none, click(&state, g.remember, 0));
    try std.testing.expect(state.remember);
    try std.testing.expectEqual(.remember, state.focus);
    try std.testing.expectEqual(picker.Action.open, click(&state, g.open, 0));
    try std.testing.expectEqual(picker.Action.cancel, click(&state, g.cancel, 0));
    try std.testing.expectEqual(picker.Action.cancel, click(&state, g.close, 0));
    try std.testing.expectEqual(picker.Action.none, click(&state, g.more, 0));
    try std.testing.expect(state.all);
    try std.testing.expectEqual(.list, state.focus);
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
    try std.testing.expectEqual(picker.Target{ .row = 1 }, hit(&state, 360, 240, compact.list.x, compact.list.y + 34));
    const short = state.geometry(360, 130);
    try std.testing.expectEqual(@as(usize, 1), short.rows);
    try std.testing.expectEqual(picker.Action.open, state.key(c.XKB_KEY_Return, false, 360, 130));
}

test "both Open With draw paths paint the same compact search field" {
    const original = theme.global;
    defer theme.global = original;
    theme.global.chrome_height = 46;
    theme.global.app_toolbar = .{ 0.1, 0.2, 0.3, 1 };
    theme.global.field_bg = .{ 1, 0, 1, 1 };
    theme.global.app_field_bg = .{ 0, 1, 0, 1 };
    theme.global.window_fg = .{ 1, 1, 1, 1 };
    theme.global.app_fg = .{ 1, 0, 0, 1 };
    theme.global.field_relief = .flat;
    const field_color: u32 = 0xffff00ff;

    const w = 360;
    const h = 240;
    const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, w, h) orelse return error.Cairo;
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface) orelse return error.Cairo;
    defer c.cairo_destroy(cr);
    const cfg: @import("../icon_theme.zig").Config = .{ .theme_name = "", .base_dirs = &.{} };
    var state = picker.State.fromApplications(.{
        .arena = std.heap.ArenaAllocator.init(std.testing.allocator),
        .paths = &.{"file.txt"},
    });
    defer state.deinit();

    const rect = state.searchRect(w, h);
    try std.testing.expectEqual(@as(f64, 28), rect.h);
    const x: usize = @intFromFloat(rect.x);
    const y: usize = @intFromFloat(rect.y);
    const right: usize = @intFromFloat(rect.x + rect.w);
    state.draw(cr, w, h, 0, 0, cfg, std.testing.io, "");
    const files_pixels = searchPixels(surface, w);
    try std.testing.expectEqual(field_color, files_pixels[y + 14][right - 4]);
    const files_field = hashField(files_pixels, x, right, y);

    // App-specific overrides must not alter the original Files field palette.
    theme.global.app_fg = .{ 0, 0, 1, 1 };
    theme.global.app_field_bg = .{ 0, 1, 1, 1 };
    state.draw(cr, w, h, 0, 0, cfg, std.testing.io, "");
    try std.testing.expectEqual(files_field, hashField(searchPixels(surface, w), x, right, y));

    state.draw(cr, w, h, 0, 0, cfg, std.testing.io, "compose");
    try std.testing.expect(files_field != hashField(searchPixels(surface, w), x, right, y));
    try std.testing.expectEqualStrings("", state.search_edit.text.items);

    try std.testing.expectEqual(rect, state.searchRect(w, h));
    state.drawWindow(cr, w, h, 0, 0, cfg, std.testing.io, "");
    try std.testing.expectEqual(files_field, hashField(searchPixels(surface, w), x, right, y));

    try state.search_edit.set(std.testing.allocator, "A very long search that will scroll horizontally when its caret is at the end of the field");
    state.drawWindow(cr, w, h, 0, 0, cfg, std.testing.io, "");
    try std.testing.expect(state.search_edit.scroll > 0);
    try std.testing.expectEqual(@as(?picker.Action, .none), state.searchKey(c.XKB_KEY_Return, false, w, h));

    c.cairo_save(cr);
    c.cairo_set_operator(cr, c.CAIRO_OPERATOR_CLEAR);
    c.cairo_paint(cr);
    c.cairo_restore(cr);
    var shortcuts = picker.State.initShortcuts(std.testing.allocator, &.{});
    defer shortcuts.deinit();
    try std.testing.expectEqual(@as(f64, 0), shortcuts.searchRect(w, h).h);
    shortcuts.drawWindow(cr, w, h, 0, 0, cfg, std.testing.io, "");
    const shortcut_pixels = searchPixels(surface, w);
    for (shortcut_pixels[0..h]) |row| try std.testing.expect(std.mem.indexOfScalar(u32, &row, field_color) == null);
}

fn searchPixels(surface: *c.cairo_surface_t, comptime width: usize) [*]const [width]u32 {
    c.cairo_surface_flush(surface);
    return @ptrCast(@alignCast(c.cairo_image_surface_get_data(surface)));
}

fn hashField(pixels: [*]const [360]u32, x: usize, right: usize, y: usize) u64 {
    var hash = std.hash.Wyhash.init(0);
    for (pixels[y + 2 .. y + 26]) |*row| hash.update(std.mem.sliceAsBytes(row[x + 2 .. right - 2]));
    return hash.final();
}
