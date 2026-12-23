//! Theme-native, paged emoji grid. All bounds and hit targets use the widget
//! tree; the catalog and the history have no dependency on the renderer.
const std = @import("std");
const ui = @import("ui");
const tr = @import("i18n").tr;
const Allocator = std.mem.Allocator;
const Widget = ui.layout.Widget;
const Theme = ui.theme.Theme;
const StartMenu = @import("StartMenu.zig");
const catalog = @import("../emoji/model.zig");
const actions = @import("menu_emoji.zig");

pub const Callbacks = struct { close: view.Callback, category: view.Callback, insert: view.Callback, page: view.Callback, favorite: view.Callback, toggleTones: view.Callback, copy: view.Callback, query: @FieldType(view.Callbacks, "query_changed") };
const view = @import("menu_view.zig");

fn label(category: catalog.Category) []const u8 {
    return switch (category) {
        .recent => tr("Recent"),
        .favorites => tr("Favorites"),
        .smileys => tr("Smileys"),
        .people => tr("People"),
        .animals => tr("Animals"),
        .food => tr("Food"),
        .travel => tr("Travel"),
        .activities => tr("Activities"),
        .objects => tr("Objects"),
        .symbols => tr("Symbols"),
        .flags => tr("Flags"),
    };
}

fn button(menu: anytype, name: []const u8, title: []const u8, id: usize, selected: bool, callback: view.Callback) Widget {
    return .{
        .name = name,
        .kind = .{ .button = .{ .owner = menu, .id = id, .label = title, .variant = .ghost, .size = .sm, .selected = selected, .on_click = callback } },
        .width = .{ .flex = 1 },
        .height = .{ .fixed = 32 },
    };
}

fn heading(a: Allocator, menu: anytype, theme: Theme, cb: Callbacks) !Widget {
    return .{
        .kind = .container,
        .width = .{ .percent = 1 },
        .@"align" = .center,
        .padding = .{ .top = 12, .left = 14, .right = 14 },
        .gap = 8,
        .children = try a.dupe(Widget, &.{
            .{ .kind = .{ .text = .{ .content = "😀", .font_size = 23, .color = theme.fg } } },
            .{ .kind = .{ .text = .{ .content = tr("Emoji"), .font_size = theme.settings_title_size, .weight = 600, .color = theme.fg } }, .width = .{ .flex = 1 } },
            .{ .name = "emoji_close", .kind = .{ .button = .{ .icon = .close, .label = tr("Close"), .variant = .ghost, .owner = menu, .on_click = cb.close } }, .width = .{ .fixed = 32 }, .height = .{ .fixed = 32 } },
        }),
    };
}

fn categoryButton(menu: anytype, id: usize, cb: Callbacks) Widget {
    const category = catalog.categories[id];
    return button(menu, @tagName(category), label(category), id, menu.emoji_picker.length == 0 and menu.emoji_picker.category == category, cb.category);
}

fn categories(a: Allocator, menu: anytype, cb: Callbacks) !Widget {
    // Nine Unicode groups in a fixed three-by-three grid. Recent and
    // Favorites are personal collections, not Unicode groups.
    const columns = 3;
    const first_group = 2;
    const group_rows = (catalog.categories.len - first_group) / columns;
    const rows = try a.alloc(Widget, group_rows + 1);
    for (rows[0..group_rows], 0..) |*row, i| {
        const first = first_group + i * columns;
        const children = try a.alloc(Widget, columns);
        for (children, first..) |*child, id| child.* = categoryButton(menu, id, cb);
        row.* = .{ .kind = .container, .width = .{ .percent = 1 }, .gap = 3, .children = children };
    }
    rows[group_rows] = .{
        .kind = .container,
        .width = .{ .percent = 1 },
        .padding = .{ .top = 4 },
        .gap = 3,
        .children = try a.dupe(Widget, &.{ categoryButton(menu, 0, cb), categoryButton(menu, 1, cb) }),
    };
    return .{ .kind = .container, .direction = .column, .width = .{ .percent = 1 }, .padding = .{ .left = 14, .right = 14, .bottom = 6 }, .gap = 2, .children = rows };
}

