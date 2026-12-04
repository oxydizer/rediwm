//! Changes inside a pair of changed lines, word by word, for highlighting.

const std = @import("std");
const lines_mod = @import("lines.zig");

/// A byte range of one side.
pub const Span = struct { start: usize, len: usize };

pub const Words = struct {
    /// Changed bytes of the old and new text, ordered and disjoint.
    a: []Span,
    b: []Span,

    pub fn deinit(self: *Words, gpa: std.mem.Allocator) void {
        gpa.free(self.a);
        gpa.free(self.b);
        self.* = undefined;
    }
};

pub const Options = struct {
    /// Above this many tokens on either side the whole text is one change:
    /// highlighting is for lines, not documents.
    max_tokens: usize = 20_000,
    cancel: ?*const std.atomic.Value(bool) = null,
};

/// The bytes that differ between `a` and `b`, compared as tokens: runs of
/// letters, digits and `_` (any non-ASCII UTF-8 sequence counts as a letter),
/// runs of spaces and tabs, and single other characters. A change that only
/// leaves whitespace unchanged between two changes is joined to them.
pub fn diff(gpa: std.mem.Allocator, old_text: []const u8, new_text: []const u8, options: Options) !Words {
    const tokens_a = try tokenize(gpa, old_text);
    defer gpa.free(tokens_a);
    const tokens_b = try tokenize(gpa, new_text);
    defer gpa.free(tokens_b);

    var a_spans: std.ArrayList(Span) = .empty;
    errdefer a_spans.deinit(gpa);
    var b_spans: std.ArrayList(Span) = .empty;
    errdefer b_spans.deinit(gpa);

    if (tokens_a.len > options.max_tokens or tokens_b.len > options.max_tokens) {
        if (old_text.len > 0) try a_spans.append(gpa, .{ .start = 0, .len = old_text.len });
        if (new_text.len > 0) try b_spans.append(gpa, .{ .start = 0, .len = new_text.len });
        return .{ .a = try a_spans.toOwnedSlice(gpa), .b = try b_spans.toOwnedSlice(gpa) };
    }

    const ids_a = try gpa.alloc(u32, tokens_a.len);
    defer gpa.free(ids_a);
    const ids_b = try gpa.alloc(u32, tokens_b.len);
    defer gpa.free(ids_b);
    {
        var interned: std.StringHashMapUnmanaged(u32) = .empty;
        defer interned.deinit(gpa);
        try interned.ensureTotalCapacity(gpa, @intCast(tokens_a.len + tokens_b.len));
        for (tokens_a, ids_a) |token, *id| id.* = intern(&interned, old_text[token.start..][0..token.len]);
        for (tokens_b, ids_b) |token, *id| id.* = intern(&interned, new_text[token.start..][0..token.len]);
    }
    // Lines are short: always the minimal answer.
    const result = try lines_mod.compareIds(gpa, ids_a, ids_b, .{ .max_cost = std.math.maxInt(usize), .cancel = options.cancel }, &.{}, "", &.{}, "");
    defer gpa.free(result.hunks);

    for (result.hunks) |h| {
        if (h.a_len > 0) try appendJoined(gpa, &a_spans, tokens_a[h.a..][0..h.a_len], old_text);
        if (h.b_len > 0) try appendJoined(gpa, &b_spans, tokens_b[h.b..][0..h.b_len], new_text);
    }
    return .{ .a = try a_spans.toOwnedSlice(gpa), .b = try b_spans.toOwnedSlice(gpa) };
}

fn intern(map: *std.StringHashMapUnmanaged(u32), bytes: []const u8) u32 {
    const entry = map.getOrPutAssumeCapacity(bytes);
    if (!entry.found_existing) entry.value_ptr.* = @intCast(map.count() - 1);
    return entry.value_ptr.*;
}

/// Adds the bytes of `run` (consecutive tokens), joined to the previous span
/// when only whitespace lies between them.
fn appendJoined(gpa: std.mem.Allocator, spans: *std.ArrayList(Span), run: []const Span, text: []const u8) !void {
    const start = run[0].start;
    const last = run[run.len - 1];
    const end = last.start + last.len;
    if (spans.items.len > 0) {
        const prev = &spans.items[spans.items.len - 1];
        const gap = text[prev.start + prev.len .. start];
        if (onlySpace(gap)) {
            prev.len = end - prev.start;
            return;
        }
    }
    try spans.append(gpa, .{ .start = start, .len = end - start });
}

fn onlySpace(bytes: []const u8) bool {
    for (bytes) |byte| {
        if (byte != ' ' and byte != '\t') return false;
    }
    return true;
}

const Class = enum { word, space, other };

fn classOf(byte: u8) Class {
    if (byte >= 0x80 or std.ascii.isAlphanumeric(byte) or byte == '_') return .word;
    if (byte == ' ' or byte == '\t') return .space;
    return .other;
}

pub fn tokenize(gpa: std.mem.Allocator, text: []const u8) ![]Span {
    var tokens: std.ArrayList(Span) = .empty;
    errdefer tokens.deinit(gpa);
    var i: usize = 0;
    while (i < text.len) {
        const class = classOf(text[i]);
        var end = i + 1;
        if (class != .other) {
            while (end < text.len and classOf(text[end]) == class) end += 1;
        }
        try tokens.append(gpa, .{ .start = i, .len = end - i });
        i = end;
    }
    return tokens.toOwnedSlice(gpa);
}
