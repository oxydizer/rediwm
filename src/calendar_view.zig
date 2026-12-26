//! Shared calendar content, locale and month arithmetic; scene hosts own placement and surface effects.
const std = @import("std");
const c = @import("c");
const i18n = @import("i18n");
const ui = @import("ui");
const paint = ui.paint;
const interaction_surface = ui.interaction_surface;
const button_widget = ui.widgets.button;
const calendar_controls = @import("calendar_controls.zig");
pub const clock_row_height: f32 = 23;
pub const clock_section_height: f32 = 29;
pub const Region = @import("config").loader.RegionConfig;

pub const Geometry = struct {
    first: i32,
    days: i32,
    rows: i32,
    month_height: f32,
    city_count: usize,
    body_height: f32,

    pub fn measure(year: i32, month: i32, prefs: Region, cities: usize, available_h: f32, tail: f32) Geometry {
        const first = monthOffset(year, month, prefs);
        const days = daysInMonth(year, month);
        const rows = @max(5, @divTrunc(first + days + 6, 7));
        const month_height: f32 = @floatFromInt(204 + rows * 38);
        const available_rows = @floor((available_h - month_height - tail - clock_section_height) / clock_row_height);
        const city_count = @min(cities, @as(usize, @intFromFloat(@max(1, available_rows))));
        return .{ .first = first, .days = days, .rows = rows, .month_height = month_height, .city_count = city_count, .body_height = month_height + if (city_count == 0) @as(f32, 0) else clock_section_height + @as(f32, @floatFromInt(city_count)) * clock_row_height };
    }
};

pub fn navigate(self: anytype, delta: i32) void {
    const index = std.math.clamp(self.year * 12 + self.month - 1 + delta, 12, 9999 * 12 + 11);
    self.year = @divFloor(index, 12);
    self.month = @mod(index, 12) + 1;
}

pub fn draw(self: anytype, renderer: *paint.Renderer, glyphs: anytype, prefs: Region, locale: c.locale_t, geometry: Geometry, tokens: ui.theme.Theme) void {
    const start: usize = @backingInt(prefs.first_day_of_week);
    const first = geometry.first;
    const days = geometry.days;
    const rows = geometry.rows;
    const month_height = geometry.month_height;
    const city_count = geometry.city_count;
    // The return-to-today header lights before its labels are drawn.
    const today_entry = &self.glow[2];
    today_entry.rect = .{ .x = 8, .y = 8, .w = 352, .h = 84 };
    today_entry.radius = 8;
    today_entry.enabled = true;
    const today_sample = interaction_surface.glowEntrySample(today_entry, self.pointer);
    button_widget.paintProximityGlowAt(renderer, today_entry.rect, today_entry.radius, today_sample.distance, today_sample.x, today_sample.y);
    const timestamp = c.time(null);
    const local = localAt(timestamp);
    var time: [64]u8 = undefined;
    var date: [192]u8 = undefined;
    label(renderer, glyphs, 24, 17, 320, 44, std.mem.trimStart(u8, formatDate(&time, prefs.timeFormat(), &local, locale), " "), 36, tokens.window_fg, true);
    label(renderer, glyphs, 24, 65, 320, 25, formatDate(&date, i18n.trc("date", "%A, %B %-d, %Y"), &local, locale), 16, tokens.window_dim, false);
    renderer.fillRect(20, 102, 328, 1, .{ .color = tokens.app_divider });
    var title: [128]u8 = undefined;
    var viewed = local;
    viewed.tm_year = self.year - 1900;
    viewed.tm_mon = self.month - 1;
    label(renderer, glyphs, 24, 116, 238, 32, formatDate(&title, i18n.trc("date", "%B %Y"), &viewed, locale), 16, tokens.text_secondary, true);
    for ([_]calendar_controls.Control{ .previous_month, .next_month }, 0..) |control, index| {
        const entry = &self.glow[index];
        const rect = control.rect();
        entry.rect = .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h };
        entry.radius = 6;
        entry.enabled = true;
        const sample = interaction_surface.glowEntrySample(entry, self.pointer);
        button_widget.paintProximityGlowAt(renderer, entry.rect, entry.radius, sample.distance, sample.x, sample.y);
    }
    label(renderer, glyphs, 282, 116, 24, 32, "‹", 26, tokens.text_secondary, false);
    label(renderer, glyphs, 324, 116, 24, 32, "›", 26, tokens.text_secondary, false);
    for (0..7) |i| centered(renderer, glyphs, @floatFromInt(i), 158, weekdayHeading(locale, (i + start) % 7), 10, tokens.window_dim);
    const previous = daysInMonth(if (self.month == 1) self.year - 1 else self.year, if (self.month == 1) 12 else self.month - 1);
    for (0..@intCast(rows * 7)) |i| {
        const day_of_month = @as(i32, @intCast(i)) - first + 1;
        const current = day_of_month >= 1 and day_of_month <= days;
        const day = if (day_of_month < 1) previous + day_of_month else if (day_of_month > days) day_of_month - days else day_of_month;
        const x: f32 = @floatFromInt(i % 7);
        const y: f32 = 188 + @as(f32, @floatFromInt(i / 7)) * 38;
        const today = current and self.year == local.tm_year + 1900 and self.month == local.tm_mon + 1 and day == local.tm_mday;
        if (today) renderer.fillRect(20 + x * 47 + 5, y, 37, 37, .{ .color = tokens.accent, .radius = 6 });
        var number: [4]u8 = undefined;
        var tone = if (today) tokens.on_accent else if (current) tokens.text_secondary else tokens.faint;
        if (!today and !current and glyphs != null) tone[3] *= 0.65;
        const value = std.fmt.bufPrint(&number, "{d}", .{day}) catch "";
        if (today) centered(renderer, null, x, y, value, 14, tone) else centered(renderer, glyphs, x, y, value, 14, tone);
    }
    if (city_count != 0) {
        renderer.fillRect(20, month_height, 328, 1, .{ .color = tokens.app_divider });
        label(renderer, glyphs, 24, month_height + 5, 320, 20, i18n.tr("World Clock"), 12, tokens.window_dim, true);
        for (self.world_clocks.entries[0..city_count], 0..) |*entry, i| {
            const y = month_height + 25 + @as(f32, @floatFromInt(i)) * clock_row_height;
            var utc: c.struct_tm = undefined;
            const shifted: c.time_t = @intCast(@as(i64, timestamp) + entry.zone.offset(timestamp));
            if (c.gmtime_r(&shifted, &utc) == null) continue;
            var digits: [64]u8 = undefined;
            const value = std.mem.trimStart(u8, formatDate(&digits, prefs.timeFormat(), &utc, locale), " ");
            label(renderer, glyphs, 24, y, 210, clock_row_height, entry.name[0..entry.name_len], 14, tokens.text_secondary, false);
            // The contrast atlas clips to the ink's width from the left
            // edge, so position the whole label instead of aligning inside it.
            const style: @import("ui").layout.TextStyle = .{
                .content = value,
                .font_size = 14,
                .color = tokens.window_fg,
                .weight = 700,
            };
            const time_width = @min(104, renderer.textWidth(style) + 2);
            drawLabel(renderer, glyphs, 344 - time_width, y, time_width, clock_row_height, style);
        }
    }
}

