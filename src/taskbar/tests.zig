//! Taskbar tests: sizing, chip rasters and battery artwork.

const std = @import("std");
const Taskbar = @import("../Taskbar.zig");
const geometry = @import("../geometry.zig");
const icon_service = @import("../icon_service.zig");
const battery = @import("../taskbar/battery.zig");
const taskbar_pointer = @import("../taskbar/pointer.zig");
const text = @import("ui").text;
const ui_theme = @import("ui").theme;
const default_bar_height = Taskbar.default_bar_height;
const bar_height = Taskbar.bar_height;
const min_bar_height = Taskbar.min_bar_height;
const base_chip_size = Taskbar.base_chip_size;
const max_chip_vertical_margin = Taskbar.max_chip_vertical_margin;
const min_chip_size = Taskbar.min_chip_size;
const min_tile_size = Taskbar.min_tile_size;
const min_tray_hit = Taskbar.min_tray_hit;
const AppKind = Taskbar.AppKind;
const ChipState = Taskbar.ChipState;
const Color = Taskbar.Color;
const ChipPaint = Taskbar.ChipPaint;
const chipVerticalMargin = Taskbar.chipVerticalMargin;
const chipSize = Taskbar.chipSize;
const tileSize = Taskbar.tileSize;
const chipPad = Taskbar.chipPad;
const trayHit = Taskbar.trayHit;
const buttonSize = Taskbar.buttonSize;
const startButtonGap = Taskbar.startButtonGap;
const startButtonLeft = Taskbar.startButtonLeft;
const startIconSize = Taskbar.startIconSize;
const firstChipX = Taskbar.firstChipX;
const paintBatteryPixel = Taskbar.paintBatteryPixel;
const chip_button = @import("chip_button.zig");
const chipTitleRect = Taskbar.chipTitleRect;
const drawChipTitle = Taskbar.drawChipTitle;
const paintChipTitleColumns = Taskbar.paintChipTitleColumns;

test "taskbar chip order looks up stable window IDs" {
    const order = [_]u64{ 42, 7, 19 };

    try std.testing.expectEqual(@as(?usize, 0), Taskbar.chipOrderIndex(&order, 42));
    try std.testing.expectEqual(@as(?usize, 1), Taskbar.chipOrderIndex(&order, 7));
    try std.testing.expectEqual(@as(?usize, 2), Taskbar.chipOrderIndex(&order, 19));
    try std.testing.expectEqual(@as(?usize, null), Taskbar.chipOrderIndex(&order, 99));
}

test "taskbar wheel focus follows chip order and wraps" {
    const next = taskbar_pointer.nextFocusChipIndex;

    try std.testing.expectEqual(@as(?usize, 1), next(5, 0, true));
    try std.testing.expectEqual(@as(?usize, 2), next(5, 1, true));
    try std.testing.expectEqual(@as(?usize, 4), next(5, 3, true));
    try std.testing.expectEqual(@as(?usize, 0), next(5, 4, true));

    try std.testing.expectEqual(@as(?usize, 3), next(5, 4, false));
    try std.testing.expectEqual(@as(?usize, 0), next(5, 1, false));
    try std.testing.expectEqual(@as(?usize, 4), next(5, 0, false));
}

test "taskbar wheel focus handles missing focus and empty chip lists" {
    const next = taskbar_pointer.nextFocusChipIndex;

    try std.testing.expectEqual(@as(?usize, 0), next(5, null, true));
    try std.testing.expectEqual(@as(?usize, 4), next(5, null, false));
    try std.testing.expectEqual(@as(?usize, 0), next(5, 99, true));
    try std.testing.expectEqual(@as(?usize, null), next(0, null, true));
}

test "taskbar chip order moves forward and preserves other IDs" {
    var order = [_]u64{ 10, 20, 30, 40, 50 };

    try std.testing.expect(Taskbar.moveChipOrder(&order, 1, 4));
    try std.testing.expectEqualSlices(u64, &.{ 10, 30, 40, 50, 20 }, &order);
}

