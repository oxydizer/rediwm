//! The actual Classic Start card caption and control overlay.
const std = @import("std");
const ui = @import("ui");
const Widget = ui.layout.Widget;

pub fn paint(renderer: *ui.paint.Renderer, row: *const Widget, box: anytype, focused: ?*const Widget) void {
    for (row.children) |*section| {
        const name = section.name orelse continue;
        if (std.mem.eql(u8, name, "preview_caption")) {
            var strip = renderer.palette.?.window_bg;
            strip[3] = 0.92;
            renderer.fillRect(0, section.computed_y - @as(f32, @floatFromInt(box.y)) - 3, @floatFromInt(box.width), @floatFromInt(box.height), .{ .color = strip });
            for (section.children) |*child| {
                const node = localWidget(child, box);
                if (node.kind != .text) continue;
                ui.paint.paintTree(&node, renderer);
            }
        } else if (std.mem.eql(u8, name, "preview_controls")) {
            for (section.children) |*child| {
                var node = localWidget(child, box);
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

fn localWidget(widget: *const Widget, box: anytype) Widget {
    var copy = widget.*;
    copy.computed_x -= @as(f32, @floatFromInt(box.x));
    copy.computed_y -= @as(f32, @floatFromInt(box.y));
    copy.children = &.{};
    return copy;
}
