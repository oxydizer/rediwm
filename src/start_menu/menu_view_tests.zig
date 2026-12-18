//! The start menu's views laid out and painted off screen with a few themes.
//! `REDIWM_START_MENU_PREVIEW=<dir>` writes the pictures.
const std = @import("std");
const ui = @import("ui");
const layout = ui.layout;
const Widget = layout.Widget;
const view = @import("menu_view.zig");

fn noop(_: ?*anyopaque, _: usize) void {}
fn noQuery(_: ?*anyopaque, _: usize, _: []const u8) void {}

const callbacks: view.Callbacks = .{
    .owner = null,
    .open_tile = noop,
    .launch_tile = noop,
    .open_row = noop,
    .toggle_pin = noop,
    .forget = noop,
    .show_home = noop,
    .show_all = noop,
    .settings = noop,
    .power = noop,
    .query_changed = noQuery,
};

const pinned = [_]view.Item{
    .{ .index = 0, .name = "Firefox", .pinned = true, .window_count_label = "1", .fallback_icon = .browser },
    .{ .index = 1, .name = "Files", .pinned = true, .window_count_label = "2", .fallback_icon = .folder },
    .{ .index = 2, .name = "RediTerm", .pinned = true, .fallback_icon = .terminal },
    .{ .index = 3, .name = "Text Editor", .pinned = true, .fallback_icon = .edit },
    .{ .index = 4, .name = "Visual Studio Code", .pinned = true, .window_count_label = "1", .fallback_icon = .edit },
    .{ .index = 5, .name = "Signal", .pinned = true, .fallback_icon = .notification },
};
const recent = [_]view.Item{
    .{ .index = 6, .name = "Calculator", .fallback_icon = .divide },
    .{ .index = 7, .name = "System Monitor", .window_count_label = "1", .fallback_icon = .cpu },
    .{ .index = 8, .name = "Image Viewer", .fallback_icon = .crop },
    .{ .index = 9, .name = "Thunderbird Mail", .fallback_icon = .globe },
    .{ .index = 10, .name = "Steam", .window_count_label = "3", .fallback_icon = .generic },
};
const rows = [_]view.Item{
    .{ .index = 0, .name = "Calculator", .detail = "· Utility", .fallback_icon = .divide },
    .{ .index = 1, .name = "Files", .detail = "· System", .pinned = true, .window_count_label = "2", .fallback_icon = .folder },
    .{ .index = 2, .name = "Firefox", .detail = "· Network", .pinned = true, .window_count_label = "1", .fallback_icon = .browser },
    .{ .index = 3, .name = "GIMP", .detail = "· Graphics", .fallback_icon = .crop },
    .{ .index = 4, .name = "Image Viewer", .detail = "· Graphics", .fallback_icon = .crop },
    .{ .index = 5, .name = "RediTerm", .detail = "· System", .fallback_icon = .terminal },
    .{ .index = 6, .name = "Signal", .detail = "· Network", .fallback_icon = .notification },
    .{ .index = 7, .name = "Steam", .detail = "· Game", .window_count_label = "3", .fallback_icon = .generic },
    .{ .index = 8, .name = "System Monitor", .detail = "· System", .fallback_icon = .cpu },
};

const width: f32 = 432;
const height: f32 = 520;

fn render(name: []const u8, s: view.Spec, theme_id: []const u8, hover: ?usize) !void {
    return renderAt(name, s, theme_id, hover, width, height);
}

fn renderAt(name: []const u8, s: view.Spec, theme_id: []const u8, hover: ?usize, w_logical: f32, h_logical: f32) !void {
    const width_ = w_logical;
    const height_ = h_logical;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t = ui.theme.shellPalette();
    for (ui.theme_presets.every) |preset| if (std.mem.eql(u8, preset.id, theme_id)) {
        t = try ui.theme.parse(a, preset.bytes);
    };
    const saved = ui.theme.global;
    defer ui.theme.global = saved;
    ui.theme.global = t;
    t = ui.theme.shellPalette();
    t.field_bg = t.start_menu_search_bg;

    var root = try view.build(a, s, t);
    root.width = .{ .fixed = width_ };
    root.height = .{ .fixed = height_ };
    root.linkParents();
    const scale: f32 = 1.5;
    ui.measure.measureAtScale(&root, width_, height_, scale);
    ui.arrange.arrange(&root, 0, 0, width_, height_);
    if (hover) |index| reveal(&root, index);

    // Every view keeps the search box, the list and the footer's controls.
    for ([_][]const u8{ "search_input", "results", "view_home", "view_all", "settings", "power" }) |wanted| {
        try std.testing.expect(find(&root, wanted) != null);
    }

    const w: i32 = @intFromFloat(width_ * scale);
    const h: i32 = @intFromFloat(height_ * scale);
    const pixels = try a.alloc(u32, @intCast(w * h));
    @memset(pixels, 0);
    var r = ui.paint.Renderer.init(pixels, w, h, scale);
    r.palette = t;
    ui.paint.paintTree(&root, &r);

    const dir = std.c.getenv("REDIWM_START_MENU_PREVIEW") orelse return;
    var path_buf: [512]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}.png", .{ std.mem.span(dir), name });
    const bytes = try @import("../screenshot/encode.zig").encodePng(a, @intCast(w), @intCast(h), pixels, @intCast(w));
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
}