test "taskbar chip order moves backward and preserves other IDs" {
    var order = [_]u64{ 10, 20, 30, 40, 50 };

    try std.testing.expect(Taskbar.moveChipOrder(&order, 4, 1));
    try std.testing.expectEqualSlices(u64, &.{ 10, 50, 20, 30, 40 }, &order);
}

test "taskbar chip order ignores invalid and unchanged moves" {
    var order = [_]u64{ 10, 20, 30 };
    const original = order;

    try std.testing.expect(!Taskbar.moveChipOrder(&order, 1, 1));
    try std.testing.expect(!Taskbar.moveChipOrder(&order, 3, 0));
    try std.testing.expect(!Taskbar.moveChipOrder(&order, 0, 3));
    try std.testing.expectEqualSlices(u64, &original, &order);
}

test "taskbar drag insertion targets visible chip midpoints" {
    const chips = [_]taskbar_pointer.ChipSlot{
        .{ .id = 10, .x = 0, .width = 100 },
        .{ .id = 20, .x = 110, .width = 100 },
        .{ .id = 30, .x = 220, .width = 100 },
    };

    try std.testing.expectEqual(
        taskbar_pointer.InsertionTarget{ .neighbor_id = 20, .before = true },
        taskbar_pointer.insertionTarget(&chips, 10, 140).?,
    );
    try std.testing.expectEqual(
        taskbar_pointer.InsertionTarget{ .neighbor_id = 30, .before = true },
        taskbar_pointer.insertionTarget(&chips, 10, 180).?,
    );
    try std.testing.expectEqual(
        taskbar_pointer.InsertionTarget{ .neighbor_id = 30, .before = true },
        taskbar_pointer.insertionTarget(&chips, 10, 220).?,
    );
    try std.testing.expectEqual(
        taskbar_pointer.InsertionTarget{ .neighbor_id = 30, .before = false },
        taskbar_pointer.insertionTarget(&chips, 10, 400).?,
    );
}

test "taskbar drag insertion ignores the dragged chip and handles a lone chip" {
    const chips = [_]taskbar_pointer.ChipSlot{
        .{ .id = 10, .x = 0, .width = 100 },
    };
    try std.testing.expectEqual(
        @as(?taskbar_pointer.InsertionTarget, null),
        taskbar_pointer.insertionTarget(&chips, 10, 50),
    );
}

test "taskbar drag threshold distinguishes clicks from drags" {
    const crossed = taskbar_pointer.dragThresholdCrossed;

    try std.testing.expect(!crossed(100, 100, 105.99, 100));
    try std.testing.expect(crossed(100, 100, 106, 100));
    try std.testing.expect(crossed(100, 100, 107, 100));
    try std.testing.expect(!crossed(100, 100, 104, 104));
    try std.testing.expect(crossed(100, 100, 104.25, 104.25));
}

test "taskbar drag insertion handles exact midpoints and a non-leading dragged chip" {
    const chips = [_]taskbar_pointer.ChipSlot{
        .{ .id = 10, .x = 0, .width = 100 },
        .{ .id = 20, .x = 110, .width = 100 },
        .{ .id = 30, .x = 220, .width = 100 },
    };

    // At the midpoint, the insertion point is after that chip.
    try std.testing.expectEqual(
        taskbar_pointer.InsertionTarget{ .neighbor_id = 30, .before = true },
        taskbar_pointer.insertionTarget(&chips, 10, 160).?,
    );

    // Excluding a dragged chip in the middle still finds the correct slot.
    try std.testing.expectEqual(
        taskbar_pointer.InsertionTarget{ .neighbor_id = 10, .before = true },
        taskbar_pointer.insertionTarget(&chips, 20, 25).?,
    );
}

test "chip/tile/tray sizing matches default theme" {
    const saved = ui_theme.global;
    defer ui_theme.global = saved;
    ui_theme.global = .{};

    try std.testing.expectEqual(@as(i32, 38), chipSize());
    try std.testing.expectEqual(@as(i32, 21), tileSize());
    try std.testing.expectEqual(@as(i32, 8), chipPad());
    try std.testing.expectEqual(@as(i32, 31), trayHit());
    try std.testing.expectEqual(chipSize(), buttonSize());
}

