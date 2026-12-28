//! Shared Classic and Clint Start/Launcher preview rim geometry and ink.
//! No window operations, pointer ownership, or backend scene state here.
const std = @import("std");
const ui = @import("ui");
const Widget = ui.layout.Widget;
pub const Slot = ui.window_chrome.Slot;
pub const width: i32 = 6;
pub const Target = struct { id: u64, slot: Slot };

pub fn slotAt(w: i32, h: i32, radius: f32, x: f32, y: f32) ?Slot {
    const slot = ui.window_chrome.bandSlotAt(w, h, width, x, y) orelse return null;
    const wf: f32 = @floatFromInt(w);
    const hf: f32 = @floatFromInt(h);
    if (ui.sdf.sdRoundedBox(x, y, 0, 0, wf, hf, @min(radius, @min(wf, hf) / 2)) > 0) return null;
    return slot;
}

pub fn paint(row: *const Widget, renderer: *ui.paint.Renderer, hovered: ?Slot) void {
    const w = @floor(row.computed_width);
    const h = @floor(row.computed_height);
    if (w < 4 * @as(f32, @floatFromInt(width)) or h < 4 * @as(f32, @floatFromInt(width))) return;
    const x = row.computed_x;
    const y = row.computed_y;
    const radius = if (row.kind.row.background) |style| style.radius else 0;
    const accent = (renderer.palette orelse ui.theme.global).accent;
    const rim: ui.layout.RectStyle = .{
        .color = .{ 0, 0, 0, 0 }, .radius = radius, .border_width = 1.25,
        .border_color = .{ accent[0], accent[1], accent[2], accent[3] * 0.65 },
    };
    renderer.fillRect(x, y, w, h, rim);
    const active_slot = hovered orelse return;
    var active = rim;
    active.border_width = 3;
    active.border_color = accent;
    // Paint the highlighted part of the same rounded outline. Sample the
    // shared hit policy for each strip so the light matches the click zone.
    const band: f32 = @floatFromInt(width);
    const xs = [_]f32{ 0, w / 4, w * 3 / 4, w };
    const ys = [_]f32{ band, h / 4, h * 3 / 4, h - band };
    const clip = renderer.clip;
    defer renderer.clip = clip;
    for (0..3) |i| {
        for ([_]f32{ 0, h - band }) |sy| {
            segment(renderer, clip, active, x, y, w, h, active_slot, .{ .x = xs[i], .y = sy, .w = xs[i + 1] - xs[i], .h = band });
        }
        for ([_]f32{ 0, w - band }) |sx| {
            segment(renderer, clip, active, x, y, w, h, active_slot, .{ .x = sx, .y = ys[i], .w = band, .h = ys[i + 1] - ys[i] });
        }
    }
}

fn segment(renderer: *ui.paint.Renderer, clip: ?ui.paint.ClipRect, style: ui.layout.RectStyle, x: f32, y: f32, w: f32, h: f32, slot: Slot, strip: ui.paint.ClipRect) void {
    if (strip.w <= 0 or strip.h <= 0) return;
    if (ui.window_chrome.bandSlotAt(@intFromFloat(w), @intFromFloat(h), width, strip.x + strip.w / 2, strip.y + strip.h / 2) != slot) return;
    renderer.clip = ui.paint.intersectClip(clip, .{ .x = x + strip.x, .y = y + strip.y, .w = strip.w, .h = strip.h });
    renderer.fillRect(x, y, w, h, style);
}

test "Start preview band keeps all eight shared zones and excludes its center" {
    const cases = [_]struct { x: f32, y: f32, slot: Slot }{
        .{ .x = 16, .y = 2, .slot = .top_left },
        .{ .x = 100, .y = 2, .slot = .top },
        .{ .x = 180, .y = 2, .slot = .top_right },
        .{ .x = 2, .y = 50, .slot = .left },
        .{ .x = 197, .y = 50, .slot = .right },
        .{ .x = 16, .y = 97, .slot = .bottom_left },
        .{ .x = 100, .y = 97, .slot = .bottom },
        .{ .x = 180, .y = 97, .slot = .bottom_right },
    };
    for (cases) |c| try std.testing.expectEqual(@as(?Slot, c.slot), slotAt(200, 100, 10, c.x, c.y));
    try std.testing.expect(slotAt(200, 100, 10, 100, 50) == null);
    try std.testing.expect(slotAt(200, 100, 10, 0, 0) == null);
}
