//! The titlebar and terminal context menus share the app menu painter.
const std = @import("std");
const c = @import("c_gfx");
const ui = @import("ui");
const tr = @import("i18n").tr;
const App = @import("app.zig").App;
const controls = @import("controls.zig");
const links = @import("../files/terminal/links.zig");
const tc = @import("../files/terminal/model.zig").c;
const menu = ui.context_menu;
const Rect = menu.Rect;

const Kind = enum { titlebar, terminal };
pub const Item = enum { new_tab, find, auto_copy, ctrl_v_paste, busy_caret, copy, paste, copy_link };

pub const Menu = struct {
    kind: ?Kind = null,
    x: f64 = 0,
    y: f64 = 0,
    selected: ?usize = null,
    link: [links.buffer_size]u8 = undefined,
    link_len: usize = 0,

    pub fn isOpen(self: *const Menu) bool {
        return self.kind != null;
    }
};

fn items(kind: Kind) []const Item {
    return switch (kind) {
        .titlebar => &.{ .new_tab, .find, .auto_copy, .ctrl_v_paste, .busy_caret },
        .terminal => &.{ .copy, .paste, .copy_link, .find },
    };
}

fn boxFor(self: *const App, count: usize) Rect {
    const width = @min(menu.width, @max(1, self.w - 12));
    const height = @min(count * menu.row_height + 2 * menu.padding, @as(usize, @intCast(@max(1, self.h - 12))));
    const max_x: f64 = @floatFromInt(@max(6, self.w - width - 6));
    const max_y: f64 = @floatFromInt(@max(6, self.h - @as(i32, @intCast(height)) - 6));
    return .{
        .x = std.math.clamp(self.menu.x, 6, max_x),
        .y = std.math.clamp(self.menu.y, @min(controls.inset(self) + 6, max_y), max_y),
        .w = @floatFromInt(width),
        .h = @floatFromInt(height),
    };
}

fn rowFor(box: Rect, count: usize, index: usize) Rect {
    const height = (box.h - 2 * menu.padding) / @as(f64, @floatFromInt(count));
    return .{
        .x = box.x + menu.padding,
        .y = box.y + menu.padding + @as(f64, @floatFromInt(index)) * height,
        .w = box.w - 2 * menu.padding,
        .h = height,
    };
}

fn damageRect(box: Rect) Rect {
    return .{ .x = box.x - 6, .y = box.y - 6, .w = box.w + 12, .h = box.h + 15 };
}

fn damage(self: *App, kind: Kind) void {
    const rect = damageRect(boxFor(self, items(kind).len));
    self.damage.add(.around(rect.x, rect.y, rect.w, rect.h));
    self.dirty = true;
}

fn open(self: *App, kind: Kind, x: f64, y: f64) void {
    const pointer_hover = self.pointer_hover;
    self.cancelDrag();
    self.pointer_hover = pointer_hover;
    self.repeat_tab = null;
    self.menu.kind = kind;
    self.menu.x = x;
    self.menu.y = y;
    self.menu.selected = null;
    damage(self, kind);
    self.damageStrip();
}

pub fn toggleTitlebar(self: *App, x: f64) void {
    if (self.closing or self.close_dialog.target != null) return;
    if (self.menu.kind == .titlebar) return dismiss(self);
    dismiss(self);
    open(self, .titlebar, x, controls.inset(self) + 6);
}

pub fn openTerminal(self: *App) void {
    var buffer: [links.buffer_size]u8 = undefined;
    const link = self.linkAt(&buffer) orelse "";
    @memcpy(self.menu.link[0..link.len], link);
    self.menu.link_len = link.len;
    open(self, .terminal, self.mouse_x, self.mouse_y);
}

pub fn dismiss(self: *App) void {
    const kind = self.menu.kind orelse return;
    self.menu.kind = null;
    self.menu.link_len = 0;
    damage(self, kind);
    self.damageStrip();
}

