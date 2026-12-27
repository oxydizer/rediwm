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

const white_ink: Color = .{ 1, 1, 1, 1 };
const black_ink: Color = .{ 0, 0, 0, 1 };

/// One small physical-pixel stroke at 100–150%; scale with higher densities.
fn strokeRadius(scale: f32) usize {
    return @intFromFloat(@max(1, @round(scale * 0.75)));
}

fn horizontalPadding(box: Geometry) f32 {
    // Preserve the existing narrow-cell caption fit; two logical pixels
    // still reserve one logical edge at either side. Normal cells have four.
    return if (box.w < 24) 2 else 4;
}

/// The source is the actual white glyph's premultiplied mask. Dilate its
/// alpha by the stroke radius, then compose white over black, without blur
/// or a second pass through text shaping. The result is premultiplied.
fn outlinedPixels(glyph: []const u32, out: []u32, w: usize, h: usize, radius: usize) void {
    for (0..h) |y| for (0..w) |x| {
        const at = y * w + x;
        const a = glyph[at] >> 24;
        var black = a;
        for (y -| radius..@min(h, y + radius + 1)) |ny| {
            for (x -| radius..@min(w, x + radius + 1)) |nx| {
                black = @max(black, glyph[ny * w + nx] >> 24);
            }
        }
        const alpha = a + (black * (255 - a) + 127) / 255;
        out[at] = (alpha << 24) | (a * 0x010101);
    };
}

fn backgroundColor() Color {
    var color = ui.theme.taskbar(.danger);
    // The underlying bell and translucent taskbar must not affect legibility.
    color[3] = 1;
    return color;
}

fn fittedStyle(renderer: *const ui.paint.Renderer, box: Geometry, label: []const u8) ui.layout.TextStyle {
    const available = @max(1, box.w - horizontalPadding(box));
    var style: ui.layout.TextStyle = .{ .content = label, .font_size = @min(font_size, box.h - 2), .weight = 700, .color = white_ink };
    // In the ordinary 34pt tray slot the 12pt face fits. At the minimum
    // tray size, keep all of 99+ inside its existing item rather than clip.
    while (style.font_size > 6 and renderer.textWidth(style) > available) {
        style.font_size -= 0.5;
    }
    return style;
}

fn drawOutlineFallback(renderer: *ui.paint.Renderer, box: Geometry, style: ui.layout.TextStyle) void {
    // Only an allocation failure or an extreme scale takes this path.
    var edge = style;
    edge.color = black_ink;
    for ([_][2]f32{ .{ -0.75, 0 }, .{ 0.75, 0 }, .{ 0, -0.75 }, .{ 0, 0.75 } }) |offset|
        renderer.drawTextCentered(box.x + offset[0], box.y + offset[1], box.w, box.h, edge);
    renderer.drawTextCentered(box.x, box.y, box.w, box.h, style);
}

fn drawOutlined(renderer: *ui.paint.Renderer, box: Geometry, style: ui.layout.TextStyle) void {
    const scale = renderer.scale;
    // Use the exact device-pixel bounds even in Classic's partial tray
    // repaint. Paint the whole tiny glyph mask; the existing image painter
    // clips its final composition to the real damage rectangle.
    const left = @floor(box.x * scale);
    const top = @floor(box.y * scale);
    const w: i32 = @intFromFloat(@ceil((box.x + box.w) * scale) - left);
    const h: i32 = @intFromFloat(@ceil((box.y + box.h) * scale) - top);
    if (w <= 0 or h <= 0) return;
    const count: usize = @as(usize, @intCast(w)) * @as(usize, @intCast(h));
    // Normal output densities need fewer than 2,000 pixels. Use the stack
    // and fall back to a bounded allocation only on unusually high scales.
    var scratch: [8192 * 2]u32 = undefined;
    const workspace = if (count <= 8192)
        scratch[0 .. count * 2]
    else blk: {
        if (count > 32768) return drawOutlineFallback(renderer, box, style);
        break :blk std.heap.page_allocator.alloc(u32, count * 2) catch return drawOutlineFallback(renderer, box, style);
    };
    defer if (count > 8192) std.heap.page_allocator.free(workspace);
    const glyph = workspace[0..count];
    const outlined = workspace[count..];
    @memset(glyph, 0);
    const x = left / scale;
    const y = top / scale;
    var mask = ui.paint.Renderer.init(glyph, w, h, scale);
    mask.palette = renderer.palette;
    mask.drawTextCentered(box.x - x, box.y - y, box.w, box.h, style);
    outlinedPixels(glyph, outlined, @intCast(w), @intCast(h), strokeRadius(scale));
    // This is a device-aligned 1:1 composite, not a scaled bitmap.
    renderer.drawImageCover(x, y, @as(f32, @floatFromInt(w)) / scale, @as(f32, @floatFromInt(h)) / scale, box.h / 2, .{
        .pixels = outlined,
        .width = w,
        .height = h,
    });
}

