//! Line differences: split both texts into lines, intern them, run the Myers
//! core, move each change to its most readable place and report hunks.

const std = @import("std");
const myers = @import("myers.zig");
const slide = @import("slide.zig");

pub const Options = struct {
    /// See `myers.Options.max_cost`. `std.math.maxInt(usize)` always finds a
    /// minimal difference (slow on large, very different texts).
    max_cost: ?usize = null,
    cancel: ?*const std.atomic.Value(bool) = null,
    /// Place changes where they read best, as Git does (`slide.zig`). Off
    /// leaves them where the algorithm put them, which is just as minimal.
    slide: bool = true,
};

/// A line: its bytes in the text, line break included. Only the last line
/// can lack one; it then differs from the same line with a break, as in Git
/// ("\ No newline at end of file").
pub const Line = struct {
    start: usize,
    len: usize,

    pub fn bytes(self: Line, text: []const u8) []const u8 {
        return text[self.start..][0..self.len];
    }
    /// The line without its break (`\n` or `\r\n`).
    pub fn content(self: Line, text: []const u8) []const u8 {
        var line_bytes = self.bytes(text);
        if (std.mem.endsWith(u8, line_bytes, "\n")) line_bytes = line_bytes[0 .. line_bytes.len - 1];
        if (std.mem.endsWith(u8, line_bytes, "\r")) line_bytes = line_bytes[0 .. line_bytes.len - 1];
        return line_bytes;
    }
    pub fn hasBreak(self: Line, text: []const u8) bool {
        return self.len > 0 and text[self.start + self.len - 1] == '\n';
    }
};

/// Lines `a .. a + a_len` of the old text became lines `b .. b + b_len` of
/// the new one. One side is empty for a pure insertion or deletion; the
/// empty side's index is where the other side's lines go or went.
pub const Hunk = struct {
    a: usize,
    a_len: usize,
    b: usize,
    b_len: usize,

    pub fn kind(self: Hunk) Kind {
        if (self.a_len == 0) return .added;
        if (self.b_len == 0) return .deleted;
        return .changed;
    }
};

pub const Kind = enum { added, deleted, changed };

pub const Diff = struct {
    a_lines: []Line,
    b_lines: []Line,
    /// Ordered, disjoint, separated by at least one unchanged line.
    hunks: []Hunk,
    /// The difference is a minimal one (the cost limit was never reached).
    minimal: bool,

    pub fn deinit(self: *Diff, gpa: std.mem.Allocator) void {
        gpa.free(self.a_lines);
        gpa.free(self.b_lines);
        gpa.free(self.hunks);
        self.* = undefined;
    }

    pub fn identical(self: Diff) bool {
        return self.hunks.len == 0;
    }

    /// Lines added and removed, as `git diff --stat` counts them.
    pub fn stat(self: Diff) struct { added: usize, removed: usize } {
        var added: usize = 0;
        var removed: usize = 0;
        for (self.hunks) |h| {
            added += h.b_len;
            removed += h.a_len;
        }
        return .{ .added = added, .removed = removed };
    }
};

pub fn split(gpa: std.mem.Allocator, text: []const u8) ![]Line {
    var count: usize = std.mem.count(u8, text, "\n");
    if (text.len > 0 and text[text.len - 1] != '\n') count += 1;
    const lines = try gpa.alloc(Line, count);
    var start: usize = 0;
    var i: usize = 0;
    while (start < text.len) : (i += 1) {
        const end = if (std.mem.indexOfScalarPos(u8, text, start, '\n')) |newline_at| newline_at + 1 else text.len;
        lines[i] = .{ .start = start, .len = end - start };
        start = end;
    }
    std.debug.assert(i == count);
    return lines;
}

/// The difference between `a` and `b`, line by line.
pub fn diff(gpa: std.mem.Allocator, old_text: []const u8, new_text: []const u8, options: Options) !Diff {
    const a_lines = try split(gpa, old_text);
    errdefer gpa.free(a_lines);
    const b_lines = try split(gpa, new_text);
    errdefer gpa.free(b_lines);

    // Equal lines get equal ids, so the core compares integers.
    const ids_a = try gpa.alloc(u32, a_lines.len);
    defer gpa.free(ids_a);
    const ids_b = try gpa.alloc(u32, b_lines.len);
    defer gpa.free(ids_b);
    {
        var interned: std.StringHashMapUnmanaged(u32) = .empty;
        defer interned.deinit(gpa);
        try interned.ensureTotalCapacity(gpa, @intCast(@min(a_lines.len + b_lines.len, std.math.maxInt(u32))));
        for (a_lines, ids_a) |line, *id| id.* = intern(&interned, line.bytes(old_text));
        for (b_lines, ids_b) |line, *id| id.* = intern(&interned, line.bytes(new_text));
    }

    const result = try compareIds(gpa, ids_a, ids_b, .{ .max_cost = options.max_cost, .cancel = options.cancel, .slide = options.slide }, a_lines, old_text, b_lines, new_text);
    return .{ .a_lines = a_lines, .b_lines = b_lines, .hunks = result.hunks, .minimal = result.minimal };
}

fn intern(map: *std.StringHashMapUnmanaged(u32), bytes: []const u8) u32 {
    const entry = map.getOrPutAssumeCapacity(bytes);
    if (!entry.found_existing) entry.value_ptr.* = @intCast(map.count() - 1);
    return entry.value_ptr.*;
}

pub const IdOptions = struct {
    max_cost: ?usize = null,
    cancel: ?*const std.atomic.Value(bool) = null,
    slide: bool = true,
};

