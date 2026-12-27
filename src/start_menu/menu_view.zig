//! The menu's widget tree (start menu and centered launcher): search on top, then
//! "Pinned & Recent" tiles, the A-Z "All" list or search results, and a
//! footer with the view switch, Settings and Power. Pure: it builds widgets
//! from a `Spec` and knows nothing of the compositor, so the same tree is
//! painted off screen by `menu_view_tests.zig`.
//!
//! Tiles and list rows keep their Pin / Remove buttons in fixed slots that
//! hold an empty container until the item is hovered (`revealActions`), so
//! the hover can show them without rebuilding the tree.

const i18n = @import("i18n");
const std = @import("std");
const Allocator = std.mem.Allocator;
const ui = @import("ui");
const layout = ui.layout;
const Widget = layout.Widget;
const Theme = ui.theme.Theme;
pub const windows_view = @import("menu_view_windows.zig");

pub const View = enum { home, all, search };

pub const Item = struct {
    /// Index into the model's results: what clicks, pins and drags act on.
    index: usize,
    desktop_id: ?[]const u8 = null,
    name: []const u8,
    /// Secondary text for list rows, such as the application category.
    detail: []const u8 = "",
    pinned: bool = false,
    /// Settings and the loading placeholder cannot be pinned or forgotten.
    pinnable: bool = true,
    window_count_label: []const u8 = "",
    fallback_icon: layout.IconId = .generic,
    /// A keyboard shortcut (commands), drawn faint on the right of a row.
    hint: []const u8 = "",
};

pub const Callback = *const fn (owner: ?*anyopaque, id: usize) void;

pub const Callbacks = struct {
    owner: ?*anyopaque,
    open_tile: Callback,
    launch_tile: Callback,
    open_row: Callback,
    toggle_pin: Callback,
    forget: Callback,
    show_home: Callback,
    show_all: Callback,
    settings: Callback,
    power: Callback,
    query_changed: *const fn (?*anyopaque, usize, []const u8) void,
    /// The list's selection and hover highlight (rows set `underlay`).
    highlights: ?*const fn (?*anyopaque, *const Widget, *ui.paint.Renderer) void = null,
};

pub const Spec = struct {
    width: f32,
    columns: usize = 4,
    /// Which list the footer shows as chosen; a query overrides it.
    view: View,
    query: []u8,
    cursor: usize,
    anchor: ?usize,
    pinned: []const Item = &.{},
    recent: []const Item = &.{},
    /// The All list or the search results, in result order.
    rows: []const Item = &.{},
    /// Keyboard selection: a tile (pinned, then recent) or a row.
    selected_tile: ?usize = null,
    selected_row: ?usize = null,
    loading: bool = false,
    error_msg: ?[]const u8 = null,
    /// One running app's windows and actions, shown instead of the lists.
    windows: ?windows_view.Spec = null,
    /// The centered launcher's All list: rows two by two.
    two_column_rows: bool = false,
    /// The centered launcher names the key that switches views.
    tab_hint: bool = false,
    placeholder: ?[]const u8 = null,
    settings_available: bool = true,
    power_available: bool = true,
    callbacks: Callbacks,
};

pub const tile_icon: f32 = 28;
pub const row_icon: f32 = 28;
pub const tile_height: f32 = 86;
pub const row_height: f32 = 46;
pub const tile_gap: f32 = 6;
pub const body_pad_x: f32 = 12;
/// Room the scroll container keeps for its bar beside the content.
const bar_room: f32 = 6;
const slot: f32 = 20;

/// Both hosts keep four home columns at the automatic 400 px floor.
/// The wider launcher uses a larger pitch.
pub fn columnsFor(width: f32, launcher: bool) usize {
    const pitch: f32 = if (launcher) 120 else 100;
    return @intFromFloat(std.math.clamp(@floor((width - 2 * body_pad_x) / pitch), 4, 8));
}

pub fn showsList(spec: Spec) bool {
    return spec.view != .home or spec.query.len > 0;
}

pub fn tileWidth(width: f32, columns: usize) f32 {
    const count: f32 = @floatFromInt(@max(columns, 1));
    return @floor((width - 2 * body_pad_x - bar_room - (count - 1) * tile_gap) / count);
}

