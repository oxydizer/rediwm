//! The editor's tabs in the compositor's titlebar (`ui/client_tabs.zig`). The
//! strip exists only under server-side decorations; otherwise, or with more
//! tabs than the protocol carries, the window keeps drawing its own.
const std = @import("std");
const ClientTabs = @import("ui").client_tabs;
const i18n = @import("i18n");
const tr = i18n.tr;
const main_mod = @import("main.zig");
const Client = main_mod.Client;

/// The protocol's limit on tabs in one commit.
const max_tabs = @import("ui").tab_strip.max_tabs;

pub fn attach(self: *Client) void {
    self.tabs.attach(self.surface, ClientTabs.handlerFor(self, @This()));
}

pub fn select(self: *Client, id: u32) void {
    const app = &self.app;
    if (app.close_tab != null) return;
    const i = app.findTab(id) orelse return;
    app.selected = i;
    app.changed();
}

pub fn close(self: *Client, id: u32) void {
    const app = &self.app;
    if (app.close_tab != null) return;
    const i = app.findTab(id) orelse return;
    app.selected = i;
    app.changed();
    app.closeSelected();
}

pub fn newTab(self: *Client) void {
    self.app.act(.new);
}

/// Moves the tab so that it ends at `index`; the selection stays on the same tab.
pub fn move(self: *Client, id: u32, index: u32) void {
    const app = &self.app;
    if (app.close_tab != null or app.tabs.items.len == 0) return;
    const from = app.findTab(id) orelse return;
    const to = @min(@as(usize, index), app.tabs.items.len - 1);
    if (from == to) return;
    const selected_id = app.tabs.items[app.selected].id;
    const tab = app.tabs.orderedRemove(from);
    app.tabs.insertAssumeCapacity(to, tab);
    app.selected = app.findTab(selected_id) orelse 0;
    app.changed();
}

/// The strip asked for this tab in a window of its own. The event loop opens it:
/// a window cannot be made from inside an event.
pub fn tearOff(self: *Client, id: u32) void {
    const app = &self.app;
    if (!app.movable() or app.tabs.items.len < 2 or app.findTab(id) == null) return;
    app.tear_tab = id;
}

/// The tab was dropped on another of this program's windows.
pub fn dropOn(from: *Client, id: u32, target: *@import("wayland").client.rediwm.TitlebarTabsV1, index: u32) void {
    const to = ClientTabs.windowFor(main_mod.open_windows.items, target) orelse return;
    if (to == from or !from.app.movable() or !to.app.movable() or to.app.closed) return;
    const tab = from.app.takeTab(id) orelse return;
    to.app.adoptTab(tab, index) catch {
        tab.deinit();
        return;
    };
}

/// The button's own press closes an open menu rather than reopening it.
pub fn leading(self: *Client, x: f64) void {
    self.app.openMenuAt(x);
}

/// The menu's Always on Top row shows what the compositor last reported and
/// sends what the user chose; the compositor owns the state.
fn syncAlwaysOnTop(self: *Client) void {
    const app = &self.app;
    if (app.window_on_top_request) |want| {
        app.window_on_top_request = null;
        self.tabs.setAlwaysOnTop(want);
    }
    const reported = self.tabs.always_on_top;
    if (app.window_on_top == reported) return;
    // A row appearing or going would shift an open menu: close it instead.
    if (app.menu_open and (app.window_on_top == null) != (reported == null)) app.dismissMenu();
    app.window_on_top = reported;
    app.dirty = true;
}

/// Shows the strip in the titlebar or takes it back, and keeps it current.
/// Cheap to call often: an unchanged strip sends nothing.
pub fn sync(self: *Client) void {
    const app = &self.app;
    syncAlwaysOnTop(self);
    const want = self.tabs.strip != null and self.decoration_mode == .server_side and
        !self.fullscreen and app.tabs.items.len > 0 and app.tabs.items.len <= max_tabs;
    if (app.strip_in_titlebar != want) {
        app.strip_in_titlebar = want;
        app.dirty = true;
        // Sizes and the view's top depend on it.
        app.changed();
    }
    if (self.tabs.strip == null) return;
    if (!want) {
        self.tabs.publish(&.{}, 0, false);
        return;
    }
    var list: [max_tabs]ClientTabs.Tab = undefined;
    self.tabs.publish(app.stripTabs(&list), @truncate(app.tabs.items[app.selected].id), true);
}
