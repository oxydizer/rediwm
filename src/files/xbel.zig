//! The freedesktop recent-file list (`recently-used.xbel`), read and edited
//! without GLib. Every application writes this file, so an edit changes only the
//! text of the entry it is about: other entries, and anything unknown inside
//! ours, stay byte for byte. A file that is not well formed is never rewritten.
//! Format: https://www.freedesktop.org/wiki/Specifications/desktop-bookmark-spec/
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{ InvalidHistory, OutOfMemory };

/// A piece of the document.
const Span = struct { start: usize, end: usize };

pub const Bookmark = struct {
    /// Decoded; allocated.
    uri: []const u8,
    /// Unix seconds of the last visit, else of the last change, else 0.
    opened: i64,
    element: Span,
    /// The opening tag, and whether it is the whole element (`<bookmark/>`).
    tag: Span,
    empty: bool,
    /// Where new children go: before the closing tag of each container, when
    /// the entry has it.
    info_end: ?usize = null,
    metadata_end: ?usize = null,
    applications_end: ?usize = null,
    mime_tag: ?Span = null,
    applications: std.ArrayList(Span) = .empty,
};

pub const Document = struct {
    bookmarks: []Bookmark,
    /// The root's opening tag, and where its closing tag starts.
    root: Span,
    root_end: usize,
};

/// `arena` owns everything returned; nothing is freed one by one.
pub fn parse(arena: Allocator, text: []const u8) Error!Document {
    var bookmarks: std.ArrayList(Bookmark) = .empty;
    // Open elements by name. The depth is bounded: real files need about 6.
    var open: [64][]const u8 = undefined;
    var depth: usize = 0;
    var current: ?Bookmark = null;
    var current_depth: usize = 0;
    // Only the freedesktop metadata block holds what we edit.
    var metadata_depth: usize = 0;
    var root: ?Span = null;
    var root_end: ?usize = null;

    var at: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, at, '<')) |start| {
        if (skipSpecial(text, start)) |end| {
            at = end orelse return error.InvalidHistory;
            continue;
        }
        const tag = try Tag.read(text, start);
        at = tag.span.end;
        if (tag.closing) {
            if (depth == 0 or !std.mem.eql(u8, open[depth - 1], tag.name)) return error.InvalidHistory;
            if (current) |*bookmark| {
                const name = local(tag.name);
                if (depth == current_depth) {
                    bookmark.element.end = tag.span.end;
                    try bookmarks.append(arena, bookmark.*);
                    current = null;
                } else if (depth == current_depth + 1 and std.mem.eql(u8, name, "info")) {
                    bookmark.info_end = tag.span.start;
                } else if (depth == metadata_depth) {
                    bookmark.metadata_end = tag.span.start;
                    metadata_depth = 0;
                } else if (metadata_depth != 0 and depth == metadata_depth + 1 and std.mem.eql(u8, name, "applications")) {
                    bookmark.applications_end = tag.span.start;
                }
            }
            depth -= 1;
            if (depth == 0) root_end = tag.span.start;
            continue;
        }

        if (depth == 0) {
            if (root != null or !std.mem.eql(u8, tag.name, "xbel")) return error.InvalidHistory;
            root = tag.span;
            if (tag.empty) root_end = tag.span.end;
        } else if (current) |*bookmark| {
            const name = local(tag.name);
            if (metadata_depth == 0) {
                if (!tag.empty and depth == current_depth + 1 and std.mem.eql(u8, name, "metadata")) {
                    const owner = try tag.attribute(arena, text, "owner") orelse "";
                    if (std.mem.eql(u8, owner, "http://freedesktop.org")) metadata_depth = depth + 1;
                }
            } else if (depth == metadata_depth and std.mem.eql(u8, name, "mime-type")) {
                bookmark.mime_tag = tag.span;
            } else if (depth == metadata_depth + 1 and std.mem.eql(u8, name, "application")) {
                try bookmark.applications.append(arena, tag.span);
            }
        } else if (std.mem.eql(u8, tag.name, "bookmark")) {
            const uri = try tag.attribute(arena, text, "href") orelse return error.InvalidHistory;
            const visited = try tag.attribute(arena, text, "visited");
            const modified = try tag.attribute(arena, text, "modified");
            const opened = (if (visited) |value| parseTime(value) else null) orelse
                (if (modified) |value| parseTime(value) else null) orelse 0;
            const bookmark: Bookmark = .{ .uri = uri, .opened = opened, .element = tag.span, .tag = tag.span, .empty = tag.empty };
            if (tag.empty) {
                try bookmarks.append(arena, bookmark);
            } else {
                current = bookmark;
                current_depth = depth + 1;
                metadata_depth = 0;
            }
        }
        if (!tag.empty) {
            if (depth == open.len) return error.InvalidHistory;
            open[depth] = tag.name;
            depth += 1;
        }
    }
    if (depth != 0) return error.InvalidHistory;
    return .{
        .bookmarks = bookmarks.items,
        .root = root orelse return error.InvalidHistory,
        .root_end = root_end orelse return error.InvalidHistory,
    };
}

