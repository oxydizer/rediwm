//! Document state has no Wayland dependency. Undo records own both sides of an edit.
const std = @import("std");
const a = std.heap.c_allocator;
const pango = @import("pango.zig");
const lines = @import("lines.zig");
/// Largest document, in bytes. The text lives in one contiguous buffer.
pub const limit: usize = 4 * 1024 * 1024 * 1024;
/// A line-number waypoint is kept about this often, so locating a line scans
/// at most this much text and edits only have to adjust a short list.
const waypoint_span: usize = 1024 * 1024;
/// How far either side of the cursor character and word movement look.
const boundary_reach: usize = 2048;
const Waypoint = struct { offset: usize, line: usize };
const Edit = struct {
    at: usize,
    before: []u8,
    after: []u8,
    cursor: usize,
    anchor: usize,
    fn deinit(edit: Edit) void {
        a.free(edit.before);
        a.free(edit.after);
    }
};
/// Which part of the text an edit left alone: the first `lo` bytes and the
/// last `suffix` bytes are the same before and after, so a position in either
/// can be mapped between the old and the new text. Edits since the last
/// `takeChange` are merged into one span.
pub const Change = struct {
    lo: usize,
    suffix: usize,
    old_len: usize,
    new_len: usize,

    /// End of the changed part of the new text.
    pub fn hi(change: Change) usize {
        return change.new_len - change.suffix;
    }
    /// The offset in the old text of the byte now at `new`, which must be at
    /// or after `hi()`.
    pub fn oldAfter(change: Change, new: usize) usize {
        return new + change.old_len - change.new_len;
    }
};
pub const Document = struct {
    text: std.ArrayList(u8) = .empty,
    cursor: usize = 0,
    anchor: usize = 0,
    history: std.ArrayList(Edit) = .empty,
    position: usize = 0,
    saved: ?usize = 0,
    history_bytes: usize = 0,
    revision: usize = 0,
    bom: bool = false,
    crlf: bool = false,
    /// Byte offset of the first line on screen. Edits keep it in step, so
    /// changing text above the view does not move what is shown.
    top: usize = 0,
    /// While a save reads the text in place, edits are refused instead of copied.
    locked: bool = false,
    waypoints: std.ArrayList(Waypoint) = .empty,
    /// Bounds of the line most recently asked about, so repeated queries in
    /// one enormous line do not each scan back to its start.
    line_memo: struct { revision: usize = std.math.maxInt(usize), start: usize = 0, end: usize = 0 } = .{},
    /// What edits changed since `takeChange`; the view uses it to glide the
    /// lines an edit moved instead of snapping them.
    change: ?Change = null,

    pub fn deinit(document: *Document) void {
        document.text.deinit(a);
        document.waypoints.deinit(a);
        for (document.history.items) |edit| edit.deinit();
        document.history.deinit(a);
    }
    pub fn init(bytes: []const u8) !Document {
        if (bytes.len > limit) return error.FileTooLarge;
        const bom = std.mem.startsWith(u8, bytes, "\xef\xbb\xbf");
        const value = bytes[if (bom) @as(usize, 3) else 0..];
        var text: std.ArrayList(u8) = .empty;
        errdefer text.deinit(a);
        try text.appendSlice(a, value);
        return adopt(text, bom);
    }
    /// Takes the already-read `text` (without its BOM) as the document. On
    /// error the caller still owns the buffer.
    pub fn adopt(text: std.ArrayList(u8), bom: bool) !Document {
        if (text.items.len > limit) return error.FileTooLarge;
        try validate(text.items);
        return .{ .text = text, .bom = bom, .crlf = hasCrlf(text.items) };
    }
    pub fn validate(value: []const u8) !void {
        if (!std.unicode.utf8ValidateSlice(value)) return error.UnsupportedEncoding;
        if (hasControl(value)) return error.BinaryFile;
    }
    /// Rejects a binary or non-UTF-8 file from its first bytes, before the rest
    /// of a huge file is read. A multi-byte character cut by the end of
    /// `prefix` is not an error.
    pub fn sniff(prefix: []const u8) !void {
        var end = prefix.len;
        while (end > 0 and prefix.len - end < 4 and !std.unicode.utf8ValidateSlice(prefix[0..end])) end -= 1;
        try validate(prefix[0..end]);
    }
    /// Any control character other than tab and line breaks.
    fn hasControl(value: []const u8) bool {
        const V = @Vector(32, u8);
        var i: usize = 0;
        while (i + 32 <= value.len) : (i += 32) {
            const chunk: V = value[i..][0..32].*;
            const low = chunk < @as(V, @splat(32));
            const allowed = (chunk == @as(V, @splat('\t'))) | (chunk == @as(V, @splat('\n'))) | (chunk == @as(V, @splat('\r')));
            if (@reduce(.Or, low & ~allowed)) return true;
        }
        for (value[i..]) |byte| if (byte < 32 and byte != '\n' and byte != '\r' and byte != '\t') return true;
        return false;
    }
    fn hasCrlf(value: []const u8) bool {
        var at: usize = 0;
        while (std.mem.indexOfScalarPos(u8, value, at, '\r')) |found| : (at = found + 1) {
            if (found + 1 < value.len and value[found + 1] == '\n') return true;
        }
        return false;
    }
    pub fn modified(document: *const Document) bool {
        return document.saved == null or document.saved.? != document.position;
    }
    pub fn selection(document: *const Document) [2]usize {
        return .{ @min(document.cursor, document.anchor), @max(document.cursor, document.anchor) };
    }
    pub fn move(document: *Document, pos: usize, extend: bool) void {
        document.cursor = @min(pos, document.text.items.len);
        if (!extend) document.anchor = document.cursor;
    }
    fn replace(document: *Document, at: usize, len: usize, bytes: []const u8) !void {
        const size = document.text.items.len - len + bytes.len;
        if (size > limit) return error.FileTooLarge;
        try document.text.ensureTotalCapacity(a, size);
        document.retarget(at, len, bytes);
        document.noteChange(at, len, bytes.len);
        const old = document.text.items.len;
        if (size > old) document.text.items.len = size;
        @memmove(document.text.items[at + bytes.len .. size], document.text.items[at + len .. old]);
        if (size < old) document.text.items.len = size;
        @memcpy(document.text.items[at..][0..bytes.len], bytes);
        document.revision +%= 1;
    }
    fn noteChange(document: *Document, at: usize, len: usize, added: usize) void {
        const old = document.text.items.len;
        const tail = old - at - len;
        document.change = if (document.change) |change| .{
            .lo = @min(change.lo, at),
            .suffix = @min(change.suffix, tail),
            .old_len = change.old_len,
            .new_len = old - len + added,
        } else .{ .lo = at, .suffix = tail, .old_len = old, .new_len = old - len + added };
    }
    /// The merged span of every edit since the last call, then forgets it.
    pub fn takeChange(document: *Document) ?Change {
        defer document.change = null;
        return document.change;
    }
    /// Keeps the view anchor and line waypoints valid across replacing
    /// `len` bytes at `at` with `bytes`. Call before the text changes.
    fn retarget(document: *Document, at: usize, len: usize, bytes: []const u8) void {
        const removed = std.mem.count(u8, document.text.items[at..][0..len], "\n");
        const added = std.mem.count(u8, bytes, "\n");
        var kept: usize = 0;
        for (document.waypoints.items) |w| {
            var next = w;
            if (w.offset > at) {
                if (w.offset < at + len) continue;
                next = .{ .offset = w.offset - len + bytes.len, .line = w.line - removed + added };
            }
            document.waypoints.items[kept] = next;
            kept += 1;
        }
        document.waypoints.shrinkRetainingCapacity(kept);
        if (document.top > at) document.top = if (document.top >= at + len) document.top - len + bytes.len else at;
    }
    /// How many line breaks precede `pos`, i.e. its zero-based line number.
    pub fn linesBefore(document: *Document, pos: usize) usize {
        const text = document.text.items;
        const end = @min(pos, text.len);
        var index = std.sort.upperBound(Waypoint, document.waypoints.items, end, struct {
            fn order(key: usize, w: Waypoint) std.math.Order {
                return std.math.order(key, w.offset);
            }
        }.order);
        var offset: usize = 0;
        var line: usize = 0;
        if (index > 0) {
            offset = document.waypoints.items[index - 1].offset;
            line = document.waypoints.items[index - 1].line;
        }
        while (end - offset > waypoint_span) {
            offset += waypoint_span;
            line += std.mem.count(u8, text[offset - waypoint_span .. offset], "\n");
            // A far jump leaves a trail of waypoints, so the next one is cheap.
            document.waypoints.insert(a, index, .{ .offset = offset, .line = line }) catch continue;
            index += 1;
        }
        return line + std.mem.count(u8, text[offset..end], "\n");
    }
    pub fn insert(document: *Document, bytes: []const u8) !void {
        if (document.locked) return error.Busy;
        try validate(bytes);
        const sel = document.selection();
        if (std.mem.eql(u8, document.text.items[sel[0]..sel[1]], bytes)) {
            document.move(sel[0] + bytes.len, false);
            return;
        }
        const before = try a.dupe(u8, document.text.items[sel[0]..sel[1]]);
        errdefer a.free(before);
        const after = try a.dupe(u8, bytes);
        errdefer a.free(after);
        try document.history.ensureUnusedCapacity(a, 1);
        try document.replace(sel[0], sel[1] - sel[0], after);
        if (document.saved) |saved| if (saved > document.position) {
            document.saved = null;
        };
        for (document.history.items[document.position..]) |edit| {
            document.history_bytes -= edit.before.len + edit.after.len;
            edit.deinit();
        }
        document.history.shrinkRetainingCapacity(document.position);
        document.history.appendAssumeCapacity(.{ .at = sel[0], .before = before, .after = after, .cursor = document.cursor, .anchor = document.anchor });
        document.position += 1;
        document.history_bytes += before.len + after.len;
        document.move(sel[0] + bytes.len, false);
        while (document.history_bytes > 64 * 1024 * 1024 and document.history.items.len > 1) {
            const edit = document.history.orderedRemove(0);
            document.history_bytes -= edit.before.len + edit.after.len;
            edit.deinit();
            document.position -= 1;
            if (document.saved) |saved| {
                document.saved = if (saved == 0) null else saved - 1;
            }
        }
    }
    pub const replaceAll = @import("document_search.zig").replaceAll;
    pub fn undo(document: *Document, redo: bool) !void {
        if (document.locked) return error.Busy;
        if (redo) {
            if (document.position == document.history.items.len) return;
            const edit = document.history.items[document.position];
            try document.replace(edit.at, edit.before.len, edit.after);
            document.move(edit.at + edit.after.len, false);
            document.position += 1;
        } else {
            if (document.position == 0) return;
            const edit = document.history.items[document.position - 1];
            try document.replace(edit.at, edit.after.len, edit.before);
            document.cursor = edit.cursor;
            document.anchor = edit.anchor;
            document.position -= 1;
        }
    }
    /// The display segment containing `pos` (see lines.zig).
    pub fn segmentAt(document: *Document, pos: usize) lines.Segment {
        const text = document.text.items;
        const clamped = @min(pos, text.len);
        const memo = &document.line_memo;
        if (memo.revision != document.revision or clamped < memo.start or clamped > memo.end) {
            memo.* = .{ .revision = document.revision, .start = lines.lineStart(text, clamped), .end = std.mem.indexOfScalarPos(u8, text, clamped, '\n') orelse text.len };
        }
        return lines.atLine(text, clamped, memo.start, lines.fold);
    }
    pub fn lineStart(document: *const Document, pos: usize) usize {
        return lines.lineStart(document.text.items, pos);
    }
    pub fn lineEnd(document: *const Document, pos: usize) usize {
        const end = if (std.mem.indexOfScalarPos(u8, document.text.items, pos, '\n')) |newline| newline else document.text.items.len;
        return if (end > pos and document.text.items[end - 1] == '\r') end - 1 else end;
    }
    /// Pango word boundaries around a hit, bounded like keyboard movement.
    /// At EOF select the preceding word; at a word start select that word.
    pub fn wordRange(document: *const Document, at: usize) [2]usize {
        const text = document.text.items;
        if (text.len == 0) return .{ 0, 0 };
        var pos = @min(at, text.len - 1);
        while (pos > 0 and text[pos] & 0xc0 == 0x80) pos -= 1;
        var probe = document.*;
        probe.cursor = pos;
        const end = probe.boundary(true, true);
        // Starting just inside this range makes the reverse lookup include
        // a boundary exactly at the hit rather than the preceding separator.
        probe.cursor = pos + (std.unicode.utf8ByteSequenceLength(text[pos]) catch 1);
        return .{ probe.boundary(false, true), end };
    }
    pub fn boundary(document: *const Document, right: bool, word: bool) usize {
        const pos = document.cursor;
        const text = document.text.items;
        if (right and pos == text.len or !right and pos == 0) return pos;
        // Only the text near the cursor is analysed, so moving along a single
        // enormous line costs the same as along a short one.
        const from = if (!right and pos > 0) pos - 1 else pos;
        const floor = from -| boundary_reach;
        var start = if (std.mem.lastIndexOfScalar(u8, text[floor..from], '\n')) |newline| floor + newline + 1 else floor;
        while (start < pos and text[start] & 0xc0 == 0x80) start += 1;
        var end = if (std.mem.indexOfScalarPos(u8, text[0..@min(text.len, pos +| boundary_reach)], pos, '\n')) |newline| newline + 1 else @min(text.len, pos +| boundary_reach);
        while (end > pos and end < text.len and text[end] & 0xc0 == 0x80) end -= 1;
        const slice = text[start..end];
        const count = std.unicode.utf8CountCodepoints(slice) catch return pos;
        const attrs = a.alloc(u32, count + 1) catch return pos;
        defer a.free(attrs);
        pango.pango_get_log_attrs(slice.ptr, @intCast(slice.len), -1, null, attrs.ptr, @intCast(attrs.len));
        var byte = start;
        var previous = start;
        const mask: u32 = if (word) 1 << 12 else 1 << 4;
        for (attrs, 0..) |attr, i| {
            if (attr & mask != 0) {
                if (right and byte > pos) return byte;
                if (!right and byte >= pos) return previous;
                previous = byte;
            }
            if (i < count) byte += std.unicode.utf8ByteSequenceLength(text[byte]) catch 1;
        }
        return if (right) end else previous;
    }
};

