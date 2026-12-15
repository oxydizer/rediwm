//! Opening a running application in the start menu shows its windows and
//! window manager actions instead of launching another copy
//! (`menu_view_windows.zig` draws them). This keeps which app is open, the
//! keyboard selection, and does what the rows and buttons ask.

const std = @import("std");
const i18n = @import("i18n");
const ui = @import("ui");
const Widget = ui.layout.Widget;
const Server = @import("../Server.zig");
const Output = @import("../Output.zig");
const Toplevel = @import("../Toplevel.zig");
const auto_tiling = @import("../auto_tiling.zig");
const workspaces_mod = @import("../workspaces.zig");
const zones = @import("../hybrid_zones.zig");
const applications = @import("applications.zig");
const placeholder_match = @import("../placeholder_match.zig");
const view = @import("menu_view_windows.zig");
const menu_list = @import("menu_list.zig");
const StartMenu = @import("StartMenu.zig");

/// The application whose windows are shown; it outlives tree rebuilds.
pub const Drill = struct {
    /// Matched against the results again on every build.
    id_buf: [256]u8 = undefined,
    id_len: usize = 0,
    selected: usize = 0,
    /// Windows asked to close but not gone yet; hidden from the list.
    closing: [16]u64 = @splat(0),

    fn id(self: *const Drill) []const u8 {
        return self.id_buf[0..self.id_len];
    }

    fn isClosing(self: *const Drill, window: u64) bool {
        return std.mem.indexOfScalar(u64, &self.closing, window) != null;
    }

    fn markClosing(self: *Drill, window: u64) void {
        for (&self.closing) |*slot| if (slot.* == 0) {
            slot.* = window;
            return;
        };
        self.closing[0] = window;
    }
};

/// Whether a window counts as one of an app's open windows (the tiles'
/// status lines use the same rule).
pub fn listed(top: *Toplevel) bool {
    return top.in_world and !top.closing and !top.backend_gone and
        !@import("../TabGroup.zig").hidden(top) and !(top.live_rules.skip_taskbar orelse false);
}

pub fn belongs(top: *Toplevel, desktop_id: []const u8, wm_class: ?[]const u8) bool {
    const app = applications.appIdentity(top.appId());
    return app.len > 0 and placeholder_match.matchesAppId(app, wm_class, desktop_id);
}

/// Opens result `index`'s windows; false when it has none (launch instead).
pub fn open(menu: *StartMenu, index: usize) bool {
    if (index >= menu.model.results.len) return false;
    const result = menu.model.results[index];
    const entry = result.app_entry orelse return false;
    var iterator = menu.server.world.toplevels.iterator(.forward);
    const any = while (iterator.next()) |top| {
        if (listed(top) and belongs(top, entry.id, entry.startup_wm_class)) break true;
    } else false;
    if (!any or result.id.len > 256) return false;
    var drill: Drill = .{ .id_len = result.id.len };
    @memcpy(drill.id_buf[0..result.id.len], result.id);
    menu.drill = drill;
    menu.card_selection = null;
    menu.hover_item = null;
    menu.buildTree();
    menu.requestRepaint();
    return true;
}

pub fn close(menu: *StartMenu) void {
    if (menu.drill == null) return;
    menu.drill = null;
    menu.buildTree();
    menu.requestRepaint();
}

fn resultIndex(menu: *const StartMenu) ?usize {
    const drill = &(menu.drill orelse return null);
    for (menu.model.results, 0..) |result, i| {
        if (result.app_entry != null and std.mem.eql(u8, result.id, drill.id())) return i;
    }
    return null;
}

