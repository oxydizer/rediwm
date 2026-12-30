//! Taskbar chip titles and part text.

const std = @import("std");
const gpa = @import("../main.zig").gpa;
const Taskbar = @import("../Taskbar.zig");
const sn = @import("../node.zig");
const battery = @import("../taskbar/battery.zig");
const battery_badge = @import("ui").widgets.battery;
const start_button = @import("../taskbar/start_button.zig");
const text = @import("ui").text;
const ui_theme = @import("ui").theme;
const clock = @import("clock.zig");
const clock_layout = @import("clock_layout.zig");
const stats = @import("../ipc/stats.zig");
const icon_scale = Taskbar.icon_scale;
const icon_text_gap = Taskbar.icon_text_gap;
const title_pad_right = Taskbar.title_pad_right;
const paint_chips = Taskbar.paint_chips;
const capture_label = Taskbar.capture_label;
const ChipState = Taskbar.ChipState;
const ChipMemo = Taskbar.ChipMemo;
const ChipRasterKey = Taskbar.ChipRasterKey;
const clock_time_size = Taskbar.clock_time_size;
const clock_date_size = Taskbar.clock_date_size;
const Color = Taskbar.Color;
const BarBuffer = Taskbar.BarBuffer;
const Part = Taskbar.Part;
const ChipPaint = Taskbar.ChipPaint;
const chipSize = Taskbar.chipSize;
const tileSize = Taskbar.tileSize;
const chipPad = Taskbar.chipPad;
const trayHit = Taskbar.trayHit;
const buttonSize = Taskbar.buttonSize;
const clockFont = Taskbar.clockFont;
const chipTitle = Taskbar.chipTitle;
const monogramOf = Taskbar.monogramOf;
const textColor = Taskbar.textColor;

/// The chip title's box in raster-local logical pixels, or null when the chip
/// is too narrow to show one. `cx` is the chip's rounded left edge.
pub fn chipTitleRect(cx: i32, bar_h: i32, chip_width: f32, origin_x: i32, origin_y: i32) ?text.Rect {
    const text_width: i32 = @as(i32, @intFromFloat(@round(chip_width))) - chipPad() - tileSize() - icon_text_gap - title_pad_right;
    if (text_width < 16) return null;
    const cy = @divTrunc(bar_h - chipSize(), 2);
    return .{ .x = cx + chipPad() + tileSize() + icon_text_gap - origin_x, .y = cy - origin_y, .w = text_width, .h = chipSize() };
}

pub fn chipTitleColor(bar: *Taskbar, chip: *const ChipState) text.Color {
    if (chip.toplevel == bar.server.world.toplevels.first() and !chip.toplevel.desktop_hidden) return Color.clock_time();
    // A minimized window reads as set aside: its title in the dim ink.
    if (chip.toplevel.minimized) return textColor(Color.fromRgba(ui_theme.taskbar(.window_dim)));
    return Color.chip_title_idle();
}

pub fn drawChipTitle(pixels: []u32, width: i32, height: i32, rect: text.Rect, title: []const u8, color: text.Color, scale: f32) void {
    if (title.len == 0) return;
    // Keep a font-metric baseline: animated title glyphs change their ink
    // bounds, which must not shift the rest of the title up and down.
    text.draw(pixels, width, height, rect, title, color, scale, .manrope, ui_theme.global.taskbar_title_size) catch {};
}

/// The device columns of a title box: the same rounding text.drawOpts applies
/// to its clip, so repainting them removes every pixel an earlier title touched.
fn titleColumns(rect: text.Rect, width: i32, scale: f32) [2]usize {
    const x0: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(rect.x)) * scale));
    const x1: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(rect.x + rect.w)) * scale));
    const low: usize = @intCast(std.math.clamp(x0, 0, width));
    return .{ low, @max(low, @as(usize, @intCast(std.math.clamp(x1, 0, width)))) };
}

