//! Day and month names in the interface language, for dates drawn by the shell.
const std = @import("std");
const i18n = @import("i18n");

/// Puts the interface language's day and month names into a `date` pattern for
/// strftime, whose own names follow the C locale: English on the lock screen,
/// or missing where the system has not generated the locale. An English
/// interface keeps strftime's names. `weekday` counts from Sunday, `month` from 0.
pub fn datePattern(buf: []u8, pattern: []const u8, weekday: usize, month: usize) error{NoSpaceLeft}![:0]const u8 {
    if (buf.len == 0) return error.NoSpaceLeft;
    var writer: std.Io.Writer = .fixed(buf[0 .. buf.len - 1]);
    // Some languages decline the month next to a day.
    const with_day = std.mem.indexOf(u8, pattern, "%-d") != null;
    const english = std.mem.eql(u8, i18n.language(), "en");
    var i: usize = 0;
    while (i < pattern.len) {
        const end = @min(i + 2, pattern.len);
        const field = pattern[i..end];
        if (field[0] != '%') {
            writer.writeByte(pattern[i]) catch return error.NoSpaceLeft;
            i += 1;
            continue;
        }
        const text = if (english)
            field
        else if (std.mem.eql(u8, field, "%A"))
            weekdayName(weekday)
        else if (std.mem.eql(u8, field, "%B"))
            (if (with_day) monthInDate(month) else monthHeading(month))
        else
            field;
        writer.writeAll(text) catch return error.NoSpaceLeft;
        i = end;
    }
    buf[writer.end] = 0;
    return buf[0..writer.end :0];
}

fn weekdayName(day: usize) []const u8 {
    return switch (day) {
        0 => i18n.tr("Sunday"),
        1 => i18n.tr("Monday"),
        2 => i18n.tr("Tuesday"),
        3 => i18n.tr("Wednesday"),
        4 => i18n.tr("Thursday"),
        5 => i18n.tr("Friday"),
        else => i18n.tr("Saturday"),
    };
}

fn monthInDate(month: usize) []const u8 {
    return switch (month) {
        0 => i18n.trc("month next to a day", "January"),
        1 => i18n.trc("month next to a day", "February"),
        2 => i18n.trc("month next to a day", "March"),
        3 => i18n.trc("month next to a day", "April"),
        4 => i18n.trc("month next to a day", "May"),
        5 => i18n.trc("month next to a day", "June"),
        6 => i18n.trc("month next to a day", "July"),
        7 => i18n.trc("month next to a day", "August"),
        8 => i18n.trc("month next to a day", "September"),
        9 => i18n.trc("month next to a day", "October"),
        10 => i18n.trc("month next to a day", "November"),
        else => i18n.trc("month next to a day", "December"),
    };
}

fn monthHeading(month: usize) []const u8 {
    return switch (month) {
        0 => i18n.trc("month as a heading", "January"),
        1 => i18n.trc("month as a heading", "February"),
        2 => i18n.trc("month as a heading", "March"),
        3 => i18n.trc("month as a heading", "April"),
        4 => i18n.trc("month as a heading", "May"),
        5 => i18n.trc("month as a heading", "June"),
        6 => i18n.trc("month as a heading", "July"),
        7 => i18n.trc("month as a heading", "August"),
        8 => i18n.trc("month as a heading", "September"),
        9 => i18n.trc("month as a heading", "October"),
        10 => i18n.trc("month as a heading", "November"),
        else => i18n.trc("month as a heading", "December"),
    };
}

fn anyFont(_: [:0]const u8) bool {
    return true;
}

test "dates take day and month names from the interface language" {
    const t = std.testing;
    defer _ = i18n.setLanguage("C", &anyFont);
    var buf: [96]u8 = undefined;
    _ = i18n.setLanguage("C", &anyFont);
    try t.expectEqualStrings("%A, %B %-d", try datePattern(&buf, "%A, %B %-d", 4, 11));
    _ = i18n.setLanguage("zh_CN", &anyFont);
    try t.expectEqualStrings("%-m月%-d日 星期四", try datePattern(&buf, i18n.trc("date", "%A, %B %-d"), 4, 11));
    _ = i18n.setLanguage("ru", &anyFont);
    try t.expectEqualStrings("Четверг, %-d декабря", try datePattern(&buf, i18n.trc("date", "%A, %B %-d"), 4, 11));
    try t.expectEqualStrings("Декабрь %Y", try datePattern(&buf, i18n.trc("date", "%B %Y"), 4, 11));
    try t.expectError(error.NoSpaceLeft, datePattern(buf[0..5], "%A", 4, 11));
}