test "shrinking the bar to its floor shrinks items without collapsing them" {
    const saved = ui_theme.global;
    defer ui_theme.global = saved;
    ui_theme.global = .{};
    ui_theme.global.taskbar_size = @floatFromInt(min_bar_height);

    try std.testing.expect(chipSize() < base_chip_size);
    try std.testing.expect(chipSize() >= min_chip_size);
    try std.testing.expect(tileSize() >= min_tile_size);
    try std.testing.expect(trayHit() >= min_tray_hit);
    try std.testing.expect(chipPad() >= 0);
}

test "a large item gap grows the pill's vertical margin up to the cap" {
    const saved = ui_theme.global;
    defer ui_theme.global = saved;
    ui_theme.global = .{};
    ui_theme.global.chip_gap = 1000;

    try std.testing.expectEqual(max_chip_vertical_margin, chipVerticalMargin());
    try std.testing.expect(chipSize() >= min_chip_size);
}

test "start button gap and icon size are theme-driven and icon is capped to the button" {
    const saved = ui_theme.global;
    defer ui_theme.global = saved;
    ui_theme.global = .{};

    try std.testing.expectEqual(@as(i32, 4), startButtonGap());
    try std.testing.expectEqual(@as(i32, 4), startButtonLeft());
    try std.testing.expectEqual(@as(i32, 4 + buttonSize() + 4), firstChipX());
    try std.testing.expectEqual(@as(i32, 36), startIconSize());

    ui_theme.global.start_button_gap = 24;
    try std.testing.expectEqual(@as(i32, 24), startButtonLeft());
    try std.testing.expectEqual(@as(i32, 24 + buttonSize() + 24), firstChipX());
    ui_theme.global.start_button_gap = 16;

    // A configured icon size larger than the (shrunk) button must not
    // overflow the button it is centered in.
    ui_theme.global.taskbar_size = @floatFromInt(min_bar_height);
    ui_theme.global.start_button_icon_size = 42;
    try std.testing.expect(startIconSize() <= buttonSize());
}

fn testChipPaint(chip: *const ChipState, x: f32, sample: chip_button.Sample) ChipPaint {
    return .{ .width = chip.width, .kind = chip.kind, .icon = chip.icon, .x = x, .bar_height = default_bar_height, .palette = chip_button.palette(), .sample = sample };
}

test "chip rasters keep the icon tile over the button body" {
    const saved = ui_theme.global;
    defer ui_theme.global = saved;
    ui_theme.global = .{};
    const scale: f32 = 1.5;
    const chip: ChipState = .{ .toplevel = undefined, .kind = .browser, .width = 180 };
    const paint = testChipPaint(&chip, 78.3, .{ .active = false, .attention = false, .hover = 0, .press = 0 });
    const origin_x: i32 = 78 - Taskbar.chipRasterPad();
    const width = geometry.devicePixels(180 + 2 * Taskbar.chipRasterPad(), scale);
    const height = geometry.devicePixels(default_bar_height, scale);
    const body = try std.testing.allocator.alloc(u32, @intCast(width * height));
    defer std.testing.allocator.free(body);
    const chip_raster = try std.testing.allocator.alloc(u32, @intCast(width * height));
    defer std.testing.allocator.free(chip_raster);
    chip_button.paintBody(body, width, height, scale, paint.box(origin_x, 0), paint.palette, paint.sample);
    Taskbar.paintChip(&paint, chip_raster, width, height, origin_x, 0, scale);
    // The tile's center differs from the bare button; its far end does not.
    const stride: usize = @intCast(width);
    const chip_y = @divTrunc(default_bar_height - chipSize(), 2);
    const tile_cx: usize = @intFromFloat((78.3 + @as(f32, @floatFromInt(chipPad() + @divTrunc(tileSize(), 2))) - @as(f32, @floatFromInt(origin_x))) * scale);
    const tile_cy: usize = @intFromFloat(@as(f32, @floatFromInt(chip_y + chipPad() + @divTrunc(tileSize(), 2))) * scale);
    try std.testing.expect(body[tile_cy * stride + tile_cx] != chip_raster[tile_cy * stride + tile_cx]);
    try std.testing.expectEqual(body[tile_cy * stride + stride - 10], chip_raster[tile_cy * stride + stride - 10]);
}

