const std = @import("std");

test {
    _ = @import("graphics_tests.zig");
}
const tc = @import("model.zig").c;
const c = @import("c_gfx");

fn feed(t: *tc.FT, bytes: []const u8) void {
    tc.ft_feed(t, bytes.ptr, bytes.len);
}
fn cell(t: *tc.FT, row: i32, col: i32) !tc.FT_Cell {
    var result: tc.FT_Cell = undefined;
    try std.testing.expect(tc.ft_cell(t, row, col, &result));
    return result;
}
test "terminal accepts chunked Unicode and escape sequences, attributes and alternate screen" {
    const t = tc.ft_new(4, 20) orelse return error.OutOfMemory;
    defer tc.ft_free(t);
    for ("Aé界e\xcc\x81\x1b[31;1mZ") |byte| feed(t, &.{byte});
    try std.testing.expectEqual(@as(u32, 'A'), (try cell(t, 0, 0)).chars[0]);
    try std.testing.expectEqual(@as(u32, 'é'), (try cell(t, 0, 1)).chars[0]);
    try std.testing.expectEqual(@as(u8, 2), (try cell(t, 0, 2)).width);
    try std.testing.expectEqual(@as(u8, 0), (try cell(t, 0, 3)).width);
    try std.testing.expectEqual(@as(u32, 0x301), (try cell(t, 0, 4)).chars[1]);
    try std.testing.expect((try cell(t, 0, 5)).attrs & tc.FT_BOLD != 0);
    feed(t, "\x1b[38;2;12;34;56mQ");
    try std.testing.expectEqualSlices(u8, &.{ 12, 34, 56 }, &(try cell(t, 0, 6)).fg);
    feed(t, "\x1b[?5h");
    try std.testing.expect((try cell(t, 0, 0)).attrs & tc.FT_REVERSE != 0);
    feed(t, "\x1b[?5l");
    try std.testing.expect((try cell(t, 0, 0)).attrs & tc.FT_REVERSE == 0);
    feed(t, "\x1b[?1049h\x1b[Halternate");
    try std.testing.expectEqual(@as(u32, 'a'), (try cell(t, 0, 0)).chars[0]);
    feed(t, "\x1b[?1049l");
    try std.testing.expectEqual(@as(u32, 'A'), (try cell(t, 0, 0)).chars[0]);
    tc.ft_resize(t, 8, 30);
    try std.testing.expectEqual(@as(i32, 8), tc.ft_rows(t));
    try std.testing.expectEqual(@as(u32, 'A'), (try cell(t, 0, 0)).chars[0]);
    tc.ft_resize(t, 0, 0);
    try std.testing.expectEqual(@as(i32, 30), tc.ft_cols(t));
}
test "terminal keeps underline styles and SGR 58 colors, as Neovim sends them" {
    const t = tc.ft_new(4, 40) orelse return error.OutOfMemory;
    defer tc.ft_free(t);
    const styled = tc.FT_UNDERLINE | tc.FT_UNDERLINE_DOUBLE | tc.FT_UNDERLINE_CURLY |
        tc.FT_UNDERLINE_DOTTED | tc.FT_UNDERLINE_DASHED;
    feed(t, "\x1b[4ma\x1b[4:2mb\x1b[4:4mc\x1b[21md\x1b[4:3me\x1b[4:5mf\x1b[4mg\x1b[4:4;4:0mh\x1b[4:5;24mi\x1b[4:4;0mj");
    const expected = [_]u16{
        tc.FT_UNDERLINE,
        tc.FT_UNDERLINE | tc.FT_UNDERLINE_DOUBLE,
        tc.FT_UNDERLINE | tc.FT_UNDERLINE_DOTTED,
        tc.FT_UNDERLINE | tc.FT_UNDERLINE_DOUBLE,
        tc.FT_UNDERLINE | tc.FT_UNDERLINE_CURLY,
        tc.FT_UNDERLINE | tc.FT_UNDERLINE_DASHED,
        tc.FT_UNDERLINE,
        0,
        0,
        0,
    };
    for (expected, 0..) |attrs, col| try std.testing.expectEqual(attrs, (try cell(t, 0, @intCast(col))).attrs & styled);

    // Neovim's colon form with an empty color space, the plain colon form,
    // the semicolon forms (whose arguments must not read as SGR 2, 5 or 0),
    // and 59 back to the text color.
    feed(t, "\r\n\x1b[4:3;58:2::200:10:20mg\x1b[58:2:1:2:3mh\x1b[58;2;4;0;6mi\x1b[58;5;196mj\x1b[59mk\x1b[58:5:1;1ml");
    const colored = [_]?[3]u8{ .{ 200, 10, 20 }, .{ 1, 2, 3 }, .{ 4, 0, 6 }, .{ 255, 0, 0 }, null };
    for (colored, 0..) |rgb, col| {
        const got = try cell(t, 1, @intCast(col));
        try std.testing.expectEqual(tc.FT_UNDERLINE | tc.FT_UNDERLINE_CURLY, got.attrs & styled);
        if (rgb) |value| {
            try std.testing.expect(got.attrs & tc.FT_UNDERLINE_COLOR != 0);
            try std.testing.expectEqualSlices(u8, &value, &got.ul);
        } else try std.testing.expect(got.attrs & tc.FT_UNDERLINE_COLOR == 0);
    }
    // 58:5:1 follows the palette; the bold after it is still applied.
    tc.ft_palette(t, 1, 11, 22, 33);
    const indexed = try cell(t, 1, 5);
    try std.testing.expectEqualSlices(u8, &.{ 11, 22, 33 }, &indexed.ul);
    try std.testing.expect(indexed.attrs & tc.FT_BOLD != 0);

    // SGR 0 and a later underline without 58 drop the color; DECSC/DECRC
    // keep the color and dotted style; a non-underlined cell reports neither.
    feed(t, "\r\n\x1b[4:4;58:2::9:9:9m\x1b7\x1b[0;4mmm\x1b8\x1b[2Cn\x1b[24mo");
    for ([_]i32{ 0, 1, 3 }) |col| try std.testing.expect((try cell(t, 2, col)).attrs & tc.FT_UNDERLINE_COLOR == 0);
    try std.testing.expect((try cell(t, 2, 0)).attrs & tc.FT_UNDERLINE != 0);
    try std.testing.expectEqual(tc.FT_UNDERLINE | tc.FT_UNDERLINE_DOTTED, (try cell(t, 2, 2)).attrs & styled);
    try std.testing.expectEqualSlices(u8, &.{ 9, 9, 9 }, &(try cell(t, 2, 2)).ul);

    // The color scrolls into the history with its cell.
    for (0..6) |_| feed(t, "\r\n");
    tc.ft_resize(t, 4, 36);
    tc.ft_scroll(t, tc.ft_history(t));
    try std.testing.expectEqual(tc.FT_UNDERLINE | tc.FT_UNDERLINE_DASHED, (try cell(t, 0, 5)).attrs & styled);
    const scrolled = try cell(t, 1, 0);
    try std.testing.expectEqual(@as(u32, 'g'), scrolled.chars[0]);
    try std.testing.expectEqualSlices(u8, &.{ 200, 10, 20 }, &scrolled.ul);
    tc.ft_scroll(t, -tc.ft_history(t));

    // Neovim turns undercurl and SGR 58 on when DECRQSS echoes 4:3.
    var bytes: [64]u8 = undefined;
    _ = tc.ft_take_output(t, &bytes, bytes.len);
    for ([_][]const u8{ "4:3", "4:4", "4:5" }) |style| {
        feed(t, "\x1b[0m\x1b[");
        feed(t, style);
        feed(t, "m\x1bP$qm\x1b\\");
        const output = bytes[0..tc.ft_take_output(t, &bytes, bytes.len)];
        var expected_reply: [16]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected_reply, "\x1bP1$r{s}m\x1b\\", .{style}), output);
    }
}