fn find(widget: *Widget, name: []const u8) ?*Widget {
    if (std.mem.eql(u8, widget.name orelse "", name)) return widget;
    for (widget.children) |*child| if (find(child, name)) |hit| return hit;
    return null;
}

fn reveal(widget: *Widget, index: usize) void {
    if (widget.kind == .row and widget.kind.row.id == index) {
        widget.kind.row.state = .hover;
        const is_tile = std.mem.eql(u8, widget.name orelse "", "app_tile");
        const label = if (is_tile)
            (if (index < pinned.len) pinned[index].window_count_label else recent[index - pinned.len].window_count_label)
        else if (index < rows.len) rows[index].window_count_label else "";
        view.revealActions(widget, .{ .index = index, .pinned = index < pinned.len, .forgettable = true, .window_count_label = label }, callbacks);
        return;
    }
    for (widget.children) |*child| reveal(child, index);
}

fn spec(v: view.View, query: []const u8) view.Spec {
    return .{
        .width = width,
        .view = v,
        .query = @constCast(query),
        .cursor = query.len,
        .anchor = null,
        .pinned = &pinned,
        .recent = &recent,
        .rows = &rows,
        .callbacks = callbacks,
    };
}

test "start menu views lay out and paint" {
    try render("home", spec(.home, ""), "", 7);
    try render("home-amber-dusk", spec(.home, ""), "amber-dusk", 2);
    var selected = spec(.home, "");
    selected.selected_tile = 1;
    try render("home-selected", selected, "graphite-scarlet", null);
    var all = spec(.all, "");
    all.selected_row = 1;
    try render("all", all, "amber-dusk", 4);
    var search = spec(.home, "fi");
    search.rows = rows[1..3];
    search.selected_row = 0;
    try render("search", search, "amber-dusk", null);
    var empty = spec(.home, "");
    empty.pinned = &.{};
    try render("home-no-pins", empty, "rediwm-light", null);
}

const windows_callbacks: view.windows_view.Callbacks = .{ .back = noop, .focus = noop, .toggle_float = noop, .close = noop, .action = noop };

test "a running app's windows and actions lay out and paint" {
    const windows = [_]view.windows_view.Window{
        .{ .id = 101, .title = "rediwm — ~/Projects/rediwm-start-menu", .detail = "WS 1 · Tiled · Focused", .focused = true, .floating = false },
        .{ .id = 102, .title = "Downloads", .detail = "WS 1 · Floating", .floating = true },
        .{ .id = 103, .title = "A window with a very long title that has to be shortened to fit", .detail = "WS 3 · Tiled" },
    };
    const actions = [_]view.windows_view.ActionRow{
        .{ .action = .new_window, .label = "Open New Window" },
        .{ .action = .move_here, .label = "Move to Workspace 1" },
        .{ .action = .toggle_split, .label = "Toggle Split" },
        .{ .action = .close_all, .label = "Close All Windows" },
    };
    var s = spec(.home, "");
    s.windows = .{ .app_index = 1, .app_name = "Files", .fallback_icon = .folder, .windows = &windows, .actions = &actions, .selected = 0, .callbacks = windows_callbacks };
    try render("windows", s, "amber-dusk", null);
    var wide = launcherSpec(.home, "");
    wide.windows = s.windows;
    wide.windows.?.preview_columns = 2;
    try renderAt("launcher-windows", wide, "amber-dusk", null, 768, 540);
    s.windows.?.selected = 4;
    try render("windows-action", s, "rediwm-light", null);
    try std.testing.expectEqual(@as(?usize, 6), view.windows_view.moveSelection(s.windows.?, 10));
    try std.testing.expectEqual(@as(?usize, 3), view.windows_view.moveSelection(s.windows.?, -1));
}