test "selection, undo saved point, branching and CRLF remain lossless" {
    var d = try Document.init("\xef\xbb\xbfhello\r\nworld\n");
    defer d.deinit();
    try std.testing.expect(d.bom and d.crlf and !d.modified());
    d.move(5, false);
    try d.insert("!");
    try std.testing.expect(d.modified());
    try d.undo(false);
    try std.testing.expect(!d.modified());
    try d.undo(true);
    d.saved = d.position;
    try d.undo(false);
    try d.insert("?");
    try std.testing.expect(d.modified());
    try std.testing.expectEqualStrings("hello?\r\nworld\n", d.text.items);
    d.move(0, false);
    d.move(d.text.items.len, true);
    try d.insert("雪");
    try d.undo(false);
    try std.testing.expectEqualStrings("hello?\r\nworld\n", d.text.items);
}
test "cursor treats combining characters, emoji and CRLF as clusters" {
    var d = try Document.init("e\xcc\x81👩‍💻\r\nx");
    defer d.deinit();
    try std.testing.expectEqual(@as(usize, 3), d.boundary(true, false));
    d.move(3, false);
    const end = d.boundary(true, false);
    try std.testing.expectEqual(@as(usize, 14), end);
    d.move(end, false);
    try std.testing.expectEqual(@as(usize, 16), d.boundary(true, false));
    d.move(16, false);
    try std.testing.expectEqual(end, d.boundary(false, false));
    try std.testing.expectError(error.BinaryFile, Document.init("abc\x00"));
    try std.testing.expectError(error.UnsupportedEncoding, Document.init("\xff"));
}