/// The chip's cached title-box background, painted again when the raster
/// key, the memo (title aside) or the box changed.
fn titleBackground(bar: *Taskbar, now_ms: i64, chip: *ChipState, key: ChipRasterKey, memo: ChipMemo, columns: [2]usize, raster_width: i32, height: i32, scale: f32) ?*const Taskbar.TitleBackground {
    if (chip.title_background) |*title_background| {
        if (title_background.x0 == columns[0] and title_background.x1 == columns[1] and title_background.height == height and
            std.meta.eql(title_background.key, key) and std.meta.eql(title_background.memo, memo)) return title_background;
        gpa.free(title_background.pixels);
        chip.title_background = null;
    }
    const paint = ChipPaint.init(bar, now_ms, chip);
    const pixels = bodyColumns(&paint, raster_width, height, key.left, columns, scale) catch return null;
    chip.title_background = .{ .pixels = pixels, .key = key, .memo = memo, .x0 = columns[0], .x1 = columns[1], .height = height };
    return &chip.title_background.?;
}

fn copyTitleBackground(pixels: []u32, width: i32, height: i32, columns: [2]usize, background: []const u32) void {
    const stride: usize = @intCast(width);
    const w = columns[1] - columns[0];
    for (0..@intCast(height)) |row| {
        @memcpy(pixels[row * stride + columns[0] ..][0..w], background[row * w ..][0..w]);
    }
}

/// What a title-only repaint does to a copy of the previous raster: the title
/// box's background put back as `titleBackground` keeps it, then the new title.
pub fn paintChipTitleColumns(paint: *const ChipPaint, pixels: []u32, width: i32, height: i32, origin_x: i32, rect: text.Rect, title: []const u8, color: text.Color, scale: f32) !void {
    const columns = titleColumns(rect, width, scale);
    const background = try bodyColumns(paint, width, height, origin_x, columns, scale);
    defer gpa.free(background);
    copyTitleBackground(pixels, width, height, columns, background);
    drawChipTitle(pixels, width, height, rect, title, color, scale);
}

/// Columns `columns` of the chip's body (`paintChip`) in a raster `width`
/// by `height` device px whose logical origin is (`origin_x`, 0), packed
/// `columns[1] - columns[0]` wide. The body is painted whole (the button
/// painter works on shapes, not columns) and only the columns are kept.
fn bodyColumns(paint: *const ChipPaint, width: i32, height: i32, origin_x: i32, columns: [2]usize, scale: f32) ![]u32 {
    const stride: usize = @intCast(width);
    const rows: usize = @intCast(height);
    const body = try gpa.alloc(u32, stride * rows);
    defer gpa.free(body);
    Taskbar.paintChip(paint, body, width, height, origin_x, 0, scale);
    const w = columns[1] - columns[0];
    const out = try gpa.alloc(u32, w * rows);
    for (0..rows) |row| @memcpy(out[row * w ..][0..w], body[row * stride + columns[0] ..][0..w]);
    return out;
}

/// Terminals animate their titles several times a second. When nothing but
/// the title changed, copy the previous raster and repaint only the title
/// box instead of the pill's edge and icon SDFs. False means a full raster
/// is needed.
pub fn repaintChipTitle(bar: *Taskbar, now_ms: i64, chip: *ChipState, memo: ChipMemo, key: ChipRasterKey, bar_h: i32, node: *sn.Buffer) bool {
    const previous = chip.raster orelse return false;
    const previous_key = chip.raster_key orelse return false;
    var painted = chip.painted orelse return false;
    if (!std.meta.eql(previous_key, key)) return false;
    painted.title_hash = memo.title_hash;
    if (!std.meta.eql(painted, memo)) return false;

    const started = stats.nowNs();
    const scale = bar.wlr_output.scale;
    const buf = BarBuffer.forPart(bar, key.left, 0, key.width, bar_h) catch return false;
    if (buf.width != previous.width or buf.height != previous.height) {
        buf.base.drop();
        return false;
    }
    @memcpy(buf.pixels, previous.pixels);
    const chip_x: i32 = @intFromFloat(@round(chip.renderX(now_ms)));
    if (!bar.icons_only) if (chipTitleRect(chip_x, bar.box.height, chip.width, key.left, 0)) |rect| {
        var background_memo = memo;
        background_memo.title_hash = 0;
        const columns = titleColumns(rect, buf.width, scale);
        const background = titleBackground(bar, now_ms, chip, key, background_memo, columns, buf.width, buf.height, scale) orelse {
            buf.base.drop();
            return false;
        };
        copyTitleBackground(buf.pixels, buf.width, buf.height, columns, background.pixels);
        drawChipTitle(buf.pixels, buf.width, buf.height, rect, chipTitle(chip.toplevel), chipTitleColor(bar, chip), scale);
    };
    node.node.setPosition(key.left, 0);
    node.setBuffer(&buf.base);
    node.setDestSize(key.width, bar_h);
    previous.base.drop();
    chip.raster = buf;
    stats.recordTaskbarPaint(stats.nowNs() -% started, @as(u64, @intCast(buf.width)) * @as(u64, @intCast(buf.height)), paint_chips);
    return true;
}

