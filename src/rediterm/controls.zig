//! RediTerm's tabs on the shared strips (the titlebar's, or `ui.tab_strip` in
//! the window when the compositor cannot show them) and its menu.
const std = @import("std");
const c = @import("c_gfx");
const ui = @import("ui");
const App = @import("app.zig").App;
const sessions = @import("sessions.zig");
const tr = @import("i18n").tr;
const shell = ui.cairo;
const menu = ui.context_menu;
const Rect = menu.Rect;
pub const MenuItem = enum { new_tab, find };
const menu_items = std.enums.values(MenuItem);

fn selectedId(self: *const App) u32 {
    return if (self.selected < self.tabs.items.len) self.tabs.items[self.selected].id else 0;
}

/// The tabs as both strips list them: the titlebar's and the window's own.
fn tabList(self: *const App, storage: *[sessions.max_tabs]ui.client_tabs.Tab) []const ui.client_tabs.Tab {
    for (self.tabs.items, 0..) |*tab, i| storage[i] = .{ .id = tab.id, .title = tab.name(), .progress = tab.progress };
    return storage[0..self.tabs.items.len];
}

pub fn titlebarTabHandler(self: *App) ui.client_tabs.Handler {
    var handler = ui.client_tabs.handlerFor(self, TitlebarTabs);
    handler.cycle_shortcut = true;
    return handler;
}

const TitlebarTabs = struct {
    pub fn select(self: *App, id: u32) void {
        dismissMenu(self);
        self.selectTab(id);
    }

    pub fn close(self: *App, id: u32) void {
        dismissMenu(self);
        self.closeTab(id);
    }

    pub fn newTab(self: *App) void {
        self.newTab();
    }

    pub fn move(self: *App, id: u32, index: u32) void {
        sessions.moveTab(self, id, index);
    }

    pub fn leading(self: *App, x: f64) void {
        toggleMenu(self, x);
    }
};

pub fn publishTitlebarTabs(self: *App, tabs: *ui.client_tabs) void {
    if (!self.strip_in_titlebar or selectedId(self) == 0) return tabs.publish(&.{}, 0, false);
    var storage: [sessions.max_tabs]ui.client_tabs.Tab = undefined;
    tabs.publish(tabList(self, &storage), selectedId(self), true);
}

pub fn inset(self: *const App) f64 {
    return if (self.strip_in_titlebar) 0 else ui.tab_strip.height();
}

pub fn hasSpinner(self: *App) bool {
    if (self.strip_in_titlebar) return false;
    for (self.tabs.items) |tab| {
        if (tab.progress.state != .indeterminate) continue;
        var storage: [sessions.max_tabs]ui.client_tabs.Tab = undefined;
        return self.strip.hasSpinner(@floatFromInt(self.w), tabList(self, &storage), selectedId(self));
    }
    return false;
}

pub fn damageStrip(self: *App) void {
    if (self.strip_in_titlebar) return;
    self.damage.add(.{ .x = 0, .y = 0, .w = self.w, .h = @intFromFloat(@ceil(inset(self))) });
    self.dirty = true;
}

fn menuBox(self: *const App) Rect {
    const width = @min(menu.width, @max(1, self.w - 12));
    return .{
        .x = std.math.clamp(self.menu_x, 6, @max(6, @as(f64, @floatFromInt(self.w - width - 6)))),
        .y = inset(self) + 6,
        .w = @floatFromInt(width),
        .h = menu_items.len * menu.row_height + 2 * menu.padding,
    };
}

fn menuRow(self: *const App, item: MenuItem) Rect {
    const box = menuBox(self);
    const offset: f64 = @floatFromInt(@backingInt(item));
    return .{ .x = box.x + menu.padding, .y = box.y + menu.padding + offset * menu.row_height, .w = box.w - 2 * menu.padding, .h = menu.row_height };
}

fn menuItemAt(self: *const App) ?MenuItem {
    for (menu_items) |item| {
        if (menuRow(self, item).contains(self.mouse_x, self.mouse_y)) return item;
    }
    return null;
}

fn newTabDisabled(self: *const App) bool {
    return self.tabs.items.len == sessions.max_tabs;
}

fn damageMenu(self: *App) void {
    const box = menuBox(self);
    // Include the shared menu frame's shadow.
    self.damage.add(.around(box.x - 6, box.y - 6, box.w + 12, box.h + 15));
    self.dirty = true;
}

