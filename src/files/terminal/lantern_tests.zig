//! The lantern cursor painted over a real session: when it lights, that it
//! goes out, and that its damage covers every pixel it changes.
const std = @import("std");
const c = @import("c_gfx");
const ui = @import("ui");
const lantern = @import("lantern.zig");
const paint = @import("paint.zig");
const tc = @import("model.zig").c;
const t = std.testing;

const metrics: paint.Metrics = .{ .cell_w = 9, .cell_h = 20, .ascent = 15, .size = 14 };
const rows = 6;
const cols = 40;
const width = cols * 9;
const height = rows * 20;
const grid: lantern.Grid = .{ .tab = 1, .rows = rows, .cols = cols, .cell_w = 9, .cell_h = 20 };

fn cursorAt(row: i32, col: i32) lantern.Cursor {
    return .{ .row = row, .col = col, .box = .{ .x = @floatFromInt(col * 9), .y = @floatFromInt(row * 20), .w = 9, .h = 20 } };
}

fn render(session: *tc.FT, state: ?*const lantern.State, pixels: *[width * height]u32) !void {
    const surface = c.cairo_image_surface_create_for_data(@ptrCast(pixels), c.CAIRO_FORMAT_ARGB32, width, height, width * 4) orelse return error.CairoFailed;
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface) orelse return error.CairoFailed;
    defer c.cairo_destroy(cr);
    paint.paintCells(cr, session, .{ .x = 0, .y = 0, .w = width, .h = height, .metrics = metrics, .focused = true, .scheme = .dark, .lantern = state });
}

test "the lantern lights on typing and jumps, not on redraws, and goes out" {
    var state: lantern.State = .{};
    state.step(1000, grid, cursorAt(2, 5));
    try t.expect(!state.active()); // appearing is not a move
    state.step(2000, grid, cursorAt(2, 6));
    try t.expect(state.active());
    state.step(2500, grid, null); // hidden for a redraw: dark, its place kept
    state.step(4000, grid, cursorAt(2, 6));
    try t.expect(!state.active());

    // A jump after a rest lights it; one on every frame is a redraw.
    state.step(5000, grid, cursorAt(4, 20));
    try t.expect(state.active());
    var now: i64 = 5000;
    while (now < 7000) : (now += 16) state.step(now, grid, cursorAt(if (@mod(now, 32) == 8) 0 else 4, 20));
    try t.expect(!state.active());

    state.step(8000, grid, cursorAt(1, 1));
    try t.expect(state.active());
    var resized = grid;
    resized.cols += 1;
    state.step(8016, resized, cursorAt(1, 30));
    try t.expect(!state.active());
}

test "the lantern changes pixels only inside its damage and leaves none behind" {
    const session = tc.ft_new(rows, cols) orelse return error.OutOfMemory;
    defer tc.ft_free(session);
    paint.applyScheme(session, .dark);
    const text = "first line of text\r\nsecond line, with words\r\nthird line being typed";
    tc.ft_feed(session, text, text.len);
    const before = try t.allocator.create([width * height]u32);
    defer t.allocator.destroy(before);
    const after = try t.allocator.create([width * height]u32);
    defer t.allocator.destroy(after);
    try render(session, null, before);

    var state: lantern.State = .{};
    state.step(1000, grid, cursorAt(2, 20));
    state.step(2000, grid, cursorAt(0, 3)); // a jump, then typing at the cursor
    const cursor = paint.Cursor.get(session).?;
    var now: i64 = 2100;
    state.step(now, grid, cursorAt(cursor.row, cursor.col));
    var tinted = false;
    while (now < 3200) : (now += 50) {
        state.step(now, grid, cursorAt(cursor.row, cursor.col));
        var region: ui.repaint.Region = .{};
        state.addDamage(&region, 0, 0);
        try render(session, &state, after);
        for (before, after, 0..) |old, new, i| {
            if (old == new) continue;
            const x: i32 = @intCast(i % width);
            const y: i32 = @intCast(i / width);
            const covered = for (region.slice()) |rect| {
                if (x >= rect.x and x < rect.x + rect.w and y >= rect.y and y < rect.y + rect.h) break true;
            } else region.full;
            try t.expect(covered);
            tinted = true;
        }
    }
    try t.expect(tinted);
    try t.expect(!state.active());
    try t.expectEqualSlices(u32, before, after);
    var idle: ui.repaint.Region = .{};
    state.addDamage(&idle, 0, 0);
    try t.expect(idle.isEmpty());
}