fn launcherSpec(v: view.View, query: []const u8) view.Spec {
    var s = spec(v, query);
    s.width = 768;
    s.columns = 6;
    s.tab_hint = true;
    s.placeholder = "Search apps, open windows, or > commands…";
    s.two_column_rows = v == .all and query.len == 0;
    return s;
}

test "the centered launcher lays out and paints" {
    try renderAt("launcher-home", launcherSpec(.home, ""), "amber-dusk", 7, 768, 540);
    var all = launcherSpec(.all, "");
    all.selected_row = 3;
    try renderAt("launcher-all", all, "amber-dusk", 4, 768, 540);
    const mixed = [_]view.Item{
        .{ .index = 0, .name = "Files", .detail = "Browse the file system", .window_count_label = "2", .fallback_icon = .folder },
        .{ .index = 1, .name = "Firefox — Pull requests", .detail = "Window · Firefox · WS 1", .pinnable = false, .fallback_icon = .maximize },
        .{ .index = 2, .name = "Toggle Floating", .detail = "Toggle the focused window between floating and automatic tiling.", .hint = "Super+F", .pinnable = false, .fallback_icon = .keyboard },
    };
    var search = launcherSpec(.home, "f");
    search.rows = &mixed;
    search.selected_row = 1;
    try renderAt("launcher-search", search, "graphite-scarlet", null, 768, 540);
}

test "hover reveals the right buttons for pinned and recent tiles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var root = try view.build(arena.allocator(), spec(.home, ""), ui.theme.shellPalette());
    root.linkParents();
    const first = find(&root, "app_tile").?;
    view.revealActions(first, .{ .index = 0, .pinned = true, .forgettable = false }, callbacks);
    const actions = first.children[0];
    try std.testing.expect(actions.children[0].kind == .container);
    try std.testing.expect(actions.children[1].kind == .button);
    try std.testing.expectEqual(layout.IconId.close, actions.children[1].kind.button.icon.?);
    view.revealActions(first, null, callbacks);
    try std.testing.expect(actions.children[1].kind == .container);
    try std.testing.expect(view.itemOf(&first.children[1]) == first);
}

test "tile retains visual hover across child targets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var root = try view.build(arena.allocator(), spec(.home, ""), ui.theme.shellPalette());
    root.linkParents();
    const tile = find(&root, "app_tile").?;
    view.revealActions(tile, .{ .index = 0, .pinned = false, .forgettable = true }, callbacks);
    const pin = &tile.children[0].children[0];
    const close = &tile.children[0].children[1];
    var dispatcher: ui.input.Dispatcher = .{};
    dispatcher.setHovered(tile);
    dispatcher.setHovered(pin);
    try std.testing.expect(tile.kind.row.child_hovered);
    try std.testing.expectEqual(layout.ButtonState.idle, tile.kind.row.state);
    dispatcher.setHovered(close);
    try std.testing.expect(tile.kind.row.child_hovered);
    dispatcher.setHovered(tile);
    try std.testing.expect(!tile.kind.row.child_hovered);
    try std.testing.expectEqual(layout.ButtonState.hover, tile.kind.row.state);
    dispatcher.setHovered(close);
    dispatcher.setHovered(null);
    try std.testing.expect(!tile.kind.row.child_hovered);
}