test "title-only chip repaints exactly match complete chip rasters" {
    const saved = ui_theme.global;
    defer ui_theme.global = saved;
    ui_theme.global = .{};

    var icon_pixels: [64 * 64]u32 = undefined;
    for (&icon_pixels, 0..) |*p, i| p.* = if (i % 7 == 0) 0x80402010 else 0xff3366cc;
    const icon: icon_service.Entry = .{ .id = 1, .pixels = &icon_pixels, .size = 64 };
    const titles = [_][]const u8{
        "Terminal",
        "Working \u{2801}",
        "Working \u{28c0}",
        "Working \u{28ff}",
        "\u{280b} Working on a task that is long enough to be ellipsized in the chip",
        "",
        "\u{2819} Working \u{2014} claude",
        "A",
    };
    const color: text.Color = .{ .r = 0.9, .g = 0.92, .b = 0.95, .a = 1 };
    for ([_]f32{ 1, 1.25, 1.5, 2 }) |scale| {
        for ([_]f32{ 78, 78.3, 366.5 }) |x| {
            for ([_]f32{ 152, 280.25 }) |chip_width| {
                const chip: ChipState = .{ .toplevel = undefined, .kind = .browser, .icon = icon, .width = chip_width };
                // Hovered with the pointer's glow on it: the title-only path
                // must carry the glow under a changing title too.
                const paint = testChipPaint(&chip, x, .{ .active = false, .attention = false, .hover = 1, .press = 0, .proximity = .{ .distance = 0, .x = 30, .y = 4 } });
                const cx: i32 = @intFromFloat(@round(x));
                const pad = Taskbar.chipRasterPad();
                const origin_x = cx - pad;
                const width = geometry.devicePixels(@as(i32, @intFromFloat(@ceil(chip_width))) + 2 * pad, scale);
                const height = geometry.devicePixels(default_bar_height, scale);
                const len: usize = @intCast(width * height);
                const rect = chipTitleRect(cx, default_bar_height, chip_width, origin_x, 0).?;
                const previous = try std.testing.allocator.alloc(u32, len);
                defer std.testing.allocator.free(previous);
                const expected = try std.testing.allocator.alloc(u32, len);
                defer std.testing.allocator.free(expected);
                const updated = try std.testing.allocator.alloc(u32, len);
                defer std.testing.allocator.free(updated);
                for (titles, 0..) |before, i| {
                    const after = titles[(i + 1) % titles.len];
                    // Full rasters, as renderPart paints a chip with an icon.
                    Taskbar.paintChip(&paint, previous, width, height, origin_x, 0, scale);
                    drawChipTitle(previous, width, height, rect, before, color, scale);
                    Taskbar.paintChip(&paint, expected, width, height, origin_x, 0, scale);
                    drawChipTitle(expected, width, height, rect, after, color, scale);
                    @memcpy(updated, previous);
                    try paintChipTitleColumns(&paint, updated, width, height, origin_x, rect, after, color, scale);
                    try std.testing.expectEqualSlices(u32, expected, updated);
                    if (std.mem.startsWith(u8, before, "Working ") and std.mem.startsWith(u8, after, "Working ")) {
                        // Changing spinner bounds must not move the unchanged words.
                        const left: usize = @intCast(geometry.devicePixels(rect.x, scale));
                        const prefix_width = try text.measureWidthF("Working", .manrope, ui_theme.global.taskbar_title_size, scale);
                        const right = left + @as(usize, @intFromFloat(@floor(prefix_width * scale)));
                        const stride: usize = @intCast(width);
                        for (0..@intCast(height)) |row| {
                            try std.testing.expectEqualSlices(u32, previous[row * stride + left .. row * stride + right], updated[row * stride + left .. row * stride + right]);
                        }
                    }
                }
            }
        }
    }
}

