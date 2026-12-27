//! Files' folder tabs in the compositor's titlebar (`ui/client_tabs.zig`). The
//! strip exists only under server-side decorations and outside a file chooser;
//! otherwise an application-owned titlebar paints the same local strip.
const std = @import("std");
const c = @import("c_gfx");
const policy = @import("ui").decoration_policy;
const header_left = policy.header_tabs_left;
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

/// Real client-side titlebar ownership only. Choosers and standalone
/// conflict dialogs have no folder tabs; never invent server-side support.
pub fn local(self: *const Client) bool {
    return policy.tabs(self.decoration_mode, self.tabs.strip != null, self.app.chooser == null and !self.app.conflict_host, false) == .client_header;
}

fn listTabs(self: *Client, list: *[app_tabs.max_tabs]ClientTabs.Tab) []const ClientTabs.Tab {
    const app = &self.app;
    const count = @min(app.tabs.items.len, app_tabs.max_tabs);
    for (app.tabs.items[0..count], 0..) |tab, i| {
        const title = app.tabTitle(i);
        list[i] = .{ .id = @truncate(tab.id), .title = if (std.unicode.utf8ValidateSlice(title)) title else "?" };
    }
    return list[0..count];
}

fn selected(self: *const Client) u32 {
    return if (self.app.tab_selected < self.app.tabs.items.len) @truncate(self.app.tabs.items[self.app.tab_selected].id) else 0;
}

fn width(self: *Client) f64 {
    const h = self.titlebarHeight();
    self.csd_tabs.fitHeight(h);
    const controls_left = @as(f64, @floatFromInt(@max(0, self.app.w - @min(h, 32))));
    return policy.headerTabsWidth(self.app.w, controls_left);
}

/// Opt-in finite receipts, with no titles, paths, text or key values.
pub fn trace(self: *Client, comptime fmt: []const u8, args: anytype) void {
    if (self.csd_trace_budget == 0) return;
    self.csd_trace_budget -= 1;
    std.debug.print("files-csd " ++ fmt ++ "\n", args);
}

pub fn paintLocal(self: *Client, cr: *c.cairo_t) bool {
    const header_h = self.titlebarHeight();
    // A body-only clipped repaint cannot retire the already painted strip.
    if (!@import("ui").cairo.clipTouches(cr, .{ .x = 0, .y = 0, .w = @floatFromInt(self.app.w), .h = @floatFromInt(header_h) })) return false;
    self.csd_painted = null;
    if (!local(self) or selected(self) == 0) return false;
    var list: [app_tabs.max_tabs]ClientTabs.Tab = undefined;
    const w = width(self);
    const tabs = listTabs(self, &list);
    const fits = self.csd_tabs.fits(w, tabs, selected(self));
    if (!fits) {
        trace(self, "paint count={d} width={d:.1} height={d} fits=0 painted=0", .{ tabs.len, w, header_h });
        return false;
    }
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_translate(cr, header_left, 0);
    var receipt: @import("ui").tab_strip.Painted = undefined;
    const painted = self.csd_tabs.paintRecorded(cr, w, tabs, selected(self), .{ .icon = .more }, &receipt);
    trace(self, "paint count={d} width={d:.1} height={d} fits=1 painted={d}", .{ tabs.len, w, header_h, @intFromBool(painted) });
    if (!painted) return false;
    self.csd_painted = receipt;
    return true;
}

fn liveReceipt(self: *Client) ?*const @import("ui").tab_strip.Painted {
    const receipt = if (self.csd_painted) |*r| r else return null;
    if (!local(self) or selected(self) == 0) return null;
    var list: [app_tabs.max_tabs]ClientTabs.Tab = undefined;
    return if (receipt.matches(width(self), @floatFromInt(self.titlebarHeight()), listTabs(self, &list), selected(self))) receipt else null;
}

pub fn motionLocal(self: *Client, point: ?[2]f64) void {
    const hover = if (liveReceipt(self)) |receipt|
        receipt.hoverKey(if (point) |p| .{ p[0] - header_left, p[1] } else null)
    else
        0;
    if (hover == self.csd_tabs.hover) return;
    self.csd_tabs.hover = hover;
    self.app.invalidate();
}

/// Use only the strip that was actually painted. A stale rectangle consumes
/// the press instead of starting a window move or acting on a different tab.
pub fn pressLocal(self: *Client, x: f64, y: f64) bool {
    const old = if (self.csd_painted) |*receipt| receipt else return false;
    if (x < header_left or x >= header_left + old.width or y < 0 or y >= old.height) return false;
    const receipt = liveReceipt(self) orelse return true;
    if (self.app.dialog != null) return true;
    switch (receipt.press(x - header_left, y)) {
        .none => return false,
        .select => |id| select(self, id),
        .close => |id| close(self, id),
        .new_tab => newTab(self),
        .leading => |box| leading(self, box.x + header_left),
    }
    self.app.invalidate();
    return true;
}

/// Both actual titlebar owners use stable folder IDs and the same actions.
pub fn sync(self: *Client) void {
    const app = &self.app;
    syncAlwaysOnTop(self);
    const server = self.decoration_mode.serverTabs(self.tabs.strip != null, app.chooser == null);
    const client = local(self);
    const visible = server or client;
    const changed = app.tabs_visible != visible;
    if (changed) {
        app.tabs_visible = visible;
        app.invalidate();
    }
    if (visible) app.ensureTabs();
    if (self.csd_trace_budget != 0 and (changed or !self.csd_trace_synced)) {
        self.csd_trace_synced = true;
        trace(self, "sync mode={s} decoration={d} strip={d} chooser={d} conflict={d} local={d} server={d} visible={d} count={d}", .{
            @tagName(self.decoration_mode),    @intFromBool(self.decoration_manager != null), @intFromBool(self.tabs.strip != null),
            @intFromBool(app.chooser != null), @intFromBool(app.conflict_host),               @intFromBool(client),
            @intFromBool(server),              @intFromBool(visible),                         app.tabs.items.len,
        });
    }
    if (self.tabs.strip == null) return;
    if (!server or selected(self) == 0) {
        self.tabs.publish(&.{}, 0, false);
        return;
    }
    var list: [app_tabs.max_tabs]ClientTabs.Tab = undefined;
    self.tabs.publish(listTabs(self, &list), selected(self), true);
}