test "patterned terminal underlines keep their pixels across runs and repaint clips" {
    const gfx = @import("c_gfx");
    const paint = @import("paint.zig");
    const cairo = @import("ui").cairo;
    const t = tc.ft_new(2, 10) orelse return error.OutOfMemory;
    defer tc.ft_free(t);
    // An explicit underline color draws the same ink through each foreground change.
    feed(t, "\x1b[4:4;58:2::255:0:0m   \x1b[32m     \x1b[0m\r\n");
    feed(t, "\x1b[4:5;58:2::255:0:0m   \x1b[32m     \x1b[0m");
    const view: paint.View = .{
        .x = 2.3,
        .y = 1.5,
        .w = 72.5,
        .h = 28,
        .metrics = .{ .cell_w = 7.25, .cell_h = 14, .ascent = 9, .size = 12 },
        .focused = false,
    };
    for ([_]f64{ 1, 1.6, 2 }) |scale| {
        const width = 160;
        const height = 64;
        const full = gfx.cairo_image_surface_create(gfx.CAIRO_FORMAT_ARGB32, width, height).?;
        defer gfx.cairo_surface_destroy(full);
        const clipped = gfx.cairo_image_surface_create(gfx.CAIRO_FORMAT_ARGB32, width, height).?;
        defer gfx.cairo_surface_destroy(clipped);
        const full_cr = gfx.cairo_create(full).?;
        defer gfx.cairo_destroy(full_cr);
        const clipped_cr = gfx.cairo_create(clipped).?;
        defer gfx.cairo_destroy(clipped_cr);
        gfx.cairo_scale(full_cr, scale, scale);
        gfx.cairo_scale(clipped_cr, scale, scale);
        paint.paintCells(full_cr, t, view);

        const cut = view.x + 4.5 * view.metrics.cell_w;
        for ([_][2]f64{ .{ view.x, cut }, .{ cut, view.x + view.w } }) |range| {
            gfx.cairo_save(clipped_cr);
            cairo.pixelRect(clipped_cr, range[0], view.y, range[1], view.y + view.h);
            gfx.cairo_clip(clipped_cr);
            paint.paintCells(clipped_cr, t, view);
            gfx.cairo_restore(clipped_cr);
        }
        gfx.cairo_surface_flush(full);
        gfx.cairo_surface_flush(clipped);
        const stride: usize = @intCast(@divExact(gfx.cairo_image_surface_get_stride(full), 4));
        const pixels: [*]const u32 = @ptrCast(@alignCast(gfx.cairo_image_surface_get_data(full)));
        const repainted: [*]const u32 = @ptrCast(@alignCast(gfx.cairo_image_surface_get_data(clipped)));
        try std.testing.expectEqualSlices(u32, pixels[0 .. stride * height], repainted[0 .. stride * height]);

        const left: usize = @intFromFloat(@round(view.x * scale));
        const right: usize = @intFromFloat(@round((view.x + 8 * view.metrics.cell_w) * scale));
        const thickness: usize = @intFromFloat(@round(scale));
        for ([_]usize{ 1, 3 }, 0..) |mark_length, row| {
            const baseline = view.y + @as(f64, @floatFromInt(row)) * view.metrics.cell_h + view.metrics.ascent;
            const y = @as(usize, @intFromFloat(@round(baseline * scale))) + thickness;
            for (left..right) |x| {
                const in_mark = (x - left) / thickness % (mark_length + 1) < mark_length;
                try std.testing.expectEqual(in_mark, pixels[y * stride + x] == 0xffff0000);
            }
            try std.testing.expect(pixels[y * stride + right] != 0xffff0000);
        }
    }
}
test "terminal collects only complete and bounded OSC 7 reports" {
    const t = tc.ft_new(4, 20) orelse return error.OutOfMemory;
    defer tc.ft_free(t);
    feed(t, "\x1b]7;file://localhost/a%");
    try std.testing.expect(tc.ft_directory_uri(t) == null);
    feed(t, "20b\x1b\\");
    try std.testing.expectEqualStrings("file://localhost/a%20b", std.mem.span(tc.ft_directory_uri(t)));

    feed(t, "\x1b]7;file:///");
    try std.testing.expectEqualStrings("file://localhost/a%20b", std.mem.span(tc.ft_directory_uri(t)));
    const chunk: [1024]u8 = @splat('a');
    for (0..16) |_| feed(t, &chunk);
    feed(t, "\x07");
    try std.testing.expect(tc.ft_directory_uri(t) == null);
    feed(t, "\x1b]7;file:///next\x07");
    try std.testing.expectEqualStrings("file:///next", std.mem.span(tc.ft_directory_uri(t)));
}