pub const Visit = struct { uri: []const u8, mime: []const u8, app: []const u8, exec: []const u8, now: i64 };

const bookmark_namespace = "xmlns:bookmark=\"http://www.freedesktop.org/standards/desktop-bookmarks\"";
const mime_namespace = "xmlns:mime=\"http://www.freedesktop.org/standards/shared-mime-info\"";
const empty_document = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<xbel version=\"1.0\"\n      " ++
    bookmark_namespace ++ "\n      " ++ mime_namespace ++ "\n>\n</xbel>\n";

/// The document with `visit` noted: a new entry, or the existing one's times,
/// type and this application's own record brought up to date.
pub fn recorded(arena: Allocator, original: []const u8, visit: Visit) Error![]const u8 {
    const text = if (std.mem.trim(u8, original, " \t\r\n").len == 0) empty_document else original;
    const document = try parse(arena, text);
    var edits: Edits = .{ .arena = arena, .text = text };
    const root = text[document.root.start..document.root.end];
    const root_empty = document.root_end == document.root.end;
    const name_end = document.root.start + "<xbel".len;
    if (std.mem.indexOf(u8, root, "xmlns:bookmark") == null) try edits.replace(name_end, name_end, " " ++ bookmark_namespace);
    if (std.mem.indexOf(u8, root, "xmlns:mime") == null) try edits.replace(name_end, name_end, " " ++ mime_namespace);

    var time_buffer: [20]u8 = undefined;
    const now = formatTime(&time_buffer, visit.now);
    const existing = for (document.bookmarks) |bookmark| {
        if (std.mem.eql(u8, bookmark.uri, visit.uri)) break bookmark;
    } else {
        const entry = try print(arena, "  <bookmark href=\"{s}\" added=\"{s}\" modified=\"{s}\" visited=\"{s}\">{s}\n  </bookmark>\n", .{
            try escape(arena, visit.uri), now, now, now, try newInfo(arena, visit, now),
        });
        if (root_empty) {
            // `<xbel .../>`: open it.
            try edits.replace(document.root.end - 2, document.root.end, try print(arena, ">\n{s}</xbel>", .{entry}));
        } else {
            try edits.replace(document.root_end, document.root_end, entry);
        }
        return edits.finish();
    };

    try edits.setAttribute(existing.tag, "modified", now);
    try edits.setAttribute(existing.tag, "visited", now);
    if (existing.empty) {
        try edits.replace(existing.tag.end - 2, existing.tag.end, try print(arena, ">{s}\n  </bookmark>", .{try newInfo(arena, visit, now)}));
        return edits.finish();
    }
    const info_end = existing.info_end orelse {
        const end = std.mem.lastIndexOf(u8, text[0..existing.element.end], "</").?;
        try edits.replace(end, end, try newInfo(arena, visit, now));
        return edits.finish();
    };
    const metadata_end = existing.metadata_end orelse {
        try edits.replace(info_end, info_end, try newMetadata(arena, visit, now));
        return edits.finish();
    };
    if (existing.mime_tag) |tag| {
        try edits.setAttribute(tag, "type", visit.mime);
    } else {
        try edits.replace(metadata_end, metadata_end, try newMime(arena, visit));
    }
    const applications_end = existing.applications_end orelse {
        try edits.replace(metadata_end, metadata_end, try newApplications(arena, visit, now));
        return edits.finish();
    };
    for (existing.applications.items) |span| {
        const tag = try Tag.read(text, span.start);
        const name = try tag.attribute(arena, text, "name") orelse continue;
        if (!std.mem.eql(u8, name, visit.app)) continue;
        const count = std.fmt.parseInt(u32, try tag.attribute(arena, text, "count") orelse "0", 10) catch 0;
        try edits.setAttribute(span, "exec", try quotedExec(arena, visit.exec));
        try edits.setAttribute(span, "modified", now);
        try edits.setAttribute(span, "count", try print(arena, "{d}", .{count +| 1}));
        break;
    } else try edits.replace(applications_end, applications_end, try newApplication(arena, visit, now));
    return edits.finish();
}