test "battery artwork remains centered as taskbar height and item gap change" {
    const saved = ui_theme.global;
    defer ui_theme.global = saved;
    for ([_]i32{ 36, 54, 84 }) |height| {
        for ([_]f32{ 0, 8, 24 }) |gap| {
            ui_theme.global = .{ .taskbar_size = @floatFromInt(height), .chip_gap = gap };
            var bar: Taskbar = undefined;
            bar.box.height = height;
            bar.battery_state = .{ .percent = 100, .plugged = true };
            for ([_]f32{ 1, 1.5, 2 }) |scale| {
                const h = geometry.devicePixels(height, scale);
                var top = h;
                var bottom: i32 = -1;
                for (0..@intCast(h)) |row| {
                    const y = (@as(f32, @floatFromInt(row)) + 0.5) / scale;
                    const pixel = paintBatteryPixel(&bar, 20, y, scale, 1);
                    if (pixel.g > 0.5 and pixel.r < 0.2) {
                        top = @min(top, @as(i32, @intCast(row)));
                        bottom = @max(bottom, @as(i32, @intCast(row)));
                    }
                }
                try std.testing.expect(bottom >= top);
                try std.testing.expect(@abs(top + bottom + 1 - h) <= 1);
            }
        }
    }
}

test "only Clear Air names the bar's glass for clock contrast" {
    const contrast = @import("paint.zig").contrastEffect;
    const serial: u64 = 42;
    // Clear Air shown: the clock reads the bar's own glass, by its serial.
    try std.testing.expectEqual(serial, contrast(.clear, .clear, serial));
    // Any other material, or none shown, keeps the theme color.
    try std.testing.expectEqual(@as(u64, 0), contrast(.frosted, .material, serial));
    try std.testing.expectEqual(@as(u64, 0), contrast(.smoke, .material, serial));
    try std.testing.expectEqual(@as(u64, 0), contrast(.clear, .conventional, serial));
    try std.testing.expectEqual(@as(u64, 0), contrast(.frosted, .conventional, serial));
    // A bar without glass names nothing.
    try std.testing.expectEqual(@as(u64, 0), contrast(.clear, .clear, 0));
    // A recreated effect is named by its new serial, never the old one.
    try std.testing.expectEqual(@as(u64, 43), contrast(.clear, .clear, 43));
}

test "tray glyph layers composite to the single raster at every scale" {
    const paint = @import("paint.zig");
    const glyph_layers = @import("glyph_layers.zig");
    const Renderer = @import("ui").paint.Renderer;
    const allocator = std.testing.allocator;
    // As renderTray places a tray item: a fractional part position, its
    // raster from the floor of it less the pad, the glyph centered in the hit.
    const part_x: f32 = 15.4;
    const origin_x: i32 = 15 - 2;
    const band_h: i32 = bar_height;
    const logical_w: i32 = trayHit() + 4;
    const hit: f32 = @floatFromInt(trayHit());
    const color = Color.tray_icon();
    for ([_]f32{ 1, 1.25, 1.5, 2 }) |scale| {
        const width: i32 = @intFromFloat(@ceil(@as(f32, @floatFromInt(logical_w)) * scale));
        const height: i32 = @intFromFloat(@ceil(@as(f32, @floatFromInt(band_h)) * scale));
        const count: usize = @intCast(width * height);
        const combined = try allocator.alloc(u32, count);
        defer allocator.free(combined);
        const body = try allocator.alloc(u32, count);
        defer allocator.free(body);
        const glyph = try allocator.alloc(u32, count);
        defer allocator.free(glyph);
        for ([_]f32{ 0, 0.5, 1 }) |hover| for ([_]f32{ 1, 0.92 }) |press| {
            for (0..@intCast(height)) |dy| for (0..@intCast(width)) |dx| {
                const px = @as(f32, @floatFromInt(origin_x)) + (@as(f32, @floatFromInt(dx)) + 0.5) / scale;
                const py = (@as(f32, @floatFromInt(dy)) + 0.5) / scale;
                const pill = paint.paintTrayPixel(band_h, hover, press, part_x, px, py, scale).argb();
                combined[dy * @as(usize, @intCast(width)) + dx] = pill;
                body[dy * @as(usize, @intCast(width)) + dx] = pill;
            };
            @memset(glyph, 0);
            const size = 20 * press;
            const x = part_x - @as(f32, @floatFromInt(origin_x)) + hit / 2 - size / 2;
            const y = @as(f32, @floatFromInt(band_h)) / 2 - size / 2;
            const style: @import("ui").layout.IconStyle = .{ .id = .wifi, .color = .{ color.r, color.g, color.b, color.a } };
            var one = Renderer.init(combined, width, height, scale);
            one.drawIcon(x, y, size, size, style);
            var layer = Renderer.init(glyph, width, height, scale);
            layer.drawIcon(x, y, size, size, style);
            var inked: usize = 0;
            for (combined, body, glyph) |expected, below, above| {
                if (above >> 24 != 0) inked += 1;
                const shown = glyph_layers.over(above, below);
                inline for (.{ 24, 16, 8, 0 }) |shift| {
                    const a: i32 = @intCast((expected >> shift) & 255);
                    const b: i32 = @intCast((shown >> shift) & 255);
                    try std.testing.expect(@abs(a - b) <= 1);
                }
            }
            try std.testing.expect(inked > 20);
        };
    }
}