// Standalone status labels align their visible ink with adjacent icons.
pub fn drawCenteredText(pixels: []u32, width: i32, height: i32, rect: text.Rect, label: []const u8, color: text.Color, scale: f32, font: text.Font, size: f32) !void {
    try text.drawOpts(pixels, width, height, label, color, scale, font, size, .{ .rect = rect, .center_ink = true });
}

const local = struct {
    fn box(x: i32, y: i32, w: i32, h: i32, origin_x: i32, origin_y: i32) text.Rect {
        return .{ .x = x - origin_x, .y = y - origin_y, .w = w, .h = h };
    }
}.box;

pub fn drawMonogram(pixels: []u32, width: i32, height: i32, x: i32, y: i32, label: []const u8, scale: f32) void {
    const size = 14 * icon_scale;
    const w = text.measureWidth(label, .manrope, size, scale) catch return;
    if (w > 0) drawCenteredText(pixels, width, height, local(x + @divTrunc(tileSize() - w, 2), y, tileSize(), tileSize(), 0, 0), label, textColor(Color.glyph), scale, .manrope, size) catch {};
}

pub fn drawClock(pixels: []u32, raster_width: i32, raster_height: i32, scale: f32, date: []const u8, line_value: ?Taskbar.ClockLine, left: i32, width: i32, band_h: i32, ox: i32, oy: i32, beside: bool) void {
    const date_width = text.measureWidth(date, clockFont(), clock_date_size, scale) catch 0;
    const line = line_value orelse Taskbar.ClockLine{};
    const layout = clock_layout.place(width, band_h, line.width, date_width, beside);
    if (line.count > 0) {
        // Every piece shares the baseline the digits would center on.
        const row = text.inkBaseline("0123456789", clockFont(), clock_time_size, scale, local(0, layout.time.y, 1, layout.time.h, ox, oy)) catch null;
        const start = left + layout.time.x;
        for (line.pieces[0..line.count]) |piece| {
            text.drawOpts(pixels, raster_width, raster_height, piece.text, Color.clock_time(), scale, clockFont(), clock_time_size, .{
                .rect = local(start + piece.x, layout.time.y, piece.w + 1, layout.time.h, ox, oy),
                .clip = local(left, layout.time.y, width, layout.time.h, ox, oy),
                .italic = ui_theme.taskbar(.clock_italic),
                .center_ink = row == null,
                .baseline = row,
            }) catch {};
        }
    }
    if (date.len != 0) text.drawOpts(pixels, raster_width, raster_height, date, Color.clock_date(), scale, clockFont(), clock_date_size, .{
        .rect = local(left + layout.date.x, layout.date.y, date_width + 1, layout.date.h, ox, oy),
        .clip = local(left, layout.date.y, width, layout.date.h, ox, oy),
        .italic = ui_theme.taskbar(.clock_italic),
        .center_ink = true,
    }) catch {};
}

pub const capture_text_size = 12;

pub fn drawCaptureLabel(pixels: []u32, width: i32, height: i32, label: []const u8, left: i32, extent: i32, band_h: i32, ox: i32, oy: i32, scale: f32) void {
    const label_w = text.measureWidth(label, .manrope, capture_text_size, scale) catch 0;
    const foreground = ui_theme.taskbar(.window_close_fg);
    if (label_w > extent - 4) {
        const size: f32 = @floatFromInt(@min(10, extent));
        var renderer = @import("ui").paint.Renderer.init(pixels, width, height, scale);
        const x = @as(f32, @floatFromInt(left - ox)) + (@as(f32, @floatFromInt(extent)) - size) / 2;
        const y = @as(f32, @floatFromInt(-oy)) + (@as(f32, @floatFromInt(band_h)) - size) / 2;
        renderer.fillRect(x, y, size, size, .{ .color = foreground, .radius = 1 });
        return;
    }
    const rect = local(left + @divTrunc(extent - label_w, 2), @divTrunc(band_h - trayHit(), 2), extent, trayHit(), ox, oy);
    drawCenteredText(pixels, width, height, rect, label, textColor(Color.fromRgba(foreground)), scale, .manrope, capture_text_size) catch {};
}

