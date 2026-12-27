//! Shared Classic and Clint unread count, anchored to the bell top.
const std = @import("std");
const ui = @import("ui");

const font_size: f32 = 12;
const badge_height: f32 = 16;
const right_inset: f32 = 2;

pub const Slot = struct { x: f32, y: f32, w: f32, h: f32 };
const Geometry = struct { x: f32, y: f32, w: f32, h: f32 };
const Color = [4]f32;

fn labelFor(unread: usize, buf: *[3]u8) []const u8 {
    if (unread == 0) return "";
    if (unread > 99) return "99+";
    return std.fmt.bufPrint(buf, "{d}", .{unread}) catch unreachable;
}

/// The tray slot is supplied in the same logical coordinates as the bell,
/// not the current damage buffer. Enlargement cannot reach another item.
fn geometry(slot: Slot, icon_y: f32, count: usize) ?Geometry {
    if (count == 0 or slot.w < 8 or slot.h < 8) return null;
    const ideal_width: f32 = if (count < 10) 18 else if (count < 100) 24 else 30;
    const w = @min(ideal_width, slot.w - right_inset);
    const h = @min(badge_height, slot.h);
    return .{
        .x = slot.x + slot.w - right_inset - w,
        .y = std.math.clamp(icon_y - 3, slot.y, slot.y + slot.h - h),
        .w = w,
        .h = h,
    };
}

fn linear(component: f32) f32 {
    return if (component <= 0.04045) component / 12.92 else std.math.pow(f32, (component + 0.055) / 1.055, 2.4);
}

fn luminance(color: Color) f32 {
    return 0.2126 * linear(color[0]) + 0.7152 * linear(color[1]) + 0.0722 * linear(color[2]);
}

fn contrastInk(background: Color) Color {
    const l = luminance(background);
    // Select the greater contrast. On an opaque background this always
    // gives at least 4.58:1 without changing the selected danger token's hue.
    return if ((l + 0.05) / 0.05 >= 1.05 / (l + 0.05)) .{ 0, 0, 0, 1 } else .{ 1, 1, 1, 1 };
}

fn backgroundColor() Color {
    var color = ui.theme.taskbar(.danger);
    // The underlying bell and translucent taskbar must not affect legibility.
    color[3] = 1;
    return color;
}

fn fittedStyle(renderer: *const ui.paint.Renderer, box: Geometry, label: []const u8, ink: Color) ui.layout.TextStyle {
    const available = @max(1, box.w - (if (box.w < 24) @as(f32, 2) else 4));
    var style: ui.layout.TextStyle = .{ .content = label, .font_size = @min(font_size, box.h - 2), .weight = 700, .color = ink };
    // In the ordinary 34pt tray slot the 12pt face fits. At the minimum
    // tray size, keep all of 99+ inside its existing item rather than clip.
    while (style.font_size > 6 and renderer.textWidth(style) > available) {
        style.font_size -= 0.5;
    }
    return style;
}

pub fn paint(renderer: *ui.paint.Renderer, slot: Slot, icon_y: f32, unread: usize) void {
    const box = geometry(slot, icon_y, unread) orelse return;
    var buf: [3]u8 = undefined;
    const label = labelFor(unread, &buf);
    const background = backgroundColor();
    renderer.fillRect(box.x, box.y, box.w, box.h, .{ .color = background, .radius = box.h / 2 });
    const style = fittedStyle(renderer, box, label, contrastInk(background));
    renderer.drawTextCentered(box.x, box.y, box.w, box.h, style);
}

test "badge plan enlarges digits and bounds count and geometry across densities" {
    const t = std.testing;
    var buf: [3]u8 = undefined;
    try t.expectEqualStrings("", labelFor(0, &buf));
    try t.expectEqualStrings("6", labelFor(6, &buf));
    try t.expectEqualStrings("99", labelFor(99, &buf));
    try t.expectEqualStrings("99+", labelFor(100, &buf));
    try t.expectEqualStrings("99+", labelFor(std.math.maxInt(usize), &buf));
    const slot: Slot = .{ .x = 10, .y = 4, .w = 34, .h = 34 };
    const six = geometry(slot, 11, 6).?;
    try t.expectEqual(@as(f32, 18), six.w);
    try t.expectEqual(@as(f32, 16), six.h);
    try t.expectEqual(@as(f32, 12), font_size);
    try t.expectEqual(@as(f32, 24), geometry(slot, 11, 99).?.w);
    try t.expectEqual(@as(f32, 30), geometry(slot, 11, 100).?.w);
    try t.expect(geometry(slot, 11, 0) == null);
    for ([_]f32{ 1, 1.25, 1.5 }) |scale| {
        for ([_]Slot{ slot, .{ .x = -4, .y = -3, .w = 20, .h = 20 } }) |cell| {
            for ([_]usize{ 6, 99, 1000 }) |count| {
                const b = geometry(cell, cell.y, count).?;
                try t.expect(@round(b.x * scale) >= @round(cell.x * scale));
                try t.expect(@round((b.x + b.w) * scale) <= @round((cell.x + cell.w) * scale));
                try t.expect(@round(b.y * scale) >= @round(cell.y * scale));
                try t.expect(@round((b.y + b.h) * scale) <= @round((cell.y + cell.h) * scale));
            }
        }
    }
}