test "Start preview cards keep their layout through wheel and scrollbar movement" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const windows = [_]view.windows_view.Window{
        .{ .id = 201, .title = "First terminal", .detail = "WS 1 · Tiled", .floating = false },
        .{ .id = 202, .title = "Second terminal", .detail = "WS 2 · Tiled", .floating = false },
        .{ .id = 203, .title = "Third terminal", .detail = "WS 3 · Floating", .floating = true },
    };
    const fixture_width: f32 = 432;
    const fixture_height: f32 = 490;
    var s = spec(.home, "");
    s.width = fixture_width;
    s.windows = .{
        .app_index = 1,
        .app_name = "Terminal",
        .windows = &windows,
        .actions = &.{},
        .callbacks = windows_callbacks,
    };
    var root = try view.build(a, s, ui.theme.shellPalette());
    root.width = .{ .fixed = fixture_width };
    root.height = .{ .fixed = fixture_height };
    root.linkParents();
    ui.measure.measureAtScale(&root, fixture_width, fixture_height, 1.5);
    ui.arrange.arrange(&root, 0, 0, fixture_width, fixture_height);
    const results = find(&root, "results").?;
    const card = find(results, "drill_window").?;
    const close = find(card, "window_close").?;
    const initial_y = card.computed_y;
    const initial_height = card.computed_height;
    const initial_close_y = close.computed_y - card.computed_y;
    try std.testing.expect(initial_height >= card.computed_width * 9 / 16);
    const scroll = ui.widgets.scroll_container;
    for (0..20) |_| scroll.scrollBy(results, 14);
    try std.testing.expect(card.computed_y < initial_y);
    try std.testing.expectEqual(initial_height, card.computed_height);
    for (0..20) |_| scroll.scrollBy(results, -14);
    try std.testing.expectEqual(initial_y, card.computed_y);
    const bar = scroll.geometry(results).?;
    const start_y = bar.thumb.y + bar.thumb.h / 2;
    try std.testing.expectEqual(scroll.BarPress.grabbed, scroll.pressBar(results, bar.thumb.x + bar.thumb.w / 2, start_y));
    for (1..16) |i| scroll.dragTo(results, start_y + @as(f32, @floatFromInt(i)) * 3);
    scroll.dragTo(results, start_y);
    scroll.endDrag(results);
    try std.testing.expectEqual(initial_y, card.computed_y);
    try std.testing.expectEqual(initial_height, card.computed_height);
    try std.testing.expectEqual(initial_close_y, close.computed_y - card.computed_y);
}

test "Start preview controls align with a compact pinned app header" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const windows = [_]view.windows_view.Window{
        .{ .id = 301, .title = "First", .detail = "WS 1 · Tiled", .floating = false },
        .{ .id = 302, .title = "Second", .detail = "WS 2 · Tiled" },
    };
    const actions = [_]view.windows_view.ActionRow{
        .{ .action = .new_window, .label = "Open New Window" },
        .{ .action = .move_here, .label = "Move to Workspace 1" },
        .{ .action = .toggle_split, .label = "Toggle Split" },
        .{ .action = .close_all, .label = "Close All Windows" },
    };
    var s = spec(.home, "");
    s.windows = .{ .app_index = 1, .app_name = "Files", .windows = &windows, .actions = &actions, .callbacks = windows_callbacks };
    var root = try view.build(a, s, ui.theme.shellPalette());
    root.width = .{ .fixed = 432 };
    root.height = .{ .fixed = 430 };
    root.linkParents();
    ui.measure.measureAtScale(&root, 432, 430, 1.5);
    ui.arrange.arrange(&root, 0, 0, 432, 430);
    const bar = find(&root, "drill_actions").?;
    const results = find(&root, "results").?;
    const header = find(&root, "drill_header").?;
    const back = find(header, "drill_back").?;
    const open_new = &bar.children[2];
    const close_all = &bar.children[3];
    const tile = find(results, "window_float").?;
    const close = find(results, "window_close").?;
    try std.testing.expect(bar.parent == back and back.parent == header);
    try std.testing.expectEqual(header.computed_width, back.computed_width);
    try std.testing.expectEqual(back.computed_y + back.computed_height / 2, bar.computed_y + bar.computed_height / 2);
    try std.testing.expectEqual(tile.computed_x, open_new.computed_x);
    try std.testing.expectEqual(close.computed_x, close_all.computed_x);
    try std.testing.expectEqual(close.computed_height, close_all.computed_height);
    try std.testing.expectEqual(tile.computed_width, open_new.computed_width);
    try std.testing.expectEqual(@as(usize, 0), open_new.kind.button.id);
    try std.testing.expectEqual(@as(usize, 3), close_all.kind.button.id);
    try std.testing.expect(ui.input.hitTest(&root, back.computed_x + 3, back.computed_y + 4) == back);
    try std.testing.expect(ui.input.hitTest(&root, close_all.computed_x + 3, close_all.computed_y + 4) == close_all);
    const heading = find(&root, "drill_open_windows").?;
    try std.testing.expect(heading.parent == &root);
    try std.testing.expectEqualStrings("2 windows", find(heading, "drill_window_count").?.kind.text.content);
    try std.testing.expect(find(header, "drill_window_count") == null);
    try std.testing.expect(bar.computed_y + bar.computed_height <= heading.computed_y);
    try std.testing.expect(heading.computed_y + heading.computed_height <= results.computed_y);
    try std.testing.expect(find(results, "drill_window_action") == null);
    try std.testing.expect(find(results, "drill_open_windows") == null);
    const scrollbar = ui.widgets.scroll_container.geometry(results).?;
    try std.testing.expectEqual(results.computed_y, scrollbar.track.y);
    try std.testing.expectEqual(results.computed_y, find(results, "drill_window").?.computed_y);
    const original_y = bar.computed_y;
    const heading_y = heading.computed_y;
    ui.widgets.scroll_container.scrollBy(results, 180);
    try std.testing.expect(results.kind.scroll_container.scroll_offset > 0);
    try std.testing.expectEqual(original_y, bar.computed_y);
    try std.testing.expectEqual(heading_y, heading.computed_y);
    const hint = find(heading, "drill_action_hint").?;
    try std.testing.expectEqualStrings("", hint.kind.text.content);
    var dispatcher: ui.input.Dispatcher = .{};
    dispatcher.pointerMotion(&root, back.computed_x + 3, back.computed_y + 4);
    try std.testing.expect(back.kind.row.state == .hover);
    dispatcher.pointerMotion(&root, close_all.computed_x + 3, close_all.computed_y + 4);
    try std.testing.expect(dispatcher.hovered == close_all);
    try std.testing.expect(back.kind.row.child_hovered);
    try std.testing.expect(view.windows_view.syncActionHint(&root));
    try std.testing.expectEqualStrings("Close All Windows", hint.kind.text.content);
    dispatcher.pointerLeave(&root);
    view.windows_view.clearAppHeaderHover(&dispatcher);
    try std.testing.expect(!back.kind.row.child_hovered);
    try std.testing.expect(view.windows_view.syncActionHint(&root));
    try std.testing.expectEqualStrings("", hint.kind.text.content);
}

