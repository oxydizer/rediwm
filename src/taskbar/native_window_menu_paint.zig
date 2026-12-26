//! Paint only compositor-selected actions; the seat owns the menu lease.
const native = @import("c_native");
const ui = @import("ui");
const i18n = @import("i18n");
const model = @import("../window_menu_model.zig");
const Box = native.struct_window_menu_box;

fn label(action: model.Action) []const u8 {
    return switch (action) {
        .maximize => i18n.tr("Maximize"),
        .restore, .exit_fullscreen => i18n.tr("Restore"),
        .minimize => i18n.tr("Minimize"),
        .close => i18n.tr("Close"),
    };
}

pub fn paint(_: ?*anyopaque, raw: [*c]const native.struct_window_menu, pixels: [*c]u32) callconv(.c) bool {
    const menu: *const native.struct_window_menu = raw orelse return false;
    if (menu.count == 0 or menu.count > menu.actions.len or menu.box.width <= 0 or menu.box.height != model.height(menu.count)) return false;
    const width: f32 = @floatFromInt(menu.box.width);
    const h: f32 = @floatFromInt(menu.box.height);
    const data = pixels[0..@intCast(menu.box.width * menu.box.height)];
    @memset(data, 0);
    var renderer = ui.paint.Renderer.init(data, menu.box.width, menu.box.height, 1);
    const palette = ui.theme.global;
    renderer.palette = palette;
    renderer.fillRect(0, 0, width, h, .{ .color = palette.popup_bg orelse palette.window_bg, .radius = palette.popup_radius, .border_width = 1, .border_color = palette.border });
    for (menu.actions[0..menu.count], 0..) |id, index| {
        const action = stdAction(id) orelse return false;
        const bounds = model.row(Box, menu.box.width, index);
        const y: f32 = @floatFromInt(bounds.y);
        if (index > 0) renderer.fillRect(12, y - 4, @max(0, width - 24), 1, .{ .color = palette.border_soft });
        const row: ui.layout.Widget = .{
            .kind = .{ .row = .{ .state = if (menu.selected == @as(i32, @intCast(index))) .hover else .idle } },
            .computed_x = @floatFromInt(bounds.x),
            .computed_y = y,
            .computed_width = @floatFromInt(bounds.width),
            .computed_height = @floatFromInt(bounds.height),
        };
        ui.paint.paint(&row, &renderer);
        renderer.drawText(18, y, @max(0, width - 36), model.row_height, .{ .content = label(action), .font_size = palette.font_size, .color = palette.window_fg });
    }
    return true;
}

fn stdAction(id: u32) ?model.Action {
    return switch (id) {
        1 => .maximize,
        2 => .restore,
        3 => .minimize,
        4 => .close,
        5 => .exit_fullscreen,
        else => null,
    };
}