pub fn drawPartText(bar: *Taskbar, now_ms: i64, part: Part, buf: *BarBuffer, ox: i32, oy: i32, band_h: i32) void {
    drawPartTextImpl(bar, now_ms, part, buf, ox, oy, band_h, true);
}

pub fn drawPartTextBody(bar: *Taskbar, now_ms: i64, part: Part, buf: *BarBuffer, ox: i32, oy: i32, band_h: i32) void {
    drawPartTextImpl(bar, now_ms, part, buf, ox, oy, band_h, false);
}

fn drawPartTextImpl(bar: *Taskbar, now_ms: i64, part: Part, buf: *BarBuffer, ox: i32, oy: i32, band_h: i32, include_title: bool) void {
    const scale = bar.wlr_output.scale;
    switch (part) {
        .start => if (bar.start_logo == null) {
            const btn_size = buttonSize();
            const w = text.measureWidth("R", .mono_bold, start_button.glyph_size_px, scale) catch 0;
            drawCenteredText(buf.pixels, buf.width, buf.height, local(bar.startX() + @divTrunc(btn_size - w, 2), @intFromFloat(@round(start_button.top(band_h, btn_size))), btn_size, btn_size, ox, oy), "R", textColor(Color.fromRgba(ui_theme.taskbar(.start_button_logo_color) orelse .{ 1, 1, 1, 1 })), scale, .mono_bold, start_button.glyph_size_px) catch {};
        },
        .clock => {
            const time = std.mem.trimStart(u8, std.mem.sliceTo(&bar.clock_time, 0), " ");
            if (bar.position.vertical() and bar.clockColumnWidth() > @as(f32, @floatFromInt(bar.box.width))) {
                const measured = text.measureWidth(time, clockFont(), clock_time_size, scale) catch return;
                const ratio = @min(1, @as(f32, @floatFromInt(@max(1, bar.box.width - 4))) / @as(f32, @floatFromInt(@max(1, measured))));
                drawCenteredText(buf.pixels, buf.width, buf.height, local(2, 0, @max(1, bar.box.width - 4), band_h, ox, oy), time, Color.clock_time(), scale, clockFont(), clock_time_size * ratio) catch {};
                return;
            }
            const date = std.mem.sliceTo(&bar.clock_date, 0);
            const left: i32 = @intFromFloat(@round(bar.clockX()));
            const width: i32 = if (bar.position.vertical()) bar.box.width else @intFromFloat(bar.clockColumnWidth());
            drawClock(buf.pixels, buf.width, buf.height, scale, date, bar.clockLine(time) catch null, left, width, band_h, ox, oy, clock.dateBeside(bar));
        },
        .chip => |chip| {
            const cx = bar.chipLocalBox(chip, now_ms).x;
            const cy = @divTrunc(band_h - chipSize(), 2);
            if (chip.icon == null and (chip.kind == .terminal or chip.kind == .other)) {
                var storage: [4]u8 = undefined;
                const label: []const u8 = if (chip.kind == .terminal) ">_" else monogramOf(chip.toplevel, &storage);
                const left = if (bar.icons_only) @divTrunc(@as(i32, @intFromFloat(@round(chip.width))) - tileSize(), 2) else chipPad();
                drawMonogram(buf.pixels, buf.width, buf.height, cx + left - ox, cy + chipPad() - oy, label, scale);
            }
            if (include_title and !bar.icons_only) if (chipTitleRect(cx, band_h, chip.width, ox, oy)) |rect| drawChipTitle(buf.pixels, buf.width, buf.height, rect, chipTitle(chip.toplevel), chipTitleColor(bar, chip), scale);
        },
        .tray => {},
        .capture => {
            const buttons = @import("ui").widgets.button;
            const vertical = bar.position.vertical();
            const item_y = if (vertical) (bar.itemLocalBox(.capture) orelse return).y else 0;
            var renderer = @import("ui").paint.Renderer.init(buf.pixels, buf.width, buf.height, scale);
            const hover = bar.capture_hover.value(now_ms);
            if (bar.captureCompletionBoxes()) |controls| {
                const progress = bar.capture_completion_progress;
                const dismiss_hover = bar.capture_dismiss_hover.value(now_ms);
                const folder_x = controls.folder.x - bar.box.x - ox;
                const folder_y = controls.folder.y - bar.box.y - item_y - oy;
                buttons.paint(&renderer, .{
                    .x = @floatFromInt(folder_x),
                    .y = @floatFromInt(folder_y),
                    .w = @floatFromInt(controls.folder.width),
                    .h = @floatFromInt(controls.folder.height),
                }, .{
                    .variant = .secondary,
                    .size = .sm,
                    .icon = if (progress > 0.40) .folder else null,
                    .icon_scale = @max(0.01, @min(0.5, (progress - 0.40) / 1.2)),
                }, .{ .pointer = if (hover > 0) .hover else .idle, .hover_amount = hover });
                if (bar.capture_completion_seconds) |seconds| {
                    if (progress < 0.5) {
                        var storage: [32]u8 = undefined;
                        const label = @import("../capture/recording.zig").label(seconds, &storage);
                        var color = textColor(Color.glyph);
                        color.a *= 1 - progress * 2;
                        drawCenteredText(buf.pixels, buf.width, buf.height, .{ .x = folder_x, .y = folder_y, .w = controls.folder.width, .h = controls.folder.height }, label, color, scale, .manrope, 12) catch {};
                    }
                }
                buttons.paint(&renderer, .{
                    .x = @floatFromInt(controls.dismiss.x - bar.box.x - ox),
                    .y = @floatFromInt(controls.dismiss.y - bar.box.y - item_y - oy),
                    .w = @floatFromInt(controls.dismiss.width),
                    .h = @floatFromInt(controls.dismiss.height),
                }, .{
                    .variant = .chrome,
                    .size = .sm,
                    .icon = .close,
                }, .{ .pointer = if (dismiss_hover > 0) .hover else .idle, .hover_amount = dismiss_hover });
                return;
            }
            if (bar.recordingBoxes()) |controls| {
                var storage: [32]u8 = undefined;
                const label = @import("../capture/recording.zig").label(bar.server.recording.elapsed_seconds orelse 0, &storage);
                drawCenteredText(buf.pixels, buf.width, buf.height, .{
                    .x = controls.duration.x - bar.box.x - ox,
                    .y = controls.duration.y - bar.box.y - item_y - oy,
                    .w = controls.duration.width,
                    .h = controls.duration.height,
                }, label, textColor(Color.glyph), scale, .manrope, 12) catch {};
                buttons.paint(&renderer, .{
                    .x = @floatFromInt(controls.stop.x - bar.box.x - ox),
                    .y = @floatFromInt(controls.stop.y - bar.box.y - item_y - oy),
                    .w = @floatFromInt(controls.stop.width),
                    .h = @floatFromInt(controls.stop.height),
                }, .{
                    .variant = .secondary,
                    .size = .sm,
                    .icon = .stop,
                    .destructive = true,
                }, .{ .pointer = if (bar.server.recording.saving()) .disabled else if (hover > 0) .hover else .idle, .hover_amount = hover });
                return;
            }
            const capture_x: i32 = @intFromFloat(@round(bar.captureX()));
            const capture_width = bar.captureWidth();
            const label = capture_label;
            const label_w = text.measureWidth(label, .manrope, 12, scale) catch 0;
            if (bar.position.vertical() and label_w > capture_width - 4) {
                const size: f32 = @floatFromInt(@min(10, capture_width));
                renderer.fillRect(@as(f32, @floatFromInt(capture_x - ox)) + (@as(f32, @floatFromInt(capture_width)) - size) / 2, (@as(f32, @floatFromInt(band_h)) - size) / 2, size, size, .{ .color = .{ 1, 1, 1, 1 }, .radius = 1 });
                return;
            }
            drawCenteredText(
                buf.pixels,
                buf.width,
                buf.height,
                local(capture_x + @divTrunc(capture_width - label_w, 2), @divTrunc(band_h - trayHit(), 2), capture_width, trayHit(), ox, oy),
                label,
                .{ .r = 1, .g = 1, .b = 1, .a = 1 },
                scale,
                .manrope,
                12,
            ) catch {};
        },
        .battery => {
            var label_buf: [8]u8 = undefined;
            const label = std.fmt.bufPrint(&label_buf, "{d}%", .{bar.battery_state.percent orelse 0}) catch unreachable;
            drawCenteredText(buf.pixels, buf.width, buf.height, .{ .x = @intFromFloat(battery_badge.label_x), .y = @divTrunc(band_h - trayHit(), 2), .w = @intFromFloat(battery_badge.label_w), .h = trayHit() }, label, Color.clock_time(), scale, .manrope, battery_badge.label_size) catch {};
        },
        .background => {},
    }
}

