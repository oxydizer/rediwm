//! The menu's list: the All apps or a search, where a search also finds open
//! windows by title and window manager commands (`>` lists only commands).
//! Rows are numbered by position; `StartMenu.list` says what each one is,
//! and `model.selected_index` is the selected position.

const std = @import("std");
const i18n = @import("i18n");
const ui = @import("ui");
const anim = ui.anim;
const Widget = ui.layout.Widget;
const keys = @import("config").keybinds;
const Toplevel = @import("../Toplevel.zig");
const view = @import("menu_view.zig");
const commands = @import("menu_commands.zig");
const menu_windows = @import("menu_windows.zig");
const menu_start = @import("menu_start.zig");
const StartMenu = @import("StartMenu.zig");

pub const Entry = union(enum) {
    /// A result index.
    app: usize,
    /// A window id.
    window: u64,
    command: keys.Action,
};

/// Open windows and commands a search lists after the apps.
pub const max_windows = 8;
const max_commands = 5;

pub fn commandMode(menu: *const StartMenu) bool {
    return commands.commandQuery(menu.model.query.items) != null;
}

/// The centered launcher's All list sits two to a line.
pub fn twoColumns(menu: *const StartMenu) bool {
    return menu.mode == .launcher and menu.model.query.items.len == 0;
}

/// The window rows a search shows, in the same order as the list.
pub fn matchingWindows(menu: *const StartMenu, matches: *[max_windows]*Toplevel) []const *Toplevel {
    const words = std.mem.trim(u8, menu.model.query.items, " \t");
    if (words.len == 0 or commandMode(menu)) return matches[0..0];

    var iterator = menu.server.world.toplevels.iterator(.forward);
    var count: usize = 0;
    while (count < matches.len) {
        const top = iterator.next() orelse break;
        if (!menu_windows.listed(top)) continue;
        if (!commands.matches(top.title(), words) and !commands.matches(top.appId(), words)) continue;
        matches[count] = top;
        count += 1;
    }
    return matches[0..count];
}

/// Builds the list's entries and their rows, keeps the entries and each
/// row's icon (a result index) in the tree arena, and clamps the selection.
pub fn items(menu: *StartMenu, a: std.mem.Allocator, windows: *const menu_start.Windows) []view.Item {
    var entries: std.ArrayList(Entry) = .empty;
    const query = menu.model.query.items;
    if (commands.commandQuery(query)) |words| {
        for (commands.matching(menu.server, a, words, 200)) |action| entries.append(a, .{ .command = action }) catch break;
    } else {
        for (0..menu.model.results.len) |index| entries.append(a, .{ .app = index }) catch break;
        var matches: [max_windows]*Toplevel = undefined;
        for (matchingWindows(menu, &matches)) |top| entries.append(a, .{ .window = top.id }) catch break;
        const words = std.mem.trim(u8, query, " \t");
        if (words.len > 0) {
            for (commands.matching(menu.server, a, words, max_commands)) |action| entries.append(a, .{ .command = action }) catch break;
        }
    }
    menu.list = entries.items;
    menu.list_icons = a.alloc(?usize, entries.items.len) catch &.{};
    const out = a.alloc(view.Item, entries.items.len) catch return &.{};
    for (entries.items, out, 0..) |entry, *item, position| {
        item.* = switch (entry) {
            .app => |index| menu_start.itemFor(menu, windows, index, true),
            .window => |id| windowItem(menu, a, id),
            .command => |action| commandItem(menu, a, action),
        };
        item.index = position;
        if (position < menu.list_icons.len) menu.list_icons[position] = switch (entry) {
            .app => |index| index,
            .window => |id| if (menu_windows.find(menu.server, id)) |top| appOf(menu, top) else null,
            .command => null,
        };
    }
    if (menu.model.selected_index >= out.len) menu.model.selected_index = out.len -| 1;
    return out;
}

/// The result whose app a window belongs to, for its icon.
fn appOf(menu: *StartMenu, top: *Toplevel) ?usize {
    for (menu.model.results, 0..) |result, index| {
        const entry = result.app_entry orelse continue;
        if (menu_windows.belongs(top, entry.id, entry.startup_wm_class)) return index;
    }
    return null;
}

fn windowItem(menu: *StartMenu, a: std.mem.Allocator, id: u64) view.Item {
    const top = menu_windows.find(menu.server, id) orelse return .{ .index = 0, .name = "", .pinnable = false };
    const app = if (appOf(menu, top)) |index| menu.model.results[index].name else top.appId();
    const spaces = &menu.server.world.workspaces;
    var buf: [24]u8 = undefined;
    // i18n: short for workspace, as in "WS 2".
    const label = if (spaces.active and top.workspace_id != 0) i18n.fmt(&buf, i18n.tr("WS {number}"), .{ .number = @import("../hybrid_zones.zig").owner(top.workspace_id) }) catch "" else "";
    return .{
        .index = 0,
        .name = a.dupe(u8, if (top.title().len > 0) top.title() else app) catch "",
        .detail = (if (label.len > 0)
            i18n.allocPrint(a, i18n.tr("Window · {app} · {workspace}"), .{ .app = app, .workspace = label })
        else
            i18n.allocPrint(a, i18n.tr("Window · {app}"), .{ .app = app })) catch "",
        .pinnable = false,
        .fallback_icon = .maximize,
    };
}

fn commandItem(menu: *StartMenu, a: std.mem.Allocator, action: keys.Action) view.Item {
    var title_buf: [128]u8 = undefined;
    var description_buf: [256]u8 = undefined;
    return .{
        .index = 0,
        .name = a.dupe(u8, commands.title(action, &title_buf)) catch "",
        .detail = a.dupe(u8, commands.description(action, &description_buf)) catch "",
        .hint = commands.shortcut(menu.server, a, action),
        .pinnable = false,
        .fallback_icon = .keyboard,
    };
}

/// The result index of a row's app (its pin button and the dock drag act on it).
pub fn appAt(menu: *const StartMenu, position: usize) ?usize {
    if (position >= menu.list.len) return null;
    return switch (menu.list[position]) {
        .app => |index| index,
        else => null,
    };
}

/// Opens, focuses or runs what the row at `position` stands for.
pub fn activate(menu: *StartMenu, position: usize) void {
    if (position >= menu.list.len) return;
    switch (menu.list[position]) {
        .app => |index| menu.activateResult(index),
        .window => |id| if (menu_windows.find(menu.server, id)) |top| menu_windows.focusWindow(menu, top),
        .command => |action| commands.run(menu, action),
    }
}

/// Moves the selection `delta` rows, gliding the highlight.
pub fn move(menu: *StartMenu, delta: isize) void {
    const count = menu.list.len;
    if (count == 0) return;
    const current: isize = @intCast(@min(menu.model.selected_index, count - 1));
    const next: usize = @intCast(std.math.clamp(current + delta, 0, @as(isize, @intCast(count - 1))));
    if (next == menu.model.selected_index) return;
    menu.model.selected_index = next;
    menu.sel_pos.retargetTo(anim.nowMs(), @floatFromInt(next), anim.curveFor(.start_glide));
    menu.syncQueryState();
    menu.buildTree();
    ensureSelectedVisible(menu);
    menu.requestRepaint();
}

pub fn ensureSelectedVisible(menu: *StartMenu) void {
    const list = menu.resultsScroll() orelse return;
    const row = menu_start.findRow(list, "app_row", menu.model.selected_index) orelse return;
    ui.widgets.scroll_container.ensureVisibleChild(list, if (row.parent != list) row.parent.? else row);
}
