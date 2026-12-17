//! Pointer and keyboard input, pasting and find.

const std = @import("std");
const i18n = @import("i18n");
const tr = i18n.tr;
const c = @import("c_gfx");
const theme = @import("ui").theme;
const scrollbar = @import("ui").widgets.scrollbar;
const input = @import("ui").input;
const a = std.heap.c_allocator;
const app_mod = @import("app.zig");
const App = app_mod.App;
const status_h = app_mod.status_h;
const recent = @import("app_recent.zig");

/// The byte offset nearest a point given relative to the text origin.
pub fn indexAt(self: *App, x: f64, y: f64) usize {
    return self.port().indexAt(x, y);
}

pub fn handleMotion(self: *App, x: f64, y: f64) void {
    const previous_hover = self.hoverTarget();
    const old_x = self.px;
    const old_y = self.py;
    self.px = x;
    self.py = y;
    if (self.proximityChanged(old_x, old_y, x, y)) self.glow_dirty = true;
    if (self.menu_open) {
        if (recent.hit(self, x, y)) |row| {
            if (self.sub_selected != row or self.menu_selected != app_mod.recent_row) self.dirty = true;
            self.sub_selected = row;
            self.menu_selected = app_mod.recent_row;
            return;
        }
        // Inside the submenu but between rows: keep what is open.
        if (recent.contains(self, x, y)) return;
        const hovered = self.menuHit(x, y);
        if (hovered != self.menu_selected or self.sub_selected != null) {
            self.menu_selected = hovered;
            self.sub_selected = null;
            self.dirty = true;
        }
        // Moving along the menu opens the submenu on its row and closes it on any other.
        if (hovered) |row| {
            const want = row == app_mod.recent_row and self.recentEnabled();
            if (want != self.sub_open) {
                self.sub_open = want;
                self.dirty = true;
            }
        }
        return;
    }
    if (self.search_dragging) {
        @import("app_paste.zig").invalidate(self);
        @import("app_search.zig").dragSearch(self);
        return;
    }
    if (self.old_dragging) {
        if (y < self.viewTop()) self.port().scrollBy(-18) else if (y > self.viewTop() + self.viewHeight()) self.port().scrollBy(18);
        @import("compare_view.zig").dragOld(self, x, y);
    }
    if (self.dragging) {
        const tab = self.current();
        if (y < self.viewTop()) self.port().scrollBy(-18) else if (y > self.viewTop() + self.viewHeight()) self.port().scrollBy(18);
        if (x < self.textOriginX()) return;
        const text_x = x - self.textOriginX() + tab.scroll_x;
        const pos = self.indexAt(text_x, y - self.viewTop());
        if (self.drag_word) |initial| {
            const range = tab.doc.wordRange(self.port().characterAt(text_x, y - self.viewTop()));
            const backwards = pos < initial[0];
            tab.doc.anchor = if (backwards) initial[1] else initial[0];
            tab.doc.cursor = if (backwards) range[0] else @max(initial[1], range[1]);
        } else tab.doc.move(pos, true);
        self.changed();
    }
    if (self.scroll_drag.active) {
        if (self.scrollbarGeometry()) |bar| self.seekScroll(self.scroll_drag.offsetAt(bar, @floatCast(x), @floatCast(y)));
        self.dirty = true;
    }
    if (!std.meta.eql(previous_hover, self.hoverTarget())) self.dirty = true;
    self.stripMotion();
}