/// The view of the open app, or null (and the drill-down ends) when it has
/// no windows left or is gone from the results. Window ids and actions are
/// kept in the tree arena for the callbacks.
pub fn spec(menu: *StartMenu, a: std.mem.Allocator, callbacks: view.Callbacks) ?view.Spec {
    const index = resultIndex(menu) orelse {
        menu.drill = null;
        return null;
    };
    const drill = &menu.drill.?;
    const result = menu.model.results[index];
    const entry = result.app_entry.?;
    const server = menu.server;
    const spaces = &server.world.workspaces;
    const focused = @import("../ipc/handlers.zig").findFocusedToplevel(server);

    var ids: std.ArrayList(u64) = .empty;
    var windows: std.ArrayList(view.Window) = .empty;
    var focused_top: ?*Toplevel = null;
    var first_top: ?*Toplevel = null;
    var elsewhere = false;
    const here = hereWorkspace(menu);
    var iterator = server.world.toplevels.iterator(.forward);
    while (iterator.next()) |top| {
        if (!listed(top) or drill.isClosing(top.id) or !belongs(top, entry.id, entry.startup_wm_class)) continue;
        const workspace: ?u8 = if (spaces.active and top.workspace_id != 0) zones.owner(top.workspace_id) else null;
        const floating: ?bool = if (canFloat(server, top)) auto_tiling.isFloating(top) else null;
        var buf: [96]u8 = undefined;
        const detail = a.dupe(u8, view.detail(&buf, workspace, if (spaces.active and spaces.tiles(top.workspace_id)) auto_tiling.isFloating(top) else null, top.minimized, top == focused)) catch return null;
        ids.append(a, top.id) catch return null;
        windows.append(a, .{
            .title = a.dupe(u8, if (top.title().len > 0) top.title() else result.name) catch return null,
            .detail = detail,
            .focused = top == focused,
            .floating = floating,
        }) catch return null;
        if (top == focused) focused_top = top;
        if (first_top == null) first_top = top;
        if (workspace) |wanted| if (here) |h| if (wanted != h) {
            elsewhere = true;
        };
    }
    if (ids.items.len == 0) {
        menu.drill = null;
        return null;
    }

    var actions: std.ArrayList(view.ActionRow) = .empty;
    actions.append(a, .{ .action = .new_window, .label = i18n.tr("Open New Window") }) catch return null;
    if (elsewhere) actions.append(a, .{
        .action = .move_here,
        .label = i18n.allocPrint(a, i18n.tr("Move to Workspace {number}"), .{ .number = here.? }) catch return null,
    }) catch return null;
    if (splitTarget(server, focused_top orelse first_top.?) != null) actions.append(a, .{
        .action = .toggle_split,
        .label = i18n.tr("Toggle Split"),
        .hint = shortcutLabel(server, a, .toggle_split),
    }) catch return null;
    actions.append(a, .{ .action = .close_all, .label = i18n.tr("Close All Windows") }) catch return null;

    menu.drill_windows = ids.items;
    menu.drill_actions = actions.items;
    const rows = ids.items.len + actions.items.len;
    if (drill.selected >= rows) drill.selected = rows - 1;
    return .{
        .app_index = index,
        .app_name = result.name,
        .windows = windows.items,
        .actions = actions.items,
        .selected = drill.selected,
        .action_columns = if (menu.mode == .launcher) 2 else 1,
        .preview_cards = menu.mode == .start,
        .preview_band = if (menu.mode == .start) .{ .owner = menu, .paint = @import("menu_preview_band.zig").paint } else null,
        .callbacks = callbacks,
    };
}

fn hereWorkspace(menu: *StartMenu) ?u8 {
    if (!menu.server.world.workspaces.active) return null;
    const output = Output.fromWlr(menu.wlr_output) orelse return null;
    return if (output.workspace_id != 0) output.workspace_id else null;
}

/// Float/Tile works on a visible window of a tiled workspace.
fn canFloat(server: *Server, top: *Toplevel) bool {
    const spaces = &server.world.workspaces;
    return spaces.active and top.workspace_id != 0 and spaces.tiles(top.workspace_id) and
        !top.minimized and workspaces_mod.visible(top);
}

/// The window Toggle Split rotates the split of, when it is in one.
fn splitTarget(server: *Server, top: *Toplevel) ?*Toplevel {
    const spaces = &server.world.workspaces;
    if (!canFloat(server, top) or spaces.layoutOf(top.workspace_id) != .split or auto_tiling.isFloating(top)) return null;
    return top;
}

fn shortcutLabel(server: *Server, a: std.mem.Allocator, action: std.meta.Tag(@import("config").keybinds.Action)) []const u8 {
    for (server.config.activeKeybinds()) |bind| {
        if (std.meta.activeTag(bind.action) != action) continue;
        return @import("config").shortcut_save.format(a, bind) catch "";
    }
    return "";
}

