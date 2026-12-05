//! Hunks with context, and the unified format (`diff -u`, `git diff`).

const std = @import("std");
const lines_mod = @import("lines.zig");
const Diff = lines_mod.Diff;
const Hunk = lines_mod.Hunk;

/// Neighbouring hunks merged with `context` unchanged lines around them, as
/// a unified diff shows them: hunks closer than `2 * context` lines share
/// one group.
pub const Group = struct {
    /// Indexes into `Diff.hunks`.
    first: usize,
    end: usize,
    a: usize,
    a_len: usize,
    b: usize,
    b_len: usize,
};

pub fn groups(gpa: std.mem.Allocator, diff: Diff, context: usize) ![]Group {
    var out: std.ArrayList(Group) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < diff.hunks.len) {
        const first = diff.hunks[i];
        var last = first;
        var end = i + 1;
        while (end < diff.hunks.len) : (end += 1) {
            const next = diff.hunks[end];
            const gap = next.a - (last.a + last.a_len);
            if (gap > 2 * context) break;
            last = next;
        }
        const a_lo = first.a -| context;
        const b_lo = first.b - (first.a - a_lo);
        const a_hi = @min(diff.a_lines.len, last.a + last.a_len + context);
        const b_hi = last.b + last.b_len + (a_hi - (last.a + last.a_len));
        try out.append(gpa, .{ .first = i, .end = end, .a = a_lo, .a_len = a_hi - a_lo, .b = b_lo, .b_len = b_hi - b_lo });
        i = end;
    }
    return out.toOwnedSlice(gpa);
}

/// Writes `d` as a unified diff with `context` lines of context, under the
/// given names (`--- a/x`, `+++ b/x` lines are the caller's business when
/// the names are null).
pub fn write(
    gpa: std.mem.Allocator,
    writer: *std.Io.Writer,
    diff: Diff,
    old_text: []const u8,
    new_text: []const u8,
    context: usize,
    names: ?struct { a: []const u8, b: []const u8 },
) !void {
    if (diff.hunks.len == 0) return;
    if (names) |labels| try writer.print("--- {s}\n+++ {s}\n", .{ labels.a, labels.b });
    const found = try groups(gpa, diff, context);
    defer gpa.free(found);
    for (found) |group| {
        try writer.writeAll("@@ -");
        try range(writer, group.a, group.a_len);
        try writer.writeAll(" +");
        try range(writer, group.b, group.b_len);
        try writer.writeAll(" @@\n");
        var old_at = group.a;
        var new_at = group.b;
        for (diff.hunks[group.first..group.end]) |h| {
            while (old_at < h.a) : ({
                old_at += 1;
                new_at += 1;
            }) try line(writer, ' ', diff.a_lines[old_at], old_text);
            for (diff.a_lines[h.a..][0..h.a_len]) |a_line| try line(writer, '-', a_line, old_text);
            for (diff.b_lines[h.b..][0..h.b_len]) |b_line| try line(writer, '+', b_line, new_text);
            old_at = h.a + h.a_len;
            new_at = h.b + h.b_len;
        }
        while (old_at < group.a + group.a_len) : (old_at += 1) try line(writer, ' ', diff.a_lines[old_at], old_text);
    }
}

/// `start,len` with 1-based starts; an empty range names the line before it.
fn range(writer: *std.Io.Writer, start: usize, len: usize) !void {
    if (len == 1) return writer.print("{d}", .{start + 1});
    try writer.print("{d},{d}", .{ if (len == 0) start else start + 1, len });
}

fn line(writer: *std.Io.Writer, mark: u8, source: lines_mod.Line, text: []const u8) !void {
    try writer.writeByte(mark);
    try writer.writeAll(source.bytes(text));
    if (!source.hasBreak(text)) try writer.writeAll("\n\\ No newline at end of file\n");
}