test {
    _ = @import("glyph_layers.zig");
}

test "planned tray feedback leaves a moving chip under its frame-start hit and drag slot" {
    const anim = @import("ui").anim;
    const ms = std.time.ns_per_ms;
    anim.beginFrame(false, null, 10);
    defer _ = anim.endFrame();

    const server = try std.testing.allocator.create(@import("../Server.zig"));
    defer std.testing.allocator.destroy(server);
    server.config.compositor.taskbar_items = .{ .visible = @splat(false), .auto = @splat(false) };
    var top: @import("../Toplevel.zig") = undefined;
    var chips = [_]ChipState{.{
        .toplevel = &top,
        .target_x = 400,
        .width = 40,
        .flip = .initDuration(-300, 0, 0, 100, .out_cubic),
    }};
    var bar: Taskbar = undefined;
    bar.server = server;
    bar.position = .bottom;
    bar.box = .{ .x = 0, .y = 0, .width = 800, .height = default_bar_height };
    bar.item_layout = .{};
    bar.network_presence = .{};
    bar.chips = .initBuffer(&chips);
    bar.chips.items.len = chips.len;
    bar.tray_clock = .{};
    bar.tray[0] = .{ .kind = .volume, .hover = .initDuration(0, 1, 0, 100, .out_cubic) };
    var tray = bar.tray_clock.frame(10 * ms, 26 * ms, null);
    try std.testing.expect(tray.transition(&bar.tray[0].hover, anim.rasterAlphaQuantum()));
    const shown = bar.tray[0].hover.value(tray.ms);
    bar.setHover(.{ .tray = 0 }, 0, Taskbar.nowMs());
    try std.testing.expectEqual(shown, bar.tray[0].hover.from);
    try std.testing.expectEqual(10, bar.tray[0].hover.start_ms);

    // Input is still on the current chip even when its planned box is disjoint.
    const chip = &chips[0];
    const area = bar.chipLocalBox(chip, Taskbar.nowMs());
    const later = bar.chipLocalBox(chip, tray.ms);
    try std.testing.expect(area.x + area.width < later.x);
    const x: f64 = @floatFromInt(area.x + area.width - 2);
    const y: f64 = @floatFromInt(area.y + @divTrunc(area.height, 2));
    const hit = bar.hitTest(x, y);
    try std.testing.expect(hit == .chip and hit.chip == &top);
    try std.testing.expect(bar.hitTest(@floatFromInt(later.x + 2), y) == .none);
    const slots = [_]taskbar_pointer.ChipSlot{.{ .id = 2, .x = chip.renderX(Taskbar.nowMs()), .width = chip.width }};
    try std.testing.expect(!taskbar_pointer.insertionTarget(&slots, 1, x).?.before);
}

test {
    _ = @import("notification_badge.zig");
}
