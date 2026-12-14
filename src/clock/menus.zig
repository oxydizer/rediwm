//! The same paged menu handles keyboard selection and pointer hits.
const std = @import("std");
const ui = @import("ui");
const c = @import("c_gfx");
const tr = @import("i18n").tr;
const cm = ui.context_menu;
const world = @import("world.zig");
const App = @import("app.zig").App;
const controls = @import("controls.zig");

pub const Menu = struct {
    kind: enum { none, search, place, alarm } = .none,
    area: cm.Rect = undefined,
    page: cm.Page = .{},
    results: [768]world.Place = undefined,
    count: usize = 0,
    selected: usize = 0,
    target: usize = 0,

    pub fn close(self: *Menu) void {
        self.kind = .none;
    }
    pub fn hit(self: *const Menu, x: f32, y: f32) ?usize {
        if (self.kind == .none or self.count == 0) return null;
        return self.page.rowAt(x - self.area.x, y - self.area.y, @intFromFloat(self.area.w));
    }
    fn paginate(self: *Menu, height: i32) void {
        const first = self.page.first;
        self.page = .{ .first = first };
        while (self.page.end() < @max(self.count, 1) and self.page.add(false, height)) {}
        self.area.h = @floatFromInt(self.page.height());
    }
    pub fn select(self: *Menu, index: usize) void {
        self.selected = @min(index, self.count -| 1);
        const page = &self.page;
        if (self.selected < page.first) page.first = self.selected;
        if (self.selected >= page.end()) page.first = self.selected + 1 - page.len;
    }
};

pub fn search(self: *App) void {
    const field = self.panel.field orelse return;
    self.panel.focus(field);
    const menu = &self.menu;
    menu.kind = .search;
    menu.count = self.places.search(field.kind.text_input.value, &menu.results);
    menu.selected = 0;
    menu.page.first = 0;
    const box = controls.rect(field);
    const width = @min(self.geometry.body.w, @max(410, box.w));
    menu.area = .{ .x = @min(box.x, self.geometry.body.x + self.geometry.body.w - width), .y = box.y + box.h + 6, .w = width, .h = 0 };
    menu.paginate(@min(300, self.h - @as(i32, @intFromFloat(menu.area.y)) - 8));
    self.invalidate();
}

pub fn open(self: *App, index: usize) void {
    const menu = &self.menu;
    ui.widgets.scroll_container.ensureVisibleChild(self.panel.list.?, &self.items[index]);
    const anchor = self.items[index].children;
    const button = &anchor[anchor.len - 1];
    self.panel.focus(button);
    const box = controls.rect(button);
    menu.kind = if (self.page == .world) .place else .alarm;
    menu.count = if (menu.kind == .place) 3 else 2;
    menu.target = index;
    menu.selected = 0;
    menu.page.first = 0;
    menu.area = .{ .x = box.x + box.w - cm.width, .y = box.y + box.h + 2, .w = cm.width, .h = 0 };
    menu.paginate(self.h);
    if (menu.area.y + menu.area.h > @as(f64, @floatFromInt(self.h)) - 6) menu.area.y = box.y - menu.area.h - 2;
    self.invalidate();
}

fn reveal(self: *App, index: usize) void {
    if (!self.places.canUndo()) {
        self.notice_until = null;
        self.message = "";
    }
    self.rebuild();
    const list = self.panel.list orelse return;
    const item = &list.children[@min(index, list.children.len - 1)];
    ui.widgets.scroll_container.ensureVisibleChild(list, item);
    self.panel.focus(&item.children[0]);
}
fn failed(self: *App, err: anyerror) void {
    if (err == error.PlacesChanged) {
        self.rebuild();
        self.notice(tr("Places changed in another window"));
        return;
    }
    self.notice(if (err == error.TooManyPlaces) tr("Remove a city before adding another") else tr("Could not save clocks"));
}
pub fn undo(self: *App) void {
    if (self.places.canUndo()) reveal(self, self.places.undo() catch |err| return failed(self, err));
}

pub fn choose(self: *App) void {
    const menu = &self.menu;
    if (menu.count == 0) return;
    const index = menu.target;
    const kind = menu.kind;
    menu.close();
    self.invalidate();
    switch (kind) {
        .none => {},
        .search => {
            const added = self.places.add(menu.results[menu.selected]) catch |err| return failed(self, err);
            ui.widgets.text_input.clear(std.heap.c_allocator, self.panel.field.?) catch {};
            reveal(self, added);
        },
        .place => {
            if (menu.selected == 2) {
                self.places.remove(index) catch |err| return failed(self, err);
                self.notice(tr("City removed · Ctrl+Z to undo"));
                reveal(self, index);
            } else {
                const target = if (menu.selected == 0) index -| 1 else @min(index + 1, self.places.rows().len - 1);
                self.places.move(index, target) catch |err| return failed(self, err);
                reveal(self, target);
            }
        },
        .alarm => {
            const alarm = self.client.state.alarms[index];
            if (menu.selected == 0) @import("dialog.zig").edit(self, alarm) else _ = self.send(.{ .remove = alarm.id });
        },
    }
}
pub fn draw(self: *App, cr: *c.cairo_t) void {
    const menu = &self.menu;
    if (menu.kind == .none) return;
    cm.frame(cr, menu.area, true);
    for (0..menu.page.len) |slot| {
        var area = menu.page.rowBox(slot, @intFromFloat(menu.area.w));
        area.x += menu.area.x;
        area.y += menu.area.y;
        const index = menu.page.first + slot;
        var buf: [512]u8 = undefined;
        var opts: cm.Row = switch (menu.kind) {
            .none => return,
            .search => if (menu.count == 0) .{ .label = tr("No matching cities"), .disabled = true } else blk: {
                const place = menu.results[index];
                const label = if (place.country.len == 0) place.city else std.fmt.bufPrint(&buf, "{s}, {s}  ·  {s}", .{ place.city, place.country, place.zone }) catch place.city;
                break :blk .{ .label = label, .icon = .globe };
            },
            .alarm => if (index == 0) .{ .label = tr("Edit"), .icon = .edit } else .{ .label = tr("Delete"), .icon = .trash },
            .place => switch (index) {
                0 => .{ .label = tr("Move up"), .icon = .chevron_up, .disabled = menu.target == 0 },
                1 => .{ .label = tr("Move down"), .icon = .chevron_down, .disabled = menu.target + 1 == self.places.rows().len },
                else => .{ .label = tr("Remove"), .icon = .trash },
            },
        };
        opts.selected = menu.selected == index;
        cm.row(cr, area, opts, true);
    }
}
