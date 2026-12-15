//! Shared UTF-8 editor for paths, queries and filenames, and multi-line
//! fields (`multiline`, laid out by `ui.text_area`).
const std = @import("std");
const c = @import("c_gfx");
const text_selection = @import("ui").text_selection;

pub const Editor = struct {
    text: std.ArrayList(u8) = .empty,
    cursor: usize = 0,
    anchor: usize = 0,
    select_all: bool = false,
    scroll: f64 = 0,
    text_revision: usize = 0,
    clicks: text_selection.ClickRun = .{},

    /// Line breaks may be typed and pasted (a commit message). Moving by
    /// line needs the layout, so the dialog handles Up/Down/Home/End.
    multiline: bool = false,
    /// Longest text accepted, in bytes.
    limit: usize = 16382,

    pub fn interruptClicks(self: *Editor) void {
        self.clicks.reset();
    }

    pub fn clickCount(self: *Editor, now: i64, x: f64, y: f64, shift: bool) u8 {
        return self.clicks.press(now, x, y, shift, text_selection.multi_click_ms, text_selection.multi_click_slop);
    }

    pub fn dragMotion(self: *Editor, x: f64, y: f64) void {
        _ = self.clicks.dragMotion(x, y, text_selection.multi_click_slop);
    }

    pub fn deinit(self: *Editor, a: std.mem.Allocator) void {
        self.text.deinit(a);
    }
    pub fn selection(self: *const Editor) [2]usize {
        if (self.select_all) return .{ 0, self.text.items.len };
        return .{ @min(self.cursor, @min(self.anchor, self.text.items.len)), @max(self.cursor, @min(self.anchor, self.text.items.len)) };
    }
    pub fn normalize(self: *Editor) void {
        self.cursor = @min(self.cursor, self.text.items.len);
        self.anchor = @min(self.anchor, self.text.items.len);
        if (self.select_all) {
            self.cursor = self.text.items.len;
            self.anchor = 0;
            self.select_all = false;
        }
    }
    /// Length of `name` without its extension (`.tar.gz` counts as one), so
    /// typing over the selection renames the file and keeps its type. A
    /// dotfile or a name without an extension is all stem.
    pub fn stemLength(name: []const u8) usize {
        return @import("ui").text_selection.stemLength(name);
    }
    pub fn applySelection(self: *Editor, decision: text_selection.Decision) void {
        switch (decision) {
            .caret => |caret| self.move(caret.offset, caret.extend),
            .select_range => |range| {
                self.move(range.start, false);
                self.move(range.end, true);
            },
        }
    }
    pub fn selectFilenameAt(self: *Editor, character: usize, whole_name: bool) void {
        const range = @import("ui").text_selection.rangeAt(self.text.items, character, whole_name);
        self.select_all = false;
        self.anchor = range[0];
        self.cursor = range[1];
    }
    /// Selects the stem of the text.
    pub fn selectStem(self: *Editor) void {
        self.select_all = false;
        self.anchor = 0;
        self.cursor = stemLength(self.text.items);
    }
    pub fn set(self: *Editor, a: std.mem.Allocator, value: []const u8) !void {
        self.interruptClicks();
        try self.text.ensureTotalCapacity(a, value.len);
        if (!std.mem.eql(u8, self.text.items, value)) self.text_revision +%= 1;
        self.text.clearRetainingCapacity();
        self.text.appendSliceAssumeCapacity(value);
        self.cursor = value.len;
        self.anchor = self.cursor;
        self.select_all = false;
        self.scroll = 0;
    }
    pub fn prev(text: []const u8, position: usize) usize {
        var at = position -| 1;
        while (at > 0 and text[at] & 0xc0 == 0x80) at -= 1;
        return at;
    }
    pub fn next(text: []const u8, position: usize) usize {
        var at = @min(text.len, position + 1);
        while (at < text.len and text[at] & 0xc0 == 0x80) at += 1;
        return at;
    }
    fn separator(char: u8) bool {
        return char == '/' or char == ' ' or char == '\t' or char == '-' or char == '_';
    }
    fn word(self: *const Editor, right: bool) usize {
        const text = self.text.items;
        var cursor = self.cursor;
        if (right) {
            while (cursor < text.len and !separator(text[cursor])) cursor = next(text, cursor);
            while (cursor < text.len and separator(text[cursor])) cursor = next(text, cursor);
        } else {
            while (cursor > 0 and separator(text[prev(text, cursor)])) cursor = prev(text, cursor);
            while (cursor > 0 and !separator(text[prev(text, cursor)])) cursor = prev(text, cursor);
        }
        return cursor;
    }
    pub fn move(self: *Editor, position: usize, extend: bool) void {
        self.normalize();
        self.cursor = @min(position, self.text.items.len);
        if (!extend) self.anchor = self.cursor;
    }
    pub fn insert(self: *Editor, a: std.mem.Allocator, bytes: []const u8) !void {
        self.interruptClicks();
        const refused: []const u8 = if (self.multiline) "\x00\r" else "\x00\r\n";
        if (!std.unicode.utf8ValidateSlice(bytes) or std.mem.indexOfAny(u8, bytes, refused) != null) return error.InvalidText;
        self.normalize();
        const sel = self.selection();
        const size = self.text.items.len - (sel[1] - sel[0]) + bytes.len;
        if (size > self.limit) return error.TextTooLong;
        try self.text.ensureTotalCapacity(a, size);
        if (!std.mem.eql(u8, self.text.items[sel[0]..sel[1]], bytes)) self.text_revision +%= 1;
        std.mem.copyForwards(u8, self.text.items[sel[0]..], self.text.items[sel[1]..]);
        self.text.shrinkRetainingCapacity(self.text.items.len - (sel[1] - sel[0]));
        try self.text.insertSlice(a, sel[0], bytes);
        self.cursor = sel[0] + bytes.len;
        self.anchor = self.cursor;
    }
    pub fn paste(self: *Editor, a: std.mem.Allocator, bytes: []const u8) !void {
        // A multi-line field takes Windows and old Mac line breaks as '\n'.
        var normalized: std.ArrayList(u8) = .empty;
        defer normalized.deinit(a);
        const text = if (self.multiline and std.mem.indexOfScalar(u8, bytes, '\r') != null) lines: {
            try normalized.ensureTotalCapacity(a, bytes.len);
            var i: usize = 0;
            while (i < bytes.len) : (i += 1) {
                if (bytes[i] == '\r') {
                    normalized.appendAssumeCapacity('\n');
                    if (i + 1 < bytes.len and bytes[i + 1] == '\n') i += 1;
                } else normalized.appendAssumeCapacity(bytes[i]);
            }
            break :lines normalized.items;
        } else bytes;
        try self.insert(a, text);
    }

    pub fn key(self: *Editor, a: std.mem.Allocator, sym: u32, utf8: []const u8, ctrl: bool, shift: bool, alt: bool) void {
        self.interruptClicks();
        self.normalize();
        if (ctrl and (sym == c.XKB_KEY_a or sym == c.XKB_KEY_A)) {
            self.anchor = 0;
            self.cursor = self.text.items.len;
            return;
        }
        const sel = self.selection();
        if (sym == c.XKB_KEY_Left or sym == c.XKB_KEY_Right or sym == c.XKB_KEY_Home or sym == c.XKB_KEY_End) {
            const right = sym == c.XKB_KEY_Right;
            const target = if (sym == c.XKB_KEY_Home) 0 else if (sym == c.XKB_KEY_End) self.text.items.len else if (!shift and sel[0] != sel[1] and !ctrl) (if (right) sel[1] else sel[0]) else if (ctrl) self.word(right) else if (right) next(self.text.items, self.cursor) else prev(self.text.items, self.cursor);
            self.move(target, shift);
        } else if (sym == c.XKB_KEY_BackSpace or sym == c.XKB_KEY_Delete) {
            if (sel[0] == sel[1]) self.anchor = if (ctrl) self.word(sym == c.XKB_KEY_Delete) else if (sym == c.XKB_KEY_Delete) next(self.text.items, self.cursor) else prev(self.text.items, self.cursor);
            self.insert(a, "") catch {};
        } else if (!ctrl and !alt and utf8.len > 0 and utf8[0] >= 32) {
            self.insert(a, utf8) catch {};
        }
    }
};

