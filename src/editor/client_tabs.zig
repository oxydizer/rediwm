//! Editor tabs use actual negotiated server chrome or a client-owned header.
//! The existing content strip stays until a client header has really painted,
//! and remains the fallback for other decoration states or insufficient room.
const std = @import("std");
const ClientTabs = @import("ui").client_tabs;
const i18n = @import("i18n");
const tr = i18n.tr;
const main_mod = @import("main.zig");
const Client = main_mod.Client;
const client_kinetic = @import("client_kinetic.zig");

/// The protocol's limit on tabs in one commit.
const max_tabs = @import("ui").tab_strip.max_tabs;

pub fn attach(self: *Client) void {
    self.tabs.attach(self.surface, ClientTabs.handlerFor(self, @This()));
}

pub fn select(self: *Client, id: u32) void {
    client_kinetic.interrupt(self);
    const app = &self.app;
    if (app.close_tab != null) return;
    const i = app.findTab(id) orelse return;
    app.selected = i;
    app.changed();
}

pub fn close(self: *Client, id: u32) void {
    client_kinetic.interrupt(self);
    const app = &self.app;
    if (app.close_tab != null) return;
    const i = app.findTab(id) orelse return;
    app.selected = i;
    app.changed();
    app.closeSelected();
}

pub fn newTab(self: *Client) void {
    client_kinetic.interrupt(self);
    self.app.act(.new);
}

/// Moves the tab so that it ends at `index`; the selection stays on the same tab.
pub fn move(self: *Client, id: u32, index: u32) void {
    client_kinetic.interrupt(self);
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
    client_kinetic.interrupt(self);
    const app = &self.app;
    if (!app.movable() or app.tabs.items.len < 2 or app.findTab(id) == null) return;
    app.tear_tab = id;
}

/// The tab was dropped on another of this program's windows.
pub fn dropOn(from: *Client, id: u32, target: *@import("wayland").client.rediwm.TitlebarTabsV1, index: u32) void {
    const to = ClientTabs.windowFor(main_mod.open_windows.items, target) orelse return;
    if (to == from or !from.app.movable() or !to.app.movable() or to.app.closed) return;
    client_kinetic.interrupt(from);
    client_kinetic.interrupt(to);
    const tab = from.app.takeTab(id) orelse return;
    to.app.adoptTab(tab, index) catch {
        tab.deinit();
        return;
    };
}