fn toggleMenu(self: *App, x: f64) void {
    if (self.closing or self.close_dialog.target != null) return;
    if (self.menu_open) return dismissMenu(self);
    self.cancelDrag();
    self.repeat_tab = null;
    self.menu_x = x;
    self.menu_open = true;
    self.menu_selected = null;
    damageMenu(self);
    self.damageStrip();
}

pub fn dismissMenu(self: *App) void {
    if (!self.menu_open) return;
    self.menu_open = false;
    damageMenu(self);
    self.damageStrip();
}

pub fn activateMenu(self: *App, item: MenuItem) void {
    dismissMenu(self);
    switch (item) {
        .new_tab => if (!newTabDisabled(self)) self.newTab(),
        .find => @import("find.zig").open(self),
    }
}

fn selectMenuRow(self: *App, selected: ?MenuItem) void {
    if (self.menu_selected == selected) return;
    self.menu_selected = selected;
    damageMenu(self);
}

pub fn moveMenuSelection(self: *App, backwards: bool) void {
    const next: MenuItem = if (self.menu_selected) |current| switch (current) {
        .new_tab => .find,
        .find => if (newTabDisabled(self)) .find else .new_tab,
    } else if (backwards or newTabDisabled(self)) .find else .new_tab;
    selectMenuRow(self, next);
}

fn overStrip(self: *const App, y: f64) bool {
    return y >= 0 and y < inset(self);
}

pub fn motion(self: *App, old_y: f64) void {
    if (!self.strip_in_titlebar and (overStrip(self, old_y) or overStrip(self, self.mouse_y))) {
        var storage: [sessions.max_tabs]ui.client_tabs.Tab = undefined;
        const point: ?[2]f64 = if (self.pointer_hover and !self.menu_open and overStrip(self, self.mouse_y)) .{ self.mouse_x, self.mouse_y } else null;
        if (self.strip.motion(@floatFromInt(self.w), tabList(self, &storage), selectedId(self), point)) self.damageStrip();
    }
    if (self.menu_open) selectMenuRow(self, if (self.pointer_hover) menuItemAt(self) else null);
}

fn act(self: *App, action: ui.tab_strip.Action) void {
    switch (action) {
        .none => {},
        .select => |id| self.selectTab(id),
        .close => |id| self.closeTab(id),
        .new_tab => self.newTab(),
        .leading => |r| toggleMenu(self, r.x),
    }
}

pub fn press(self: *App, primary: bool) bool {
    if (self.menu_open) {
        const item = if (primary) menuItemAt(self) else null;
        if (item) |selected| activateMenu(self, selected) else dismissMenu(self);
        return true;
    }
    if (!overStrip(self, self.mouse_y)) return self.mouse_y < 0;
    if (!primary) return true;
    var storage: [sessions.max_tabs]ui.client_tabs.Tab = undefined;
    act(self, self.strip.press(@floatFromInt(self.w), tabList(self, &storage), selectedId(self), self.mouse_x, self.mouse_y));
    return true;
}

pub fn axis(self: *App, dy: f64) bool {
    if (self.menu_open) return true;
    if (!overStrip(self, self.mouse_y)) return self.mouse_y < 0;
    var storage: [sessions.max_tabs]ui.client_tabs.Tab = undefined;
    act(self, self.strip.scroll(@floatFromInt(self.w), tabList(self, &storage), selectedId(self), dy));
    return true;
}

pub fn render(self: *App, cr: *c.cairo_t) void {
    if (!self.strip_in_titlebar) {
        var storage: [sessions.max_tabs]ui.client_tabs.Tab = undefined;
        self.strip.paint(cr, @floatFromInt(self.w), tabList(self, &storage), selectedId(self), .{ .icon = .more });
    }
    if (self.menu_open) {
        const box = menuBox(self);
        if (!shell.clipTouches(cr, .{ .x = @floatCast(box.x - 6), .y = @floatCast(box.y - 6), .w = @floatCast(box.w + 12), .h = @floatCast(box.h + 15) })) return;
        menu.frame(cr, box, true);
        menu.row(cr, menuRow(self, .new_tab), .{
            .label = tr("New tab"),
            .hint = "CTRL+SHIFT+T",
            .icon = .plus,
            .selected = self.menu_selected == .new_tab,
            .disabled = newTabDisabled(self),
        }, true);
        menu.row(cr, menuRow(self, .find), .{
            .label = tr("Find"),
            .hint = "CTRL+SHIFT+F",
            .icon = .search,
            .selected = self.menu_selected == .find,
        }, true);
    }
}