fn label(renderer: *paint.Renderer, frame: anytype, x: f32, y: f32, w: f32, h: f32, value: []const u8, size: f32, color: [4]f32, bold: bool) void {
    const style: @import("ui").layout.TextStyle = .{ .content = value, .font_size = size, .color = color, .weight = if (bold) 700 else 400 };
    drawLabel(renderer, frame, x, y, w, h, style);
}
fn drawLabel(renderer: *paint.Renderer, frame: anytype, x: f32, y: f32, w: f32, h: f32, style: @import("ui").layout.TextStyle) void {
    if (@TypeOf(frame) != @TypeOf(null)) {
        if (frame) |split| {
            split.draw(renderer, .{ .x = x, .y = y, .w = w, .h = h }, style);
            return;
        }
    }
    renderer.drawText(x, y, w, h, style);
}
fn centered(renderer: *paint.Renderer, frame: anytype, column: f32, y: f32, value: []const u8, size: f32, color: [4]f32) void {
    const width = @import("ui").text.measureWidthF(value, .manrope, size, renderer.scale) catch 0;
    label(renderer, frame, 20 + column * 47 + (47 - width) / 2, y, width + 1, 37, value, size, color, false);
}
pub fn localNow() c.struct_tm {
    return localAt(c.time(null));
}
pub fn localAt(timestamp: c.time_t) c.struct_tm {
    var raw = timestamp;
    var local: c.struct_tm = std.mem.zeroes(c.struct_tm);
    _ = c.localtime_r(&raw, &local);
    return local;
}
pub fn timeLocale(allocator: std.mem.Allocator, name: []const u8) c.locale_t {
    const terminated = allocator.dupeSentinel(u8, name, 0) catch return null;
    defer allocator.free(terminated);
    // Locale objects are private to this paint. Reloading formats updates an
    // already-open calendar without changing libc's process-wide locale.
    return c.newlocale(c.LC_TIME_MASK, terminated, null) orelse c.newlocale(c.LC_TIME_MASK, "C", null);
}

const short_weekdays = [_]i18n.Message{ i18n.msg("Sun"), i18n.msg("Mon"), i18n.msg("Tue"), i18n.msg("Wed"), i18n.msg("Thu"), i18n.msg("Fri"), i18n.msg("Sat") };

