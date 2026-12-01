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

pub fn groups(gpa: std.mem.Allocator, d: Diff, context: usize) ![]Group {
    var out: std.ArrayList(Group) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < d.hunks.len) {
        const first = d.hunks[i];
        var last = first;
        var end = i + 1;
        while (end < d.hunks.len) : (end += 1) {
            const next = d.hunks[end];
            const gap = next.a - (last.a + last.a_len);
            if (gap > 2 * context) break;
            last = next;
        }
        const a_lo = first.a -| context;
        const b_lo = first.b - (first.a - a_lo);
        const a_hi = @min(d.a_lines.len, last.a + last.a_len + context);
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
    d: Diff,
    a: []const u8,
    b: []const u8,
    context: usize,
    names: ?struct { a: []const u8, b: []const u8 },
) !void {
    if (d.hunks.len == 0) return;
    if (names) |n| try writer.print("--- {s}\n+++ {s}\n", .{ n.a, n.b });
    const gs = try groups(gpa, d, context);
    defer gpa.free(gs);
    for (gs) |g| {
        try writer.writeAll("@@ -");
        try range(writer, g.a, g.a_len);
        try writer.writeAll(" +");
        try range(writer, g.b, g.b_len);
        try writer.writeAll(" @@\n");
        var ai = g.a;
        var bi = g.b;
        for (d.hunks[g.first..g.end]) |h| {
            while (ai < h.a) : ({
                ai += 1;
                bi += 1;
            }) try line(writer, ' ', d.a_lines[ai], a);
            for (d.a_lines[h.a..][0..h.a_len]) |l| try line(writer, '-', l, a);
            for (d.b_lines[h.b..][0..h.b_len]) |l| try line(writer, '+', l, b);
            ai = h.a + h.a_len;
            bi = h.b + h.b_len;
        }
        while (ai < g.a + g.a_len) : (ai += 1) try line(writer, ' ', d.a_lines[ai], a);
    }
}

/// `start,len` with 1-based starts; an empty range names the line before it.
fn range(writer: *std.Io.Writer, start: usize, len: usize) !void {
    if (len == 1) return writer.print("{d}", .{start + 1});
    try writer.print("{d},{d}", .{ if (len == 0) start else start + 1, len });
}

fn line(writer: *std.Io.Writer, mark: u8, l: lines_mod.Line, text: []const u8) !void {
    try writer.writeByte(mark);
    try writer.writeAll(l.bytes(text));
    if (!l.hasBreak(text)) try writer.writeAll("\n\\ No newline at end of file\n");
}