fn naiveLines(text: []const u8, pos: usize) usize {
    return std.mem.count(u8, text[0..pos], "\n");
}

test "line numbers and the view anchor survive edits across waypoints" {
    const gpa = std.testing.allocator;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(gpa);
    var i: usize = 0;
    while (source.items.len < 3 * waypoint_span + 1000) : (i += 1) try source.print(gpa, "line {d} of the document\n", .{i});
    var d = try Document.init(source.items);
    defer d.deinit();
    const len = d.text.items.len;
    // A far query leaves waypoints behind, and they agree with a plain count.
    try std.testing.expectEqual(naiveLines(d.text.items, len), d.linesBefore(len));
    try std.testing.expect(d.waypoints.items.len >= 2);
    for ([_]usize{ 0, 17, waypoint_span - 1, waypoint_span, waypoint_span + 5, 2 * waypoint_span + 99, len }) |pos| {
        try std.testing.expectEqual(naiveLines(d.text.items, pos), d.linesBefore(pos));
    }
    d.top = 2 * waypoint_span;
    // Inserting lines before the view moves the anchor by the inserted bytes.
    d.move(100, false);
    try d.insert("a\nb\nc\n");
    try std.testing.expectEqual(2 * waypoint_span + 6, d.top);
    // Replacing text that spans the anchor pulls it back to the edit.
    d.move(d.top - 50, false);
    d.move(d.top + 50, true);
    try d.insert("x");
    try std.testing.expectEqual(2 * waypoint_span + 6 - 50, d.top);
    // After every edit the waypoints still describe the new text.
    d.move(waypoint_span + 3, false);
    d.move(waypoint_span + 3000, true);
    try d.insert("replaced\nwith\nthree lines\n");
    try d.undo(false);
    try d.undo(false);
    try d.undo(false);
    const total = d.text.items.len;
    for ([_]usize{ 0, 100, waypoint_span, waypoint_span + 3000, 2 * waypoint_span, 3 * waypoint_span, total }) |pos| {
        try std.testing.expectEqual(naiveLines(d.text.items, pos), d.linesBefore(pos));
    }
    try std.testing.expectEqualStrings(source.items, d.text.items);
}