test "UTF-8 selection, words, deletion and shortcut isolation" {
    const a = std.testing.allocator;
    var e: Editor = .{};
    defer e.deinit(a);
    try e.set(a, "/tmp/été.txt");
    e.key(a, c.XKB_KEY_Left, "", true, true, false);
    try std.testing.expectEqualStrings("été.txt", e.text.items[e.selection()[0]..e.selection()[1]]);
    try e.insert(a, "雪");
    try std.testing.expectEqualStrings("/tmp/雪", e.text.items);
    e.key(a, c.XKB_KEY_BackSpace, "", false, false, false);
    try std.testing.expectEqualStrings("/tmp/", e.text.items);
    e.key(a, c.XKB_KEY_a, "a", true, false, false);
    try e.insert(a, "αβ");
    e.key(a, c.XKB_KEY_Home, "", false, false, false);
    e.key(a, c.XKB_KEY_Right, "", false, true, false);
    try std.testing.expectEqualStrings("α", e.text.items[e.selection()[0]..e.selection()[1]]);
    e.key(a, c.XKB_KEY_c, "c", true, false, false);
    try std.testing.expectEqualStrings("αβ", e.text.items);
}

test "multi-line editors take line breaks, single-line ones refuse them" {
    const a = std.testing.allocator;
    var single: Editor = .{};
    defer single.deinit(a);
    try std.testing.expectError(error.InvalidText, single.insert(a, "a\nb"));
    var multi: Editor = .{ .multiline = true, .limit = 8 };
    defer multi.deinit(a);
    try multi.insert(a, "a\nb");
    try std.testing.expectEqualStrings("a\nb", multi.text.items);
    try std.testing.expectError(error.InvalidText, multi.insert(a, "\r\n"));
    try std.testing.expectError(error.TextTooLong, multi.insert(a, "123456"));
}