pub fn handleButton(self: *App, code: u32, pressed: bool) void {
    if (pressed) @import("app_paste.zig").invalidate(self);
    if (code != 0x110) {
        if (pressed) @import("app_search.zig").interruptSearchClicks(self);
        return;
    }
    if (pressed) self.caret_activity +%= 1;
    if (!pressed) {
        self.cancelDrag();
        return;
    }
    const search_control = if (!self.menu_open and self.close_tab == null) self.searchHit(self.px, self.py) else null;
    if (search_control == null or search_control.? != self.search_focus) @import("app_search.zig").interruptSearchClicks(self);
    self.cancelDrag();
    const last_click = self.last_text_click;
    self.last_text_click = null;
    self.caret_snap = true;
    if (self.close_tab != null) {
        if (self.operation == null) if (self.closeFooter().hit(self.px, self.py)) |action| {
            switch (action) {
                .cancel => {
                    self.close_tab = null;
                    self.close_all = false;
                },
                .discard => self.finishClose(),
                .save => self.save(false),
            }
            self.dirty = true;
        };
        return;
    }
    if (self.menu_open) {
        if (recent.hit(self, self.px, self.py)) |row| {
            recent.activate(self, row);
            return;
        }
        if (recent.contains(self, self.px, self.py)) return;
        const row = self.menuHit(self.px, self.py);
        if (row == app_mod.recent_row) {
            // Opening a submenu is not choosing a command: the menu stays.
            if (self.recentEnabled()) self.sub_open = true;
            self.dirty = true;
            return;
        }
        self.dismissMenu();
        if (row) |i| self.act(@import("app_paint.zig").menuAction(i));
        return;
    }
    if (self.py < 0) return;
    if (self.py < self.topInset()) {
        var storage: [@import("ui").tab_strip.max_tabs]@import("ui").client_tabs.Tab = undefined;
        self.stripAction(self.strip.press(@floatFromInt(self.w), self.stripTabs(&storage), @truncate(self.current().id), self.px, self.py));
    } else if (@import("compare_view.zig").headerHit(self, self.px, self.py)) |control| {
        @import("compare_view.zig").act(self, control);
    } else if (search_control) |control| {
        @import("app_search.zig").pressSearch(self, control);
    } else if (self.py >= self.viewTop() and self.py < @as(f64, @floatFromInt(self.h)) - status_h) {
        if (self.px > @as(f64, @floatFromInt(self.w)) - scrollbar.gutter(theme.global.scrollbar_width)) {
            if (self.scrollbarGeometry()) |bar| {
                const scroll = self.scrollOffset();
                if (scrollbar.press(bar, @floatCast(self.px), @floatCast(self.py), scroll)) |action| {
                    switch (action) {
                        .grab => self.scroll_drag.begin(bar, @floatCast(self.px), @floatCast(self.py), scroll),
                        .page => |offset| self.seekScroll(offset),
                    }
                    self.dirty = true;
                }
            }
            return;
        }
        const text_y = self.py - self.viewTop();
        if (@import("compare_view.zig").overOld(self, self.px, self.py)) {
            @import("compare_view.zig").pressOld(self, self.px, self.py);
            return;
        }
        if (self.px < self.textOriginX()) return;
        @import("compare_view.zig").leaveOld(self);
        self.find_open = false;
        const tab = self.current();
        const text_x = self.px - self.textOriginX() + tab.scroll_x;
        const pos = self.indexAt(text_x, text_y);
        const now = @import("ui").key_repeat.nowMs();
        const double = if (last_click) |last| last.tab == tab.id and now - last.time <= input.multi_click_ms and
            @abs(self.px - last.x) <= input.multi_click_slop and @abs(self.py - last.y) <= input.multi_click_slop else false;
        if (double and !self.shift) {
            const range = tab.doc.wordRange(self.port().characterAt(text_x, text_y));
            tab.doc.anchor = range[0];
            tab.doc.cursor = range[1];
            self.drag_word = range;
        } else {
            tab.doc.move(pos, self.shift);
            self.last_text_click = .{ .time = now, .x = self.px, .y = self.py, .tab = tab.id };
        }
        self.dragging = true;
        self.changed();
    }
}

pub fn pasteText(self: *App, bytes: []const u8) void {
    if (!@import("app_paste.zig").consume(self)) return;
    insertText(self, bytes);
}

// IME delivery has its own authorization; it is not a clipboard response.
pub fn insertText(self: *App, bytes: []const u8) void {
    @import("app_paste.zig").invalidate(self);
    @import("app_search.zig").interruptSearchClicks(self);
    self.caret_activity +%= 1;
    if (self.close_tab != null or self.menu_open) return;
    if (self.find_open) {
        if (self.searchEditor()) |editor| editor.insert(a, bytes) catch |err| self.failure(err);
        self.dirty = true;
        return;
    }
    self.document().insert(bytes) catch |err| {
        self.failure(err);
        return;
    };
    self.notice_len = 0;
    self.reveal();
}

pub fn keyRepeats(self: *App, sym: u32, utf8: []const u8) bool {
    if (self.close_tab != null or self.menu_open or self.alt) return false;
    if (self.ctrl) return switch (sym) {
        c.XKB_KEY_Left, c.XKB_KEY_Right, c.XKB_KEY_BackSpace, c.XKB_KEY_Delete => !self.find_open,
        else => false,
    };
    if (!self.find_open) switch (sym) {
        c.XKB_KEY_Return, c.XKB_KEY_KP_Enter, c.XKB_KEY_Tab, c.XKB_KEY_Home, c.XKB_KEY_End, c.XKB_KEY_Page_Up, c.XKB_KEY_Page_Down => return true,
        else => {},
    };
    return @import("ui").key_repeat.editingKey(switch (sym) {
        c.XKB_KEY_Left, c.XKB_KEY_Right, c.XKB_KEY_Up, c.XKB_KEY_Down, c.XKB_KEY_BackSpace, c.XKB_KEY_Delete => true,
        else => false,
    }, utf8);
}