test "terminal coalesces BEL without redrawing or ringing for an OSC terminator" {
    const t = tc.ft_new(4, 20) orelse return error.OutOfMemory;
    defer tc.ft_free(t);
    try std.testing.expect(!tc.ft_take_bell(t));
    feed(t, "\x1b]2;quiet title\x07");
    try std.testing.expect(!tc.ft_take_bell(t));
    _ = tc.ft_changed(t);
    feed(t, "\x07\x07");
    try std.testing.expect(tc.ft_take_bell(t));
    try std.testing.expect(!tc.ft_take_bell(t));
    try std.testing.expect(!tc.ft_changed(t));
}

test "terminal reports synchronized output and retains damage through a bounded hold" {
    const t = tc.ft_new(4, 20) orelse return error.OutOfMemory;
    defer tc.ft_free(t);
    var reply: [64]u8 = undefined;
    feed(t, "\x1b[?2026$p");
    try std.testing.expectEqualStrings("\x1b[?2026;0$y", reply[0..tc.ft_take_output(t, &reply, reply.len)]);
    tc.ft_sync_enable(t);
    _ = tc.ft_changed(t);
    var rows: [4]u8 = undefined;
    _ = tc.ft_take_damage(t, &rows, rows.len);
    feed(t, "\x1b[?2026$p");
    try std.testing.expectEqualStrings("\x1b[?2026;2$y", reply[0..tc.ft_take_output(t, &reply, reply.len)]);

    feed(t, "\x1b[?25;20");
    try std.testing.expectEqual(@as(i64, 0), tc.ft_sync_deadline(t));
    feed(t, "26hhello\x1b[?2026$p");
    const deadline = tc.ft_sync_deadline(t);
    try std.testing.expect(deadline > 0);
    try std.testing.expectEqualStrings("\x1b[?2026;1$y", reply[0..tc.ft_take_output(t, &reply, reply.len)]);
    try std.testing.expect(!tc.ft_changed(t));
    try std.testing.expectEqual(@as(u32, 'h'), (try cell(t, 0, 0)).chars[0]);
    feed(t, "\x1b[?2026h");
    try std.testing.expectEqual(deadline, tc.ft_sync_deadline(t));
    feed(t, "\x1b[?2026l");
    try std.testing.expectEqual(@as(i64, 0), tc.ft_sync_deadline(t));
    try std.testing.expect(tc.ft_changed(t));
    try std.testing.expect(!tc.ft_take_damage(t, &rows, rows.len));
    try std.testing.expect(rows[0] != 0);

    // Adjacent batches before any display frame share the first deadline.
    feed(t, "\x1b[?2026hworld");
    try std.testing.expectEqual(deadline, tc.ft_sync_deadline(t));
    tc.ft_sync_expire(t, deadline - 1);
    try std.testing.expect(!tc.ft_changed(t));
    tc.ft_sync_expire(t, deadline);
    try std.testing.expectEqual(@as(i64, 0), tc.ft_sync_deadline(t));
    try std.testing.expect(tc.ft_changed(t));
    tc.ft_sync_presented(t);
    feed(t, "\x1b[?2026h\x1bc\x1b[?2026$p");
    try std.testing.expectEqual(@as(i64, 0), tc.ft_sync_deadline(t));
    try std.testing.expectEqualStrings("\x1b[?2026;2$y", reply[0..tc.ft_take_output(t, &reply, reply.len)]);
}