test "edits since the last look merge into one span of what they left alone" {
    var d = try Document.init("0123456789");
    defer d.deinit();
    try std.testing.expectEqual(@as(?Change, null), d.takeChange());
    d.move(4, false);
    try d.insert("ab");
    const one = d.takeChange().?;
    try std.testing.expectEqual(Change{ .lo = 4, .suffix = 6, .old_len = 10, .new_len = 12 }, one);
    // The "4" that followed the edit was at 4 and is now at 6.
    try std.testing.expectEqual(@as(usize, 6), one.hi());
    try std.testing.expectEqual(@as(usize, 4), one.oldAfter(6));
    try std.testing.expectEqual(@as(?Change, null), d.takeChange());
    // Two edits, the second before and shorter: one span covering both.
    try d.insert("c");
    d.move(1, false);
    d.anchor = 2;
    try d.insert("");
    try d.insert("xyz");
    const two = d.takeChange().?;
    try std.testing.expectEqual(@as(usize, 1), two.lo);
    try std.testing.expectEqual(@as(usize, 6), two.suffix);
    try std.testing.expectEqual(@as(usize, 12), two.old_len);
    try std.testing.expectEqual(d.text.items.len, two.new_len);
    // Undo is an edit too.
    try d.undo(false);
    try std.testing.expect(d.takeChange() != null);
}

