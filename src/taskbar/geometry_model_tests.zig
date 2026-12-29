const std = @import("std");
const m = @import("geometry_model.zig");
const ui = @import("ui");
const Box = struct { x: i32, y: i32, width: i32, height: i32 };
fn yes() bool {
    return true;
}
fn no() bool {
    return false;
}
test "actual taskbar metrics and old formulas" {
    const saved = ui.theme.global;
    defer ui.theme.global = saved;
    var cases: usize = 0;
    for ([_]f32{ 36, 44, 54, 64, 82 }) |height| for ([_]f32{ 0, 2, 8, 16, 24 }) |gap| {
        ui.theme.global.taskbar_size = height;
        ui.theme.global.chip_gap = gap;
        ui.theme.global.start_button_gap = 7;
        ui.theme.global.start_button_icon_size = 36;
        const old_margin = @min(gap * (6.0 / 8.0), 16.0);
        const old_chip = @max(18, @as(i32, @intFromFloat(@round(height - 2 * old_margin))));
        const old_tile = @max(10, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(old_chip)) * (26.0 * (0.8 * 1.1) / 42.0)))));
        const old_hit = @max(20, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(old_chip)) * (34.0 / 42.0)))));
        try std.testing.expectEqual(old_chip, m.chipSize());
        try std.testing.expectEqual(old_tile, m.tileSize());
        try std.testing.expectEqual(old_hit, m.trayHit());
        const old_pad = @divTrunc(old_chip - old_tile, 2);
        try std.testing.expectEqual(old_pad, m.chipPad());
        for ([_]usize{ 0, 1, 2, 8, 32 }) |count| for ([_]f32{ 0, 50, 250, 600, 3000 }) |available| {
            const old_width = if (count == 0) 280 else @max(1, @min(280, (available - @round(gap) * @as(f32, @floatFromInt(count - 1))) / @as(f32, @floatFromInt(count))));
            try std.testing.expectEqual(old_width, m.fitChipWidth(280, count, available));
            cases += 1;
        };
        const box = m.startButtonBox(Box, .{ .x = 70, .y = 40, .width = 1200, .height = @intFromFloat(height) }, 12, null);
        try std.testing.expectEqualDeep(Box{ .x = 82, .y = 40 + @divTrunc(@as(i32, @intFromFloat(height)) - old_chip, 2), .width = old_chip, .height = old_chip }, box);
    };
    try std.testing.expectEqual(@as(usize, 625), cases);
}
test "actual fallback and polygon policy" {
    const saved = ui.theme.global;
    defer ui.theme.global = saved;
    ui.theme.global.taskbar_shape = "0 -0, 14 0, -14 0, -0 -0";
    var cache: m.PolygonCache = .{};
    try std.testing.expect(!cache.resolve(false, yes).active);
    try std.testing.expect(cache.resolve(true, yes).active);
    try std.testing.expectEqual(@as(f32, 0), m.barRadius(cache.resolve(true, yes)));
    var unsupported: m.PolygonCache = .{};
    try std.testing.expect(!unsupported.resolve(true, no).active);
    try std.testing.expectEqual(m.AppKind.terminal, m.classifyText("org.alacritty", "Firefox"));
    try std.testing.expectEqual(m.AppKind.browser, m.classifyText("firefox", ""));
    var storage: [4]u8 = undefined;
    try std.testing.expectEqualStrings("É", m.monogram("", "Éditeur", &storage));
    try std.testing.expectEqualStrings("A", m.monogram("abc", "", &storage));
}