test "terminal progress belongs to each PTY and accepts fragmented OSC 9;4" {
    const t = tc.ft_new(4, 20) orelse return error.OutOfMemory;
    defer tc.ft_free(t);
    const other = tc.ft_new(4, 20) orelse return error.OutOfMemory;
    defer tc.ft_free(other);

    for ("\x1b]9;4;1;35\x1b\\") |byte| feed(t, &.{byte});
    try std.testing.expectEqual(tc.FT_Progress{ .state = 1, .percent = 35 }, tc.ft_progress(t));
    try std.testing.expectEqual(tc.FT_Progress{ .state = 0, .percent = -1 }, tc.ft_progress(other));

    feed(t, "\x1b]9;test notification\x07\x1b]9;4;1;4x\x07");
    feed(t, "\x1b]9;4;1;0000000000000000000000000000000000000\x07");
    try std.testing.expectEqual(tc.FT_Progress{ .state = 1, .percent = 35 }, tc.ft_progress(t));
    feed(t, "\x1b]9;4;4;800\x07");
    try std.testing.expectEqual(tc.FT_Progress{ .state = 4, .percent = 100 }, tc.ft_progress(t));
    feed(t, "\x1b]9;4;3\x07");
    try std.testing.expectEqual(tc.FT_Progress{ .state = 3, .percent = -1 }, tc.ft_progress(t));
    feed(t, "\x1b]9;4;2\x07");
    try std.testing.expectEqual(tc.FT_Progress{ .state = 2, .percent = -1 }, tc.ft_progress(t));
    feed(t, "\x1b]9;4;0\x1b\\");
    try std.testing.expectEqual(tc.FT_Progress{ .state = 0, .percent = -1 }, tc.ft_progress(t));
}