test "start menu views: app tiles fit launch and window controls in opposite bottom corners" {
    const palette = ui.theme.shellPalette();
    const items = [_]view.Item{
        .{ .index = 0, .name = "Terminal", .window_count_label = "12" },
        .{ .index = 1, .name = "Editor" },
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]usize{ 4, 6 }, [_]f32{ 432, 768 }) |columns, panel_width| {
        var s = spec(.home, "");
        s.width = panel_width;
        s.columns = columns;
        s.pinned = &items;
        s.recent = &.{};
        var root = try view.build(arena.allocator(), s, palette);
        root.width = .{ .fixed = panel_width };
        root.height = .{ .fixed = 500 };
        root.linkParents();
        ui.measure.measureAtScale(&root, panel_width, 500, 1.5);
        ui.arrange.arrange(&root, 0, 0, panel_width, 500);
        const tile = find(&root, "app_tile").?;
        const row = find(tile, "tile_window_actions").?;
        const launch = &row.children[0];
        const count = &row.children[1];
        try std.testing.expectEqualStrings("Terminal", tile.children[2].kind.text.content);
        try std.testing.expect(launch.kind == .container and count.kind == .container);
        const launch_x = launch.computed_x + 5;
        const count_x = count.computed_x + 5;
        const y = launch.computed_y + 5;
        try std.testing.expect(ui.input.findInteractive(ui.input.hitTest(&root, launch_x, y)) == tile);
        try std.testing.expect(ui.input.findInteractive(ui.input.hitTest(&root, count_x, y)) == tile);
        view.revealActions(tile, .{ .index = 0, .pinned = true, .forgettable = false, .window_count_label = "12" }, callbacks);
        try std.testing.expectEqual(layout.IconId.plus, launch.kind.button.icon.?);
        try std.testing.expectEqualStrings("12", count.kind.button.label);
        try std.testing.expectEqual(launch.computed_y, count.computed_y);
        try std.testing.expect(launch.computed_y >= tile.children[2].computed_y + tile.children[2].computed_height);
        try std.testing.expect(launch.computed_y + launch.computed_height <= tile.computed_y + tile.computed_height);
        try std.testing.expect(launch.computed_x + launch.computed_width <= count.computed_x);
        try std.testing.expectEqual(tile.computed_x + tile.computed_width - 4, count.computed_x + count.computed_width);
        try std.testing.expect(ui.input.hitTest(&root, launch.computed_x + 5, launch.computed_y + 5) == launch);
        try std.testing.expect(ui.input.hitTest(&root, count.computed_x + 5, count.computed_y + 5) == count);
        try std.testing.expect(find(&root, "count_placeholder") != null);
        view.revealActions(tile, null, callbacks);
        try std.testing.expect(launch.kind == .container and count.kind == .container);
        try std.testing.expect(ui.input.findInteractive(ui.input.hitTest(&root, launch_x, y)) == tile);
        try std.testing.expect(ui.input.findInteractive(ui.input.hitTest(&root, count_x, y)) == tile);
    }
}