/// The document without the entries whose index is set in `drop`.
pub fn without(arena: Allocator, text: []const u8, document: Document, drop: []const bool) Error![]const u8 {
    var edits: Edits = .{ .arena = arena, .text = text };
    for (document.bookmarks, drop) |bookmark, dropped| {
        if (!dropped) continue;
        // Take the line's indentation along, not what precedes the line.
        var start = bookmark.element.start;
        while (start > 0 and (text[start - 1] == ' ' or text[start - 1] == '\t')) start -= 1;
        var end = bookmark.element.end;
        if (end < text.len and text[end] == '\n' and (start == 0 or text[start - 1] == '\n')) end += 1 else start = bookmark.element.start;
        try edits.replace(start, end, "");
    }
    return edits.finish();
}

fn newInfo(arena: Allocator, visit: Visit, now: []const u8) Error![]const u8 {
    return print(arena, "\n    <info>{s}\n    </info>", .{try newMetadata(arena, visit, now)});
}

fn newMetadata(arena: Allocator, visit: Visit, now: []const u8) Error![]const u8 {
    return print(arena, "\n      <metadata owner=\"http://freedesktop.org\">{s}{s}\n      </metadata>", .{
        try newMime(arena, visit), try newApplications(arena, visit, now),
    });
}

fn newMime(arena: Allocator, visit: Visit) Error![]const u8 {
    return print(arena, "\n        <mime:mime-type type=\"{s}\"/>", .{try escape(arena, visit.mime)});
}

fn newApplications(arena: Allocator, visit: Visit, now: []const u8) Error![]const u8 {
    return print(arena, "\n        <bookmark:applications>{s}\n        </bookmark:applications>", .{try newApplication(arena, visit, now)});
}

fn newApplication(arena: Allocator, visit: Visit, now: []const u8) Error![]const u8 {
    return print(arena, "\n          <bookmark:application name=\"{s}\" exec=\"{s}\" modified=\"{s}\" count=\"1\"/>", .{
        try escape(arena, visit.app), try escape(arena, try quotedExec(arena, visit.exec)), now,
    });
}

/// GLib stores the command shell-quoted, and unquotes it when reading.
fn quotedExec(arena: Allocator, exec: []const u8) Error![]const u8 {
    std.debug.assert(std.mem.indexOfScalar(u8, exec, '\'') == null); // Ours are fixed strings.
    return print(arena, "'{s}'", .{exec});
}

fn print(arena: Allocator, comptime format: []const u8, args: anytype) Error![]const u8 {
    return std.fmt.allocPrint(arena, format, args);
}