test "badge contrast selects readable ink for both dark and light danger tokens" {
    const t = std.testing;
    try t.expectEqual(@as(Color, .{ 1, 1, 1, 1 }), contrastInk(.{ 0.6, 0.03, 0.03, 1 }));
    try t.expectEqual(@as(Color, .{ 0, 0, 0, 1 }), contrastInk(.{ 0.9725, 0.4431, 0.4431, 1 }));
    for ([_]Color{
        .{ 0.9725, 0.4431, 0.4431, 1 },
        .{ 0.6, 0.03, 0.03, 1 },
        .{ 0.46, 0.46, 0.46, 1 },
        .{ 0, 0, 0, 1 },
        .{ 1, 1, 1, 1 },
    }) |bg| {
        const a = luminance(bg);
        const b = luminance(contrastInk(bg));
        try t.expect((@max(a, b) + 0.05) / (@min(a, b) + 0.05) >= 4.5);
    }
}

test "badge raster uses larger actual glyphs at three densities and bounds 99+" {
    const t = std.testing;
    const saved = ui.theme.taskbar_override;
    defer ui.theme.taskbar_override = saved;
    var test_theme = ui.theme.global;
    test_theme.danger = .{ 0.6, 0.03, 0.03, 1 };
    ui.theme.taskbar_override = test_theme;
    const slot: Slot = .{ .x = 4, .y = 4, .w = 34, .h = 34 };
    const icon_y: f32 = 11;
    const old: Geometry = .{ .x = slot.x + slot.w - 13 - 2, .y = icon_y - 3, .w = 13, .h = 12 };
    const current = geometry(slot, icon_y, 6).?;
    for ([_]f32{ 1, 1.25, 1.5 }) |scale| {
        const pw = ui.text.devicePixels(42, scale);
        const ph = ui.text.devicePixels(42, scale);
        const len: usize = @intCast(pw * ph);
        const pixels = try t.allocator.alloc(u32, len);
        defer t.allocator.free(pixels);
        const blank = try t.allocator.alloc(u32, len);
        defer t.allocator.free(blank);
        @memset(pixels, 0);
        @memset(blank, 0);
        var renderer = ui.paint.Renderer.init(pixels, pw, ph, scale);
        var bare = ui.paint.Renderer.init(blank, pw, ph, scale);
        const danger = ui.theme.taskbar(.danger);
        bare.fillRect(old.x, old.y, old.w, old.h, .{ .color = danger, .radius = 6 });
        renderer.fillRect(old.x, old.y, old.w, old.h, .{ .color = danger, .radius = 6 });
        renderer.drawTextCentered(old.x, old.y, old.w, old.h, .{ .content = "6", .font_size = 9, .weight = 700, .color = .{ 1, 1, 1, 1 } });
        var old_ink: usize = 0;
        for (pixels, blank) |p, b| old_ink += @intFromBool(p != b);
        @memset(pixels, 0);
        @memset(blank, 0);
        renderer = ui.paint.Renderer.init(pixels, pw, ph, scale);
        bare = ui.paint.Renderer.init(blank, pw, ph, scale);
        bare.fillRect(current.x, current.y, current.w, current.h, .{ .color = backgroundColor(), .radius = current.h / 2 });
        paint(&renderer, slot, icon_y, 6);
        var new_ink: usize = 0;
        for (pixels, blank) |p, b| new_ink += @intFromBool(p != b);
        try t.expect(old_ink > 0 and new_ink > old_ink);

        for ([_]Slot{ slot, .{ .x = 4, .y = 4, .w = 20, .h = 20 } }) |cell| {
            @memset(pixels, 0);
            renderer = ui.paint.Renderer.init(pixels, pw, ph, scale);
            const box = geometry(cell, cell.y, 9999).?;
            const style = fittedStyle(&renderer, box, "99+", contrastInk(backgroundColor()));
            const padding: f32 = if (box.w < 24) 2 else 4;
            try t.expect(renderer.textWidth(style) <= box.w - padding);
            paint(&renderer, cell, cell.y, 9999);
            const l: usize = @intCast(ui.text.devicePixels(@intFromFloat(cell.x), scale));
            const r: usize = @intCast(ui.text.devicePixels(@intFromFloat(cell.x + cell.w), scale));
            const top: usize = @intCast(ui.text.devicePixels(@intFromFloat(cell.y), scale));
            const bottom: usize = @intCast(ui.text.devicePixels(@intFromFloat(cell.y + cell.h), scale));
            const stride: usize = @intCast(pw);
            var count: usize = 0;
            for (pixels, 0..) |pixel, i| if (pixel != 0) {
                count += 1;
                try t.expect(i % stride >= l and i % stride < r);
                try t.expect(i / stride >= top and i / stride < bottom);
            };
            try t.expect(count > 0);
        }
    }
}
