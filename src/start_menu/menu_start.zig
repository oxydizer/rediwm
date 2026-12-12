//! The start menu and the centred launcher: gathers pins, recents, the list
//! (`menu_list.zig`) and each app's open windows into a `menu_view.Spec`,
//! and handles the two views, tile keyboard movement and the hover buttons.
//! The launcher is the same menu, wider (6 columns, All two by two).

const std = @import("std");
const i18n = @import("i18n");
const ui = @import("ui");
const Widget = ui.layout.Widget;
const Toplevel = @import("../Toplevel.zig");
const applications = @import("applications.zig");
const placeholder_match = @import("../placeholder_match.zig");
const panel = @import("panel.zig");
const view = @import("menu_view.zig");
const search = @import("search.zig");
const StartMenu = @import("StartMenu.zig");
const menu_windows = @import("menu_windows.zig");
const menu_list = @import("menu_list.zig");

pub const View = enum { home, all };

pub fn showingHome(menu: *const StartMenu) bool {
    return menu.view == .home and menu.model.query.items.len == 0;
}

pub fn build(menu: *StartMenu) void {
    _ = menu.tree_arena.reset(.retain_capacity);
    const a = menu.tree_arena.allocator();
    const results = menu.model.results;

    var windows = Windows.collect(menu, a);
    const width = menu.layoutWidth();
    const columns = columnsFor(menu, width);
    var spec: view.Spec = .{
        .width = width,
        .columns = columns,
        .view = if (menu.view == .home) .home else .all,
        .query = menu.model.query.items,
        .cursor = menu.query_cursor,
        .anchor = menu.query_anchor,
        .loading = menu.model.isLoading(),
        .error_msg = menu.model.error_msg,
        .tab_hint = menu.mode == .launcher,
        .placeholder = if (menu.mode == .launcher) i18n.tr("Search apps, open windows, or > commands…") else null,
        .callbacks = callbacks(menu),
    };

    menu.list = &.{};
    menu.list_icons = &.{};
    menu.tile_indices = &.{};
    menu.pinned_count = 0;
    menu.drill_windows = &.{};
    menu.drill_actions = &.{};
    if (menu.drill != null) spec.windows = menu_windows.spec(menu, a, .{
        .back = menu_windows.onBack,
        .focus = menu_windows.onFocus,
        .toggle_float = menu_windows.onToggleFloat,
        .close = menu_windows.onClose,
        .action = menu_windows.onAction,
    });
    if (spec.windows != null) {
        menu.card_selection = null;
        menu.hover_item = null;
    } else if (showingHome(menu)) {
        const history = &menu.server.launcher_history;
        const indices = a.alloc(usize, results.len) catch return;
        menu.pinned_count = history.resolve(results, true, indices);
        // Twelve recents: three rows of four, two of six.
        const recent_limit = if (menu.mode == .launcher) columns * 2 else columns * 3;
        const recent_count = history.resolve(results, false, indices[menu.pinned_count..][0..@min(recent_limit, results.len - menu.pinned_count)]);
        menu.tile_indices = indices[0 .. menu.pinned_count + recent_count];
        const items = a.alloc(view.Item, menu.tile_indices.len) catch return;
        for (menu.tile_indices, items) |index, *item| item.* = itemFor(menu, &windows, index, false);
        spec.pinned = items[0..menu.pinned_count];
        spec.recent = items[menu.pinned_count..];
        if (menu.card_selection) |selected| {
            if (selected >= items.len) menu.card_selection = if (items.len > 0) items.len - 1 else null;
        }
        spec.selected_tile = menu.card_selection;
    } else {
        menu.card_selection = null;
        spec.rows = menu_list.items(menu, a, &windows);
        spec.selected_row = if (spec.rows.len > 0) menu.model.selected_index else null;
        spec.two_column_rows = menu_list.twoColumns(menu);
    }
    // Tiles keep icons by result index, rows by position.
    menu.visible_icon_ids = a.alloc(?u64, @max(results.len, menu.list.len)) catch return;
    @memset(menu.visible_icon_ids, null);

    const palette = panelPalette(menu);
    menu.root = view.build(a, spec, palette) catch return;
    // Hover buttons outlive a rebuild (a pin click rebuilds under the pointer).
    if (menu.hover_item) |index| {
        if (findItem(&menu.root, index)) |item| view.revealActions(item, actionsFor(menu, index), callbacks(menu));
    }
}

