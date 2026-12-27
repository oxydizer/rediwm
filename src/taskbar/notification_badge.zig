//! Shared Classic and Clint unread count, anchored to the bell top.
const std = @import("std");
const ui = @import("ui");

pub fn paint(renderer: *ui.paint.Renderer, right: f32, icon_y: f32, unread: usize) void {
    if (unread == 0) return;
    var buf: [8]u8 = undefined;
    const label = std.fmt.bufPrint(&buf, "{d}", .{unread}) catch return;
    const width: f32 = if (unread > 9) 18 else 13;
    const x = right - width - 2;
    const y = icon_y - 3;
    renderer.fillRect(x, y, width, 12, .{ .color = ui.theme.taskbar(.danger), .radius = 6 });
    renderer.drawTextCentered(x, y, width, 12, .{ .content = label, .font_size = 9, .weight = 700, .color = .{ 1, 1, 1, 1 } });
}