pub fn build(a: Allocator, spec: Spec, theme: Theme) !Widget {
    var kids: std.ArrayList(Widget) = .empty;
    try kids.append(a, try header(a, spec, theme));
    try kids.append(a, hairline(theme));
    if (spec.error_msg) |msg| try kids.append(a, try banner(a, msg, theme));
    if (spec.windows) |windows| {
        try kids.append(a, try windows_view.appHeader(a, spec.callbacks.owner, windows, theme, body_pad_x));
        try kids.append(a, try windows_view.openWindowsHeading(a, theme, body_pad_x, windows.windows.len));
    }
    try kids.append(a, try body(a, spec, theme));
    try kids.append(a, hairline(theme));
    try kids.append(a, try footer(a, spec, theme));
    return panel(try kids.toOwnedSlice(a), spec.width, theme);
}

pub fn panel(children: []Widget, width: f32, theme: Theme) Widget {
    return .{
        .kind = .{ .rect = .{
            .color = theme.start_menu_bg,
            .radius = theme.start_menu_radius,
            .bevel = theme.start_menu_bevel,
            .border_width = 1,
            .border_color = theme.start_menu_border,
        } },
        .direction = .column,
        .width = .{ .fixed = width },
        .height = .auto,
        .children = children,
    };
}

pub fn hairline(theme: Theme) Widget {
    return .{ .kind = .{ .rect = .{ .color = theme.border_soft } }, .width = .{ .percent = 1 }, .height = .{ .fixed = 1 } };
}

fn header(a: Allocator, spec: Spec, theme: Theme) !Widget {
    return searchField(a, spec.query, spec.cursor, spec.anchor, spec.placeholder orelse i18n.tr("Search apps…"), spec.callbacks.query_changed, theme);
}

pub fn searchField(a: Allocator, query: []const u8, cursor: usize, anchor_pos: ?usize, placeholder: []const u8, changed: @FieldType(Callbacks, "query_changed"), theme: Theme) !Widget {
    const value = try a.dupe(u8, query);
    const field = try a.dupe(Widget, &.{.{
        .name = "search_input",
        .kind = .{ .text_input = .{
            .placeholder = placeholder,
            .field = .{ .leading_icon = .search, .leading_icon_size = 20, .leading_icon_color = theme.accent },
            .value = value,
            .cursor_pos = @min(cursor, value.len),
            .selection_anchor = if (anchor_pos) |anchor| @min(anchor, value.len) else null,
            .on_change = changed,
        } },
        .width = .{ .percent = 1 },
    }});
    return .{
        .name = "search",
        .kind = .container,
        .width = .{ .percent = 1 },
        .padding = .{ .top = 14, .left = 14, .right = 14, .bottom = 12 },
        .children = field,
    };
}

fn banner(a: Allocator, msg: []const u8, theme: Theme) !Widget {
    return .{
        .kind = .{ .rect = .{ .color = .{ theme.danger[0], theme.danger[1], theme.danger[2], 0.15 }, .radius = 6 } },
        .padding = layout.Edges.xy(12, 6),
        .margin = .{ .top = 8, .left = 14, .right = 14 },
        .width = .{ .percent = 1 },
        .children = try a.dupe(Widget, &.{.{ .kind = .{ .text = .{ .content = msg, .font_size = 12, .color = theme.danger } } }}),
    };
}

