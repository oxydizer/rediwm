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
const menu_glide = ui.menu_glide;
const Rect = menu.Rect;

const Kind = enum { titlebar, terminal };
const Item = enum { new_window, new_tab, find, options, colors, colors_system, colors_light, colors_dark, auto_copy, ctrl_v_paste, busy_caret, lantern_cursor, back, copy, paste, copy_link };
const titlebar_items = [_]Item{ .new_window, .new_tab, .find, .options, .colors };
const terminal_items = [_]Item{ .copy, .paste, .copy_link, .find };
const option_items = [_]Item{ .auto_copy, .ctrl_v_paste, .busy_caret, .lantern_cursor, .back };
const color_items = [_]Item{ .colors_system, .colors_light, .colors_dark, .back };

pub const Menu = struct {
    kind: ?Kind = null,
    x: f64 = 0,
    y: f64 = 0,
    preferred_width: f64 = menu.width,
    options_width: f64 = menu.width,
    selected: ?Item = null,
    glide: menu_glide.Glide = .{},
    submenu: ?Item = null,
    option_selected: ?Item = null,
    option_glide: menu_glide.Glide = .{},
    link: [links.buffer_size]u8 = undefined,
    link_len: usize = 0,

    pub fn isOpen(self: *const Menu) bool {
        return self.kind != null;
    }
};

const Panel = struct {
    box: Rect,
    items: []const Item,

    fn hit(self: Panel, x: f64, y: f64) ?Item {
        for (self.items, 0..) |item, i| {
            if (rowFor(self.box, self.items.len, i).contains(x, y)) return item;
        }
        return null;
    }
};

fn boxFor(self: *const App, count: usize, x: f64, y: f64, preferred_width: f64) Rect {
    const window_w: f64 = @floatFromInt(self.w);
    const width = @min(preferred_width, @max(1, window_w - 12));
    const height = @min(count * menu.row_height + 2 * menu.padding, @as(usize, @intCast(@max(1, self.h - 12))));
    const max_x = @max(6, window_w - width - 6);
    const max_y: f64 = @floatFromInt(@max(6, self.h - @as(i32, @intCast(height)) - 6));
    return .{
        .x = std.math.clamp(x, 6, max_x),
        .y = std.math.clamp(y, @min(controls.inset(self) + 6, max_y), max_y),
        .w = width,
        .h = @floatFromInt(height),
    };
}

fn mainItems(kind: Kind) []const Item {
    return switch (kind) {
        .titlebar => &titlebar_items,
        .terminal => &terminal_items,
    };
}

fn preferredWidth(self: *const App, items: []const Item) f64 {
    var width: f64 = menu.width;
    const scale: f32 = @floatFromInt(@max(1, self.scale));
    for (items) |item| {
        const row = describe(self, item);
        width = @max(width, menu.preferredRowWidth(row.label, row.shortcut, row.submenu, true, scale));
    }
    return width;
}

fn mainPanel(self: *const App, kind: Kind) Panel {
    const items = mainItems(kind);
    return .{ .box = boxFor(self, items.len, self.menu.x, self.menu.y, self.menu.preferred_width), .items = items };
}

const OptionsPanel = struct { panel: Panel, compact: bool };

fn optionsPanel(self: *const App, main: Panel) OptionsPanel {
    const trigger = self.menu.submenu orelse .options;
    const all_items = if (trigger == .colors) &color_items else &option_items;
    const overlap = menu.padding;
    const right = main.box.x + main.box.w - overlap;
    const left = main.box.x - self.menu.options_width + overlap;
    const window_width: f64 = @floatFromInt(self.w);
    // In narrow windows, show Options in the main menu's space with a Back row.
    const x = if (right + self.menu.options_width <= window_width - 6) right else if (left >= 6) left else return .{
        .panel = .{ .box = boxFor(self, all_items.len, main.box.x, main.box.y, self.menu.options_width), .items = all_items },
        .compact = true,
    };
    const anchor = rowFor(main.box, titlebar_items.len, titlebar_items.len - @as(usize, if (trigger == .colors) 1 else 2));
    const items = all_items[0 .. all_items.len - 1];
    return .{ .panel = .{ .box = boxFor(self, items.len, x, anchor.y - menu.padding, self.menu.options_width), .items = items }, .compact = false };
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
    const main = mainPanel(self, kind);
    damageBox(self, main.box);
    if (self.menu.submenu != null) damageBox(self, optionsPanel(self, main).panel.box);
    self.dirty = true;
}