/// Replacements in the original text, in any order, none overlapping. Several
/// at one place are applied in the order they were added.
const Edits = struct {
    const Edit = struct { start: usize, end: usize, text: []const u8, order: usize };
    arena: Allocator,
    text: []const u8,
    list: std.ArrayList(Edit) = .empty,

    fn replace(self: *Edits, start: usize, end: usize, text: []const u8) Error!void {
        try self.list.append(self.arena, .{ .start = start, .end = end, .text = text, .order = self.list.items.len });
    }

    fn setAttribute(self: *Edits, span: Span, name: []const u8, value: []const u8) Error!void {
        const tag = try Tag.read(self.text, span.start);
        const escaped = try escape(self.arena, value);
        var attributes = tag.attributes(self.text);
        while (try attributes.next()) |attribute| {
            if (std.mem.eql(u8, attribute.name, name))
                return self.replace(attribute.value.start - 1, attribute.value.end + 1, try print(self.arena, "\"{s}\"", .{escaped}));
        }
        const end = span.start + 1 + tag.name.len;
        try self.replace(end, end, try print(self.arena, " {s}=\"{s}\"", .{ name, escaped }));
    }

    fn finish(self: *Edits) Error![]const u8 {
        std.mem.sort(Edit, self.list.items, {}, struct {
            fn before(_: void, x: Edit, y: Edit) bool {
                return if (x.start != y.start) x.start < y.start else x.order < y.order;
            }
        }.before);
        var out: std.ArrayList(u8) = .empty;
        var at: usize = 0;
        for (self.list.items) |edit| {
            std.debug.assert(edit.start >= at);
            try out.appendSlice(self.arena, self.text[at..edit.start]);
            try out.appendSlice(self.arena, edit.text);
            at = edit.end;
        }
        try out.appendSlice(self.arena, self.text[at..]);
        return out.items;
    }
};

/// The end of a comment, CDATA section, declaration or processing instruction
/// at `start`; null inside when it never ends, null when it is a tag.
fn skipSpecial(text: []const u8, start: usize) ??usize {
    const rest = text[start..];
    inline for (.{ .{ "<!--", "-->" }, .{ "<![CDATA[", "]]>" }, .{ "<?", "?>" } }) |pair| {
        if (std.mem.startsWith(u8, rest, pair[0])) {
            const end = std.mem.indexOfPos(u8, text, start + pair[0].len, pair[1]) orelse return @as(?usize, null);
            return @as(?usize, end + pair[1].len);
        }
    }
    if (!std.mem.startsWith(u8, rest, "<!")) return null;
    // A DOCTYPE. One with its own declarations is nothing we should edit.
    const end = std.mem.indexOfScalarPos(u8, text, start, '>') orelse return @as(?usize, null);
    if (std.mem.indexOfScalar(u8, text[start..end], '[') != null) return @as(?usize, null);
    return @as(?usize, end + 1);
}

const Tag = struct {
    span: Span,
    name: []const u8,
    closing: bool,
    empty: bool,

    fn read(text: []const u8, start: usize) Error!Tag {
        const closing = start + 1 < text.len and text[start + 1] == '/';
        const name_start = start + 1 + @intFromBool(closing);
        var at = name_start;
        while (at < text.len and !isSpace(text[at]) and text[at] != '>' and text[at] != '/') at += 1;
        const name = text[name_start..at];
        if (name.len == 0 or std.mem.indexOfAny(u8, name, "<\"'=&") != null) return error.InvalidHistory;
        var tag: Tag = .{ .span = .{ .start = start, .end = at }, .name = name, .closing = closing, .empty = false };
        var iterator = tag.attributes(text);
        while (try iterator.next()) |_| if (closing) return error.InvalidHistory;
        at = iterator.at;
        if (at < text.len and text[at] == '/') {
            if (closing) return error.InvalidHistory;
            tag.empty = true;
            at += 1;
        }
        if (at >= text.len or text[at] != '>') return error.InvalidHistory;
        tag.span.end = at + 1;
        return tag;
    }

    fn attributes(self: Tag, text: []const u8) Attributes {
        return .{ .text = text, .at = self.span.start + 1 + @intFromBool(self.closing) + self.name.len };
    }

    fn attribute(self: Tag, arena: Allocator, text: []const u8, name: []const u8) Error!?[]const u8 {
        var iterator = self.attributes(text);
        while (try iterator.next()) |found| {
            if (std.mem.eql(u8, found.name, name)) return try unescape(arena, text[found.value.start..found.value.end]);
        }
        return null;
    }
};