fn body(a: Allocator, spec: Spec, theme: Theme) !Widget {
    var kids: std.ArrayList(Widget) = .empty;
    if (spec.windows) |windows| {
        try kids.appendSlice(a, try windows_view.build(a, spec.callbacks.owner, windows, theme, spec.width - 2 * body_pad_x));
    } else if (showsList(spec)) {
        if (spec.two_column_rows) {
            var start: usize = 0;
            while (start < spec.rows.len) : (start += 2) {
                const pair = try a.alloc(Widget, @min(2, spec.rows.len - start));
                for (pair, 0..) |*cell, i| {
                    cell.* = try row(a, spec, spec.rows[start + i], spec.selected_row == start + i, true, theme);
                }
                try kids.append(a, .{ .name = "row_pair", .kind = .container, .direction = .row, .gap = tile_gap, .width = .{ .percent = 1 }, .children = pair });
            }
        } else for (spec.rows, 0..) |item, i| try kids.append(a, try row(a, spec, item, spec.selected_row == i, false, theme));
        if (spec.rows.len == 0) try kids.append(a, try note(a, if (spec.query.len > 0) i18n.tr("No applications found") else i18n.tr("No applications installed"), theme));
    } else {
        try kids.append(a, try sectionHeading(a, i18n.tr("Pinned"), spec.pinned.len, theme));
        if (spec.pinned.len == 0) {
            try kids.append(a, try note(a, i18n.tr("Pin apps from All or Recent to keep them here."), theme));
        } else {
            try grid(a, &kids, spec, spec.pinned, 0, "pinned_grid", theme);
        }
        if (spec.recent.len > 0) {
            try kids.append(a, .{ .kind = .container, .height = .{ .fixed = 12 } });
            try kids.append(a, try sectionHeading(a, i18n.tr("Recent"), 0, theme));
            try grid(a, &kids, spec, spec.recent, spec.pinned.len, "recent_grid", theme);
        }
    }
    return .{
        .name = "results",
        .kind = .{ .scroll_container = .{ .underlay = if (spec.windows == null and !spec.two_column_rows and showsList(spec)) if (spec.callbacks.highlights) |paint| .{ .owner = spec.callbacks.owner, .paint = paint } else null else null } },
        .direction = .column,
        .gap = if (spec.windows != null or showsList(spec)) 2 else 0,
        .padding = .{ .top = if (spec.windows != null) 0 else 8, .bottom = 8, .left = body_pad_x, .right = body_pad_x },
        .width = .{ .percent = 1 },
        .height = .{ .flex = 1 },
        .children = try kids.toOwnedSlice(a),
    };
}

pub fn note(a: Allocator, text: []const u8, theme: Theme) !Widget {
    return .{
        .name = "empty_note",
        .kind = .container,
        .direction = .row,
        .@"align" = .center,
        .padding = .{ .left = 6, .right = 6 },
        .width = .{ .percent = 1 },
        .height = .{ .fixed = 40 },
        .children = try a.dupe(Widget, &.{.{ .kind = .{ .text = .{ .content = text, .font_size = 12, .color = theme.faint } } }}),
    };
}

fn sectionHeading(a: Allocator, label: []const u8, count: usize, theme: Theme) !Widget {
    var kids: std.ArrayList(Widget) = .empty;
    try kids.append(a, .{ .kind = .{ .text = .{ .content = label, .font_size = 11.5, .weight = 600, .color = theme.dim } } });
    if (count > 0) try kids.append(a, .{ .kind = .{ .text = .{
        .content = try std.fmt.allocPrint(a, "{d}", .{count}),
        .font_size = 10.5,
        .family = .mono,
        .color = theme.faint,
    } } });
    return .{
        .name = "section_heading",
        .kind = .container,
        .direction = .row,
        .@"align" = .center,
        .gap = 8,
        .padding = .{ .left = 6, .right = 6 },
        .width = .{ .percent = 1 },
        .height = .{ .fixed = 26 },
        .children = try kids.toOwnedSlice(a),
    };
}

fn grid(a: Allocator, out: *std.ArrayList(Widget), spec: Spec, items: []const Item, first: usize, name: []const u8, theme: Theme) !void {
    const columns = @max(spec.columns, 1);
    const w = tileWidth(spec.width, columns);
    var start: usize = 0;
    while (start < items.len) : (start += columns) {
        const end = @min(start + columns, items.len);
        const tiles = try a.alloc(Widget, end - start);
        for (items[start..end], 0..) |item, i| {
            const flat = first + start + i;
            tiles[i] = try tile(a, item, w, spec.selected_tile == flat, spec.callbacks, theme);
        }
        try out.append(a, .{
            .name = name,
            .kind = .container,
            .direction = .row,
            .gap = tile_gap,
            .padding = .{ .bottom = tile_gap },
            .width = .{ .percent = 1 },
            .children = tiles,
        });
    }
}

fn tileStyle(theme: Theme, selected: bool) layout.RectStyle {
    return .{
        .color = if (selected) theme.start_menu_selected_bg else theme.surface_hover,
        .radius = theme.radius,
        .border_width = 1,
        .border_color = if (selected) withAlpha(theme.accent, 0.55) else theme.border_soft,
    };
}

