const std = @import("std");
const model = @import("model.zig");
const selection = @import("selection.zig");
const tc = model.c;
const a = std.testing.allocator;
const grid: selection.Grid = .{ .x = 0, .y = 10, .height = 30, .cell_w = 10, .cell_h = 10 };

fn feed(t: *tc.FT, bytes: []const u8) void {
    tc.ft_feed(t, bytes.ptr, bytes.len);
}

fn click(drag: *selection.Drag, t: *tc.FT, previous: ?model.Selection, x: f64, y: f64, shift: bool, now: i64) model.Selection {
    const selected = drag.begin(t, previous, grid.point(t, x, y), x, y, shift, now);
    drag.finish();
    return selected;
}

fn expectText(t: *tc.FT, selected: model.Selection, expected: []const u8) !void {
    const text = try @import("paint.zig").selectionText(a, t, selected);
    defer a.free(text);
    try std.testing.expectEqualStrings(expected, text);
}

test "terminal double-click expands over a wrapped wide word and triple-click selects its logical line" {
    const t = tc.ft_new(4, 5) orelse return error.OutOfMemory;
    defer tc.ft_free(t);
    feed(t, " abc界def!\r\nend");
    var drag: selection.Drag = .{};
    const first = click(&drag, t, null, 14, 24, false, 1);
    try expectText(t, first, "");
    const word = click(&drag, t, first, 14, 24, false, 90); // The trailing cell of 界.
    try expectText(t, word, "abc界def");
    const line = click(&drag, t, word, 14, 24, false, 170);
    try expectText(t, line, " abc界def!");
    const earlier = click(&drag, t, line, 34, 44, true, 230);
    try expectText(t, earlier, " abc界def!\nend");
}

test "terminal selection drag scrolls on deadlines until release or the end of history" {
    const t = tc.ft_new(3, 16) orelse return error.OutOfMemory;
    defer tc.ft_free(t);
    feed(t, "first\r\nsecond\r\nthird\r\nfourth\r\nfifth\r\nsixth");
    var drag: selection.Drag = .{};
    const point = grid.point(t, 55, 24);
    _ = drag.begin(t, null, point, 55, 24, false, 10);
    _ = drag.move(t, grid, 0, 4, 12);
    try std.testing.expectEqual(@as(?i64, 52), drag.deadline);
    try std.testing.expect(drag.step(t, grid, 0, 4, 51) == null);
    const first = drag.step(t, grid, 0, 4, 52) orelse return error.NoSelection;
    try std.testing.expectEqual(@as(c_int, 1), tc.ft_offset(t));
    try expectText(t, first, "third\nfourth\nfifth");
    _ = drag.step(t, grid, 0, 4, 92);
    _ = drag.step(t, grid, 0, 4, 132);
    try std.testing.expectEqual(tc.ft_history(t), tc.ft_offset(t));
    try std.testing.expect(drag.deadline == null);
    _ = drag.move(t, grid, 55, 44, 140);
    try std.testing.expect(drag.deadline != null);
    _ = drag.step(t, grid, 55, 44, 180);
    try std.testing.expectEqual(@as(c_int, 2), tc.ft_offset(t));
    drag.finish();
    try std.testing.expect(drag.step(t, grid, 55, 44, 1000) == null);
}