fn damageBox(self: *App, box: Rect) void {
    const rect = damageRect(box);
    self.damage.add(.around(rect.x, rect.y, rect.w, rect.h));
}

fn open(self: *App, kind: Kind, x: f64, y: f64) void {
    const pointer_hover = self.pointer_hover;
    self.cancelDrag();
    self.pointer_hover = pointer_hover;
    self.repeat_tab = null;
    self.invalidateComposition();
    self.menu.kind = kind;
    self.menu.preferred_width = preferredWidth(self, mainItems(kind));
    if (kind == .titlebar) self.menu.options_width = @max(preferredWidth(self, &option_items), preferredWidth(self, &color_items));
    self.menu.x = x;
    self.menu.y = y;
    self.menu.selected = null;
    self.menu.glide.reset();
    self.menu.option_glide.reset();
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
    damage(self, kind);
    self.menu.kind = null;
    self.menu.link_len = 0;
    self.menu.submenu = null;
    self.menu.option_selected = null;
    self.menu.glide.reset();
    self.menu.option_glide.reset();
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
        .new_window, .options, .colors, .back, .colors_system, .colors_light, .colors_dark, .auto_copy, .ctrl_v_paste, .busy_caret, .lantern_cursor, .find => false,
    };
}

pub fn activate(self: *App, item: Item) void {
    if (disabled(self, item)) return;
    if (item == .options or item == .colors) return showOptions(self, item);
    if (item == .back) return leaveOptions(self);
    const link = self.menu.link[0..self.menu.link_len];
    dismiss(self);
    switch (item) {
        .new_window => self.new_window_requested = true,
        .new_tab => self.newTab(),
        .find => @import("find.zig").open(self),
        .colors_system => self.colors_preference.set(self.io, .system),
        .colors_light => self.colors_preference.set(self.io, .light),
        .colors_dark => self.colors_preference.set(self.io, .dark),
        .auto_copy => self.auto_copy_preference.toggle(self.io),
        .ctrl_v_paste => self.paste_preference.toggle(self.io),
        .busy_caret => {
            self.busy_preference.toggle(self.io);
            @import("busy.zig").wake(self);
        },
        .lantern_cursor => self.lantern_preference.toggle(self.io),
        .copy => self.copySelection(),
        .paste => self.requestPaste(),
        .copy_link => self.copyText(link),
        .options, .colors, .back => unreachable,
    }
}

pub fn activateSelected(self: *App) void {
    const kind = self.menu.kind orelse return;
    const main = mainPanel(self, kind);
    if (self.menu.submenu != null) {
        activate(self, self.menu.option_selected orelse optionsPanel(self, main).panel.items[0]);
    } else {
        activate(self, self.menu.selected orelse main.items[0]);
    }
}

fn showOptions(self: *App, item: Item) void {
    if (self.menu.submenu == item) return;
    damage(self, .titlebar);
    self.menu.selected = item;
    self.menu.submenu = item;
    self.menu.option_selected = null;
    self.menu.option_glide.reset();
    damage(self, .titlebar);
}

pub fn enterOptions(self: *App) void {
    if (self.menu.selected) |item| {
        if (item == .options or item == .colors) showOptions(self, item);
    }
}

pub fn leaveOptions(self: *App) void {
    if (self.menu.submenu == null) return;
    damage(self, .titlebar);
    self.menu.submenu = null;
    self.menu.option_selected = null;
}