fn tile(a: Allocator, item: Item, width: f32, selected: bool, callbacks: Callbacks, theme: Theme) !Widget {
    const kids = try a.dupe(Widget, &.{
        // Pin (recent) top-left, Remove top-right; empty until hovered.
        .{
            .name = "tile_actions",
            .kind = .container,
            .direction = .row,
            .justify = .space_between,
            .width = .{ .percent = 1 },
            // The corner buttons use a full slot but share vertical space
            // with the centered app icon.
            .height = .{ .fixed = 8 },
            .margin = .{ .bottom = 8 - slot },
            .children = try a.dupe(Widget, &.{ emptySlot("slot_left"), emptySlot("slot_right") }),
        },
        .{
            .kind = .{ .image = .{ .radius = 7, .fallback_icon = item.fallback_icon } },
            .width = .{ .fixed = tile_icon },
            .height = .{ .fixed = tile_icon },
        },
        .{
            .kind = .{ .text = .{ .content = item.name, .font_size = 12, .color = theme.fg } },
            .max_width = width - 12,
            .height = .{ .fixed = 17 },
        },
        .{
            .name = "tile_window_actions",
            .kind = .container,
            .direction = .row,
            .justify = .space_between,
            .width = .{ .percent = 1 },
            .height = .{ .fixed = slot },
            .children = try a.dupe(Widget, &.{
                emptySlot("tile_launch"),
                countSlot(item.window_count_label),
            }),
        },
    });
    return .{
        .name = "app_tile",
        .kind = .{ .row = .{
            .owner = callbacks.owner,
            .id = item.index,
            .on_click = callbacks.open_tile,
            .selected = selected,
            .background = .{ .color = .{ 0, 0, 0, 0 }, .radius = theme.radius },
            .hover_background = tileStyle(theme, selected),
            .hover_with_children = true,
        } },
        .direction = .column,
        .@"align" = .center,
        .gap = 2,
        .padding = .{ .top = 4, .left = 4, .right = 4, .bottom = 3 },
        .width = .{ .fixed = width },
        .height = .{ .fixed = tile_height },
        .children = kids,
    };
}

/// A list row. `paired` rows sit two to a line and draw their own fills; the
/// single column's highlight glides underneath (`underlay`).
fn row(a: Allocator, spec: Spec, item: Item, selected: bool, paired: bool, theme: Theme) !Widget {
    var kids: std.ArrayList(Widget) = .empty;
    try kids.append(a, .{
        .kind = .{ .image = .{ .radius = 6, .fallback_icon = item.fallback_icon } },
        .width = .{ .fixed = row_icon },
        .height = .{ .fixed = row_icon },
    });
    var text_kids: std.ArrayList(Widget) = .empty;
    try text_kids.append(a, .{ .kind = .{ .text = .{ .content = item.name, .font_size = 13, .color = theme.fg, .highlight_query = spec.query } } });
    if (item.detail.len > 0) try text_kids.append(a, .{ .kind = .{ .text = .{ .content = item.detail, .font_size = 11, .color = theme.dim } } });
    try kids.append(a, .{
        .kind = .container,
        .direction = .column,
        .gap = 1,
        .@"align" = .stretch,
        .width = .{ .flex = 1 },
        .children = try text_kids.toOwnedSlice(a),
    });
    if (item.window_count_label.len > 0) try kids.append(a, countSlot(item.window_count_label));
    if (item.hint.len > 0) try kids.append(a, .{ .kind = .{ .text = .{ .content = item.hint, .font_size = 10.5, .family = .mono, .color = theme.faint } } });
    try kids.append(a, emptySlot("slot_right"));
    const own_highlight = paired or spec.callbacks.highlights == null;
    return .{
        .name = "app_row",
        .automation_id = if (item.desktop_id) |id| try std.fmt.allocPrint(a, "app_row_{s}", .{id}) else null,
        .kind = .{ .row = .{
            .owner = spec.callbacks.owner,
            .id = item.index,
            .on_click = spec.callbacks.open_row,
            .selected = selected,
            .underlay = !own_highlight,
            .background = if (own_highlight) .{ .color = if (selected and !paired) theme.start_menu_selected_bg else .{ 0, 0, 0, 0 }, .radius = theme.radius } else null,
            .hover_background = if (own_highlight) tileStyle(theme, selected) else null,
            .hover_with_children = own_highlight,
        } },
        .direction = .row,
        .@"align" = .center,
        .gap = 10,
        .padding = .{ .left = 10, .right = 6 },
        .width = if (paired) .{ .flex = 1 } else .{ .percent = 1 },
        .height = .{ .fixed = row_height },
        .children = try kids.toOwnedSlice(a),
    };
}