pub fn find(server: *Server, id: u64) ?*Toplevel {
    var iterator = server.world.toplevels.iterator(.forward);
    while (iterator.next()) |top| if (top.id == id) return top;
    return null;
}

fn windowAt(menu: *StartMenu, index: usize) ?*Toplevel {
    if (index >= menu.drill_windows.len) return null;
    return find(menu.server, menu.drill_windows[index]);
}

fn rebuild(menu: *StartMenu) void {
    const scroll = menu.currentScrollOffset();
    menu.buildTree();
    menu.restoreScrollOffset(scroll);
    menu.requestRepaint();
}

pub fn onBack(owner: ?*anyopaque, _: usize) void {
    close(@ptrCast(@alignCast(owner orelse return)));
}

/// Focuses (or restores) the window and closes the menu.
pub fn onFocus(owner: ?*anyopaque, id: usize) void {
    const menu: *StartMenu = @ptrCast(@alignCast(owner orelse return));
    focusWindow(menu, windowAt(menu, id) orelse return);
}

pub fn focusWindow(menu: *StartMenu, top: *Toplevel) void {
    const output = Output.fromWlr(menu.wlr_output) orelse return;
    const server = menu.server;
    // Closing the menu first, as the dock's window picker does.
    output.closeStartMenu();
    if (top.minimized) top.restore() else server.world.focus(top);
    server.world.navigateTo(top, output);
}

pub fn onToggleFloat(owner: ?*anyopaque, id: usize) void {
    const menu: *StartMenu = @ptrCast(@alignCast(owner orelse return));
    const top = windowAt(menu, id) orelse return;
    if (!canFloat(menu.server, top)) return;
    auto_tiling.execute(menu.server, top, .toggle_floating);
    if (menu.drill) |*drill| drill.selected = id;
    rebuild(menu);
}

pub fn onClose(owner: ?*anyopaque, id: usize) void {
    const menu: *StartMenu = @ptrCast(@alignCast(owner orelse return));
    const top = windowAt(menu, id) orelse return;
    const window = top.id;
    // Shell windows can go away synchronously: note it before asking.
    if (menu.drill) |*drill| drill.markClosing(window);
    top.closeWindow();
    rebuild(menu);
}

pub fn onAction(owner: ?*anyopaque, id: usize) void {
    const menu: *StartMenu = @ptrCast(@alignCast(owner orelse return));
    if (id >= menu.drill_actions.len) return;
    run(menu, menu.drill_actions[id].action);
}

fn run(menu: *StartMenu, action: view.Action) void {
    const server = menu.server;
    switch (action) {
        .new_window => {
            const index = resultIndex(menu) orelse return;
            menu.launchResult(index);
        },
        .move_here => {
            const here = hereWorkspace(menu) orelse return;
            const destination = zones.active(&server.world.workspaces, here);
            for (menu.drill_windows) |window| {
                const top = find(server, window) orelse continue;
                if (zones.owner(top.workspace_id) != here) server.world.workspaces.moveTo(top, destination);
            }
            rebuild(menu);
        },
        .toggle_split => {
            const first = windowAt(menu, 0) orelse return;
            const focused = @import("../ipc/handlers.zig").findFocusedToplevel(server);
            const top = splitTarget(server, for (menu.drill_windows) |w| {
                if (focused) |window| if (window.id == w) break window;
            } else first) orelse return;
            auto_tiling.execute(server, top, .toggle_split);
            rebuild(menu);
        },
        .close_all => {
            const windows = menu.drill_windows;
            menu.drill = null;
            for (windows) |window| if (find(server, window)) |top| top.closeWindow();
            rebuild(menu);
        },
    }
}

/// Keys while an app's windows are shown: arrows move, Enter acts, Escape
/// and Left go back.
pub fn key(menu: *StartMenu, keysym: @import("xkbcommon").Keysym) bool {
    const xkb = @import("xkbcommon");
    const drill = &(menu.drill orelse return false);
    const rows = menu.drill_windows.len + menu.drill_actions.len;
    switch (keysym) {
        xkb.Keysym.Escape, xkb.Keysym.Left => close(menu),
        xkb.Keysym.Up, xkb.Keysym.Down, xkb.Keysym.Page_Up, xkb.Keysym.Page_Down, xkb.Keysym.Home, xkb.Keysym.End => {
            if (rows == 0) return true;
            const next: usize = switch (keysym) {
                xkb.Keysym.Up => drill.selected -| 1,
                xkb.Keysym.Down => @min(drill.selected + 1, rows - 1),
                xkb.Keysym.Page_Up, xkb.Keysym.Home => 0,
                else => rows - 1,
            };
            if (next == drill.selected) return true;
            drill.selected = next;
            rebuild(menu);
            ensureSelectedVisible(menu);
        },
        xkb.Keysym.Return, xkb.Keysym.KP_Enter => activate(menu),
        else => return false,
    }
    return true;
}

