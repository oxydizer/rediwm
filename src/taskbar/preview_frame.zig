//! A taskbar preview's panel: where it settles beside its chip, where the
//! window goes inside it, and its painted background. Both compositors use
//! it; projection, blur and the window's own pictures stay with the host.
const std = @import("std");
const ui = @import("ui");
const laser = @import("../effects/laser.zig");
const geometry = @import("../switcher/preview_geometry.zig");
const popup_geometry = @import("../popup_geometry.zig");

/// Space between the panel's edge and the window inside it, logical px.
pub const pad: i32 = @intFromFloat(geometry.taskbar_pad);
pub const title_height = geometry.taskbar_title_height;

fn rectOf(box: anytype) laser.Rect {
    return .{ .x = @floatFromInt(box.x), .y = @floatFromInt(box.y), .w = @floatFromInt(box.width), .h = @floatFromInt(box.height) };
}

/// The panel for a window of `source` beside `trigger`; null without room.
/// `popups` is where taskbar panels may go, `usable` what the preset is
/// measured against on a horizontal taskbar, `output` the whole display.
pub fn place(comptime Box: type, preset: laser.Preset, source: [2]f32, title: bool, trigger: Box, position: anytype, usable: Box, popups: Box, output: Box) ?Box {
    const edge: laser.Edge = switch (position) {
        .top => .top,
        .bottom => .bottom,
        .left => .left,
        .right => .right,
    };
    const natural = geometry.taskbarNatural(source, title);
    const rect = laser.previewRect(
        preset,
        natural[0],
        natural[1],
        rectOf(trigger),
        edge,
        rectOf(if (position.vertical()) popups else usable),
        rectOf(output),
    ) orelse return null;
    const box = laser.snap(rect);
    if (!geometry.taskbarRoom(box[2], box[3])) return null;
    // On the popups' base line, whatever the preset's gap.
    if (popup_geometry.sideTaskbarPopup(popups, position, trigger.y + @divTrunc(trigger.height, 2), box[2], box[3], laser.popup_base_gap)) |side| return side;
    return .{ .x = box[0], .y = popup_geometry.taskbarPopupY(popups, position, box[3], laser.popup_base_gap), .width = box[2], .height = box[3] };
}

/// What the window is fitted into, in the panel's own coordinates.
pub fn content(comptime Box: type, panel: Box, title: bool) Box {
    const top: i32 = pad + @as(i32, if (title) title_height else 0);
    return .{ .x = pad, .y = top, .width = @max(0, panel.width - 2 * pad), .height = @max(0, panel.height - top - pad) };
}

/// The projection setting's opacity, kept readable.
pub fn opacity(configured: f32) f32 {
    return std.math.clamp(configured, 0.55, 0.92);
}

/// A projected panel's body. One opacity for the whole surface, never the
/// theme's on top of it: the text above stays opaque.
pub fn paintBody(renderer: *ui.paint.Renderer, width: f32, height: f32, alpha: f32) void {
    const palette = renderer.palette.?;
    var fill = palette.popup_bg orelse palette.window_bg;
    fill[3] = alpha;
    paintEdge(renderer, width, height, fill);
}

/// A panel's edge around `fill`; clear for one that lies over its material.
pub fn paintEdge(renderer: *ui.paint.Renderer, width: f32, height: f32, fill: [4]f32) void {
    const palette = renderer.palette.?;
    const border = palette.popup_border orelse palette.border_hover;
    renderer.fillRect(0, 0, width, height, .{ .color = fill, .radius = palette.popup_radius, .border_width = 1, .border_color = border });
    renderer.fillRect(1, 1, width - 2, height - 2, .{ .color = .{ 0, 0, 0, 0 }, .radius = @max(0, palette.popup_radius - 1), .border_width = 1, .border_color = .{ border[0], border[1], border[2], border[3] * 0.18 } });
}

pub fn paintTitle(renderer: *ui.paint.Renderer, width: i32, label: []const u8) void {
    const color = renderer.palette.?.window_fg;
    const rect: ui.text.Rect = .{ .x = pad, .y = pad, .w = @max(1, width - 2 * pad), .h = title_height };
    ui.text.draw(renderer.pixels, renderer.width, renderer.height, rect, label, .{ .r = color[0], .g = color[1], .b = color[2], .a = color[3] }, renderer.scale, .manrope, ui.theme.global.taskbar_title_size) catch {};
}

test "native chip preview panel sits on the popup line on every edge and keeps the window's shape" {
    const Box = struct { x: i32 = 0, y: i32 = 0, width: i32 = 0, height: i32 = 0 };
    const Position = @import("config").types.TaskbarPosition;
    const t = std.testing;
    const output: Box = .{ .width = 1920, .height = 1080 };
    for (std.enums.values(Position)) |position| {
        const bar = 40;
        const free: Box = switch (position) {
            .top => .{ .y = bar, .width = 1920, .height = 1080 - bar },
            .bottom => .{ .width = 1920, .height = 1080 - bar },
            .left => .{ .x = bar, .width = 1920 - bar, .height = 1080 },
            .right => .{ .width = 1920 - bar, .height = 1080 },
        };
        const chip: Box = switch (position) {
            .top => .{ .x = 900, .width = 120, .height = bar },
            .bottom => .{ .x = 900, .y = 1080 - bar, .width = 120, .height = bar },
            .left => .{ .y = 500, .width = bar, .height = 40 },
            .right => .{ .x = 1920 - bar, .y = 500, .width = bar, .height = 40 },
        };
        const box = place(Box, .balanced, .{ 1600, 900 }, false, chip, position, free, free, output).?;
        const gap = laser.popup_base_gap;
        switch (position) {
            .top => try t.expectEqual(bar + gap, box.y),
            .bottom => try t.expectEqual(1080 - bar - gap, box.y + box.height),
            .left => try t.expectEqual(bar + gap, box.x),
            .right => try t.expectEqual(1920 - bar - gap, box.x + box.width),
        }
        const inner = content(Box, box, false);
        try t.expectApproxEqAbs(@as(f32, 16.0 / 9.0), @as(f32, @floatFromInt(inner.width)) / @as(f32, @floatFromInt(inner.height)), 0.05);
        try t.expectEqual(inner.y + title_height, content(Box, box, true).y);
    }
    try t.expect(place(Box, .balanced, .{ 0, 900 }, false, output, Position.bottom, output, output, output) == null);
}
