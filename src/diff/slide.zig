//! Moving each change to where it reads best, as Git does
//! (`xdl_change_compact` in libxdiff, with its indent heuristic).
//!
//! A run of changed lines can often move: down one place when its first line
//! equals the line after it, up when its last equals the line before. That
//! keeps the unchanged lines the same sequence, so the difference stays valid
//! and just as small. For each run this slides it as far up and down as it
//! goes (merging with runs it meets), then:
//! * lines it up with a change on the other side if some position allows,
//!   so a replaced block reads as one hunk;
//! * otherwise, for lines, picks the position whose two boundaries look most
//!   like natural breaks (blank lines, indentation) by Git's scoring;
//! * otherwise leaves it at the bottom.
//! Run on the old text against the new, then the new against the old.

const std = @import("std");
const Line = @import("lines.zig").Line;

/// `changed` has one sentinel `false` at each end: `changed[0]` stands for
/// index -1 and `changed[ids.len + 1]` for `ids.len`.
pub const Side = struct {
    ids: []const u32,
    changed: []bool,
    /// The side's lines and text, for the indent heuristic; null for tokens.
    lines: ?[]const Line = null,
    text: []const u8 = "",

    fn n(self: Side) usize {
        return self.ids.len;
    }
    fn isChanged(self: Side, i: isize) bool {
        return self.changed[@intCast(i + 1)];
    }
    fn set(self: Side, i: usize, value: bool) void {
        self.changed[i + 1] = value;
    }
};

const Group = struct { start: usize, end: usize };

fn first(side: Side) Group {
    var end: usize = 0;
    while (side.isChanged(@intCast(end))) end += 1;
    return .{ .start = 0, .end = end };
}

fn next(side: Side, group: *Group) bool {
    if (group.end == side.n()) return false;
    group.start = group.end + 1;
    group.end = group.start;
    while (side.isChanged(@intCast(group.end))) group.end += 1;
    return true;
}

fn previous(side: Side, group: *Group) bool {
    if (group.start == 0) return false;
    group.end = group.start - 1;
    group.start = group.end;
    while (side.isChanged(@as(isize, @intCast(group.start)) - 1)) group.start -= 1;
    return true;
}

fn slideDown(side: Side, group: *Group) bool {
    if (group.end >= side.n() or side.ids[group.start] != side.ids[group.end]) return false;
    side.set(group.start, false);
    side.set(group.end, true);
    group.start += 1;
    group.end += 1;
    while (side.isChanged(@intCast(group.end))) group.end += 1;
    return true;
}

fn slideUp(side: Side, group: *Group) bool {
    if (group.start == 0 or side.ids[group.start - 1] != side.ids[group.end - 1]) return false;
    group.start -= 1;
    group.end -= 1;
    side.set(group.start, true);
    side.set(group.end, false);
    while (side.isChanged(@as(isize, @intCast(group.start)) - 1)) group.start -= 1;
    return true;
}

/// Compacts the runs of `side`, keeping `other`'s groups in step.
pub fn compact(side: Side, other: Side) void {
    var group = first(side);
    var other_group = first(other);
    while (true) {
        if (group.end != group.start) place(side, other, &group, &other_group);
        if (!next(side, &group)) break;
        const moved = next(other, &other_group);
        std.debug.assert(moved);
    }
}

fn place(side: Side, other: Side, group: *Group, other_group: *Group) void {
    var size: usize = undefined;
    var earliest_end: usize = undefined;
    var end_matching_other: ?usize = null;
    // Slide up then down as far as each goes; a run that merged with a
    // neighbour may move again.
    while (true) {
        size = group.end - group.start;
        end_matching_other = null;
        while (slideUp(side, group)) {
            const moved = previous(other, other_group);
            std.debug.assert(moved);
        }
        earliest_end = group.end;
        if (other_group.end > other_group.start) end_matching_other = group.end;
        while (slideDown(side, group)) {
            const moved = next(other, other_group);
            std.debug.assert(moved);
            if (other_group.end > other_group.start) end_matching_other = group.end;
        }
        if (size == group.end - group.start) break;
    }

    if (group.end == earliest_end) return;
    if (end_matching_other != null) {
        while (other_group.end == other_group.start) {
            const up = slideUp(side, group);
            std.debug.assert(up);
            const moved = previous(other, other_group);
            std.debug.assert(moved);
        }
        return;
    }
    const lines = side.lines orelse return;

    // Score every end position the run can take (the last hundred at most)
    // and keep the best, the lowest among equals.
    var shift = earliest_end;
    if (group.end > size + 1 and group.end - size - 1 > shift) shift = group.end - size - 1;
    if (group.end > max_sliding and group.end - max_sliding > shift) shift = group.end - max_sliding;
    var best_shift: ?usize = null;
    var best: Score = .{};
    while (shift <= group.end) : (shift += 1) {
        var score: Score = .{};
        score.add(measure(side, lines, shift));
        score.add(measure(side, lines, shift - size));
        if (best_shift == null or score.cmp(best) <= 0) {
            best = score;
            best_shift = shift;
        }
    }
    while (group.end > best_shift.?) {
        const up = slideUp(side, group);
        std.debug.assert(up);
        const moved = previous(other, other_group);
        std.debug.assert(moved);
    }
}