fn launchButton(index: usize, callbacks: Callbacks) layout.WidgetKind {
    return .{ .button = .{
        .label = i18n.tr("Open New Window"),
        .icon = .plus,
        .icon_scale = 0.65,
        .variant = .ghost,
        .size = .sm,
        .owner = callbacks.owner,
        .id = index,
        .on_click = callbacks.launch_tile,
    } };
}

fn countSlot(label: []const u8) Widget {
    if (label.len == 0) return emptySlot("count_placeholder");
    var widget = emptySlot("window_count");
    widget.width = .{ .fixed = @max(slot, 6 + 9 * @as(f32, @floatFromInt(label.len))) };
    return widget;
}

fn countButton(label: []const u8, id: usize, callbacks: Callbacks, on_click: Callback) ?layout.WidgetKind {
    if (label.len == 0) return null;
    return .{ .button = .{
        .label = label,
        .variant = .ghost,
        .size = .sm,
        .owner = callbacks.owner,
        .id = id,
        .on_click = on_click,
    } };
}

fn emptySlot(name: []const u8) Widget {
    return .{ .name = name, .kind = .container, .width = .{ .fixed = slot }, .height = .{ .fixed = slot } };
}

/// What an item's hover buttons do; null hides them.
pub const Actions = struct {
    index: usize,
    pinned: bool,
    /// A recent tile can be forgotten; a pinned tile is unpinned instead.
    forgettable: bool,
    window_count_label: []const u8 = "",
};

const ActionSlots = struct {
    left: ?*Widget = null,
    right: ?*Widget = null,
    launch: ?*Widget = null,
    count: ?*Widget = null,
};

/// Shows or hides the app's controls without moving its icon or name.
pub fn revealActions(item: *Widget, actions: ?Actions, callbacks: Callbacks) void {
    const is_tile = item.kind == .row and std.mem.eql(u8, item.name orelse "", "app_tile");
    var slots: ActionSlots = .{};
    findSlots(item, &slots);
    setSlot(slots.count, if (actions) |act|
        countButton(act.window_count_label, item.kind.row.id, callbacks, if (is_tile) callbacks.open_tile else callbacks.open_row)
    else
        null);
    if (is_tile) {
        setSlot(slots.launch, if (actions) |act| launchButton(act.index, callbacks) else null);
        // Pinned tiles: × unpins. Recent tiles: pin on the left, × forgets.
        setSlot(slots.left, if (actions) |act| if (!act.pinned) pinButton(act, callbacks, false) else null else null);
        setSlot(slots.right, if (actions) |act| if (act.pinned)
            closeButton(act, callbacks, i18n.tr("Remove from Pinned"), callbacks.toggle_pin)
        else if (act.forgettable)
            closeButton(act, callbacks, i18n.tr("Remove from Recent"), callbacks.forget)
        else
            null else null);
    } else {
        setSlot(slots.right, if (actions) |act| pinButton(act, callbacks, true) else null);
    }
}

fn findSlots(widget: *Widget, slots: *ActionSlots) void {
    for (widget.children) |*child| {
        const name = child.name orelse "";
        if (std.mem.eql(u8, name, "slot_left")) slots.left = child;
        if (std.mem.eql(u8, name, "slot_right")) slots.right = child;
        if (std.mem.eql(u8, name, "tile_launch")) slots.launch = child;
        if (std.mem.eql(u8, name, "window_count")) slots.count = child;
        if (child.kind == .container) findSlots(child, slots);
    }
}

fn setSlot(target: ?*Widget, kind: ?layout.WidgetKind) void {
    const widget = target orelse return;
    const next = kind orelse layout.WidgetKind.container;
    if (std.meta.activeTag(widget.kind) == std.meta.activeTag(next) and next != .button) return;
    widget.kind = next;
    widget.markPaintDirty();
    if (widget.parent) |parent| parent.markPaintDirty();
}

fn pinButton(act: Actions, callbacks: Callbacks, in_row: bool) layout.WidgetKind {
    return .{ .button = .{
        .label = if (act.pinned) i18n.tr("Unpin") else i18n.tr("Pin"),
        .icon = if (act.pinned) .pin_off else .pin,
        .icon_scale = if (in_row) 0.62 else 0.7,
        .variant = .ghost,
        .size = .sm,
        .owner = callbacks.owner,
        .id = act.index,
        .on_click = callbacks.toggle_pin,
    } };
}