fn grid(a: Allocator, menu: anytype, theme: Theme, width: f32, cb: Callbacks) !Widget {
    const picker = &menu.emoji_picker;
    const ids = picker.result.visible();
    const cell_size: f32 = 48;
    const gap: f32 = 4;
    const columns: usize = @min(12, @max(1, @as(usize, @intFromFloat(@max(1, width - 36 + gap) / (cell_size + gap)))));
    picker.column_count = columns;
    const rows = try a.alloc(Widget, if (ids.len == 0) 1 else (ids.len + columns - 1) / columns);
    if (ids.len == 0) {
        rows[0] = try view.note(a, if (picker.length != 0) tr("No matching emoji") else if (picker.category == .favorites) tr("Select an emoji and add it to favorites.") else tr("Recently used emoji appear here."), theme);
    } else for (rows, 0..) |*row, i| {
        const first = i * columns;
        const children = try a.alloc(Widget, @min(columns, ids.len - first));
        for (children, ids[first .. first + children.len]) |*cell, id| {
            const entry = catalog.get(id).?;
            cell.* = .{
                .name = "emoji_cell",
                .automation_id = try std.fmt.allocPrint(a, "emoji_{d}", .{id}),
                .kind = .{ .row = .{ .label = entry.name, .owner = menu, .id = id, .on_click = cb.insert, .selected = picker.selected == id, .hover_with_children = true } },
                .width = .{ .fixed = cell_size },
                .height = .{ .fixed = cell_size },
                .justify = .center,
                .@"align" = .center,
                .children = try a.dupe(Widget, &.{.{ .kind = .{ .text = .{ .content = entry.glyph, .font_size = 27, .color = theme.fg } } }}),
            };
        }
        row.* = .{ .kind = .container, .width = .{ .percent = 1 }, .gap = gap, .children = children };
    }
    return .{ .name = "emoji_grid", .kind = .{ .scroll_container = .{} }, .direction = .column, .width = .{ .percent = 1 }, .height = .{ .flex = 1 }, .padding = .{ .left = 14, .right = 14, .bottom = 6 }, .gap = gap, .children = rows };
}

fn footer(a: Allocator, menu: anytype, theme: Theme, history: *const catalog.History, cb: Callbacks) !Widget {
    const picker = &menu.emoji_picker;
    const current = catalog.get(picker.selected);
    const page_count = @max(1, (picker.result.total + catalog.page_size - 1) / catalog.page_size);
    const page_text = try std.fmt.allocPrint(a, "{d}/{d}", .{ picker.result.page + 1, page_count });
    const favorite = history.isFavorite(picker.selected);
    var previous = button(menu, "emoji_previous", tr("Previous page"), 0, false, cb.page);
    previous.kind.button.icon = .chevron_left;
    previous.width = .{ .fixed = 30 };
    if (picker.result.page == 0) previous.kind.button.state = .disabled;
    var next = button(menu, "emoji_next", tr("Next page"), 1, false, cb.page);
    next.kind.button.icon = .chevron_right;
    next.width = .{ .fixed = 30 };
    if (picker.result.page + 1 >= page_count) next.kind.button.state = .disabled;
    var pin = button(menu, "emoji_favorite", if (favorite) tr("Remove favorite") else tr("Add favorite"), picker.selected, favorite, cb.favorite);
    if (current == null) pin.kind.button.state = .disabled;
    const tone = button(menu, "emoji_tones", tr("Skin tones"), 0, picker.tones, cb.toggleTones);
    var copy = button(menu, "emoji_copy", tr("Copy"), picker.selected, false, cb.copy);
    copy.kind.button.icon = .copy;
    copy.width = .{ .fixed = 30 };
    if (current == null) copy.kind.button.state = .disabled;
    return .{
        .kind = .container,
        .direction = .column,
        .width = .{ .percent = 1 },
        .padding = .{ .left = 14, .right = 14, .top = 5, .bottom = 10 },
        .gap = 4,
        .children = try a.dupe(Widget, &.{
            .{ .kind = .container, .width = .{ .percent = 1 }, .@"align" = .center, .gap = 4, .children = try a.dupe(Widget, &.{
                tone,
                pin,
                copy,
                previous,
                .{ .kind = .{ .text = .{ .content = page_text, .font_size = theme.font_size, .color = theme.dim } } },
                next,
            }) },
            .{ .name = "emoji_selected_name", .kind = .{ .text = .{ .content = if (current) |entry| entry.name else "", .font_size = theme.font_size, .color = theme.dim } }, .width = .{ .percent = 1 } },
        }),
    };
}

pub fn build(menu: *StartMenu, a: Allocator, theme: Theme) !Widget {
    return buildFor(menu, a, theme, &menu.server.emoji_history, .{
        .close = actions.close,
        .category = actions.category,
        .insert = actions.insert,
        .page = actions.page,
        .favorite = actions.favorite,
        .toggleTones = actions.toggleTones,
        .copy = actions.copy,
        .query = StartMenu.onQueryChanged,
    });
}

pub fn buildFor(menu: anytype, a: Allocator, theme: Theme, history: *const catalog.History, cb: Callbacks) !Widget {
    const picker = &menu.emoji_picker;
    const width = menu.layoutWidth();
    return view.panel(try a.dupe(Widget, &.{
        try heading(a, menu, theme, cb),
        try view.searchField(a, picker.text(), menu.query_cursor, menu.query_anchor, tr("Search emoji…"), cb.query, theme),
        try categories(a, menu, cb),
        try grid(a, menu, theme, width, cb),
        view.hairline(theme),
        try footer(a, menu, theme, history, cb),
    }), width, theme);
}