fn select(self: *App, kind: Kind, item: ?Item) void {
    const selected = if (self.menu.submenu != null) &self.menu.option_selected else &self.menu.selected;
    if (selected.* == item) return;
    selected.* = item;
    damage(self, kind);
}

pub fn moveSelection(self: *App, backward: bool) void {
    const kind = self.menu.kind orelse return;
    const main = mainPanel(self, kind);
    const panel = if (self.menu.submenu != null) optionsPanel(self, main).panel else main;
    const selected = if (self.menu.submenu != null) self.menu.option_selected else self.menu.selected;
    var index = if (backward) @as(usize, 0) else panel.items.len - 1;
    for (panel.items, 0..) |item, i| {
        if (item == selected) index = i;
    }
    for (panel.items) |_| {
        index = if (backward) (index + panel.items.len - 1) % panel.items.len else (index + 1) % panel.items.len;
        const item = panel.items[index];
        if (!disabled(self, item)) return select(self, kind, item);
    }
}

pub fn motion(self: *App) void {
    const kind = self.menu.kind orelse return;
    if (!self.pointer_hover) return select(self, kind, null);
    const main = mainPanel(self, kind);
    const options = optionsPanel(self, main);
    const x = self.mouse_x;
    const y = self.mouse_y;
    if (self.menu.submenu != null) {
        if (options.panel.box.contains(x, y) or options.compact) {
            return select(self, kind, options.panel.hit(x, y));
        }
        if (main.hit(x, y)) |item| {
            if (item != self.menu.submenu) leaveOptions(self);
        }
        if (self.menu.submenu != null) return select(self, kind, null);
    }
    const item = main.hit(x, y);
    if ((item == .options or item == .colors) and !options.compact) return showOptions(self, item.?);
    select(self, kind, item);
}

pub fn press(self: *App, primary: bool) bool {
    const kind = self.menu.kind orelse return false;
    const main = mainPanel(self, kind);
    if (primary) {
        const x = self.mouse_x;
        const y = self.mouse_y;
        if (self.menu.submenu != null) {
            const options = optionsPanel(self, main);
            if (options.panel.box.contains(x, y)) {
                if (options.panel.hit(x, y)) |item| activate(self, item);
                return true;
            }
            if (options.compact) {
                dismiss(self);
                return true;
            }
        }
        if (main.hit(x, y)) |item| {
            activate(self, item);
            return true;
        }
    }
    dismiss(self);
    return true;
}

/// Samples both panels. Call before the frame copies `App.damage`. Returns
/// whether another frame is needed. Closing resets the glides in `dismiss`.
pub fn step(self: *App) bool {
    const now = ui.key_repeat.nowMs();
    const kind = self.menu.kind orelse {
        self.menu.glide.reset();
        self.menu.option_glide.reset();
        return false;
    };
    const main = mainPanel(self, kind);
    const options = optionsPanel(self, main);
    const scale: f32 = @floatFromInt(@max(self.scale, 1));
    var live = false;
    if (self.menu.submenu != null and options.compact) {
        self.menu.glide.reset();
    } else {
        const target = rowTarget(self, main.items, if (self.menu.submenu != null) self.menu.submenu else self.menu.selected);
        if (self.menu.glide.follow(now, target, rowPitch(main.box, main.items.len), scale)) damageBox(self, main.box);
        live = self.menu.glide.animating(now);
    }
    if (self.menu.submenu != null) {
        const pitch = rowPitch(options.panel.box, options.panel.items.len);
        if (self.menu.option_glide.follow(now, rowTarget(self, options.panel.items, self.menu.option_selected), pitch, scale))
            damageBox(self, options.panel.box);
        live = live or self.menu.option_glide.animating(now);
    } else self.menu.option_glide.reset();
    return live;
}

