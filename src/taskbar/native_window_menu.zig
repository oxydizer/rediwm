//! Window actions for a live mapping. Both the taskbar and XDG clients
//! use the same popup and the same seat-side action checks.
const std = @import("std");
const c = @import("c_gfx");
const native = @import("c_native");
const ui = @import("ui");
const i18n = @import("i18n");
const menu = ui.context_menu;
const Box = @import("native.zig").Box;
const Menu = @This();

const Action = enum(native.enum_desktop_window_action) {
    minimize = native.WINDOW_MINIMIZE,
    restore = native.WINDOW_RESTORE,
    maximize = native.WINDOW_MAXIMIZE,
    unmaximize = native.WINDOW_UNMAXIMIZE,
    close = native.WINDOW_CLOSE,
    exit_fullscreen = native.WINDOW_EXIT_FULLSCREEN,

    fn label(self: Action) []const u8 {
        return switch (self) {
            .minimize => i18n.tr("Minimize"),
            .restore, .unmaximize, .exit_fullscreen => i18n.tr("Restore"),
            .maximize => i18n.tr("Maximize"),
            .close => i18n.tr("Close"),
        };
    }
};

open: bool = false,
id: u64 = 0,
state: native.struct_desktop_window_state = .{},
anchor: Box = .{},
xdg: bool = false,
head: u32 = 0,
xdg_work: Box = .{},
box: Box = .{},
page: menu.Page = .{},
actions: []const Action = &.{},
hover: ?usize = null,
pressed: ?usize = null,
selected: ?usize = null,

pub fn show(self: *Menu, server: *anyopaque, id: u64, anchor: Box, work: Box, head: ?u32) bool {
    var state: native.struct_desktop_window_state = .{};
    if (!native.desktop_window_state(server, id, &state)) return false;
    self.* = .{ .open = true, .id = id, .anchor = anchor, .state = state, .xdg = head != null, .head = head orelse 0, .xdg_work = work };
    self.actions = if (state.minimized)
        &.{ .restore, .close }
    else if (state.fullscreen)
        &.{ .minimize, .exit_fullscreen, .close }
    else if (state.maximized)
        &.{ .minimize, .unmaximize, .close }
    else
        &.{ .minimize, .maximize, .close };
    for (self.actions) |action| {
        _ = self.page.add(action == .close, std.math.maxInt(i32));
    }
    self.layout(work);
    return self.open;
}

pub fn valid(self: *const Menu, server: *anyopaque) bool {
    var state: native.struct_desktop_window_state = .{};
    return native.desktop_window_state(server, self.id, &state) and std.meta.eql(state, self.state);
}

pub fn dismiss(self: *Menu) void {
    self.* = .{};
}

pub fn layout(self: *Menu, panel_work: Box) void {
    if (!self.open) return;
    const work = if (self.xdg) self.xdg_work else panel_work;
    const width = @min(menu.width, work.width);
    const height = self.page.height();
    if (width < (if (self.xdg) @as(i32, 96) else 2 * menu.padding + 1) or height > work.height) return self.dismiss();
    const anchor = self.anchor;
    const x = if (anchor.width == 0) anchor.x else anchor.x + @divTrunc(anchor.width - width, 2);
    var y = anchor.y + anchor.height;
    if (self.xdg) {
        y += 4;
        if (y + height > work.y + work.height) y = anchor.y - height - 4;
    }
    const next: Box = .{
        .x = std.math.clamp(x, work.x, work.x + work.width - width),
        .y = std.math.clamp(y, work.y, work.y + work.height - height),
        .width = width,
        .height = height,
    };
    if (!std.meta.eql(self.box, next)) {
        self.hover = null;
        self.pressed = null;
        self.box = next;
    }
}

pub fn motion(self: *Menu, x: f64, y: f64, inside: bool) bool {
    const hit = if (inside) self.page.rowAt(x - @as(f64, @floatFromInt(self.box.x)), y - @as(f64, @floatFromInt(self.box.y)), self.box.width) else null;
    if (self.hover == hit) return false;
    self.hover = hit;
    self.selected = hit;
    return true;
}

fn activate(self: *Menu, server: *anyopaque, index: usize) void {
    const id = self.id;
    const action = self.actions[index];
    const current = self.valid(server);
    self.dismiss();
    if (current) native.desktop_window_action(server, id, @backingInt(action));
}

pub fn button(self: *Menu, server: *anyopaque, down: bool) void {
    if (down) {
        self.pressed = self.hover;
        if (self.pressed == null) self.dismiss();
        return;
    }
    const index = self.pressed orelse return;
    self.pressed = null;
    if (self.hover == index) self.activate(server, index);
}

pub fn key(self: *Menu, server: *anyopaque, sym: u32) void {
    const count = self.page.len;
    switch (sym) {
        c.XKB_KEY_Escape => self.dismiss(),
        c.XKB_KEY_Down => self.selected = if (self.selected) |index| (index + 1) % count else 0,
        c.XKB_KEY_Up => self.selected = ((self.selected orelse 0) + count - 1) % count,
        c.XKB_KEY_Home => self.selected = 0,
        c.XKB_KEY_End => self.selected = count - 1,
        c.XKB_KEY_Return, c.XKB_KEY_KP_Enter, c.XKB_KEY_space => if (self.selected) |index| self.activate(server, index),
        else => {},
    }
}

pub fn paint(self: *const Menu, pixels: [*c]u32) bool {
    const box = self.box;
    @memset(pixels[0..@intCast(box.width * box.height)], 0);
    const surface = c.cairo_image_surface_create_for_data(@ptrCast(pixels), c.CAIRO_FORMAT_ARGB32, box.width, box.height, box.width * 4) orelse return false;
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface) orelse return false;
    defer c.cairo_destroy(cr);
    menu.frame(cr, .{ .x = 0, .y = 0, .w = @floatFromInt(box.width), .h = @floatFromInt(box.height) }, true);
    for (self.actions[0..self.page.len], 0..) |action, i| {
        menu.row(cr, self.page.rowBox(i, box.width), .{
            .label = action.label(),
            .selected = self.selected == i,
            .separator = self.page.slots[i].separator,
        }, true);
    }
    c.cairo_surface_flush(surface);
    return c.cairo_status(cr) == c.CAIRO_STATUS_SUCCESS and c.cairo_surface_status(surface) == c.CAIRO_STATUS_SUCCESS;
}

pub fn snapshot(self: *const Menu, allocator: std.mem.Allocator) ?ui.client_inspection.MenuState {
    const rows = allocator.alloc(ui.client_inspection.MenuRow, self.page.len) catch return null;
    for (rows, 0..) |*row, i| {
        const rect = self.page.rowBox(i, self.box.width);
        row.* = .{
            .id = @tagName(self.actions[i]),
            .rect = .{ .x = @as(f64, @floatFromInt(self.box.x)) + rect.x, .y = @as(f64, @floatFromInt(self.box.y)) + rect.y, .w = rect.w, .h = rect.h },
            .enabled = true,
        };
    }
    return .{ .kind = "window_menu", .rows = rows };
}