test "terminal history stays bounded and preserves a reader's position" {
    const t = tc.ft_new(3, 80) orelse return error.OutOfMemory;
    defer tc.ft_free(t);
    for (0..100) |_| feed(t, "line\r\n");
    tc.ft_scroll(t, 30);
    const top = tc.ft_line(t) - tc.ft_offset(t);
    feed(t, "new\r\n");
    try std.testing.expectEqual(top, tc.ft_line(t) - tc.ft_offset(t));
    for (0..10000) |_| feed(t, "bounded\r\n");
    try std.testing.expect(tc.ft_history(t) <= 4096);
    try std.testing.expect(tc.ft_history_bytes(t) <= 8 * 1024 * 1024);
    tc.ft_scroll(t, -100000);
    try std.testing.expectEqual(@as(i32, 0), tc.ft_offset(t));
    feed(t, "\x1b[3J");
    try std.testing.expectEqual(@as(i32, 0), tc.ft_history(t));
}
test "terminal encodes controls, application cursors, bracketed paste and mouse modes" {
    const t = tc.ft_new(4, 20) orelse return error.OutOfMemory;
    defer tc.ft_free(t);
    var bytes: [128]u8 = undefined;
    const ctrl = 4;
    const alt = 2;
    const shift = 1;
    const keys = [_]struct { sym: u32, modifiers: c_int, expected: []const u8 }{
        .{ .sym = c.XKB_KEY_c, .modifiers = ctrl, .expected = "\x03" },
        .{ .sym = c.XKB_KEY_C, .modifiers = ctrl | shift, .expected = "\x03" },
        .{ .sym = c.XKB_KEY_i, .modifiers = ctrl, .expected = "\t" },
        .{ .sym = c.XKB_KEY_j, .modifiers = ctrl, .expected = "\n" },
        .{ .sym = c.XKB_KEY_m, .modifiers = ctrl, .expected = "\r" },
        .{ .sym = c.XKB_KEY_bracketleft, .modifiers = ctrl, .expected = "\x1b" },
        .{ .sym = c.XKB_KEY_slash, .modifiers = ctrl, .expected = "\x1f" },
        .{ .sym = c.XKB_KEY_slash, .modifiers = ctrl | alt, .expected = "\x1b\x1f" },
        .{ .sym = c.XKB_KEY_space, .modifiers = ctrl, .expected = "\x00" },
        .{ .sym = c.XKB_KEY_BackSpace, .modifiers = ctrl, .expected = "\x1b\x7f" },
        .{ .sym = c.XKB_KEY_BackSpace, .modifiers = 0, .expected = "\x7f" },
        .{ .sym = c.XKB_KEY_KP_Up, .modifiers = 0, .expected = "\x1b[A" },
        .{ .sym = c.XKB_KEY_KP_Down, .modifiers = 0, .expected = "\x1b[B" },
        .{ .sym = c.XKB_KEY_KP_Right, .modifiers = 0, .expected = "\x1b[C" },
        .{ .sym = c.XKB_KEY_KP_Left, .modifiers = ctrl, .expected = "\x1b[1;5D" },
        .{ .sym = c.XKB_KEY_KP_Home, .modifiers = 0, .expected = "\x1b[H" },
        .{ .sym = c.XKB_KEY_KP_End, .modifiers = 0, .expected = "\x1b[F" },
        .{ .sym = c.XKB_KEY_KP_Insert, .modifiers = 0, .expected = "\x1b[2~" },
        .{ .sym = c.XKB_KEY_KP_Delete, .modifiers = 0, .expected = "\x1b[3~" },
        .{ .sym = c.XKB_KEY_KP_Page_Up, .modifiers = 0, .expected = "\x1b[5~" },
        .{ .sym = c.XKB_KEY_KP_Page_Down, .modifiers = 0, .expected = "\x1b[6~" },
    };
    for (keys) |key| {
        tc.ft_key(t, key.sym, "", 0, key.modifiers);
        try std.testing.expectEqualStrings(key.expected, bytes[0..tc.ft_take_output(t, &bytes, bytes.len)]);
    }
    feed(t, "\x1b[?1h");
    tc.ft_key(t, c.XKB_KEY_Up, "", 0, 0);
    tc.ft_key(t, c.XKB_KEY_KP_Up, "", 0, 0);
    tc.ft_key(t, c.XKB_KEY_KP_8, "8", 1, 0);
    try std.testing.expectEqualStrings("\x1bOA\x1bOA8", bytes[0..tc.ft_take_output(t, &bytes, bytes.len)]);
    const mixed = "one\r\ntwo\nthree\rfour";
    try std.testing.expect(tc.ft_paste(t, mixed, mixed.len));
    try std.testing.expectEqualStrings("one\rtwo\rthree\rfour", bytes[0..tc.ft_take_output(t, &bytes, bytes.len)]);
    feed(t, "\x1b[?2004h");
    try std.testing.expect(tc.ft_paste(t, "hi\r\n\x1btext", 9));
    try std.testing.expectEqualStrings("\x1b[200~hi\rtext\x1b[201~", bytes[0..tc.ft_take_output(t, &bytes, bytes.len)]);
    feed(t, "\x1b[?1000h\x1b[?1006h");
    try std.testing.expect(tc.ft_mouse_mode(t) != 0);
    tc.ft_mouse(t, 1, 2, 1, true, 0);
    try std.testing.expectEqualStrings("\x1b[<0;3;2M", bytes[0..tc.ft_take_output(t, &bytes, bytes.len)]);
    // Without an opt-in receiver OSC 52 is ignored, including queries.
    feed(t, "\x1b]52;c;?\x07\x1b]52;c;YmFk\x07");
    try std.testing.expectEqual(@as(usize, 0), tc.ft_take_output(t, &bytes, bytes.len));
    const large = try std.testing.allocator.alloc(u8, 1024 * 1024);
    defer std.testing.allocator.free(large);
    @memset(large, 'x');
    tc.ft_key(t, c.XKB_KEY_a, "a", 1, 0);
    try std.testing.expect(tc.ft_paste(t, large.ptr, large.len));
    try std.testing.expect(!tc.ft_paste(t, large.ptr, large.len));
    try std.testing.expectEqualStrings("a\x1b[200~", bytes[0..tc.ft_take_output(t, &bytes, 7)]);
    try std.testing.expectEqual(large.len, tc.ft_take_output(t, large.ptr, large.len));
    try std.testing.expect(std.mem.allEqual(u8, large, 'x'));
    try std.testing.expectEqualStrings("\x1b[201~", bytes[0..tc.ft_take_output(t, &bytes, bytes.len)]);
    try std.testing.expectEqual(@as(usize, 0), tc.ft_take_output(t, &bytes, bytes.len));
}
test "terminal sessions and palette defaults remain independent" {
    const t = tc.ft_new(3, 10) orelse return error.OutOfMemory;
    defer tc.ft_free(t);
    const other = tc.ft_new(3, 10) orelse return error.OutOfMemory;
    defer tc.ft_free(other);
    feed(t, "hello");
    tc.ft_palette(t, tc.FT_DEFAULT_FG, 12, 34, 56);
    try std.testing.expectEqualSlices(u8, &.{ 12, 34, 56 }, &(try cell(t, 0, 0)).fg);
    try std.testing.expectEqual(@as(u32, 0), (try cell(other, 0, 0)).chars[0]);
}