const Attributes = struct {
    text: []const u8,
    at: usize,

    const Attribute = struct { name: []const u8, value: Span };

    /// Null at the end of the tag, with `at` on its `/` or `>`.
    fn next(self: *Attributes) Error!?Attribute {
        const text = self.text;
        const before = self.at;
        self.skipSpace();
        if (self.at >= text.len) return error.InvalidHistory;
        if (text[self.at] == '>' or text[self.at] == '/') return null;
        if (self.at == before) return error.InvalidHistory; // Two attributes run together.
        const name_start = self.at;
        while (self.at < text.len and !isSpace(text[self.at]) and std.mem.indexOfScalar(u8, "=<>/\"'", text[self.at]) == null) self.at += 1;
        const name = text[name_start..self.at];
        self.skipSpace();
        if (name.len == 0 or self.at >= text.len or text[self.at] != '=') return error.InvalidHistory;
        self.at += 1;
        self.skipSpace();
        if (self.at >= text.len or (text[self.at] != '"' and text[self.at] != '\'')) return error.InvalidHistory;
        const start = self.at + 1;
        const end = std.mem.indexOfScalarPos(u8, text, start, text[self.at]) orelse return error.InvalidHistory;
        if (std.mem.indexOfScalar(u8, text[start..end], '<') != null) return error.InvalidHistory;
        self.at = end + 1;
        return .{ .name = name, .value = .{ .start = start, .end = end } };
    }

    fn skipSpace(self: *Attributes) void {
        while (self.at < self.text.len and isSpace(self.text[self.at])) self.at += 1;
    }
};

fn isSpace(char: u8) bool {
    return char == ' ' or char == '\t' or char == '\r' or char == '\n';
}

/// The name without its namespace prefix.
fn local(name: []const u8) []const u8 {
    return if (std.mem.indexOfScalar(u8, name, ':')) |colon| name[colon + 1 ..] else name;
}

fn escape(arena: Allocator, value: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (value) |char| switch (char) {
        '&' => try out.appendSlice(arena, "&amp;"),
        '<' => try out.appendSlice(arena, "&lt;"),
        '>' => try out.appendSlice(arena, "&gt;"),
        '"' => try out.appendSlice(arena, "&quot;"),
        '\'' => try out.appendSlice(arena, "&apos;"),
        else => try out.append(arena, char),
    };
    return out.items;
}

fn unescape(arena: Allocator, value: []const u8) Error![]const u8 {
    if (std.mem.indexOfScalar(u8, value, '&') == null) return value;
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    while (at < value.len) {
        if (value[at] != '&') {
            try out.append(arena, value[at]);
            at += 1;
            continue;
        }
        const end = std.mem.indexOfScalarPos(u8, value, at, ';') orelse return error.InvalidHistory;
        const name = value[at + 1 .. end];
        at = end + 1;
        const names = .{ .{ "amp", '&' }, .{ "lt", '<' }, .{ "gt", '>' }, .{ "quot", '"' }, .{ "apos", '\'' } };
        const plain: ?u8 = inline for (names) |pair| {
            if (std.mem.eql(u8, name, pair[0])) break pair[1];
        } else null;
        if (plain) |char| {
            try out.append(arena, char);
            continue;
        }
        if (name.len < 2 or name[0] != '#') return error.InvalidHistory;
        const hex = name[1] == 'x';
        const code = std.fmt.parseInt(u21, name[if (hex) 2 else 1..], if (hex) 16 else 10) catch return error.InvalidHistory;
        var buffer: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(code, &buffer) catch return error.InvalidHistory;
        try out.appendSlice(arena, buffer[0..len]);
    }
    return out.items;
}

