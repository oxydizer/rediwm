//! The actual Classic Start card caption and control overlay.
const std = @import("std");
const ui = @import("ui");
const Widget = ui.layout.Widget;

/// Behind a picture that does not fill its card.
pub const backing_pixel: u32 = 0xff202226;
pub const backing: [4]f32 = .{ 32.0 / 255.0, 34.0 / 255.0, 38.0 / 255.0, 1 };

/// In a buffer of the card alone.
pub fn paint(renderer: *ui.paint.Renderer, row: *const Widget, box: anytype, focused: ?*const Widget) void {
    paintAt(renderer, row, box, 0, 0, focused);
}

/// With the card's corner at `x`, `y`. The caller clips to the card.
pub fn paintAt(renderer: *ui.paint.Renderer, row: *const Widget, box: anytype, x: f32, y: f32, focused: ?*const Widget) void {
    const dx = x - @as(f32, @floatFromInt(box.x));
    const dy = y - @as(f32, @floatFromInt(box.y));
    for (row.children) |*section| {
        const name = section.name orelse continue;
        if (std.mem.eql(u8, name, "preview_caption")) {
            var strip = renderer.palette.?.window_bg;
            strip[3] = 0.92;
            renderer.fillRect(x, section.computed_y + dy - 3, @floatFromInt(box.width), @floatFromInt(box.height), .{ .color = strip });
            for (section.children) |*child| {
                const node = localWidget(child, dx, dy);
                if (node.kind != .text) continue;
                ui.paint.paintTree(&node, renderer);
            }
        } else if (std.mem.eql(u8, name, "preview_controls")) {
            for (section.children) |*child| {
                var node = localWidget(child, dx, dy);
                if (node.kind != .button) continue;
                // Paint the same widget and its current hover/proximity
                // state, translated into this transparent card buffer.
                var dispatcher: ui.input.Dispatcher = .{ .focused = if (focused == child) &node else null };
                const previous = ui.input.active_dispatcher;
                ui.input.active_dispatcher = &dispatcher;
                defer ui.input.active_dispatcher = previous;
                ui.paint.paintTree(&node, renderer);
            }
        }
    }
}

fn localWidget(widget: *const Widget, dx: f32, dy: f32) Widget {
    var copy = widget.*;
    copy.computed_x += dx;
    copy.computed_y += dy;
    copy.children = &.{};
    return copy;
}