test "terminal color queries match the theme and the painted xterm palette" {
    const t = tc.ft_new(3, 10) orelse return error.OutOfMemory;
    defer tc.ft_free(t);
    tc.ft_palette(t, tc.FT_DEFAULT_FG, 12, 34, 56);
    tc.ft_palette(t, tc.FT_DEFAULT_BG, 1, 2, 3);
    tc.ft_palette(t, tc.FT_CURSOR_COLOR, 255, 128, 0);
    tc.ft_palette(t, 1, 190, 21, 42);

    feed(t, "\x1b[31;48;5;17mA\x1b[38;5;232;48;5;255mB\x1b[0mC");
    try std.testing.expectEqual([3]u8{ 190, 21, 42 }, (try cell(t, 0, 0)).fg);
    try std.testing.expectEqual([3]u8{ 0, 0, 95 }, (try cell(t, 0, 0)).bg);
    try std.testing.expectEqual([3]u8{ 8, 8, 8 }, (try cell(t, 0, 1)).fg);
    try std.testing.expectEqual([3]u8{ 238, 238, 238 }, (try cell(t, 0, 1)).bg);
    try std.testing.expectEqual([3]u8{ 1, 2, 3 }, (try cell(t, 0, 2)).bg);

    var bytes: [256]u8 = undefined;
    for ("\x1b]10;?;?;?\x1b") |byte| feed(t, &.{byte});
    try std.testing.expectEqual(@as(usize, 0), tc.ft_take_output(t, &bytes, bytes.len));
    feed(t, "\\\x1b]4;1;?;17;?;255;?\x07");
    try std.testing.expectEqualStrings(
        "\x1b]10;rgb:0c0c/2222/3838\x1b\\\x1b]11;rgb:0101/0202/0303\x1b\\" ++
            "\x1b]12;rgb:ffff/8080/0000\x1b\\\x1b]4;1;rgb:bebe/1515/2a2a\x1b\\" ++
            "\x1b]4;17;rgb:0000/0000/5f5f\x1b\\\x1b]4;255;rgb:eeee/eeee/eeee\x1b\\",
        bytes[0..tc.ft_take_output(t, &bytes, bytes.len)],
    );
    feed(t, "\x1b]4;256;?;-1;?;1;#000000\x07\x1b]11;#ffffff\x07\x1b]10;??\x07");
    try std.testing.expectEqual(@as(usize, 0), tc.ft_take_output(t, &bytes, bytes.len));
    try std.testing.expectEqual([3]u8{ 190, 21, 42 }, (try cell(t, 0, 0)).fg);
    try std.testing.expectEqual([3]u8{ 1, 2, 3 }, (try cell(t, 0, 2)).bg);

    tc.ft_palette(t, tc.FT_DEFAULT_BG, 245, 246, 247);
    feed(t, "\x1b]11;?\x07");
    try std.testing.expectEqualStrings("\x1b]11;rgb:f5f5/f6f6/f7f7\x1b\\", bytes[0..tc.ft_take_output(t, &bytes, bytes.len)]);
    try std.testing.expectEqual([3]u8{ 245, 246, 247 }, (try cell(t, 0, 2)).bg);
}

