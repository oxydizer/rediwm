//! Shapes from glyphs.zig, read back as pixels: lines join across cells of
//! fractional width at one thickness, blocks tile without gaps or overlap.
const std = @import("std");
const c = @import("c_gfx");
const glyphs = @import("glyphs.zig");

const Canvas = struct {
    surface: *c.cairo_surface_t,
    cr: *c.cairo_t,

    fn init(w: c_int, h: c_int) Canvas {
        const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, w, h).?;
        return .{ .surface = surface, .cr = c.cairo_create(surface).? };
    }

    fn deinit(self: Canvas) void {
        c.cairo_destroy(self.cr);
        c.cairo_surface_destroy(self.surface);
    }

    fn draw(self: Canvas, cp: u32, x0: f64, y0: f64, x1: f64, y1: f64) void {
        std.debug.assert(glyphs.draw(self.cr, cp, x0, y0, x1, y1, .{ 1, 1, 1, 1 }));
    }

    fn alpha(self: Canvas, x: c_int, y: c_int) u8 {
        c.cairo_surface_flush(self.surface);
        const data = c.cairo_image_surface_get_data(self.surface);
        const stride = c.cairo_image_surface_get_stride(self.surface);
        const pixel: *const u32 = @ptrCast(@alignCast(data + @as(usize, @intCast(y * stride + x * 4))));
        return @intCast(pixel.* >> 24);
    }

    /// The rows of column `x` that are painted, as a bit set.
    fn column(self: Canvas, x: c_int, h: c_int) u64 {
        var rows: u64 = 0;
        for (0..@intCast(h)) |y| if (self.alpha(x, @intCast(y)) > 127) {
            rows |= @as(u64, 1) << @intCast(y);
        };
        return rows;
    }

    fn row(self: Canvas, y: c_int, w: c_int) u64 {
        var cols: u64 = 0;
        for (0..@intCast(w)) |x| if (self.alpha(@intCast(x), y) > 127) {
            cols |= @as(u64, 1) << @intCast(x);
        };
        return cols;
    }
};

test "box lines join across fractional cells at one thickness" {
    const canvas = Canvas.init(48, 40);
    defer canvas.deinit();
    // Cells 9.6 px wide snap to 10 and 9 px; ─ must not jog or thin out.
    for (0..5) |i| {
        const x: f64 = @as(f64, @floatFromInt(i)) * 9.6;
        canvas.draw(0x2500, x, 0, x + 9.6, 20);
        canvas.draw(0x2502, x, 20, x + 9.6, 40);
    }
    const line = canvas.column(0, 20);
    try std.testing.expectEqual(@as(u32, 1), @popCount(line));
    for (1..48) |x| try std.testing.expectEqual(line, canvas.column(@intCast(x), 20));
    // │ in each column runs the full height of its cell.
    for (0..5) |i| {
        const x: f64 = @as(f64, @floatFromInt(i)) * 9.6;
        const middle: c_int = @intFromFloat(@round(x) + 4);
        var painted: u32 = 0;
        for (20..40) |y| painted += @intFromBool(canvas.alpha(middle, @intCast(y)) > 127 or canvas.alpha(middle - 1, @intCast(y)) > 127);
        try std.testing.expectEqual(@as(u32, 20), painted);
    }
}

test "crossings and double lines" {
    const plus = Canvas.init(9, 20);
    defer plus.deinit();
    plus.draw(0x253c, 0, 0, 9, 20); // ┼ reaches every edge
    try std.testing.expect(plus.alpha(4, 0) > 127 and plus.alpha(4, 19) > 127);
    try std.testing.expect(plus.alpha(0, 9) > 127 and plus.alpha(8, 9) > 127);

    const double = Canvas.init(9, 20);
    defer double.deinit();
    double.draw(0x256c, 0, 0, 9, 20); // ╬: four inner corners, open centre
    try std.testing.expectEqual(@as(u64, 0b101000), double.row(0, 9));
    try std.testing.expectEqual(@as(u64, 0b101000), double.row(19, 9));
    try std.testing.expectEqual(@as(u64, 0b10100000000), double.column(0, 20));
    try std.testing.expectEqual(@as(u32, 0), double.alpha(4, 9));
    try std.testing.expectEqual(@as(u32, 0), double.alpha(4, 8));
    try std.testing.expect(double.alpha(3, 8) > 127 and double.alpha(5, 10) > 127);

    const corner = Canvas.init(9, 20);
    defer corner.deinit();
    corner.draw(0x2557, 0, 0, 9, 20); // ╗: outer corner top right, inner below it
    try std.testing.expect(corner.alpha(5, 8) > 127 and corner.alpha(3, 10) > 127);
    try std.testing.expectEqual(@as(u32, 0), corner.alpha(4, 9));
    try std.testing.expectEqual(@as(u64, 0), corner.row(0, 9));
}

test "blocks fill the snapped cell and halves tile it" {
    const full = Canvas.init(12, 24);
    defer full.deinit();
    full.draw(0x2588, 0.3, 0.4, 9.9, 21.4);
    for (0..24) |y| for (0..12) |x| {
        const inside = x < 10 and y < 21;
        try std.testing.expectEqual(inside, full.alpha(@intCast(x), @intCast(y)) == 255);
    };
    const upper = Canvas.init(9, 21);
    defer upper.deinit();
    upper.draw(0x2580, 0, 0, 9, 21);
    const lower = Canvas.init(9, 21);
    defer lower.deinit();
    lower.draw(0x2584, 0, 0, 9, 21);
    for (0..21) |y| try std.testing.expect((upper.alpha(4, @intCast(y)) == 255) != (lower.alpha(4, @intCast(y)) == 255));
    const shade = Canvas.init(9, 20);
    defer shade.deinit();
    shade.draw(0x2592, 0, 0, 9, 20);
    try std.testing.expect(shade.alpha(4, 10) > 100 and shade.alpha(4, 10) < 155);
}

test "braille dots, Powerline arrows and codepoints left to the font" {
    const dots = Canvas.init(10, 20);
    defer dots.deinit();
    dots.draw(0x2801, 0, 0, 10, 20); // dot 1 only: upper left
    var painted: u32 = 0;
    for (0..20) |y| for (0..10) |x| if (dots.alpha(@intCast(x), @intCast(y)) > 127) {
        painted += 1;
        try std.testing.expect(x < 5 and y < 5);
    };
    try std.testing.expect(painted > 0);

    const arrow = Canvas.init(9, 20);
    defer arrow.deinit();
    arrow.draw(0xe0b0, 0, 0, 9, 20);
    // The base is the cell's left edge; only its corners are cut by the slants.
    for (1..19) |y| try std.testing.expect(arrow.alpha(0, @intCast(y)) > 250);
    try std.testing.expect(arrow.alpha(0, 0) > 64 and arrow.alpha(0, 19) > 64);
    try std.testing.expect(arrow.alpha(8, 10) > 0);
    try std.testing.expectEqual(@as(u32, 0), arrow.alpha(8, 0));

    try std.testing.expect(!glyphs.handles('A'));
    try std.testing.expect(!glyphs.handles(0x25a0));
    try std.testing.expect(!glyphs.draw(arrow.cr, 'A', 0, 0, 9, 20, .{ 1, 1, 1, 1 }));
}