test "start menu views: an app list count uses the row position and disappears on hover leave" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var s = spec(.all, "");
    s.rows = rows[1..2];
    var root = try view.build(arena.allocator(), s, ui.theme.shellPalette());
    root.linkParents();
    const row = find(&root, "app_row").?;
    const count = find(row, "window_count").?;
    try std.testing.expect(count.kind == .container);
    view.revealActions(row, .{ .index = 49, .pinned = true, .forgettable = false, .window_count_label = "2" }, callbacks);
    try std.testing.expectEqualStrings("2", count.kind.button.label);
    try std.testing.expectEqual(row.kind.row.id, count.kind.button.id);
    view.revealActions(row, null, callbacks);
    try std.testing.expect(count.kind == .container);
}

test "centered launcher preview pairs keep their width while scrolling and fall back on narrow outputs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const windows = [_]view.windows_view.Window{
        .{ .id = 401, .title = "First", .detail = "WS 1 · Tiled", .floating = false },
        .{ .id = 402, .title = "Second", .detail = "WS 1 · Floating", .floating = true },
        .{ .id = 403, .title = "Third", .detail = "WS 2 · Tiled" },
    };
    var s = launcherSpec(.home, "");
    s.windows = .{
        .app_index = 1,
        .app_name = "Terminal",
        .windows = &windows,
        .actions = &.{},
        .preview_columns = 2,
        .callbacks = windows_callbacks,
    };
    for ([_]f32{ 955, 480 }) |panel_width| {
        s.width = panel_width;
        const panel_height = 420;
        var root = try view.build(a, s, ui.theme.shellPalette());
        root.height = .{ .fixed = panel_height };
        root.linkParents();
        ui.measure.measureAtScale(&root, panel_width, panel_height, 1.5);
        ui.arrange.arrange(&root, 0, 0, panel_width, panel_height);
        const results = find(&root, "results").?;
        var cards: view.windows_view.CardIterator = .{ .lines = results.children };
        const first = cards.next().?;
        const second = cards.next().?;
        const last = cards.next().?;
        try std.testing.expect(cards.next() == null);
        try std.testing.expectEqual(@as(?usize, 0), view.windows_view.cardIndex(first));
        try std.testing.expectEqual(@as(?usize, 1), view.windows_view.cardIndex(second));
        try std.testing.expectEqual(@as(?usize, 2), view.windows_view.cardIndex(last));
        try std.testing.expectEqualStrings("drill_window_401", first.automation_id.?);
        try std.testing.expectEqualStrings("drill_window_402", second.automation_id.?);
        try std.testing.expectEqualStrings("drill_window_403", last.automation_id.?);
        try std.testing.expectEqualStrings("drill_window_402_close", find(second, "window_close").?.automation_id.?);
        try std.testing.expectEqualStrings("drill_window_402_float", find(second, "window_float").?.automation_id.?);
        if (panel_width == 480) {
            try std.testing.expectEqual(first.computed_x, second.computed_x);
            try std.testing.expect(second.computed_y > first.computed_y);
            continue;
        }
        try std.testing.expectEqual(first.computed_y, second.computed_y);
        try std.testing.expect(second.computed_x >= first.computed_x + first.computed_width);
        try std.testing.expectEqual(first.computed_x, last.computed_x);
        try std.testing.expectEqual(first.computed_width, last.computed_width);
        const second_close = find(second, "window_close").?;
        try std.testing.expect(ui.input.hitTest(&root, second_close.computed_x + 4, second_close.computed_y + 4) == second_close);
        try std.testing.expectEqual(@as(usize, 1), second_close.kind.button.id);
        try std.testing.expect(ui.input.hitTest(&root, second.computed_x + 40, second.computed_y + 2) == second);
        const heading_y = find(&root, "drill_open_windows").?.computed_y;
        const last_y = last.computed_y;
        const last_height = last.computed_height;
        ui.widgets.scroll_container.ensureVisibleChild(results, last.parent.?);
        try std.testing.expect(last.computed_y < last_y);
        try std.testing.expectEqual(last_height, last.computed_height);
        try std.testing.expectEqual(heading_y, find(&root, "drill_open_windows").?.computed_y);
        ui.widgets.scroll_container.scrollBy(results, -1000);
        try std.testing.expectEqual(last_y, last.computed_y);
    }
}