pub fn paint(renderer: *ui.paint.Renderer, slot: Slot, icon_y: f32, unread: usize) void {
    const box = geometry(slot, icon_y, unread) orelse return;
    var buf: [3]u8 = undefined;
    const label = labelFor(unread, &buf);
    const background = backgroundColor();
    renderer.fillRect(box.x, box.y, box.w, box.h, .{ .color = background, .radius = box.h / 2 });
    const style = fittedStyle(renderer, box, label);
    drawOutlined(renderer, box, style);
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

test "badge stroke composes opaque black edge and white core without blur at fractional scales" {
    const t = std.testing;
    const glyph = [_]u32{
        0, 0, 0,          0,          0,
        0, 0, 0,          0,          0,
        0, 0, 0xffffffff, 0x80808080, 0,
        0, 0, 0,          0,          0,
        0, 0, 0,          0,          0,
    };
    var out: [glyph.len]u32 = undefined;
    for ([_]f32{ 1, 1.25, 1.5 }) |scale| {
        try t.expectEqual(@as(usize, 1), strokeRadius(scale));
        outlinedPixels(&glyph, &out, 5, 5, strokeRadius(scale));
        try t.expectEqual(@as(u32, 0xffffffff), out[12]); // white core
        try t.expectEqual(@as(u32, 0xff808080), out[13]); // white AA over black
        try t.expectEqual(@as(u32, 0xff000000), out[7]); // contiguous outline
        try t.expectEqual(@as(u32, 0x80000000), out[14]); // AA outer edge
        try t.expectEqual(@as(u32, 0), out[0]); // untouched exterior
        for (out) |pixel| try t.expect((pixel & 0xff) <= pixel >> 24);
    }
    try t.expectEqual(@as(usize, 2), strokeRadius(2));
    try t.expectEqual(@as(f32, 2), horizontalPadding(geometry(.{ .x = 0, .y = 0, .w = 20, .h = 20 }, 0, 100).?));
}

test "badge raster uses larger actual glyphs at three densities and bounds 99+" {
    const t = std.testing;
    const saved = ui.theme.taskbar_override;
    defer ui.theme.taskbar_override = saved;
    var test_theme = ui.theme.global;
    test_theme.danger = .{ 0.9725, 0.4431, 0.4431, 1 };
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
        var white: usize = 0;
        var black: usize = 0;
        for (pixels, blank) |p, b| {
            new_ink += @intFromBool(p != b);
            white += @intFromBool(p == 0xffffffff and p != b);
            black += @intFromBool(p == 0xff000000 and p != b);
        }
        try t.expect(old_ink > 0 and new_ink > old_ink);
        try t.expect(white > 0 and black > 0);

        for ([_]Slot{ slot, .{ .x = 4, .y = 4, .w = 20, .h = 20 } }) |cell| {
            @memset(pixels, 0);
            renderer = ui.paint.Renderer.init(pixels, pw, ph, scale);
            const box = geometry(cell, cell.y, 9999).?;
            const style = fittedStyle(&renderer, box, "99+");
            const padding = horizontalPadding(box);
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