/// Mean premultiplied sRGB of the actual painted body in the title rectangle.
pub fn titleUnder(buf: *const BarBuffer, rect: text.Rect, scale: f32) [4]f32 {
    return titleUnderPixels(buf.pixels, buf.width, buf.height, rect, scale);
}

fn titleUnderPixels(pixels: []const u32, width: i32, height: i32, rect: text.Rect, scale: f32) [4]f32 {
    const xs = titleColumns(rect, width, scale);
    const y0: usize = @intCast(std.math.clamp(@as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(rect.y)) * scale))), 0, height));
    const y1: usize = @intCast(std.math.clamp(@as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(rect.y + rect.h)) * scale))), 0, height));
    if (xs[0] == xs[1] or y1 <= y0) return @splat(0);
    var sums: [4]u64 = @splat(0);
    const stride: usize = @intCast(width);
    for (y0..y1) |y| {
        for (pixels[y * stride + xs[0] .. y * stride + xs[1]]) |pixel| {
            inline for (.{ 16, 8, 0, 24 }, 0..) |shift, i| sums[i] += (pixel >> shift) & 255;
        }
    }
    const denom: f32 = @as(f32, @floatFromInt((xs[1] - xs[0]) * (y1 - y0))) * 255;
    var result: [4]f32 = undefined;
    for (&result, sums) |*channel, sum| channel.* = @as(f32, @floatFromInt(sum)) / denom;
    return result;
}

