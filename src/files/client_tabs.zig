//! Files' folder tabs in the compositor's titlebar (`ui/client_tabs.zig`). The
//! strip exists only under server-side decorations and outside a file chooser;
//! otherwise Files has no tabs to show, and the tab keys do nothing.
const std = @import("std");
const ClientTabs = @import("ui").client_tabs;
const Client = @import("Client.zig");
const app_tabs = @import("app_tabs.zig");
const main_mod = @import("main.zig");

pub fn attach(self: *Client) void {
    self.tabs.attach(self.surface, ClientTabs.handlerFor(self, @This()));
}

pub fn select(self: *Client, id: u32) void {
    const i = self.app.findFolderTab(id) orelse return;
    self.app.switchTab(i);
}

pub fn close(self: *Client, id: u32) void {
    const i = self.app.findFolderTab(id) orelse return;
    self.app.closeTab(i);
}

pub fn newTab(self: *Client) void {
    self.app.newTab();
}

pub fn move(self: *Client, id: u32, index: u32) void {
    const from = self.app.findFolderTab(id) orelse return;
    self.app.moveTab(from, index);
}

/// The strip asked for this tab in a window of its own. The event loop opens it:
/// a window cannot be made from inside an event.
pub fn tearOff(self: *Client, id: u32) void {
    const app = &self.app;
    if (!app.movable() or app.tabs.items.len < 2 or app.findFolderTab(id) == null) return;
    app.tear_tab = id;
}

/// The tab was dropped on another of this program's windows. A window whose
/// last tab goes closes; the event loop sees to that.
pub fn dropOn(from: *Client, id: u32, target: *@import("wayland").client.rediwm.TitlebarTabsV1, index: u32) void {
    const to = ClientTabs.windowFor(main_mod.open_windows.items, target) orelse return;
    if (to == from or !from.app.movable() or !to.app.movable() or to.app.closed) return;
    const tab = from.app.takeTab(id) orelse return;
    to.app.adoptTab(tab, index) catch {
        to.app.discardTab(tab);
        return;
    };
}

/// The application icon in the titlebar opens the application menu under it.
pub fn leading(self: *Client, x: f64) void {
    self.app.toggleAppMenu(x);
}

/// The application menu's Always on Top row shows what the compositor last
/// reported and sends what the user chose; the compositor owns the state.
fn syncAlwaysOnTop(self: *Client) void {
    const app = &self.app;
    if (app.window_on_top_request) |want| {
        app.window_on_top_request = null;
        self.tabs.setAlwaysOnTop(want);
    }
    const reported = self.tabs.always_on_top;
    if (app.window_on_top == reported) return;
    // A row appearing or going would shift an open menu: close it instead.
    if (app.menu == .app and (app.window_on_top == null) != (reported == null)) app.dismissMenu();
    app.window_on_top = reported;
    app.dirty = true;
}

/// Shows the strip in the titlebar or takes it back, and keeps it current.
/// Cheap to call often: an unchanged strip sends nothing.
pub fn sync(self: *Client) void {
    const app = &self.app;
    syncAlwaysOnTop(self);
    const want = self.tabs.strip != null and self.decoration_mode == .server_side and app.chooser == null;
    app.tabs_visible = want;
    if (self.tabs.strip == null) return;
    if (!want) {
        self.tabs.publish(&.{}, 0, false);
        return;
    }
    app.ensureTabs();
    var list: [app_tabs.max_tabs]ClientTabs.Tab = undefined;
    const count = @min(app.tabs.items.len, app_tabs.max_tabs);
    for (app.tabs.items[0..count], 0..) |tab, i| {
        const title = app.tabTitle(i);
        list[i] = .{ .id = @truncate(tab.id), .title = if (std.unicode.utf8ValidateSlice(title)) title else "?" };
    }
    self.tabs.publish(list[0..count], @truncate(app.tabs.items[@min(app.tab_selected, count - 1)].id), true);
}