/// The button's own press closes an open menu rather than reopening it.
pub fn leading(self: *Client, x: f64) void {
    client_kinetic.interrupt(self);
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

const ui = @import("ui");
const policy = ui.decoration_policy;
const Strip = ui.tab_strip;
const left = policy.header_tabs_left;

fn enabled(self: *const Client) bool {
    return self.app.tabs.items.len > 0 and self.app.tabs.items.len <= max_tabs and self.app.selected < self.app.tabs.items.len;
}

fn serverWanted(self: *const Client) bool {
    return self.decoration_mode.serverTabs(self.tabs.strip != null, enabled(self) and !self.fullscreen);
}

fn localWanted(self: *Client) bool {
    if (policy.tabs(self.decoration_mode, self.tabs.strip != null, enabled(self), self.fullscreen) != .client_header or self.titlebarHeight() <= 0) return false;
    var list: [max_tabs]ClientTabs.Tab = undefined;
    self.header_tabs.fitHeight(self.titlebarHeight());
    return self.header_tabs.fits(localWidth(self), self.app.stripTabs(&list), selected(self));
}

fn selected(self: *const Client) u32 {
    return @truncate(self.app.tabs.items[self.app.selected].id);
}
fn localWidth(self: *const Client) f64 {
    return policy.headerTabsWidth(self.app.w, self.headerButton(.minimize).x);
}

pub fn paintLocal(self: *Client, cr: *@import("c_gfx").cairo_t) ?Strip.Painted {
    if (!localWanted(self)) return null;
    var list: [max_tabs]ClientTabs.Tab = undefined;
    return self.header_tabs.paintHeader(cr, localWidth(self), self.titlebarHeight(), self.app.stripTabs(&list), selected(self), self.header_icon.leading(ui.cairo.scaleOf(cr)));
}

// A stale receipt cannot select a moved or closed document, or turn a tab
// click into a window drag. Its old header rectangle remains the owner.
fn liveReceipt(self: *Client) ?*const Strip.Painted {
    const receipt = if (self.header_painted) |*r| r else return null;
    if (!localWanted(self)) return null;
    var list: [max_tabs]ClientTabs.Tab = undefined;
    return if (receipt.matches(localWidth(self), @as(f64, @floatFromInt(self.titlebarHeight())), self.app.stripTabs(&list), selected(self))) receipt else null;
}

pub fn motionLocal(self: *Client, point: ?[2]f64) void {
    const next = if (liveReceipt(self)) |receipt|
        receipt.hoverKey(if (self.app.menu_open or self.app.close_tab != null) null else if (point) |p| .{ p[0] - left, p[1] } else null)
    else
        0;
    if (next == self.header_tabs.hover) return;
    self.header_tabs.hover = next;
    self.app.dirty = true;
}

fn paintedArea(self: *const Client, x: f64, y: f64) bool {
    const receipt = if (self.header_painted) |*r| r else return false;
    return x >= left and x < left + receipt.width and y >= 0 and y < receipt.height;
}

pub fn pressLocal(self: *Client, x: f64, y: f64) bool {
    if (!paintedArea(self, x, y)) return false;
    const receipt = liveReceipt(self) orelse return true;
    const action = receipt.press(x - left, y);
    if (action == .none) return false;
    if (self.app.close_tab != null) return true;
    // The menu button toggles itself; clicking another tab while a menu is
    // open only dismisses it, just like the existing content menu path.
    if (action == .leading) {
        leading(self, action.leading.x + left);
    } else if (self.app.menu_open) {
        self.app.dismissMenu();
    } else {
        self.app.cancelDrag();
        self.app.last_text_click = null;
        self.app.stripAction(action);
    }
    self.app.dirty = true;
    return true;
}

pub fn scrollLocal(self: *Client, x: f64, y: f64, amount: f64) bool {
    if (!paintedArea(self, x, y)) return false;
    const receipt = liveReceipt(self) orelse return true;
    if (self.app.close_tab == null and !self.app.menu_open) self.app.stripAction(receipt.scroll(amount));
    return true;
}

fn setPlacement(self: *Client, in_header: bool) bool {
    const app = &self.app;
    if (app.strip_in_titlebar == in_header) return false;
    app.dismissMenu();
    app.cancelDrag();
    app.last_text_click = null;
    app.strip.hover = 0;
    self.header_tabs.hover = 0;
    app.strip_in_titlebar = in_header;
    app.changed();
    return true;
}

// Called in the same render turn, before drawing the content area's view.
// A failed header paint takes the old content strip back, never hides it.
pub fn installPainted(self: *Client, receipt: ?Strip.Painted) bool {
    self.header_painted = receipt;
    const changed = setPlacement(self, serverWanted(self) or receipt != null);
    if (self.header_painted) |*painted| if (!self.app.menu_open) {
        if (painted.leadingX()) |x| self.app.menu_anchor = x + left;
    };
    return changed;
}

pub fn targetsChanged(self: *const Client, next: ?*const Strip.Painted) bool {
    const old = if (self.header_painted) |*receipt| receipt else return next != null;
    return if (next) |receipt| !old.sameTargets(receipt) else true;
}

/// Actual negotiated SSD alone publishes the protocol strip. CSD retains
/// the content strip until the client really paints its header.
pub fn sync(self: *Client) void {
    const app = &self.app;
    syncAlwaysOnTop(self);
    const server = serverWanted(self);
    const want_local = !server and localWanted(self);
    if (self.header_wanted != want_local) {
        self.header_wanted = want_local;
        app.dirty = true;
    }
    // If allocating the header layer fails, the fallback remains until a
    // later ordinary frame; do not start an idle repaint loop.
    if (server) {
        _ = setPlacement(self, true);
    } else if (!want_local and self.header_painted == null) {
        _ = setPlacement(self, false);
    }
    // The last committed client header remains the old input receipt until
    // the replacement frame actually commits. Pending resize cannot turn
    // its former tab rectangles into content or title-drag targets.
    if (self.tabs.strip == null) return;
    if (!server) {
        self.tabs.publish(&.{}, 0, false);
        return;
    }
    var list: [max_tabs]ClientTabs.Tab = undefined;
    self.tabs.publish(app.stripTabs(&list), selected(self), true);
}

test "Editor actual CSD header paint owns tabs, stable actions and body viewport" {
    const t = std.testing;
    const c = @import("c_gfx");
    // Nothing here creates or calls a Wayland proxy. The actual application
    // and Cairo painter run against an inert 800x500 image surface.
    var client: Client = .{ .display = undefined, .app = try @import("app.zig").App.init(t.io) };
    defer client.app.deinit();
    client.app.resize(800, 500);
    try client.app.newTab();
    const initial = client.app.topInset();
    try t.expect(initial > 0 and !client.app.strip_in_titlebar);
    const height = client.titlebarHeight();
    const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, 800, height + 500) orelse return error.CairoFailed;
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface) orelse return error.CairoFailed;
    defer c.cairo_destroy(cr);
    // The clip refuses all header pixels: the body strip must stay alive.
    c.cairo_save(cr);
    c.cairo_rectangle(cr, 0, @floatFromInt(height), 800, 500);
    c.cairo_clip(cr);
    try t.expect(paintLocal(&client, cr) == null);
    try t.expect(!installPainted(&client, null));
    try t.expectEqual(initial, client.app.topInset());
    c.cairo_restore(cr);
    const receipt = paintLocal(&client, cr) orelse return error.HeaderNotPainted;
    try t.expect(!client.app.strip_in_titlebar); // paint does not publish early
    try t.expect(receipt.geometry.count == 2);
    try t.expect(installPainted(&client, receipt));
    try t.expect(client.app.strip_in_titlebar);
    try t.expectEqual(@as(f64, 0), client.app.topInset());
    try t.expect(left + receipt.width + 48 <= client.headerButton(.minimize).x);
    const first = receipt.geometry.tab(0);
    try t.expect(pressLocal(&client, left + first.x + 4, first.y + first.h / 2));
    try t.expectEqual(@as(usize, 0), client.app.selected);
    // The old painted selection is stale. It cannot close another tab.
    const close_box = receipt.geometry.close(1);
    try t.expect(pressLocal(&client, left + close_box.x + close_box.w / 2, close_box.y + close_box.h / 2));
    try t.expectEqual(@as(usize, 2), client.app.tabs.items.len);
    client.fullscreen = true;
    try t.expect(paintLocal(&client, cr) == null);
    try t.expect(installPainted(&client, null));
    try t.expectEqual(initial, client.app.topInset());
}