pub fn handleKey(self: *App, sym: u32, utf8: []const u8) void {
    @import("app_paste.zig").invalidate(self);
    @import("app_search.zig").interruptSearchClicks(self);
    self.caret_activity +%= 1;
    self.last_text_click = null;
    if (self.close_tab != null) {
        if (sym == c.XKB_KEY_Escape and self.operation == null) {
            self.close_tab = null;
            self.close_all = false;
            self.dirty = true;
        }
        if (self.operation == null) {
            if (sym == c.XKB_KEY_Tab or sym == c.XKB_KEY_ISO_Left_Tab or sym == c.XKB_KEY_Left or sym == c.XKB_KEY_Right) {
                // Focus moves through the buttons as they are shown.
                const backward = self.shift or sym == c.XKB_KEY_Left or sym == c.XKB_KEY_ISO_Left_Tab;
                if (self.closeFooter().next(@as(@import("app_controls.zig").CloseAction, @enumFromInt(self.close_choice)), backward)) |action| self.close_choice = @intFromEnum(action);
                self.dirty = true;
            }
            if (sym == c.XKB_KEY_Return or sym == c.XKB_KEY_space) switch (self.close_choice) {
                0 => {
                    self.close_tab = null;
                    self.close_all = false;
                    self.dirty = true;
                },
                1 => self.finishClose(),
                else => self.save(false),
            };
        }
        return;
    }
    if (sym == c.XKB_KEY_F10 and !self.ctrl and !self.alt) {
        // Under the compositor's titlebar the menu hangs from the leading button.
        const anchor = if (self.strip_in_titlebar) self.menu_anchor else @as(f64, @floatFromInt(self.w)) - 8;
        self.toggleMenu(anchor, self.strip_in_titlebar);
        return;
    }
    if (self.menu_open and self.sub_selected != null) {
        // Keyboard focus is in the Open Recent submenu.
        const count = recent.rowCount(self);
        const at = self.sub_selected.?;
        switch (sym) {
            c.XKB_KEY_Escape, c.XKB_KEY_Left, c.XKB_KEY_Right => {
                self.sub_selected = null;
                self.sub_open = false;
            },
            c.XKB_KEY_Down => self.sub_selected = (at + 1) % count,
            c.XKB_KEY_Up => self.sub_selected = (at + count - 1) % count,
            c.XKB_KEY_Home => self.sub_selected = 0,
            c.XKB_KEY_End => self.sub_selected = count - 1,
            c.XKB_KEY_Return, c.XKB_KEY_KP_Enter, c.XKB_KEY_space => recent.activate(self, at),
            else => {},
        }
        self.dirty = true;
        return;
    }
    if (self.menu_open) {
        // Moving by keyboard never opens the submenu; Right/Left/Enter on its row does.
        switch (sym) {
            c.XKB_KEY_Escape => self.dismissMenu(),
            c.XKB_KEY_Down => self.menu_selected = if (self.menu_selected) |i| (i + 1) % self.menuCount() else 0,
            c.XKB_KEY_Up => self.menu_selected = if (self.menu_selected) |i| (i + self.menuCount() - 1) % self.menuCount() else self.menuCount() - 1,
            c.XKB_KEY_Home => self.menu_selected = 0,
            c.XKB_KEY_End => self.menu_selected = self.menuCount() - 1,
            c.XKB_KEY_Return, c.XKB_KEY_KP_Enter, c.XKB_KEY_space, c.XKB_KEY_Right, c.XKB_KEY_Left => if (self.menu_selected) |i| {
                if (i == app_mod.recent_row) {
                    if (self.recentEnabled()) {
                        self.sub_open = true;
                        self.sub_selected = 0;
                    }
                } else if (sym != c.XKB_KEY_Right and sym != c.XKB_KEY_Left) {
                    self.dismissMenu();
                    self.act(@import("app_paint.zig").menuAction(i));
                }
            },
            else => {},
        }
        if (self.menu_selected != app_mod.recent_row and self.sub_selected == null) self.sub_open = false;
        self.dirty = true;
        if (!self.ctrl) return;
        self.dismissMenu();
    }
    if (self.ctrl) switch (sym) {
        c.XKB_KEY_n, c.XKB_KEY_N, c.XKB_KEY_t, c.XKB_KEY_T => {
            self.act(if (self.shift and (sym == c.XKB_KEY_n or sym == c.XKB_KEY_N)) .new_window else .new);
            return;
        },
        c.XKB_KEY_o, c.XKB_KEY_O => {
            self.act(.open);
            return;
        },
        c.XKB_KEY_s, c.XKB_KEY_S => {
            self.save(self.shift);
            return;
        },
        c.XKB_KEY_w, c.XKB_KEY_W => {
            self.closeSelected();
            return;
        },
        c.XKB_KEY_q, c.XKB_KEY_Q => {
            self.requestClose();
            return;
        },
        c.XKB_KEY_grave => if (!self.alt and !self.shift) {
            @import("app_search.zig").toggleDrawer(self);
            return;
        },
        c.XKB_KEY_f, c.XKB_KEY_F => {
            self.openSearch(false);
            return;
        },
        c.XKB_KEY_h, c.XKB_KEY_H => {
            self.openSearch(true);
            return;
        },
        c.XKB_KEY_Tab, c.XKB_KEY_ISO_Left_Tab, c.XKB_KEY_Page_Up, c.XKB_KEY_Page_Down => {
            self.selected = if (self.shift or sym == c.XKB_KEY_Page_Up) (self.selected + self.tabs.items.len - 1) % self.tabs.items.len else (self.selected + 1) % self.tabs.items.len;
            self.changed();
            return;
        },
        else => {},
    };
    if (sym == c.XKB_KEY_Escape) {
        self.find_open = false;
        self.notice_len = 0;
        self.dirty = true;
        return;
    }
    if (self.find_open) {
        self.searchKey(sym, utf8);
        return;
    }
    self.editKey(sym, utf8);
}