fn rowTarget(self: *App, items: []const Item, item: ?Item) ?usize {
    const wanted = item orelse return null;
    for (items, 0..) |candidate, index| {
        if (candidate == wanted) return if (disabled(self, candidate)) null else index;
    }
    return null;
}

fn rowPitch(box: Rect, count: usize) f32 {
    if (count == 0) return 1;
    return @floatCast((box.h - 2 * @as(f64, menu.padding)) / @as(f64, @floatFromInt(count)));
}

pub fn render(self: *App, cr: *c.cairo_t) void {
    const kind = self.menu.kind orelse return;
    const main = mainPanel(self, kind);
    if (self.menu.submenu == null) return paintPanel(self, cr, main, &self.menu.glide);
    const options = optionsPanel(self, main);
    if (!options.compact) paintPanel(self, cr, main, &self.menu.glide);
    paintPanel(self, cr, options.panel, &self.menu.option_glide);
}

fn paintPanel(self: *App, cr: *c.cairo_t, panel: Panel, glide: *const menu_glide.Glide) void {
    const rect = damageRect(panel.box);
    if (!ui.cairo.clipTouches(cr, .{ .x = @floatCast(rect.x), .y = @floatCast(rect.y), .w = @floatCast(rect.w), .h = @floatCast(rect.h) })) return;
    menu.frame(cr, panel.box, true);
    if (glide.frame.alpha > 0 and panel.items.len > 0) {
        const span = menu_glide.ends(panel.items.len, glide.frame.pos);
        const low = rowFor(panel.box, panel.items.len, span.index);
        const high = rowFor(panel.box, panel.items.len, span.next);
        menu.highlight(cr, menu.glideBox(low, high, span.fraction), glide.frame.alpha, true);
    }
    for (panel.items, 0..) |item, i| {
        var row = describe(self, item);
        row.selected = false;
        row.disabled = disabled(self, item);
        menu.row(cr, rowFor(panel.box, panel.items.len, i), row, true);
    }
}

fn describe(self: *const App, item: Item) menu.Row {
    return switch (item) {
        .new_window => .{ .label = tr("New Window"), .shortcut = "CTRL+N", .icon = .plus },
        .new_tab => .{ .label = tr("New tab"), .shortcut = "CTRL+SHIFT+T", .icon = .plus },
        .find => .{ .label = tr("Find"), .shortcut = "CTRL+SHIFT+F", .icon = .search },
        .options => .{ .label = tr("Options"), .icon = .settings, .submenu = true },
        .colors => .{ .label = tr("Color Scheme"), .submenu = true },
        .colors_system => .{ .label = tr("System"), .icon = if (self.colors_preference.scheme == .system) .checkmark else null },
        .colors_light => .{ .label = tr("Light"), .icon = if (self.colors_preference.scheme == .light) .checkmark else null },
        .colors_dark => .{ .label = tr("Dark"), .icon = if (self.colors_preference.scheme == .dark) .checkmark else null },
        .auto_copy => .{ .label = tr("Auto copy selection"), .icon = if (self.auto_copy_preference.on) .checkmark else null },
        .ctrl_v_paste => .{ .label = tr("Paste with Ctrl+V"), .icon = if (self.paste_preference.on) .checkmark else null },
        .busy_caret => .{ .label = tr("Animate busy cursor"), .icon = if (self.busy_preference.on) .checkmark else null },
        .lantern_cursor => .{ .label = tr("Lantern cursor"), .icon = if (self.lantern_preference.on) .checkmark else null },
        .back => .{ .label = tr("Back"), .icon = .chevron_left },
        .copy => .{ .label = tr("Copy"), .shortcut = "CTRL+SHIFT+C", .icon = .copy },
        .paste => .{ .label = tr("Paste"), .shortcut = if (self.paste_preference.on) "CTRL+V" else "CTRL+SHIFT+V", .icon = .paste },
        .copy_link => .{ .label = tr("Copy link"), .icon = .globe },
    };
}