fn disabled(self: *App, item: Item) bool {
    return switch (item) {
        .new_tab => self.tabs.items.len == @import("sessions.zig").max_tabs,
        .copy => blk: {
            const tab = self.inputTab() orelse break :blk true;
            const selection = tab.selection orelse break :blk true;
            break :blk std.meta.eql(selection.anchor, selection.end);
        },
        .paste => blk: {
            const tab = self.inputTab() orelse break :blk true;
            break :blk if (tab.session) |session| !tc.ft_running(session) else true;
        },
        .copy_link => self.menu.link_len == 0,
        .auto_copy, .ctrl_v_paste, .busy_caret, .find => false,
    };
}

pub fn activate(self: *App, item: Item) void {
    if (disabled(self, item)) return;
    const link = self.menu.link[0..self.menu.link_len];
    dismiss(self);
    switch (item) {
        .new_tab => self.newTab(),
        .find => @import("find.zig").open(self),
        .auto_copy => self.auto_copy_selection = !self.auto_copy_selection,
        .ctrl_v_paste => self.paste_preference.toggle(self.io),
        .busy_caret => {
            self.busy_preference.toggle(self.io);
            @import("busy.zig").wake(self);
        },
        .copy => self.copySelection(),
        .paste => self.requestPaste(),
        .copy_link => self.copyText(link),
    }
}

pub fn activateSelected(self: *App) void {
    const kind = self.menu.kind orelse return;
    activate(self, items(kind)[self.menu.selected orelse 0]);
}

fn select(self: *App, kind: Kind, index: ?usize) void {
    if (self.menu.selected == index) return;
    self.menu.selected = index;
    damage(self, kind);
}

pub fn moveSelection(self: *App, backwards: bool) void {
    const kind = self.menu.kind orelse return;
    const entries = items(kind);
    var index = self.menu.selected orelse (if (backwards) 0 else entries.len - 1);
    for (entries) |_| {
        index = if (backwards) (index + entries.len - 1) % entries.len else (index + 1) % entries.len;
        if (!disabled(self, entries[index])) return select(self, kind, index);
    }
}

fn hit(self: *const App, kind: Kind) ?usize {
    const count = items(kind).len;
    const box = boxFor(self, count);
    for (0..count) |i| if (rowFor(box, count, i).contains(self.mouse_x, self.mouse_y)) return i;
    return null;
}

pub fn motion(self: *App) void {
    const kind = self.menu.kind orelse return;
    select(self, kind, if (self.pointer_hover) hit(self, kind) else null);
}

pub fn press(self: *App, primary: bool) bool {
    const kind = self.menu.kind orelse return false;
    const index = if (primary) hit(self, kind) else null;
    if (index) |i| activate(self, items(kind)[i]) else dismiss(self);
    return true;
}

pub fn render(self: *App, cr: *c.cairo_t) void {
    const kind = self.menu.kind orelse return;
    const entries = items(kind);
    const box = boxFor(self, entries.len);
    const rect = damageRect(box);
    if (!ui.cairo.clipTouches(cr, .{ .x = @floatCast(rect.x), .y = @floatCast(rect.y), .w = @floatCast(rect.w), .h = @floatCast(rect.h) })) return;
    menu.frame(cr, box, true);
    for (entries, 0..) |item, i| {
        var row: menu.Row = switch (item) {
            .new_tab => .{ .label = tr("New tab"), .hint = "CTRL+SHIFT+T", .icon = .plus },
            .find => .{ .label = tr("Find"), .hint = "CTRL+SHIFT+F", .icon = .search },
            .auto_copy => .{ .label = tr("Auto copy selection"), .icon = if (self.auto_copy_selection) .checkmark else null },
            .ctrl_v_paste => .{ .label = tr("Paste with Ctrl+V"), .icon = if (self.paste_preference.on) .checkmark else null },
            .busy_caret => .{ .label = tr("Animate busy cursor"), .icon = if (self.busy_preference.on) .checkmark else null },
            .copy => .{ .label = tr("Copy"), .hint = "CTRL+SHIFT+C", .icon = .copy },
            .paste => .{ .label = tr("Paste"), .hint = if (self.paste_preference.on) "CTRL+V" else "CTRL+SHIFT+V", .icon = .paste },
            .copy_link => .{ .label = tr("Copy link"), .icon = .globe },
        };
        row.selected = self.menu.selected == i;
        row.disabled = disabled(self, item);
        menu.row(cr, rowFor(box, entries.len, i), row, true);
    }
}
