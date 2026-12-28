//! RediTerm's tabs on the shared strips (the titlebar's, or `ui.tab_strip` in
//! the window when the compositor cannot show them).
const c = @import("c_gfx");
const ui = @import("ui");
const App = @import("app.zig").App;
const sessions = @import("sessions.zig");
const menus = @import("menus.zig");

pub fn selectedId(self: *const App) u32 {
    return if (self.selected < self.tabs.items.len) self.tabs.items[self.selected].id else 0;
}

/// The tabs as both strips list them: the titlebar's and the window's own.
pub fn tabList(self: *const App, storage: *[sessions.max_tabs]ui.client_tabs.Tab) []const ui.client_tabs.Tab {
    for (self.tabs.items, 0..) |*tab, i| storage[i] = .{ .id = tab.id, .title = tab.name(), .attention = tab.completion_attention, .attention_kind = tab.completion_result, .progress = tab.progress };
    return storage[0..self.tabs.items.len];
}

pub fn titlebarTabHandler(self: *App) ui.client_tabs.Handler {
    // Ctrl+Tab is reserved from the compositor's switcher only while there are
    // tabs to cycle (publishTitlebarTabs).
    return ui.client_tabs.handlerFor(self, TitlebarTabs);
}

const TitlebarTabs = struct {
    pub fn select(self: *App, id: u32) void {
        menus.dismiss(self);
        self.selectTab(id);
    }

    pub fn close(self: *App, id: u32) void {
        menus.dismiss(self);
        self.closeTab(id);
    }

    pub fn newTab(self: *App) void {
        self.newTab();
    }

    pub fn move(self: *App, id: u32, index: u32) void {
        sessions.moveTab(self, id, index);
    }

    pub fn tearOff(self: *App, id: u32) void {
        self.tab_transfer = .{ .tear_off = id };
    }

    pub fn dropOn(self: *App, id: u32, target: *@import("app_kit").wayland.client.rediwm.TitlebarTabsV1, index: u32) void {
        self.tab_transfer = .{ .drop = .{ .id = id, .target = target, .index = index } };
    }

    pub fn leading(self: *App, x: f64) void {
        menus.toggleTitlebar(self, x);
    }
};

pub fn publishTitlebarTabs(self: *App, tabs: *ui.client_tabs, server_tabs: bool) void {
    tabs.reserveCycleShortcut(self.tabs.items.len >= 2);
    if (!server_tabs or selectedId(self) == 0) return tabs.publish(&.{}, 0, false);
    var storage: [sessions.max_tabs]ui.client_tabs.Tab = undefined;
    tabs.publish(tabList(self, &storage), selectedId(self), true);
}

pub fn inset(self: *const App) f64 {
    return if (self.strip_in_titlebar) 0 else ui.tab_strip.height();
}

pub fn hasSpinner(self: *App) bool {
    if (self.strip_in_titlebar and self.header_width == 0) return false;
    for (self.tabs.items) |tab| {
        if (tab.progress.state != .indeterminate) continue;
        var storage: [sessions.max_tabs]ui.client_tabs.Tab = undefined;
        return if (self.header_width > 0) self.header_strip.hasSpinner(self.header_width, tabList(self, &storage), selectedId(self)) else self.strip.hasSpinner(@floatFromInt(self.w), tabList(self, &storage), selectedId(self));
    }
    return false;
}

pub fn damageStrip(self: *App) void {
    if (self.header_width > 0) {
        self.header_dirty = true;
        self.dirty = true;
        return;
    }
    if (self.strip_in_titlebar) return;
    self.damage.add(.{ .x = 0, .y = 0, .w = self.w, .h = @intFromFloat(@ceil(inset(self))) });
    self.dirty = true;
}

fn overStrip(self: *const App, y: f64) bool {
    return y >= 0 and y < inset(self);
}

pub fn motion(self: *App, old_y: f64) void {
    if (!self.strip_in_titlebar and (overStrip(self, old_y) or overStrip(self, self.mouse_y))) {
        var storage: [sessions.max_tabs]ui.client_tabs.Tab = undefined;
        const point: ?[2]f64 = if (self.pointer_hover and !self.menu.isOpen() and overStrip(self, self.mouse_y)) .{ self.mouse_x, self.mouse_y } else null;
        if (self.strip.motion(@floatFromInt(self.w), tabList(self, &storage), selectedId(self), point)) self.damageStrip();
    }
}

pub fn headerAction(self: *App, action: ui.tab_strip.Action) void {
    if (self.closing or self.close_dialog.target != null) return;
    if (action == .none) return;
    @import("find.zig").interrupt(self);
    @import("hints.zig").close(self);
    if (action == .leading) {
        menus.toggleTitlebar(self, action.leading.x + ui.decoration_policy.header_tabs_left);
        return;
    }
    if (self.menu.isOpen()) return menus.dismiss(self);
    self.cancelDrag();
    act(self, action);
}

fn act(self: *App, action: ui.tab_strip.Action) void {
    switch (action) {
        .none => {},
        .select => |id| self.selectTab(id),
        .close => |id| self.closeTab(id),
        .new_tab => self.newTab(),
        .leading => |area| menus.toggleTitlebar(self, area.x),
    }
}

pub fn press(self: *App, primary: bool) bool {
    if (!overStrip(self, self.mouse_y)) return self.mouse_y < 0;
    if (!primary) return true;
    var storage: [sessions.max_tabs]ui.client_tabs.Tab = undefined;
    act(self, self.strip.press(@floatFromInt(self.w), tabList(self, &storage), selectedId(self), self.mouse_x, self.mouse_y));
    return true;
}

pub fn axis(self: *App, dy: f64) bool {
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
}