/// Unix seconds of `2026-12-26T11:00:00[.123][Z|+08[:00]]`; UTC without a zone.
fn parseTime(text: []const u8) ?i64 {
    if (text.len < 19 or text[4] != '-' or text[7] != '-' or (text[10] != 'T' and text[10] != ' ') or text[13] != ':' or text[16] != ':') return null;
    const year = digits(text[0..4]) orelse return null;
    const month = digits(text[5..7]) orelse return null;
    const day = digits(text[8..10]) orelse return null;
    const hour = digits(text[11..13]) orelse return null;
    const minute = digits(text[14..16]) orelse return null;
    const second = digits(text[17..19]) orelse return null;
    if (month < 1 or month > 12 or day < 1 or day > 31 or hour > 24 or minute > 59 or second > 60) return null;
    var seconds = daysFromCivil(year, month, day) * 86400 + hour * 3600 + minute * 60 + second;
    var zone = text[19..];
    if (zone.len > 0 and (zone[0] == '.' or zone[0] == ',')) {
        zone = zone[1..];
        while (zone.len > 0 and std.ascii.isDigit(zone[0])) zone = zone[1..];
    }
    if (zone.len == 0 or std.mem.eql(u8, zone, "Z")) return seconds;
    if (zone[0] != '+' and zone[0] != '-') return null;
    if (zone.len != 3 and zone.len != 5 and zone.len != 6) return null;
    const zone_hours = digits(zone[1..3]) orelse return null;
    const zone_minutes = if (zone.len == 3) 0 else digits(zone[zone.len - 2 ..]) orelse return null;
    const offset = zone_hours * 3600 + zone_minutes * 60;
    seconds += if (zone[0] == '+') -offset else offset;
    return seconds;
}

fn digits(text: []const u8) ?i64 {
    for (text) |char| if (!std.ascii.isDigit(char)) return null;
    return std.fmt.parseInt(i64, text, 10) catch null;
}

fn daysFromCivil(year: i64, month: i64, day: i64) i64 {
    // Years start in March, so the leap day comes last.
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const year_of_era = y - era * 400;
    const day_of_year = @divFloor(153 * (if (month > 2) month - 3 else month + 9) + 2, 5) + day - 1;
    const day_of_era = year_of_era * 365 + @divFloor(year_of_era, 4) - @divFloor(year_of_era, 100) + day_of_year;
    return era * 146097 + day_of_era - 719468;
}

fn formatTime(buffer: *[20]u8, seconds: i64) []const u8 {
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(0, seconds)) };
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const time = epoch.getDaySeconds();
    return std.fmt.bufPrint(buffer, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year_day.year,          month_day.month.numeric(), month_day.day_index + 1,
        time.getHoursIntoDay(), time.getMinutesIntoHour(), time.getSecondsIntoMinute(),
    }) catch unreachable;
}

const testing = std.testing;
const test_visit: Visit = .{ .uri = "file:///tmp/a%20b.txt", .mime = "text/plain", .app = "RediWM Files", .exec = "rediwm-files %f", .now = 1798254000 };
/// As GTK writes it, with an entry of another application and unknown content.
const test_other =
    \\  <!-- <bookmark href="file:///not/this"> -->
    \\  <bookmark href="file:///tmp/x&amp;y" added="2026-12-01T00:00:00Z" modified="2026-12-01T00:00:00Z" visited="2026-12-02T08:00:00+08:00">
    \\    <title>Kept &lt;title&gt;</title>
    \\    <info>
    \\      <metadata owner="http://example.org"><thing/></metadata>
    \\      <metadata owner="http://freedesktop.org">
    \\        <mime:mime-type type="image/png"/>
    \\        <bookmark:groups><bookmark:group>Graphics</bookmark:group></bookmark:groups>
    \\        <bookmark:applications>
    \\          <bookmark:application name="gimp" exec="&apos;gimp %u&apos;" modified="2026-12-01T00:00:00Z" count="4"/>
    \\        </bookmark:applications>
    \\      </metadata>
    \\    </info>
    \\  </bookmark>
    \\
;
const test_document = empty_document[0 .. empty_document.len - "</xbel>\n".len] ++ test_other ++ "</xbel>\n";

test "times are read in every zone form and written in UTC" {
    var buffer: [20]u8 = undefined;
    try testing.expectEqualStrings("2026-12-26T03:00:00Z", formatTime(&buffer, 1798254000));
    for ([_][]const u8{ "2026-12-26T03:00:00Z", "2026-12-26T03:00:00.123456Z", "2026-12-26T11:00:00+08:00", "2026-12-26T11:00:00+08", "2026-12-25T21:30:00-0530", "2026-12-26T03:00:00" }) |text|
        try testing.expectEqual(1798254000, parseTime(text));
    for ([_][]const u8{ "", "2026-12-26", "2026-13-26T03:00:00Z", "2026-12-26T03:00:00+8", "yesterday, some time" }) |text|
        try testing.expectEqual(null, parseTime(text));
    try testing.expectEqual(951782400, parseTime("2000-02-29T00:00:00Z"));
}