test "stem selection keeps the extension" {
    try std.testing.expectEqual(@as(usize, 5), Editor.stemLength("photo.png"));
    try std.testing.expectEqual(@as(usize, 7), Editor.stemLength("archive.tar.gz"));
    try std.testing.expectEqual(@as(usize, 7), Editor.stemLength("archive.TAR"));
    try std.testing.expectEqual(@as(usize, 7), Editor.stemLength(".bashrc"));
    try std.testing.expectEqual(@as(usize, 4), Editor.stemLength("name"));
    try std.testing.expectEqual(@as(usize, 0), Editor.stemLength(""));
    try std.testing.expectEqual(@as(usize, 4), Editor.stemLength(".tar"));
}

test "shared selection decisions preserve Files editor replacement and anchor" {
    const a = std.testing.allocator;
    var e: Editor = .{};
    defer e.deinit(a);
    try e.set(a, "été.tar.gz");
    e.applySelection(text_selection.decide(e.text.items, .filename, 2, 5, 0, false));
    try std.testing.expectEqualStrings("été", e.text.items[e.selection()[0]..e.selection()[1]]);
    try e.insert(a, "雪");
    try std.testing.expectEqualStrings("雪.tar.gz", e.text.items);
    e.applySelection(text_selection.decide(e.text.items, .filename, 2, 5, 5, false));
    try std.testing.expectEqualStrings("tar.gz", e.text.items[e.selection()[0]..e.selection()[1]]);
    e.applySelection(text_selection.decide(e.text.items, .filename, 1, 0, 0, true));
    try std.testing.expectEqualStrings("雪.", e.text.items[e.selection()[0]..e.selection()[1]]);
}

test "Files editor click history is local and interrupted by edits" {
    const a = std.testing.allocator;
    var first: Editor = .{};
    defer first.deinit(a);
    var second: Editor = .{};
    defer second.deinit(a);
    try first.set(a, "report.pdf");
    try std.testing.expectEqual(@as(u8, 1), first.clickCount(100, 10, 10, false));
    try std.testing.expectEqual(@as(u8, 1), second.clickCount(110, 10, 10, false));
    try std.testing.expectEqual(@as(u8, 2), first.clickCount(120, 10, 10, false));
    first.dragMotion(30, 10);
    try std.testing.expectEqual(@as(u8, 1), first.clickCount(130, 10, 10, false));
    first.key(a, c.XKB_KEY_End, "", false, false, false);
    try std.testing.expectEqual(@as(u8, 1), first.clickCount(140, 10, 10, false));
    try first.insert(a, "x");
    try std.testing.expectEqual(@as(u8, 1), first.clickCount(150, 10, 10, false));
    try first.set(a, "other.pdf");
    try std.testing.expectEqual(@as(u8, 1), first.clickCount(160, 10, 10, false));
}
