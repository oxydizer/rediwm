//! Exercise the real CPU shell paint paths without a font server or GPU.
const std = @import("std");
const ui = @import("ui");
const hub = @import("switcher/hub.zig");
const layout = @import("switcher/layout.zig");
const expect = std.testing.expect;
test "circular hub icon, group count disc and page markers rasterize at fractional scales" {
    const palette: ui.theme.Theme = .{};
    for ([_]i32{ 360, 720 }) |width| {
        const m = hub.metrics(width);
        const at = layout.Frame.init(width, 10, 0, 0, 0, 1, 1).place(0, 0).?;
        const b = hub.badge(width, at.sector);
        const a = hub.arrow(width, 0);
        try expect(@abs(m.icon_x * 2 + m.icon_size - width) <= 1 and m.icon_y > m.x and a.y < m.icon_y);
        for ([_]f32{ 1, 1.25, 1.5, 2 }) |scale| {
            const size: usize = @intFromFloat(@as(f32, @floatFromInt(width)) * scale);
            const pixels = try std.testing.allocator.alloc(u32, size * size);
            defer std.testing.allocator.free(pixels);
            @memset(pixels, 0);
            var r = ui.paint.Renderer.init(pixels, @intCast(size), @intCast(size), scale);
            r.palette = palette;
            const x: f32 = @floatFromInt(m.x);
            hub.disc(&r, x, x, @floatFromInt(m.size), palette);
            const icon: [16]u32 = @splat(0xff37a2e1);
            hub.icon(&r, m, palette, .{ .pixels = &icon, .width = 4, .height = 4 });
            const iy: usize = @intFromFloat(@as(f32, @floatFromInt(m.icon_y + @divTrunc(m.icon_size, 2))) * scale);
            try expect(pixels[iy * size + size / 2] == icon[0] and pixels[0] == 0);
            const by: f32 = @floatFromInt(b.y);
            const bx: f32 = @floatFromInt(b.x);
            const badge_y: usize = @intFromFloat((by + b.diameter / 2) * scale);
            try expect(pixels[badge_y * size + size / 2] == 0);
            hub.badgeDisc(&r, bx, by, b.diameter, palette);
            try expect(pixels[badge_y * size + size / 2] != 0);
            const prev = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(pixels));
            hub.dots(&r, x, @floatFromInt(m.size), m.factor, 10, 0, palette);
            try expect(std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(pixels)) != prev);
        }
    }
}