test "a binary or non-UTF-8 file is refused from its first bytes" {
    try Document.sniff("plain text, even cut mid-character: \xc3");
    try Document.sniff("日本語".*[0..4]);
    try std.testing.expectError(error.BinaryFile, Document.sniff("ok\x00binary"));
    try std.testing.expectError(error.UnsupportedEncoding, Document.sniff("bad \xff byte"));
}

test "documents refuse edits while a save reads them in place" {
    var d = try Document.init("abc");
    defer d.deinit();
    d.locked = true;
    try std.testing.expectError(error.Busy, d.insert("x"));
    try std.testing.expectError(error.Busy, d.undo(false));
    d.locked = false;
    try d.insert("x");
    try std.testing.expectEqualStrings("xabc", d.text.items);
}

test "moving by character or word inside an enormous line looks only nearby" {
    const gpa = std.testing.allocator;
    const line = try gpa.alloc(u8, 4 * 1024 * 1024);
    defer gpa.free(line);
    for (line, 0..) |*b, n| b.* = if (n % 8 == 7) ' ' else 'a';
    var d = try Document.init(line);
    defer d.deinit();
    d.move(2 * 1024 * 1024 + 3, false);
    try std.testing.expectEqual(d.cursor + 1, d.boundary(true, false));
    try std.testing.expectEqual(d.cursor - 1, d.boundary(false, false));
    // The next word boundary is found without scanning the line.
    const word = d.boundary(true, true);
    try std.testing.expect(word > d.cursor and word - d.cursor < 16);
}

test "double-click word ranges include Unicode and exclude neighbouring words" {
    var d = try Document.init("hello café, snow 雪!\r\n");
    defer d.deinit();
    for ([_]usize{ 0, 2, 4 }) |pos| try std.testing.expectEqualStrings("hello", d.text.items[d.wordRange(pos)[0]..d.wordRange(pos)[1]]);
    for ([_]usize{ 6, 8, 10 }) |pos| try std.testing.expectEqualStrings("café", d.text.items[d.wordRange(pos)[0]..d.wordRange(pos)[1]]);
    const snow = d.wordRange(18);
    try std.testing.expectEqualStrings("雪", d.text.items[snow[0]..snow[1]]);
    const punctuation = d.wordRange(11);
    try std.testing.expectEqualStrings(",", d.text.items[punctuation[0]..punctuation[1]]);
    var empty: Document = .{};
    try std.testing.expectEqual([2]usize{ 0, 0 }, empty.wordRange(0));
    var eof = try Document.init("last");
    defer eof.deinit();
    try std.testing.expectEqual([2]usize{ 0, 4 }, eof.wordRange(4));
}