const FailingAllocator = struct {
    calls: usize = 0,
    fail_at: usize,
    active: usize = 0,
    fn alloc(owner: ?*anyopaque, size: usize) callconv(.c) ?*anyopaque {
        const self: *FailingAllocator = @ptrCast(@alignCast(owner.?));
        self.calls += 1;
        if (self.calls == self.fail_at) return null;
        const pointer = c.malloc(size) orelse return null;
        self.active += 1;
        return pointer;
    }
    fn free(owner: ?*anyopaque, pointer: ?*anyopaque) callconv(.c) void {
        const self: *FailingAllocator = @ptrCast(@alignCast(owner.?));
        if (pointer != null) self.active -= 1;
        c.free(pointer);
    }
};
test "libvterm allocation failures release partial construction and fail resize safely" {
    var reached_success = false;
    for (1..40) |fail_at| {
        var state: FailingAllocator = .{ .fail_at = fail_at };
        const allocator: tc.FT_Allocator = .{ .owner = &state, .alloc = FailingAllocator.alloc, .free = FailingAllocator.free };
        if (tc.ft_new_alloc(4, 20, &allocator)) |t| {
            state.calls = 0;
            state.fail_at = 1;
            tc.ft_resize(t, 24, 120);
            try std.testing.expect(tc.ft_error(t) != null);
            var result: tc.FT_Cell = undefined;
            try std.testing.expect(!tc.ft_cell(t, 0, 0, &result));
            tc.ft_free(t);
            reached_success = true;
        }
        try std.testing.expectEqual(@as(usize, 0), state.active);
        if (reached_success) break;
    }
    try std.testing.expect(reached_success);
}

