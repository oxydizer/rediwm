//! Pure filename completion and token editing for the Files chooser.
const std = @import("std");
const fold = @import("ui").fold;
const collation = @import("collation.zig");
const Allocator = std.mem.Allocator;

pub const Span = struct { start: usize, end: usize };
pub const Mode = enum { single, multiple };
pub const Token = struct {
    span: Span,
    quoted: bool = false,
    incomplete: bool = false,
};
pub const Edit = struct { text: []u8, caret: usize };

pub fn splitPath(text: []const u8) struct { prefix: []const u8, basename: []const u8 } {
    const end = if (std.mem.lastIndexOfScalar(u8, text, '/')) |slash| slash + 1 else 0;
    return .{ .prefix = text[0..end], .basename = text[end..] };
}

fn editorText(text: []const u8) bool {
    return std.unicode.utf8ValidateSlice(text) and std.mem.indexOfAny(u8, text, "\x00\r\n") == null;
}

fn separator(byte: u8) bool {
    return std.ascii.isWhitespace(byte) and byte != '\r' and byte != '\n';
}

fn quoteEscape(byte: u8) bool {
    return byte == '"' or byte == '\\';
}

/// Start cursor at zero. Successful calls advance past one token (or trailing whitespace).
/// Only editing accepts an unfinished final quote or escape.
pub fn nextToken(text: []const u8, cursor: *usize, allow_incomplete: bool) !?Token {
    if (cursor.* > text.len) return error.InvalidCaret;
    var pos = cursor.*;
    while (pos < text.len and separator(text[pos])) : (pos += 1) {}
    if (pos == text.len) {
        cursor.* = pos;
        return null;
    }

    const start = pos;
    const quoted = text[pos] == '"';
    var incomplete = false;
    if (quoted) {
        pos += 1;
        while (pos < text.len and text[pos] != '"') : (pos += 1) {
            if (text[pos] != '\\') continue;
            pos += 1;
            if (pos == text.len) break;
            if (!quoteEscape(text[pos])) return error.InvalidEscape;
        }
        incomplete = pos == text.len;
        if (incomplete) {
            if (!allow_incomplete) return error.IncompleteToken;
        } else {
            if (pos == start + 1 and !allow_incomplete) return error.EmptyToken;
            pos += 1;
            if (pos != text.len and !separator(text[pos])) return error.InvalidQuote;
        }
    } else {
        while (pos < text.len and !separator(text[pos])) : (pos += 1) {
            if (text[pos] == '"') return error.InvalidQuote;
        }
    }

    if (!editorText(text[start..pos])) return error.InvalidText;
    cursor.* = pos;
    return .{ .span = .{ .start = start, .end = pos }, .quoted = quoted, .incomplete = incomplete };
}

/// Both endpoints belong to their token. A caret strictly inside a separator
/// run gets an empty insertion span. Single mode treats the whole field literally.
pub fn activeToken(text: []const u8, caret: usize, mode: Mode) !Token {
    if (!editorText(text)) return error.InvalidText;
    if (caret > text.len or (caret < text.len and text[caret] & 0xc0 == 0x80)) return error.InvalidCaret;
    if (mode == .single) return .{ .span = .{ .start = 0, .end = text.len } };

    var active: Token = .{ .span = .{ .start = caret, .end = caret } };
    var cursor: usize = 0;
    while (try nextToken(text, &cursor, true)) |token| {
        if (caret >= token.span.start and caret <= token.span.end) active = token;
    }
    return active;
}

/// Token must come from this text. An unfinished escape contributes no bytes.
pub fn decodeToken(allocator: Allocator, text: []const u8, token: Token) ![]u8 {
    const raw = text[token.span.start..token.span.end];
    if (!token.quoted) return allocator.dupe(u8, raw);
    const content = raw[1 .. raw.len - @intFromBool(!token.incomplete)];
    var decoded: std.ArrayList(u8) = .empty;
    errdefer decoded.deinit(allocator);
    var pos: usize = 0;
    while (pos < content.len) : (pos += 1) {
        if (content[pos] == '\\') {
            pos += 1;
            if (pos == content.len) break;
        }
        try decoded.append(allocator, content[pos]);
    }
    return decoded.toOwnedSlice(allocator);
}

