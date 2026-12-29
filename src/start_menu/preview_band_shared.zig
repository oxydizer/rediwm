//! Shared Classic and Clint preview rim geometry and ink. No input or scene ownership.
const ui = @import("ui");
pub const Slot = ui.window_chrome.Slot;
pub const Target = struct { id: u64, slot: Slot };
pub const width: i32 = 6;

pub fn slotAt(w: i32, h: i32, radius: f32, x: f32, y: f32) ?Slot {
    const slot = ui.window_chrome.bandSlotAt(w, h, width, x, y) orelse return null;
    const wf: f32 = @floatFromInt(w);
    const hf: f32 = @floatFromInt(h);
    if (ui.sdf.sdRoundedBox(x, y, 0, 0, wf, hf, @min(radius, @min(wf, hf) / 2)) > 0) return null;
    return slot;
}

pub fn paintRect(renderer: *ui.paint.Renderer, x: f32, y: f32, w_raw: f32, h_raw: f32, radius: f32, hover_slot: ?Slot) void {
    const w = @floor(w_raw);
    const h = @floor(h_raw);
    if (w < 4 * @as(f32, @floatFromInt(width)) or h < 4 * @as(f32, @floatFromInt(width))) return;
    const accent = (renderer.palette orelse ui.theme.global).accent;
    const rim: ui.layout.RectStyle = .{
        .color = .{ 0, 0, 0, 0 },
        .radius = radius,
        .border_width = 1.25,
        .border_color = .{ accent[0], accent[1], accent[2], accent[3] * 0.65 },
    };
    renderer.fillRect(x, y, w, h, rim);
    const hovered = hover_slot orelse return;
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
            segment(renderer, clip, active, x, y, w, h, hovered, .{ .x = xs[i], .y = sy, .w = xs[i + 1] - xs[i], .h = band });
        }
        for ([_]f32{ 0, w - band }) |sx| {
            segment(renderer, clip, active, x, y, w, h, hovered, .{ .x = sx, .y = ys[i], .w = band, .h = ys[i + 1] - ys[i] });
        }
    }
}

/// Widget convenience for either host. All paint and hit geometry is in paintRect.
pub fn paint(row: *const ui.layout.Widget, renderer: *ui.paint.Renderer, hover_slot: ?Slot) void {
    const radius = if (row.kind.row.background) |style| style.radius else 0;
    paintRect(renderer, row.computed_x, row.computed_y, row.computed_width, row.computed_height, radius, hover_slot);
}

fn segment(renderer: *ui.paint.Renderer, clip: ?ui.paint.ClipRect, style: ui.layout.RectStyle, x: f32, y: f32, w: f32, h: f32, slot: Slot, strip: ui.paint.ClipRect) void {
    if (strip.w <= 0 or strip.h <= 0) return;
    if (ui.window_chrome.bandSlotAt(@intFromFloat(w), @intFromFloat(h), width, strip.x + strip.w / 2, strip.y + strip.h / 2) != slot) return;
    renderer.clip = ui.paint.intersectClip(clip, .{ .x = x + strip.x, .y = y + strip.y, .w = strip.w, .h = strip.h });
    renderer.fillRect(x, y, w, h, style);
}

test "Classic card rim geometry and clip match across fractional scales" {
    const t = @import("std").testing;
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
    for (cases) |c| try t.expectEqual(@as(?Slot, c.slot), slotAt(200, 100, 10, c.x, c.y));
    try t.expect(slotAt(200, 100, 10, 100, 50) == null);
    try t.expect(slotAt(200, 100, 10, 0, 0) == null);
    for ([_]f32{ 1, 1.25, 1.5, 2 }) |scale| {
        const w: i32 = @intFromFloat(200 * scale);
        const h: i32 = @intFromFloat(100 * scale);
        const n: usize = @intCast(w * h);
        const pixels = try t.allocator.alloc(u32, n);
        defer t.allocator.free(pixels);
        @memset(pixels, 0);
        var renderer = ui.paint.Renderer.init(pixels, w, h, scale);
        const original: ui.paint.ClipRect = .{ .x = 0, .y = 0, .w = 200, .h = 100 };
        renderer.clip = original;
        paintRect(&renderer, 0, 0, 200, 100, 10, .top);
        try t.expectEqualDeep(@as(?ui.paint.ClipRect, original), renderer.clip);
        const x: usize = @intFromFloat(100 * scale);
        try t.expect(pixels[x] != 0);
        try t.expectEqual(@as(u32, 0), pixels[@as(usize, @intFromFloat(50 * scale)) * @as(usize, @intCast(w)) + x]);
    }
}

test "row convenience paints exactly the same rounded rim and restores clip" {
    const t = @import("std").testing;
    const row: ui.layout.Widget = .{ .kind = .{ .row = .{ .background = .{ .color = .{ 0, 0, 0, 0 }, .radius = 10 } } }, .computed_x = 4.25, .computed_y = 2.5, .computed_width = 200.75, .computed_height = 100.25 };
    const clip: ui.paint.ClipRect = .{ .x = 2, .y = 1, .w = 205, .h = 103 };
    const slots = [_]?Slot{ null, .top_left, .top, .top_right, .left, .right, .bottom_left, .bottom, .bottom_right };
    for ([_]f32{ 1, 1.25, 1.5, 2 }) |scale| {
        const w: i32 = @intFromFloat(220 * scale);
        const h: i32 = @intFromFloat(120 * scale);
        const n: usize = @intCast(w * h);
        const first = try t.allocator.alloc(u32, n);
        defer t.allocator.free(first);
        const second = try t.allocator.alloc(u32, n);
        defer t.allocator.free(second);
        for (slots) |slot| {
            @memset(first, 0);
            @memset(second, 0);
            var r1 = ui.paint.Renderer.init(first, w, h, scale);
            var r2 = ui.paint.Renderer.init(second, w, h, scale);
            r1.clip = clip;
            r2.clip = clip;
            paintRect(&r1, row.computed_x, row.computed_y, row.computed_width, row.computed_height, 10, slot);
            paint(&row, &r2, slot);
            try t.expectEqualSlices(u32, first, second);
            try t.expectEqualDeep(@as(?ui.paint.ClipRect, clip), r1.clip);
            try t.expectEqualDeep(r1.clip, r2.clip);
        }
    }
}