fn activate(menu: *StartMenu) void {
    const selected = (menu.drill orelse return).selected;
    if (selected < menu.drill_windows.len) return onFocus(menu, selected);
    const action = selected - menu.drill_windows.len;
    if (action < menu.drill_actions.len) run(menu, menu.drill_actions[action].action);
}

fn ensureSelectedVisible(menu: *StartMenu) void {
    const list = menu.resultsScroll() orelse return;
    const selected = (menu.drill orelse return).selected;
    const in_windows = selected < menu.drill_windows.len;
    const name = if (in_windows) "drill_window" else "drill_action";
    const id = if (in_windows) selected else selected - menu.drill_windows.len;
    if (@import("menu_start.zig").findRow(list, name, id)) |row| {
        ui.widgets.scroll_container.ensureVisibleChild(list, if (row.parent != list) row.parent.? else row);
    }
}

/// What the start menu shows of the open windows, hashed: a change rebuilds
/// it on the next frame (`windowsChanged`, `menu_anim.tick`).
pub fn signature(menu: *const StartMenu) u64 {
    const server = menu.server;
    var hasher = std.hash.Wyhash.init(0);
    const focused = @import("../ipc/handlers.zig").findFocusedToplevel(server);
    const drill_entry = if (resultIndex(menu)) |index| menu.model.results[index].app_entry else null;
    var iterator = server.world.toplevels.iterator(.forward);
    while (iterator.next()) |top| {
        if (!listed(top)) continue;
        hasher.update(std.mem.asBytes(&top.id));
        hasher.update(&.{ top.workspace_id, @intFromBool(top.minimized), @intFromBool(top == focused), @intFromBool(auto_tiling.isFloating(top)) });
        hasher.update(top.appId());
        // The app list shows window counts and workspaces. Titles only
        // appear in window search results or the opened app's window list.
        if (drill_entry) |entry| {
            if (!menu.drill.?.isClosing(top.id) and belongs(top, entry.id, entry.startup_wm_class)) hasher.update(top.title());
        }
    }
    if (drill_entry == null) {
        var matches: [menu_list.max_windows]*Toplevel = undefined;
        for (menu_list.matchingWindows(menu, &matches)) |top| {
            hasher.update(std.mem.asBytes(&top.id));
            hasher.update(top.title());
        }
    }
    return hasher.final();
}

/// Windows opened, closed, moved or retitled somewhere.
pub fn windowsChanged(menu: *StartMenu) void {
    menu.windows_dirty = true;
    menu.wlr_output.scheduleFrame();
}

/// From the frame tick: rebuild when what the menu shows of the windows
/// changed. A release schedules a frame to apply any deferred rebuild.
pub fn refreshIfChanged(menu: *StartMenu) void {
    if (!menu.windows_dirty or menu.dispatcher.pressed != null or menu.dispatcher.scroll_drag != null) return;
    menu.windows_dirty = false;
    if (signature(menu) == menu.windows_signature) return;
    rebuild(menu);
}

test "Start preview lists the tab group front and ordinary minimized windows" {
    var front: Toplevel = undefined;
    var other: Toplevel = undefined;
    var group: @import("../TabGroup.zig") = .{ .front = &front };
    for ([_]*Toplevel{ &front, &other }) |window| {
        window.in_world = true;
        window.closing = false;
        window.backend_gone = false;
        window.live_rules = .{};
        window.minimized = true;
        window.tab_group = &group;
    }
    try std.testing.expect(listed(&front));
    try std.testing.expect(!listed(&other));
    group.front = &other;
    try std.testing.expect(!listed(&front));
    try std.testing.expect(listed(&other));
    front.tab_group = null;
    try std.testing.expect(listed(&front));
}
