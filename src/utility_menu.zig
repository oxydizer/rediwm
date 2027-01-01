//! A contextual action on a named utility row. Use the menu's own geometry
//! for painting, pointer dispatch and surface-local client inspection.
const std = @import("std");
const kit = @import("app_kit");
const menu = kit.ui.context_menu;
const inspect = kit.ui.client_inspection;
const Menu = @This();
pub const Action = struct { id: []const u8, label: []const u8, icon: kit.ui.layout.IconId };
action: Action,
frame: menu.Rect,
row: menu.Rect,
hovered: bool = false,

pub fn open(action: Action, x: f32, y: f32, w: f32, h: f32) Menu {
    var page: menu.Page = .{};
    _ = page.add(false, @intFromFloat(h));
    const width: i32 = @intFromFloat(@min(w, @max(menu.width, @ceil(menu.preferredRowWidth(action.label, null, false, true, 1)) + 2 * menu.padding)));
    const frame: menu.Rect = .{ .x = @min(x, w - @as(f32, @floatFromInt(width))), .y = @min(y, h - @as(f32, @floatFromInt(page.height()))), .w = @floatFromInt(width), .h = @floatFromInt(page.height()) };
    var row = page.rowBox(0, width);
    row.x += frame.x;
    row.y += frame.y;
    return .{ .action = action, .frame = frame, .row = row };
}

pub fn draw(self: Menu, cr: *kit.c.cairo_t) void {
    menu.frame(cr, self.frame, true);
    menu.row(cr, self.row, .{ .label = self.action.label, .selected = self.hovered, .icon = self.action.icon }, true);
}

pub fn snapshot(self: Menu, allocator: std.mem.Allocator, titlebar: i32) !inspect.MenuState {
    const rows = try allocator.alloc(inspect.MenuRow, 1);
    rows[0] = .{ .id = self.action.id, .rect = .{ .x = self.row.x, .y = self.row.y + @as(f64, @floatFromInt(titlebar)), .w = self.row.w, .h = self.row.h } };
    return .{ .kind = "context", .rows = rows };
}