test "recording adds one entry and leaves the others byte for byte" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const once = try recorded(arena, test_document, test_visit);
    try testing.expect(std.mem.indexOf(u8, once, test_other) != null);
    var later = test_visit;
    later.now += 60;
    const twice = try recorded(arena, once, later);
    try testing.expect(std.mem.indexOf(u8, twice, test_other) != null);
    try testing.expect(std.mem.indexOf(u8, twice, "exec=\"&apos;rediwm-files %f&apos;\" modified=\"2026-12-26T03:01:00Z\" count=\"2\"") != null);
    const document = try parse(arena, twice);
    try testing.expectEqual(2, document.bookmarks.len);
    try testing.expectEqualStrings("file:///tmp/x&y", document.bookmarks[0].uri);
    try testing.expectEqual(parseTime("2026-12-02T00:00:00Z").?, document.bookmarks[0].opened);
    try testing.expectEqual(later.now, document.bookmarks[1].opened);
    // Removing it again restores the file exactly.
    try testing.expectEqualStrings(test_document, try without(arena, twice, document, &.{ false, true }));
}

test "another application's entry keeps what it holds" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var visit = test_visit;
    visit.uri = "file:///tmp/x&y";
    const text = try recorded(arena, test_document, visit);
    for ([_][]const u8{ "Kept &lt;title&gt;", "<thing/>", "Graphics", "name=\"gimp\" exec=\"&apos;gimp %u&apos;\" modified=\"2026-12-01T00:00:00Z\" count=\"4\"", "name=\"RediWM Files\"", "type=\"text/plain\"", "added=\"2026-12-01T00:00:00Z\" modified=\"2026-12-26T03:00:00Z\" visited=\"2026-12-26T03:00:00Z\"" }) |part|
        try testing.expect(std.mem.indexOf(u8, text, part) != null);
    try testing.expectEqual(1, (try parse(arena, text)).bookmarks.len);
}

test "sparse entries and roots gain only what is missing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const href = "<bookmark href='file:///tmp/a%20b.txt'";
    for ([_][]const u8{
        "",                                                                                                         "<xbel version='1.0'/>",
        "<xbel>" ++ href ++ "/></xbel>",                                                                            "<xbel>" ++ href ++ "></bookmark></xbel>",
        "<xbel>" ++ href ++ "><info></info></bookmark></xbel>",                                                     "<xbel>" ++ href ++ "><info/></bookmark></xbel>",
        "<xbel>" ++ href ++ "><info><metadata owner='http://freedesktop.org'></metadata></info></bookmark></xbel>",
    }) |text| {
        const result = try recorded(arena, text, test_visit);
        const document = try parse(arena, result);
        try testing.expectEqual(1, document.bookmarks.len);
        try testing.expectEqual(test_visit.now, document.bookmarks[0].opened);
        try testing.expectEqual(1, document.bookmarks[0].applications.items.len);
        try testing.expect(document.bookmarks[0].mime_tag != null);
        try testing.expectEqual(1, std.mem.count(u8, result, "xmlns:mime"));
    }
}

test "damaged files are refused, wherever they break off" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (1..test_document.len - "\n".len) |len| {
        if (std.mem.trim(u8, test_document[0..len], " \n").len == 0) continue;
        try testing.expectError(error.InvalidHistory, recorded(arena, test_document[0..len], test_visit));
    }
    for ([_][]const u8{ "text", "<html></html>", "<xbel><a></b></xbel>", "<xbel></xbel><xbel></xbel>", "<xbel><bookmark/></xbel>", "<xbel><bookmark href='&bad;'/></xbel>", "<xbel a='1'b='2'></xbel>", "<!DOCTYPE xbel [<!ENTITY a 'b'>]><xbel></xbel>" }) |text|
        try testing.expectError(error.InvalidHistory, recorded(arena, text, test_visit));
}