test "terminal font zoom steps by a point and returns to the UI size" {
    const paint = @import("paint.zig");
    const base: f32 = 13;
    var delta: f32 = 0;
    for (0..4) |_| delta = paint.zoomDelta(base, delta, paint.font_zoom_step);
    try std.testing.expect(paint.zoomedFontSize(base, delta) > base);
    for (0..4) |_| delta = paint.zoomDelta(base, delta, -paint.font_zoom_step);
    try std.testing.expectEqual(@as(f32, 0), delta);
    delta = paint.zoomDelta(base, delta, -paint.font_zoom_step);
    try std.testing.expect(paint.zoomedFontSize(base, delta) < base);
    try std.testing.expectEqual(@as(f32, 0), paint.zoomDelta(base, delta, 0));
    try std.testing.expectEqual(paint.font_min, paint.zoomedFontSize(1, 0));
    try std.testing.expectEqual(paint.font_max, paint.zoomedFontSize(200, 0));
    const topped = paint.zoomDelta(base, 1000, paint.font_zoom_step);
    try std.testing.expectEqual(topped, paint.zoomDelta(base, topped, paint.font_zoom_step));
    const floored = paint.zoomDelta(base, -1000, -paint.font_zoom_step);
    try std.testing.expectEqual(floored, paint.zoomDelta(base, floored, -paint.font_zoom_step));
}

test {
    _ = @import("reflow_tests.zig");
    _ = @import("selection_tests.zig");
    _ = @import("link_tests.zig");
    _ = @import("prompt_tests.zig");
    _ = @import("keys_tests.zig");
    _ = @import("glyphs_tests.zig");
    _ = @import("search.zig");
}
