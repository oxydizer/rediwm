//! The Show Desktop control at the far end of the taskbar: a slim raised lip,
//! like the bar on the selected place in Files, in a target as deep as the bar.
//! It lives in the bar's end padding, so no item moves for it.
const std = @import("std");
const ui = @import("ui");
const Rect = ui.paint.ClipRect;

const width: f32 = 3;
const length: f32 = 24;
/// Logical px between the lip and the end of a bar with the plain padding.
const inset: f32 = 5;
const plain_pad: f32 = 20;

pub const Look = struct { hover: bool = false, pressed: bool = false, active: bool = false };

/// The pointer target in bar-local coordinates. `pad` is what the bar keeps
/// free at its end; `side` a bar along the left or right of the display.
pub fn target(comptime Box: type, bar_width: i32, bar_height: i32, pad: i32, side: bool) Box {
    return if (side)
        .{ .x = 0, .y = bar_height - pad, .width = bar_width, .height = pad }
    else
        .{ .x = bar_width - pad, .y = 0, .width = pad, .height = bar_height };
}

/// The lip within its target.
fn lip(area: Rect, side: bool, look: Look) Rect {
    const along = if (side) area.w else area.h;
    const across = if (side) area.h else area.w;
    const grown: f32 = if (look.hover and !look.pressed) 1 else 0;
    const long = @min(along, @min(length + 4 * grown, @max(8, along - 12)));
    const thick = width + grown;
    // A bar cut to a shape has a deeper padding; the lip moves in with it.
    const at = across - thick - @max(inset, across - plain_pad + inset);
    const start = (along - long) / 2;
    return if (side)
        .{ .x = area.x + start, .y = area.y + at, .w = long, .h = thick }
    else
        .{ .x = area.x + at, .y = area.y + start, .w = thick, .h = long };
}

pub fn paint(renderer: *ui.paint.Renderer, area: Rect, side: bool, look: Look) void {
    if (area.w <= 0 or area.h <= 0) return;
    const box = lip(area, side, look);
    const lit = look.hover or look.active;
    var color = ui.theme.global.app_sidebar_selected_marker orelse ui.theme.shellPalette().accent;
    if (!lit) color[3] *= 0.75;
    if (lit) for (1..4) |i| {
        const halo: f32 = @floatFromInt(i);
        var glow = ui.theme.shellPalette().accent;
        glow[3] *= 0.06;
        renderer.fillRect(box.x - halo, box.y - halo, box.w + 2 * halo, box.h + 2 * halo, .{ .color = glow, .radius = halo + 1.5 });
    };
    const radius = @min(box.w, box.h) / 2;
    // Raised: the theme's relief, or a soft shadow where it has none.
    if (!renderer.reliefActive(.raised) and !look.pressed)
        renderer.fillRect(box.x + 1, box.y + 1, box.w, box.h, .{ .color = .{ 0, 0, 0, 0.35 }, .radius = radius });
    renderer.fillRect(box.x, box.y, box.w, box.h, .{ .color = color, .radius = radius, .relief = if (look.pressed) .flat else .raised });
}

test "the lip stays inside its target on every bar" {
    const t = std.testing;
    const Box = struct { x: i32, y: i32, width: i32, height: i32 };
    for ([_]bool{ false, true }) |side| for ([_]i32{ 20, 46 }) |pad| for ([_]i32{ 36, 54, 80 }) |thickness| {
        const area = if (side) target(Box, thickness, 700, pad, true) else target(Box, 1280, thickness, pad, false);
        try t.expectEqual(if (side) @as(i32, 700) else 1280, if (side) area.y + area.height else area.x + area.width);
        const rect: Rect = .{ .x = @floatFromInt(area.x), .y = @floatFromInt(area.y), .w = @floatFromInt(area.width), .h = @floatFromInt(area.height) };
        for ([_]Look{ .{}, .{ .hover = true }, .{ .hover = true, .pressed = true } }) |look| {
            const box = lip(rect, side, look);
            try t.expect(box.x >= rect.x and box.y >= rect.y and box.x + box.w <= rect.x + rect.w - (if (side) @as(f32, 0) else 4) and box.y + box.h <= rect.y + rect.h - (if (side) @as(f32, 4) else 0));
            try t.expect(if (side) box.w > box.h else box.h > box.w);
        }
    };
}
