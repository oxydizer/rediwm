//! Native seat adapter for the Start search model and desktop catalog.
const std = @import("std");
const ui = @import("ui");
const c = @import("c_gfx");
const i18n = @import("i18n");
const menu = ui.context_menu;
const Inspection = ui.client_inspection;
const Model = @import("../start_menu/model.zig").Model;
const App = @import("../desktop/app.zig").App;
const Box = @import("native.zig").Box;
const Start = @This();
const a = std.heap.c_allocator;

open: bool = false,
model: Model = .init(a),
catalog_len: usize = 0,
page: menu.Page = .{},
box: Box = .{},
hover: ?usize = null,
pressed: ?usize = null,

pub fn show(self: *Start, app: *App) void {
    self.model.category = .apps;
    self.model.setQuery("", app.catalog) catch return;
    self.catalog_len = app.catalog.len;
    if (app.catalog.len == 0) app.worker.enqueue(.{ .kind = .catalog, .path = "" });
    self.open = true;
    self.page.first = 0;
    self.hover = null;
    self.pressed = null;
}

pub fn sync(self: *Start, app: *App) bool {
    if (!self.open or self.catalog_len == app.catalog.len) return false;
    self.model.update(app.catalog, true) catch return false;
    self.catalog_len = app.catalog.len;
    self.pressed = null;
    return true;
}

pub fn layout(self: *Start, work: Box, anchor: Box) void {
    self.box = .{};
    if (!self.open) return;
    const rows = self.model.results.len;
    const first = @min(self.page.first, self.model.selected_index);
    self.page = .{ .first = first };
    // The header shows the current type-ahead query.
    _ = self.page.add(false, work.height);
    while (self.page.len <= rows and self.page.add(false, work.height)) {}
    const capacity = self.page.len - 1;
    if (capacity > 0) {
        self.page.first = @min(rows - capacity, @max(first, self.model.selected_index + 1 -| capacity));
    }
    const width = @min(menu.width, work.width);
    const height = @min(self.page.height(), work.height);
    self.box = .{
        .x = std.math.clamp(anchor.x, work.x, work.x + work.width - width),
        .y = std.math.clamp(anchor.y, work.y, work.y + work.height - height),
        .width = width,
        .height = height,
    };
}

fn index(self: *const Start, slot: usize) usize {
    return self.page.first + slot - 1;
}

pub fn paint(self: *const Start, cr: *c.cairo_t) void {
    const width = self.box.width;
    menu.frame(cr, .{ .x = 0, .y = 0, .w = @floatFromInt(width), .h = @floatFromInt(self.box.height) }, true);
    const query = self.model.query.items;
    menu.row(cr, self.page.rowBox(0, width), .{ .label = if (query.len == 0) i18n.msg("Search applications").get() else query, .disabled = true }, true);
    for (1..self.page.len) |slot| {
        const row = self.index(slot);
        menu.row(cr, self.page.rowBox(slot, width), .{
            .label = self.model.results[row].name,
            .selected = self.model.selected_index == row,
        }, true);
    }
}

pub fn motion(self: *Start, x: f64, y: f64, inside: bool) bool {
    if (!self.open) return false;
    const row = if (inside) self.page.rowAt(x - @as(f64, @floatFromInt(self.box.x)), y - @as(f64, @floatFromInt(self.box.y)), self.box.width) else null;
    const next = if (row) |item| (if (item > self.page.first) item - 1 else null) else null;
    if (!inside) self.pressed = null;
    if (next == self.hover) return false;
    self.hover = next;
    if (next) |item| self.model.selected_index = item;
    return true;
}

fn launch(self: *Start, app: *App) void {
    const result = self.model.selectedResult() orelse return;
    const entry = result.app_entry orelse return;
    app.worker.enqueue(.{ .kind = .catalog_launch, .path = entry.desktop_file_path, .value = entry.id, .token = app.beginLaunch() });
    self.open = false;
}

pub fn button(self: *Start, app: *App, pressed: bool) void {
    if (pressed) {
        self.pressed = self.hover;
    } else {
        if (self.pressed != null and self.hover == self.pressed and self.model.selected_index == self.hover.?) {
            self.launch(app);
        } else if (self.pressed == null and self.hover == null) self.open = false;
        self.pressed = null;
    }
}

pub fn key(self: *Start, app: *App, sym: u32, text: []const u8) void {
    self.pressed = null;
    const query = &self.model.query;
    switch (sym) {
        c.XKB_KEY_Escape => self.open = false,
        c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => self.launch(app),
        c.XKB_KEY_Up => _ = self.model.moveSelection(-1),
        c.XKB_KEY_Down => _ = self.model.moveSelection(1),
        c.XKB_KEY_Home => _ = self.model.selectFirst(),
        c.XKB_KEY_End => _ = self.model.selectLast(),
        else => {
            if (sym == c.XKB_KEY_BackSpace) {
                query.shrinkRetainingCapacity(ui.text_area.prevBoundary(query.items, query.items.len));
            } else if (text.len > 0 and text[0] >= ' ' and text[0] != 127) {
                query.appendSlice(a, text) catch return;
            } else return;
            self.model.update(app.catalog, false) catch return;
            self.page.first = 0;
            self.hover = null;
        },
    }
}

pub fn snapshot(self: *const Start, mem: std.mem.Allocator) ?Inspection.MenuState {
    if (!self.open or self.page.len == 0) return null;
    const rows = mem.alloc(Inspection.MenuRow, self.page.len - 1) catch return null;
    for (rows, 1..) |*row, slot| {
        const item = self.model.results[self.index(slot)];
        const rect = self.page.rowBox(slot, self.box.width);
        row.* = .{
            .id = std.fmt.allocPrint(mem, "start/app/{s}", .{item.id}) catch return null,
            .rect = .{ .x = rect.x + @as(f64, @floatFromInt(self.box.x)), .y = rect.y + @as(f64, @floatFromInt(self.box.y)), .w = rect.w, .h = rect.h },
        };
    }
    return .{ .kind = "start", .rows = rows };
}