fn closeButton(act: Actions, callbacks: Callbacks, label: []const u8, on_click: Callback) layout.WidgetKind {
    return .{ .button = .{
        .label = label,
        .icon = .close,
        .icon_scale = 0.5,
        .variant = .ghost,
        .size = .sm,
        .owner = callbacks.owner,
        .id = act.index,
        .on_click = on_click,
    } };
}

/// The tile or row a hovered widget belongs to, if any.
pub fn itemOf(widget: *Widget) ?*Widget {
    var current: ?*Widget = widget;
    while (current) |w| : (current = w.parent) {
        const name = w.name orelse "";
        if (w.kind == .row and (std.mem.eql(u8, name, "app_tile") or std.mem.eql(u8, name, "app_row"))) return w;
    }
    return null;
}

fn footer(a: Allocator, spec: Spec, theme: Theme) !Widget {
    const home = spec.view == .home;
    const hint: Widget = .{
        .kind = .{
            .text = .{
                // i18n: raw — the key's name, as printed on it.
                .content = "Tab",
                .font_size = 10.5,
                .family = .mono,
                .color = theme.faint,
            },
        },
    };
    const switcher = try a.dupe(Widget, &.{
        viewButton("view_home", i18n.tr("Pinned & Recent"), home, spec.callbacks.show_home, spec.callbacks.owner),
        viewButton("view_all", i18n.tr("All"), !home, spec.callbacks.show_all, spec.callbacks.owner),
    });
    const actions = try a.dupe(Widget, &.{
        footerAction("settings", .settings, i18n.tr("Settings"), spec.callbacks.settings, spec.callbacks.owner, spec.settings_available),
        footerAction("power", .power, i18n.tr("Power"), spec.callbacks.power, spec.callbacks.owner, spec.power_available),
    });
    return .{
        .name = "footer",
        .kind = .container,
        .direction = .row,
        .@"align" = .center,
        .justify = .space_between,
        .padding = .{ .left = 12, .right = 10, .top = 9, .bottom = 9 },
        .width = .{ .percent = 1 },
        .height = .{ .fixed = 50 },
        .children = try a.dupe(Widget, &.{
            .{ .kind = .container, .direction = .row, .@"align" = .center, .gap = 10, .children = try a.dupe(Widget, if (spec.tab_hint) &.{ views(switcher, theme), hint } else &.{views(switcher, theme)}) },
            .{ .kind = .container, .direction = .row, .@"align" = .center, .gap = 4, .children = actions },
        }),
    };
}

fn views(switcher: []Widget, theme: Theme) Widget {
    return .{
        .name = "views",
        .kind = .{ .rect = .{ .color = theme.start_menu_search_bg, .radius = theme.radius + 2, .border_width = 1, .border_color = theme.border_soft } },
        .direction = .row,
        .@"align" = .center,
        .gap = 2,
        .padding = layout.Edges.all(2),
        .children = switcher,
    };
}

fn viewButton(name: []const u8, label: []const u8, chosen: bool, on_click: Callback, owner: ?*anyopaque) Widget {
    return .{
        .name = name,
        .kind = .{ .button = .{
            .label = label,
            .variant = if (chosen) .primary else .ghost,
            .size = .sm,
            .selected = chosen,
            .owner = owner,
            .on_click = on_click,
        } },
        .height = .{ .fixed = 26 },
    };
}

fn footerAction(name: []const u8, icon: layout.IconId, label: []const u8, on_click: Callback, owner: ?*anyopaque, available: bool) Widget {
    var button = iconButton(name, icon, label, on_click, owner);
    if (!available) button.kind.button.state = .disabled;
    return button;
}

fn iconButton(name: []const u8, icon: layout.IconId, label: []const u8, on_click: Callback, owner: ?*anyopaque) Widget {
    return .{
        .name = name,
        .kind = .{ .button = .{ .variant = .ghost, .icon = icon, .icon_scale = 0.56, .label = label, .owner = owner, .on_click = on_click } },
        .width = .{ .fixed = 32 },
        .height = .{ .fixed = 32 },
    };
}

fn withAlpha(color: [4]f32, alpha: f32) [4]f32 {
    return .{ color[0], color[1], color[2], alpha };
}