pub fn panelPalette(menu: *StartMenu) ui.theme.Theme {
    var palette = panel.menuPalette();
    // Projected out of the start button, the panel takes the projection's
    // one background opacity, as popups do, so the beam shows through; a
    // background material replaces the fill altogether.
    const projected = menu.mode == .start and @import("../effects/laser_scene.zig").enabled(menu.server, .start);
    const popup_style = @import("../popup_style.zig");
    var surface: popup_style.Surface = if (projected) .{ .projected = true, .alpha = @import("../effects/laser_scene.zig").surfaceAlpha(menu.server) } else .{};
    surface.material = @import("../effects/material_scene.zig").current(menu.server) != null;
    palette.start_menu_bg[3] = popup_style.rootAlpha(surface, palette.start_menu_bg[3]);
    return palette;
}

pub fn columnsFor(menu: *const StartMenu, width: f32) usize {
    // 4 at the start menu's design width, 6 at the launcher's; wider menus
    // (a theme's own width) get more.
    const pitch: f32 = if (menu.mode == .launcher) 120 else 100;
    return std.math.clamp(@as(usize, @intFromFloat(@floor((width - 2 * view.body_pad_x) / pitch))), 4, 8);
}

fn callbacks(menu: *StartMenu) view.Callbacks {
    return .{
        .owner = menu,
        .open_tile = StartMenu.onCardClick,
        .open_row = StartMenu.onRowClick,
        .toggle_pin = StartMenu.onPinClick,
        .forget = onForgetClick,
        .show_home = onShowHome,
        .show_all = onShowAll,
        .settings = StartMenu.onSettingsButtonClick,
        .power = StartMenu.onPowerButtonClick,
        .query_changed = StartMenu.onQueryChanged,
        .highlights = StartMenu.paintHighlights,
    };
}

pub fn itemFor(menu: *StartMenu, windows: *const Windows, index: usize, in_list: bool) view.Item {
    const result = menu.model.results[index];
    const entry = result.app_entry;
    return .{
        .index = index,
        .name = result.name,
        // The All list names a category; search results say what the app is.
        .detail = if (!in_list) "" else if (menu.model.query.items.len == 0 and entry != null)
            categoryDetail(menu, entry.?.categories)
        else
            result.description,
        .pinned = menu.server.launcher_history.pinned(result.id),
        .pinnable = entry != null,
        .running = if (entry) |found| windows.of(found.id, found.startup_wm_class) else .{},
        .fallback_icon = if (result.is_settings) .settings else .generic,
    };
}

fn categoryDetail(menu: *StartMenu, categories: []const u8) []const u8 {
    const label = view.categoryLabel(categories);
    if (label.len == 0) return "";
    return std.fmt.allocPrint(menu.tree_arena.allocator(), "· {s}", .{label}) catch "";
}

/// The open windows' app ids and workspaces, gathered once per build.
pub const Windows = struct {
    ids: []const []const u8 = &.{},
    workspaces: []const u8 = &.{},
    use_workspaces: bool = false,

    fn collect(menu: *StartMenu, a: std.mem.Allocator) Windows {
        var ids: std.ArrayList([]const u8) = .empty;
        var workspaces: std.ArrayList(u8) = .empty;
        var iterator = menu.server.world.toplevels.iterator(.forward);
        while (iterator.next()) |top| {
            if (!top.in_world or top.closing or top.backend_gone) continue;
            if (top.live_rules.skip_taskbar orelse false) continue;
            const id = applications.appIdentity(top.appId());
            if (id.len == 0) continue;
            ids.append(a, id) catch break;
            workspaces.append(a, @import("../hybrid_zones.zig").owner(top.workspace_id)) catch break;
        }
        return .{ .ids = ids.items, .workspaces = workspaces.items, .use_workspaces = menu.server.world.workspaces.active };
    }

    fn of(self: *const Windows, desktop_id: []const u8, wm_class: ?[]const u8) view.Running {
        var running: view.Running = .{};
        var workspace: ?u8 = null;
        var shared = true;
        for (self.ids, self.workspaces) |id, shown_on| {
            if (!placeholder_match.matchesAppId(id, wm_class, desktop_id)) continue;
            running.windows += 1;
            if (workspace) |w| {
                if (w != shown_on) shared = false;
            } else workspace = shown_on;
        }
        if (self.use_workspaces and shared) if (workspace) |w| {
            if (w != 0) running.workspace = w;
        };
        return running;
    }
};

fn findItem(widget: *Widget, index: usize) ?*Widget {
    if (widget.kind == .row and widget.kind.row.id == index and view.itemOf(widget) == widget) return widget;
    for (widget.children) |*child| if (findItem(child, index)) |hit| return hit;
    return null;
}

/// The row named `name` with id `id`, anywhere under `widget`.
pub fn findRow(widget: *Widget, name: []const u8, id: usize) ?*Widget {
    if (widget.kind == .row and widget.kind.row.id == id and std.mem.eql(u8, widget.name orelse "", name)) return widget;
    for (widget.children) |*child| if (findRow(child, name, id)) |hit| return hit;
    return null;
}