/// In the interface language, like the date above it. An English interface
/// shows the names of the regional format.
fn weekdayHeading(locale: c.locale_t, day: usize) []const u8 {
    return if (std.mem.eql(u8, i18n.language(), "en")) weekdayName(locale, day) else short_weekdays[day].get();
}

pub fn weekdayName(locale: c.locale_t, day: usize) []const u8 {
    return std.mem.span(c.nl_langinfo_l(@as(c.nl_item, c.ABDAY_1) + @as(c.nl_item, @intCast(day)), locale));
}

pub fn formatDate(destination: []u8, pattern: []const u8, local: *const c.struct_tm, locale: c.locale_t) []const u8 {
    var terminated: [256]u8 = undefined;
    if (std.mem.indexOfScalar(u8, pattern, 0) != null) return "";
    const named = @import("date_names.zig").datePattern(&terminated, pattern, @intCast(local.tm_wday), @intCast(local.tm_mon)) catch return "";
    const length = c.strftime_l(destination.ptr, destination.len, named, local, locale);
    return destination[0..length];
}
pub fn daysInMonth(year: i32, month: i32) i32 {
    return switch (month) {
        2 => if (@mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0)) 29 else 28,
        4, 6, 9, 11 => 30,
        else => 31,
    };
}
pub fn monthOffset(year: i32, month: i32, prefs: @import("config").loader.RegionConfig) i32 {
    return @mod(firstWeekday(year, month) - @as(i32, @backingInt(prefs.first_day_of_week)), 7);
}
pub fn firstWeekday(year: i32, month: i32) i32 {
    const offsets = [_]i32{ 0, 3, 2, 5, 0, 3, 5, 1, 4, 6, 2, 4 };
    const y = year - @as(i32, if (month < 3) 1 else 0);
    return @mod(y + @divFloor(y, 4) - @divFloor(y, 100) + @divFloor(y, 400) + offsets[@intCast(month - 1)] + 1, 7);
}

test "calendar leap centuries and month alignment" {
    try std.testing.expectEqual(@as(i32, 29), daysInMonth(2000, 2));
    try std.testing.expectEqual(@as(i32, 28), daysInMonth(1900, 2));
    try std.testing.expectEqual(@as(i32, 29), daysInMonth(2024, 2));
    try std.testing.expectEqual(@as(i32, 4), firstWeekday(2025, 5));
    try std.testing.expectEqual(@as(i32, 0), firstWeekday(2026, 2));
    try std.testing.expectEqual(@as(i32, 6), firstWeekday(2026, 8));
    // February 2026 starts Sunday: Monday-first wraps into the last column.
    try std.testing.expectEqual(@as(i32, 6), monthOffset(2026, 2, .{ .first_day_of_week = .monday }));
    try std.testing.expectEqual(@as(i32, 0), monthOffset(2026, 8, .{ .first_day_of_week = .saturday }));
    // May 2026 needs six rows for Sunday-first, only five for Monday-first.
    for (0..7) |start| {
        const offset = monthOffset(2026, 5, .{ .first_day_of_week = @fromBackingInt(@intCast(start)) });
        try std.testing.expectEqual(@mod(@as(i32, 5) - @as(i32, @intCast(start)), 7), offset);
    }
}

test "calendar dates use a private regional locale and bounded translated patterns" {
    const locale = timeLocale(std.testing.allocator, "C") orelse return error.LocaleUnavailable;
    defer c.freelocale(locale);
    const tm = std.mem.zeroInit(c.struct_tm, .{ .tm_year = 126, .tm_mon = 9, .tm_mday = 20, .tm_wday = 2 });
    var buffer: [192]u8 = undefined;
    try std.testing.expectEqualStrings("Tuesday, October 20, 2026", formatDate(&buffer, "%A, %B %-d, %Y", &tm, locale));
    try std.testing.expectEqualStrings("20 de October de 2026", formatDate(&buffer, "%-d de %B de %Y", &tm, locale));
    try std.testing.expectEqualStrings("October 2026", formatDate(&buffer, "%B %Y", &tm, locale));
    try std.testing.expectEqualStrings("Sun", weekdayName(locale, 0));
    try std.testing.expectEqualStrings("Sat", weekdayName(locale, 6));
    try std.testing.expectEqualStrings("", formatDate(buffer[0..2], "%B", &tm, locale));
    try std.testing.expectEqualStrings("", formatDate(&buffer, "bad\x00format", &tm, locale));
    const fallback = timeLocale(std.testing.allocator, "rediwm_nonexistent_locale") orelse return error.LocaleUnavailable;
    defer c.freelocale(fallback);
    try std.testing.expectEqualStrings("October 2026", formatDate(&buffer, "%B %Y", &tm, fallback));
}