/// The hunks between two id sequences. Pass the texts' lines for line ids,
/// so changes are placed by Git's indent heuristic, or empty slices (words).
pub fn compareIds(
    gpa: std.mem.Allocator,
    ids_a: []const u32,
    ids_b: []const u32,
    options: IdOptions,
    a_lines: []const Line,
    old_text: []const u8,
    b_lines: []const Line,
    new_text: []const u8,
) !struct { hunks: []Hunk, minimal: bool } {
    // One sentinel at each end for `slide`.
    const marks_a = try gpa.alloc(bool, ids_a.len + 2);
    defer gpa.free(marks_a);
    const marks_b = try gpa.alloc(bool, ids_b.len + 2);
    defer gpa.free(marks_b);
    @memset(marks_a, false);
    @memset(marks_b, false);
    const changed_a = marks_a[1 .. ids_a.len + 1];
    const changed_b = marks_b[1 .. ids_b.len + 1];
    const minimal = try compareMatchable(gpa, ids_a, ids_b, changed_a, changed_b, .{ .max_cost = options.max_cost, .cancel = options.cancel });
    if (options.slide) {
        const side_a: slide.Side = .{ .ids = ids_a, .changed = marks_a, .lines = if (a_lines.len == ids_a.len and ids_a.len > 0) a_lines else null, .text = old_text };
        const side_b: slide.Side = .{ .ids = ids_b, .changed = marks_b, .lines = if (b_lines.len == ids_b.len and ids_b.len > 0) b_lines else null, .text = new_text };
        slide.compact(side_a, side_b);
        slide.compact(side_b, side_a);
    }
    return .{ .hunks = try collect(gpa, ids_a, ids_b, changed_a, changed_b), .minimal = minimal };
}

/// Runs the core on the elements that occur on both sides. The others can
/// never be part of a common subsequence, so they are changed whatever the
/// core would find; leaving them out keeps the result and makes texts that
/// share little (a rewritten file) as cheap as Git finds them.
fn compareMatchable(
    gpa: std.mem.Allocator,
    ids_a: []const u32,
    ids_b: []const u32,
    changed_a: []bool,
    changed_b: []bool,
    options: myers.Options,
) !bool {
    var id_count: usize = 0;
    for (ids_a) |id| id_count = @max(id_count, @as(usize, id) + 1);
    for (ids_b) |id| id_count = @max(id_count, @as(usize, id) + 1);
    var in_a = try std.DynamicBitSetUnmanaged.initEmpty(gpa, id_count);
    defer in_a.deinit(gpa);
    var in_b = try std.DynamicBitSetUnmanaged.initEmpty(gpa, id_count);
    defer in_b.deinit(gpa);
    for (ids_a) |id| in_a.set(id);
    for (ids_b) |id| in_b.set(id);

    const kept_a = try keep(gpa, ids_a, in_b, changed_a);
    defer gpa.free(kept_a.ids);
    defer gpa.free(kept_a.index);
    const kept_b = try keep(gpa, ids_b, in_a, changed_b);
    defer gpa.free(kept_b.ids);
    defer gpa.free(kept_b.index);

    const marks_a = try gpa.alloc(bool, kept_a.ids.len);
    defer gpa.free(marks_a);
    const marks_b = try gpa.alloc(bool, kept_b.ids.len);
    defer gpa.free(marks_b);
    @memset(marks_a, false);
    @memset(marks_b, false);
    const minimal = try myers.compare(gpa, kept_a.ids, kept_b.ids, marks_a, marks_b, options);
    for (marks_a, kept_a.index) |mark, i| changed_a[i] = mark;
    for (marks_b, kept_b.index) |mark, i| changed_b[i] = mark;
    return minimal;
}

/// The elements of `ids` found in `other`, with their original indexes;
/// the rest are marked changed.
fn keep(gpa: std.mem.Allocator, ids: []const u32, other: std.DynamicBitSetUnmanaged, changed: []bool) !struct { ids: []u32, index: []usize } {
    var count: usize = 0;
    for (ids) |id| count += @intFromBool(other.isSet(id));
    const kept = try gpa.alloc(u32, count);
    errdefer gpa.free(kept);
    const index = try gpa.alloc(usize, count);
    var k: usize = 0;
    for (ids, 0..) |id, i| {
        if (other.isSet(id)) {
            kept[k] = id;
            index[k] = i;
            k += 1;
        } else changed[i] = true;
    }
    return .{ .ids = kept, .index = index };
}

/// Pairs the runs of changed elements on each side into hunks. Unchanged
/// elements are equal pairwise, in order, so walking both sides together
/// lines them up.
fn collect(gpa: std.mem.Allocator, ids_a: []const u32, ids_b: []const u32, changed_a: []const bool, changed_b: []const bool) ![]Hunk {
    var hunks: std.ArrayList(Hunk) = .empty;
    errdefer hunks.deinit(gpa);
    var i: usize = 0;
    var j: usize = 0;
    while (i < ids_a.len or j < ids_b.len) {
        const a_changed = i < ids_a.len and changed_a[i];
        const b_changed = j < ids_b.len and changed_b[j];
        if (!a_changed and !b_changed) {
            std.debug.assert(i < ids_a.len and j < ids_b.len and ids_a[i] == ids_b[j]);
            i += 1;
            j += 1;
            continue;
        }
        var h: Hunk = .{ .a = i, .a_len = 0, .b = j, .b_len = 0 };
        while (i < ids_a.len and changed_a[i]) : (i += 1) h.a_len += 1;
        while (j < ids_b.len and changed_b[j]) : (j += 1) h.b_len += 1;
        try hunks.append(gpa, h);
    }
    return hunks.toOwnedSlice(gpa);
}