/// A tile's id is its result index; a row's is its position in the list.
fn actionsFor(menu: *StartMenu, item_id: usize) ?view.Actions {
    const index = if (showingHome(menu)) item_id else menu_list.appAt(menu, item_id) orelse return null;
    if (index >= menu.model.results.len) return null;
    const result = menu.model.results[index];
    if (result.app_entry == null) return null;
    return .{
        .index = index,
        .pinned = menu.server.launcher_history.pinned(result.id),
        .forgettable = showingHome(menu),
    };
}

/// Shows the Pin / Remove buttons of the tile or row under the pointer and
/// hides the last one's. Called after every pointer motion.
pub fn syncHoverItem(menu: *StartMenu) void {
    const hovered = if (menu.dispatcher.hovered) |w| view.itemOf(w) else null;
    const index: ?usize = if (hovered) |item| item.kind.row.id else null;
    if (index == menu.hover_item) return;
    // Keep a pressed item's buttons until the release decides the click.
    if (menu.dispatcher.pressed) |pressed| {
        if (menu.hover_item) |old| if (view.itemOf(pressed)) |item| if (item.kind.row.id == old) return;
    }
    if (menu.hover_item) |old| if (findItem(&menu.root, old)) |item| view.revealActions(item, null, callbacks(menu));
    menu.hover_item = index;
    if (hovered) |item| view.revealActions(item, actionsFor(menu, index.?), callbacks(menu));
    menu.requestWidgetRepaint();
}

pub fn clearHoverItem(menu: *StartMenu) void {
    if (menu.hover_item == null) return;
    if (findItem(&menu.root, menu.hover_item.?)) |item| view.revealActions(item, null, callbacks(menu));
    menu.hover_item = null;
    menu.requestWidgetRepaint();
}

/// The model's category follows the view: All leaves Settings to the footer's
/// button, while Pinned & Recent and any search include it.
pub fn syncCategory(menu: *StartMenu) void {
    const wanted: search.Category = if (menu.view == .all and menu.model.query.items.len == 0) .apps else .all;
    const snap = menu.server.start_menu_catalog.retainSnapshot();
    defer snap.release();
    menu.model.setCategorySnapshot(wanted, snap) catch {};
}

pub fn setView(menu: *StartMenu, next: View) void {
    if (menu.view == next and menu.drill == null) return;
    menu.view = next;
    menu.drill = null;
    menu.card_selection = null;
    menu.hover_item = null;
    syncCategory(menu);
    menu.buildTree();
    menu.requestRepaint();
}

pub fn onShowHome(owner: ?*anyopaque, _: usize) void {
    setView(@ptrCast(@alignCast(owner orelse return)), .home);
}

pub fn onShowAll(owner: ?*anyopaque, _: usize) void {
    setView(@ptrCast(@alignCast(owner orelse return)), .all);
}

pub fn onForgetClick(owner: ?*anyopaque, id: usize) void {
    const menu: *StartMenu = @ptrCast(@alignCast(owner orelse return));
    if (id >= menu.model.results.len) return;
    menu.server.launcher_history.forget(menu.server, menu.model.results[id].id);
    menu.hover_item = null;
    const scroll = menu.currentScrollOffset();
    menu.buildTree();
    menu.restoreScrollOffset(scroll);
    menu.requestRepaint();
}

/// Arrow keys over the tiles; true when the key was used.
pub fn moveTile(menu: *StartMenu, move: view.Move) bool {
    if (!showingHome(menu)) return false;
    const recent = menu.tile_indices.len - menu.pinned_count;
    const next = view.gridMove(menu.pinned_count, recent, columnsFor(menu, menu.layoutWidth()), menu.card_selection, move) orelse return true;
    if (menu.card_selection == next) return true;
    menu.card_selection = next;
    const scroll = menu.currentScrollOffset();
    menu.buildTree();
    menu.restoreScrollOffset(scroll);
    if (findItem(&menu.root, menu.tile_indices[next])) |tile| {
        if (menu.resultsScroll()) |list| ui.widgets.scroll_container.ensureVisibleChild(list, tile.parent orelse tile);
    }
    menu.requestRepaint();
    return true;
}

pub fn activateTile(menu: *StartMenu) bool {
    if (!showingHome(menu)) return false;
    const selected = menu.card_selection orelse return true;
    if (selected < menu.tile_indices.len) menu.activateResult(menu.tile_indices[selected]);
    return true;
}

/// Escape clears a search first, and closes the menu only when there is none.
pub fn clearQuery(menu: *StartMenu) bool {
    if (menu.model.query.items.len == 0) return false;
    const snap = menu.server.start_menu_catalog.retainSnapshot();
    defer snap.release();
    menu.model.setQuerySnapshot("", snap) catch {};
    menu.query_cursor = 0;
    menu.query_anchor = null;
    syncCategory(menu);
    menu.buildTree();
    menu.requestRepaint();
    return true;
}