test "title under samples uniform and mixed premultiplied body pixels" {
    const rect: text.Rect = .{ .x = 0, .y = 0, .w = 2, .h = 1 };
    const uniform = titleUnderPixels(&.{ 0x80402010, 0x80402010 }, 2, 1, rect, 1);
    const expected = [4]f32{ 64.0 / 255.0, 32.0 / 255.0, 16.0 / 255.0, 128.0 / 255.0 };
    for (uniform, expected) |actual, want| try std.testing.expectApproxEqAbs(want, actual, 1e-6);
    const mixed = titleUnderPixels(&.{ 0xff000000, 0x80804020 }, 2, 1, rect, 1);
    const mixed_expected = [4]f32{ 64.0 / 255.0, 32.0 / 255.0, 16.0 / 255.0, 191.5 / 255.0 };
    for (mixed, mixed_expected) |actual, want| try std.testing.expectApproxEqAbs(want, actual, 1e-6);
    try std.testing.expectEqual([4]f32{ 0, 0, 0, 0 }, titleUnderPixels(&.{ 0, 0 }, 2, 1, rect, 1));
}

test "title under clips rectangles and respects fractional device bounds" {
    const pixels = [_]u32{ 0xffffffff, 0, 0xff000000, 0xffffffff, 0, 0xff000000, 0xffffffff, 0, 0xff000000 };
    const clipped: text.Rect = .{ .x = -2, .y = -1, .w = 3, .h = 4 };
    try std.testing.expectEqual([4]f32{ 1, 1, 1, 1 }, titleUnderPixels(&pixels, 3, 3, clipped, 1));
    const outside: text.Rect = .{ .x = 4, .y = 0, .w = 2, .h = 2 };
    try std.testing.expectEqual([4]f32{ 0, 0, 0, 0 }, titleUnderPixels(&pixels, 3, 3, outside, 1));
    const fractional: text.Rect = .{ .x = 1, .y = 0, .w = 1, .h = 2 };
    try std.testing.expectEqual([4]f32{ 0, 0, 0, 1 }, titleUnderPixels(&pixels, 3, 3, fractional, 1.5));
}