/// The first main category of a desktop entry's `Categories`, for the All
/// list ("Graphics", "System"...); empty when it names none of them.
pub fn categoryLabel(categories: []const u8) []const u8 {
    const names = .{
        .{ "AudioVideo", i18n.msg("Multimedia") }, .{ "Audio", i18n.msg("Multimedia") },
        .{ "Video", i18n.msg("Multimedia") },      .{ "Development", i18n.msg("Development") },
        .{ "Education", i18n.msg("Education") },   .{ "Game", i18n.msg("Games") },
        .{ "Graphics", i18n.msg("Graphics") },     .{ "Network", i18n.msg("Internet") },
        .{ "Office", i18n.msg("Office") },         .{ "Science", i18n.msg("Science") },
        .{ "Settings", i18n.msg("Settings") },     .{ "System", i18n.msg("System") },
        .{ "Utility", i18n.msg("Utilities") },
    };
    var words: @import("key_file").List = .{ .raw = categories };
    while (words.nextRaw()) |category| {
        inline for (names) |pair| if (std.mem.eql(u8, category, pair[0])) return pair[1].get();
    }
    return "";
}

test "category labels take the first main category" {
    try std.testing.expectEqualStrings("Graphics", categoryLabel("2DGraphics;Graphics;RasterGraphics;"));
    try std.testing.expectEqualStrings("Internet", categoryLabel("Network;WebBrowser;"));
    try std.testing.expectEqualStrings("", categoryLabel("X-Custom;"));
    try std.testing.expectEqualStrings("", categoryLabel(""));
}

/// Arrow-key movement through two grids laid out one above the other, each
/// `columns` wide: up and down keep the column, crossing between the grids.
pub const Move = enum { left, right, up, down };

pub fn gridMove(pinned: usize, recent: usize, columns: usize, from: ?usize, move: Move) ?usize {
    const total = pinned + recent;
    if (total == 0) return null;
    const cur = from orelse return 0;
    if (cur >= total) return total - 1;
    const cols = @max(columns, 1);
    const in_recent = cur >= pinned;
    const base = if (in_recent) pinned else 0;
    const len = if (in_recent) recent else pinned;
    const local = cur - base;
    const col = local % cols;
    return switch (move) {
        .left => cur -| 1,
        .right => @min(cur + 1, total - 1),
        .down => if (local + cols < len)
            cur + cols
        else if (!in_recent and (local / cols) == (len - 1) / cols and recent > 0)
            pinned + @min(col, recent - 1)
        else if (local + cols >= len and (local / cols) < (len - 1) / cols)
            base + len - 1
        else
            cur,
        .up => if (local >= cols)
            cur - cols
        else if (in_recent and pinned > 0)
            ((pinned - 1) / cols) * cols + @min(col, (pinned - 1) % cols)
        else
            cur,
    };
}

test "grid movement keeps the column and crosses between pinned and recent" {
    // 6 pinned (rows of 4: 0-3, 4-5), 5 recent (6-9, 10).
    try std.testing.expectEqual(@as(?usize, 0), gridMove(6, 5, 4, null, .down));
    try std.testing.expectEqual(@as(?usize, 4), gridMove(6, 5, 4, 0, .down));
    // From a short last row, down enters recent in the same column.
    try std.testing.expectEqual(@as(?usize, 7), gridMove(6, 5, 4, 5, .down));
    // Column 3 has no tile below in the pinned grid: go to its last tile.
    try std.testing.expectEqual(@as(?usize, 5), gridMove(6, 5, 4, 3, .down));
    try std.testing.expectEqual(@as(?usize, 10), gridMove(6, 5, 4, 6, .down));
    try std.testing.expectEqual(@as(?usize, 10), gridMove(6, 5, 4, 10, .down));
    // Up from the top recent row lands in the pinned grid's last row.
    try std.testing.expectEqual(@as(?usize, 4), gridMove(6, 5, 4, 6, .up));
    try std.testing.expectEqual(@as(?usize, 5), gridMove(6, 5, 4, 9, .up));
    try std.testing.expectEqual(@as(?usize, 1), gridMove(6, 5, 4, 1, .up));
    try std.testing.expectEqual(@as(?usize, 6), gridMove(6, 5, 4, 5, .right));
    try std.testing.expectEqual(@as(?usize, 0), gridMove(6, 5, 4, 0, .left));
    // No pins: recent alone.
    try std.testing.expectEqual(@as(?usize, 1), gridMove(0, 3, 4, 1, .up));
    try std.testing.expectEqual(@as(?usize, null), gridMove(0, 0, 4, null, .down));
}