// Git's weights (xdiffi.c), tuned on a corpus of real changes.
const start_of_file_penalty = 1;
const end_of_file_penalty = 21;
const total_blank_weight = -30;
const post_blank_weight = 6;
const relative_indent_penalty = -4;
const relative_indent_with_blank_penalty = 10;
const relative_outdent_penalty = 24;
const relative_outdent_with_blank_penalty = 17;
const relative_dedent_penalty = 23;
const relative_dedent_with_blank_penalty = 17;
const indent_weight = 60;
const max_sliding = 100;
const max_indent = 200;
const max_blanks = 20;

/// Columns of leading space (tabs to the next multiple of 8), or null for a
/// blank line.
fn indentOf(line: Line, text: []const u8) ?i32 {
    var indent: i32 = 0;
    for (line.bytes(text)) |byte| {
        switch (byte) {
            ' ' => indent += 1,
            '\t' => indent += 8 - @mod(indent, 8),
            '\n', '\r', 0x0b, 0x0c => {},
            else => return indent,
        }
        if (indent >= max_indent) return max_indent;
    }
    return null;
}

const Measurement = struct {
    end_of_file: bool,
    indent: ?i32,
    pre_blank: i32,
    pre_indent: ?i32,
    post_blank: i32,
    post_indent: ?i32,
};

/// What surrounds a boundary just before line `split`.
fn measure(side: Side, lines: []const Line, split: usize) Measurement {
    var measurement: Measurement = .{
        .end_of_file = split >= side.n(),
        .indent = if (split >= side.n()) null else indentOf(lines[split], side.text),
        .pre_blank = 0,
        .pre_indent = null,
        .post_blank = 0,
        .post_indent = null,
    };
    var i = split;
    while (i > 0) {
        i -= 1;
        measurement.pre_indent = indentOf(lines[i], side.text);
        if (measurement.pre_indent != null) break;
        measurement.pre_blank += 1;
        if (measurement.pre_blank == max_blanks) {
            measurement.pre_indent = 0;
            break;
        }
    }
    i = split + 1;
    while (i < side.n()) : (i += 1) {
        measurement.post_indent = indentOf(lines[i], side.text);
        if (measurement.post_indent != null) break;
        measurement.post_blank += 1;
        if (measurement.post_blank == max_blanks) {
            measurement.post_indent = 0;
            break;
        }
    }
    return measurement;
}

const Score = struct {
    effective_indent: i32 = 0,
    penalty: i32 = 0,

    fn add(self: *Score, measurement: Measurement) void {
        if (measurement.pre_indent == null and measurement.pre_blank == 0) self.penalty += start_of_file_penalty;
        if (measurement.end_of_file) self.penalty += end_of_file_penalty;
        const post_blank: i32 = if (measurement.indent == null) 1 + measurement.post_blank else 0;
        const total_blank = measurement.pre_blank + post_blank;
        self.penalty += total_blank_weight * total_blank;
        self.penalty += post_blank_weight * post_blank;
        const indent = measurement.indent orelse measurement.post_indent;
        const any_blanks = total_blank != 0;
        self.effective_indent += indent orelse -1;
        const here = indent orelse return;
        const pre = measurement.pre_indent orelse return;
        if (here > pre) {
            self.penalty += if (any_blanks) relative_indent_with_blank_penalty else relative_indent_penalty;
        } else if (here < pre) {
            if (measurement.post_indent != null and measurement.post_indent.? > here) {
                self.penalty += if (any_blanks) relative_outdent_with_blank_penalty else relative_outdent_penalty;
            } else {
                self.penalty += if (any_blanks) relative_dedent_with_blank_penalty else relative_dedent_penalty;
            }
        }
    }

    fn cmp(self: Score, other: Score) i32 {
        const indents: i32 = @as(i32, @intFromBool(self.effective_indent > other.effective_indent)) - @intFromBool(self.effective_indent < other.effective_indent);
        return indent_weight * indents + (self.penalty - other.penalty);
    }
};