pub fn formatToken(allocator: Allocator, path: []const u8, limit: usize) ![]u8 {
    if (path.len == 0 or !editorText(path)) return error.InvalidText;
    if (path.len > limit) return error.TextTooLong;
    var quoted = false;
    var escapes: usize = 0;
    for (path) |byte| {
        const escape = quoteEscape(byte);
        quoted = quoted or escape or separator(byte);
        escapes += @intFromBool(escape);
    }
    if (!quoted) return allocator.dupe(u8, path);
    if (escapes > limit - path.len or limit - path.len - escapes < 2) return error.TextTooLong;
    const result = try allocator.alloc(u8, path.len + escapes + 2);
    result[0] = '"';
    var pos: usize = 1;
    for (path) |byte| {
        if (quoteEscape(byte)) {
            result[pos] = '\\';
            pos += 1;
        }
        result[pos] = byte;
        pos += 1;
    }
    result[pos] = '"';
    return result;
}

/// Returns owned text. The caller can keep its previous state on any error.
pub fn replaceActive(allocator: Allocator, text: []const u8, caret: usize, mode: Mode, path: []const u8, limit: usize) !Edit {
    const span = (try activeToken(text, caret, mode)).span;
    if (path.len == 0 or !editorText(path)) return error.InvalidText;
    const retained = text.len - (span.end - span.start);
    if (retained > limit or path.len > limit - retained) return error.TextTooLong;
    if (mode == .single) return .{ .text = try allocator.dupe(u8, path), .caret = path.len };

    const encoded = try formatToken(allocator, path, limit - retained);
    defer allocator.free(encoded);
    const result = try allocator.alloc(u8, retained + encoded.len);
    const end = span.start + encoded.len;
    @memcpy(result[0..span.start], text[0..span.start]);
    @memcpy(result[span.start..end], encoded);
    @memcpy(result[end..], text[span.end..]);
    return .{ .text = result, .caret = end };
}

pub fn ghostSuffix(text: []const u8, completed: []const u8, caret: usize, anchor: usize, limit: usize) ?[]const u8 {
    if (caret != text.len or anchor != caret or completed.len <= text.len or completed.len > limit) return null;
    if (!editorText(text) or !editorText(completed) or !std.mem.startsWith(u8, completed, text)) return null;
    return completed[text.len..];
}

pub const Candidate = struct {
    name: []const u8,
    key: []const u8,
    path: []const u8 = "",
    is_dir: bool = false,
};

pub const Kind = enum { exact, equivalent, prefix, boundary, substring, fuzzy, empty };
pub const Score = struct { kind: Kind, span: Span, gaps: usize = 0 };

/// Match classes descend from literal equality to a folded subsequence.
pub fn match(name: []const u8, query: []const u8, options: fold.Options) ?Score {
    if (!editorText(name) or !editorText(query)) return null;
    if (query.len == 0) return .{ .kind = .empty, .span = .{ .start = 0, .end = 0 } };
    if (std.mem.eql(u8, name, query)) return .{ .kind = .exact, .span = .{ .start = 0, .end = name.len } };

    var query_units: fold.Iterator = .{ .text = query, .options = options };
    const first = query_units.next() orelse return null;
    var name_units: fold.Iterator = .{ .text = name, .options = options };
    var previous_start: ?usize = null;
    var substring: ?Score = null;
    while (name_units.next()) |unit| {
        const at_start = previous_start == null;
        const boundary = previous_start != unit.start and unit.start > 0 and
            (separator(name[unit.start - 1]) or std.mem.indexOfScalar(u8, "._-", name[unit.start - 1]) != null);
        previous_start = unit.start;
        if (first.value != unit.value) continue;

        var rest = name_units;
        var remaining = query_units;
        var end = unit.end;
        while (remaining.next()) |expected| {
            const actual = rest.next() orelse break;
            if (actual.value != expected.value) break;
            end = actual.end;
        } else {
            const span: Span = .{ .start = unit.start, .end = end };
            if (at_start) return .{ .kind = if (rest.next() == null) .equivalent else .prefix, .span = span };
            if (boundary) return .{ .kind = .boundary, .span = span };
            if (substring == null) substring = .{ .kind = .substring, .span = span };
        }
    }
    return substring orelse (fuzzyMatch(name, query, options, null) catch unreachable);
}

const HighlightBuffer = struct {
    spans: []Span,
    count: usize = 0,

    fn append(self: *HighlightBuffer, span: Span) error{NoSpaceLeft}!void {
        if (self.count > 0) {
            const last = &self.spans[self.count - 1];
            if (span.start <= last.end) {
                last.end = @max(last.end, span.end);
                return;
            }
        }
        if (self.count == self.spans.len) return error.NoSpaceLeft;
        self.spans[self.count] = span;
        self.count += 1;
    }
};

fn fuzzyMatch(name: []const u8, query: []const u8, options: fold.Options, output: ?*HighlightBuffer) error{NoSpaceLeft}!?Score {
    var query_units: fold.Iterator = .{ .text = query, .options = options };
    var name_units: fold.Iterator = .{ .text = name, .options = options };
    var expected = query_units.next() orelse return null;
    var start: ?usize = null;
    var gaps: usize = 0;
    while (name_units.next()) |unit| {
        if (unit.value != expected.value) {
            if (start != null) gaps += 1;
            continue;
        }
        if (start == null) start = unit.start;
        if (output) |spans| try spans.append(.{ .start = unit.start, .end = unit.end });
        expected = query_units.next() orelse return .{ .kind = .fuzzy, .span = .{ .start = start.?, .end = unit.end }, .gaps = gaps };
    }
    return null;
}

/// Pass the score returned for these same inputs. Only retained results need
/// to materialize highlight spans.
pub fn highlights(name: []const u8, query: []const u8, options: fold.Options, score: Score, buffer: []Span) error{NoSpaceLeft}![]const Span {
    var output: HighlightBuffer = .{ .spans = buffer };
    switch (score.kind) {
        .empty => {},
        .fuzzy => _ = try fuzzyMatch(name, query, options, &output),
        else => try output.append(score.span),
    }
    return buffer[0..output.count];
}

pub const Result = struct { candidate: Candidate, score: Score };

fn resultLessThan(left: Result, right: Result) bool {
    if (left.score.kind != right.score.kind) return @backingInt(left.score.kind) < @backingInt(right.score.kind);
    if (left.score.kind == .fuzzy) {
        if (left.score.gaps != right.score.gaps) return left.score.gaps < right.score.gaps;
        const left_width = left.score.span.end - left.score.span.start;
        const right_width = right.score.span.end - right.score.span.start;
        if (left_width != right_width) return left_width < right_width;
    }
    const first = left.candidate;
    const second = right.candidate;
    return switch (collation.order(first.key, second.key, first.name, second.name, first.path, second.path)) {
        .lt => true,
        .gt => false,
        .eq => first.is_dir and !second.is_dir,
    };
}

/// Keeps only the strongest candidates. Candidate strings remain caller-owned.
pub const Results = struct {
    pub const capacity = 14;
    items: [capacity]Result = undefined,
    len: usize = 0,

    pub fn slice(self: *const Results) []const Result {
        return self.items[0..self.len];
    }

    pub fn consider(self: *Results, candidate: Candidate, query: []const u8, options: fold.Options, limit: usize) void {
        const name = candidate.name;
        if (name.len == 0 or name.len > limit or (candidate.is_dir and name.len == limit)) return;
        if (std.mem.indexOfScalar(u8, name, '/') != null or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return;
        const score = match(name, query, options) orelse return;
        const entry: Result = .{ .candidate = candidate, .score = score };
        var index = self.len;
        while (index > 0 and resultLessThan(entry, self.items[index - 1])) : (index -= 1) {}
        if (index == capacity) return;
        const copied_until = @min(self.len, capacity - 1);
        std.mem.copyBackwards(Result, self.items[index + 1 .. copied_until + 1], self.items[index..copied_until]);
        self.items[index] = entry;
        self.len = @min(self.len + 1, capacity);
    }
};
