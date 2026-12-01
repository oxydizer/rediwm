//! Drawing a compare: the old text beside the document, lined up by padding
//! (`compare.zig` says where and how much), changes tinted, a header with
//! the other version's label, previous and next change, and closing the
//! compare. The right pane is the document itself, edited as ever; this
//! file only adds what is around and beside it.

const std = @import("std");
const i18n = @import("i18n");
const tr = i18n.tr;
const c = @import("../files/c.zig").api;
const ui = @import("ui").cairo;
const theme = @import("ui").theme;
const field = @import("ui").widgets.field;
const p = @import("pango.zig");
const view = @import("view.zig");
const lines = @import("lines.zig");
const diff = @import("../diff/mod.zig");
const compare_mod = @import("compare.zig");
const Compare = compare_mod.Compare;
const app_mod = @import("app.zig");
const App = app_mod.App;

/// What `Port.pad` needs, refreshed by `App.port` for the current tab.
pub const PadContext = struct {
    cmp: *Compare,
    layouts: *view.Layouts,
    text: []const u8,
};

/// The padding of one segment of the document: a gap above a line's first
/// segment or below its last, where a change's old side is taller.
pub fn padding(context: *anyopaque, seg: lines.Segment) view.Padding {
    const ctx: *PadContext = @ptrCast(@alignCast(context));
    const result = ctx.cmp.result orelse return .{};
    const line = lineIndex(result.b_lines, seg.line) orelse return .{};
    var out: view.Padding = .{};
    const first = seg.start == seg.line;
    const last = seg.terminated() or seg.next >= ctx.text.len;
    for (gapsAt(ctx, line)) |maybe| {
        const found = maybe orelse continue;
        if (found.above and first) out.above += found.right_px;
        if (!found.above and last) out.below += found.right_px;
    }
    return out;
}

/// The new line starting at byte `start`, by the diff's line table.
pub fn lineIndex(table: []const diff.Line, start: usize) ?usize {
    var lo: usize = 0;
    var hi: usize = table.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (table[mid].start < start) lo = mid + 1 else hi = mid;
    }
    return if (lo < table.len and table[lo].start == start) lo else null;
}

/// The gaps whose padding sits on new line `line` (at most a change ending
/// there and a deletion right after it).
fn gapsAt(ctx: *PadContext, line: usize) [2]?compare_mod.Gap {
    var out: [2]?compare_mod.Gap = .{ null, null };
    const result = ctx.cmp.result orelse return out;
    const hunks = result.hunks;
    if (ctx.cmp.hunkAt(line)) |h| {
        if (hunks[h].b + hunks[h].b_len - 1 == line) out[0] = gap(ctx, h);
    }
    // A deletion before `line`, or after it when `line` is the last.
    for ([_]usize{ line, line + 1 }) |b| {
        if (deletionAt(hunks, b)) |h| {
            const g = gap(ctx, h);
            if (g.line == line) out[1] = g;
        }
    }
    return out;
}

fn deletionAt(hunks: []const diff.Hunk, b: usize) ?usize {
    var lo: usize = 0;
    var hi: usize = hunks.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (hunks[mid].b < b) lo = mid + 1 else hi = mid;
    }
    while (lo < hunks.len and hunks[lo].b == b) : (lo += 1) {
        if (hunks[lo].b_len == 0) return lo;
    }
    return null;
}

fn gap(ctx: *PadContext, h: usize) compare_mod.Gap {
    const cmp = ctx.cmp;
    // Cached per hunk while the diff and the layouts stay the same.
    if (cmp.gaps_revision != cmp.revision or cmp.gaps_epoch != ctx.layouts.epoch) {
        cmp.gaps.clearRetainingCapacity();
        cmp.gaps_revision = cmp.revision;
        cmp.gaps_epoch = ctx.layouts.epoch;
    }
    if (cmp.gaps.get(h)) |cached| return cached;
    const g = measureGap(ctx, h);
    cmp.gaps.put(cmp.allocator, h, g) catch {};
    return g;
}

fn measureGap(ctx: *PadContext, h: usize) compare_mod.Gap {
    const result = ctx.cmp.result.?;
    const hunk = result.hunks[h];
    const old_px = linesHeight(ctx.layouts, ctx.cmp.old, result.a_lines[hunk.a..][0..hunk.a_len]);
    const new_px = linesHeight(ctx.layouts, ctx.text, result.b_lines[hunk.b..][0..hunk.b_len]);
    return compare_mod.gapFor(hunk, old_px, new_px, result.b_lines.len);
}

/// The laid-out height of whole lines of `text`, as the view stacks them.
pub fn linesHeight(layouts: *view.Layouts, text: []const u8, table: []const diff.Line) f64 {
    var total: f64 = 0;
    for (table) |line| {
        var seg = lines.at(text, line.start, lines.fold);
        while (true) {
            if (layouts.line(text, seg)) |l| total += l.height;
            if (seg.terminated() or seg.next >= text.len) break;
            seg = lines.after(text, seg, lines.fold) orelse break;
        }
    }
    return total;
}

// Painting ------------------------------------------------------------------

fn tint(kind: enum { removed, added, gap }) [4]f32 {
    var color = switch (kind) {
        .removed => theme.global.danger,
        .added => theme.global.app_git_added,
        .gap => theme.global.window_fg,
    };
    color[3] = if (kind == .gap) 0.04 else 0.16;
    return color;
}

fn fill(cr: *c.cairo_t, x: f64, y: f64, w: f64, h: f64, color: [4]f32) void {
    if (w <= 0 or h <= 0) return;
    ui.setSource(cr, color);
    c.cairo_rectangle(cr, x, y, w, h);
    c.cairo_fill(cr);
}

/// Draws one laid-out segment's text at `y` (its row's top) in a pane.
fn drawText(cr: *c.cairo_t, l: view.Line, x: f64, y: f64) void {
    ui.setSource(cr, theme.global.window_fg);
    const iter = p.pango_layout_get_iter(l.layout) orelse return;
    defer p.pango_layout_iter_free(iter);
    while (true) {
        var rect: p.Rectangle = undefined;
        p.pango_layout_iter_get_line_extents(iter, null, &rect);
        c.cairo_move_to(cr, x + @as(f64, @floatFromInt(rect.x)) / 1024, y + @as(f64, @floatFromInt(p.pango_layout_iter_get_baseline(iter))) / 1024);
        p.pango_cairo_show_layout_line(cr, p.pango_layout_iter_get_line_readonly(iter));
        if (p.pango_layout_iter_next_line(iter) == 0) break;
    }
}

/// Tints the document's changed lines and gaps, then draws the old pane.
/// Runs after the right pane's rows are known (`App.rows`) and before the
/// document's text is painted over its tints.
pub fn paintBehind(self: *App, cr: *c.cairo_t) void {
    const tab = self.current();
    const cmp = tab.compare orelse return;
    const result = cmp.result orelse return;
    const geometry = self.editorLayout();
    const top = geometry.viewport.y;
    const right = geometry.viewport;
    for (self.rows.items) |row| {
        const line = lineIndex(result.b_lines, row.line.seg.line) orelse continue;
        const y = top + row.y;
        if (row.line.above > 0) fill(cr, right.x, y, right.w, row.line.above, tint(.gap));
        if (row.line.below > 0) fill(cr, right.x, y + row.line.height - row.line.below, right.w, row.line.below, tint(.gap));
        if (cmp.hunkAt(line) != null) fill(cr, right.x, y + row.line.above, right.w, row.line.textHeight(), tint(.added));
    }
    paintOld(self, cr, cmp, result);
}

fn paintOld(self: *App, cr: *c.cairo_t, cmp: *Compare, result: diff.Diff) void {
    const tab = self.current();
    const geometry = self.editorLayout();
    const pane = geometry.old_view;
    const top = pane.y;
    const x = pane.x + 4 - tab.scroll_x;
    if (self.line_numbers and geometry.old_gutter.w > 0) fill(cr, geometry.old_gutter.x, geometry.old_gutter.y, geometry.old_gutter.w, geometry.old_gutter.h, theme.global.app_bar);
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_rectangle(cr, geometry.old_gutter.x, pane.y, pane.x + pane.w - geometry.old_gutter.x, pane.h);
    c.cairo_clip(cr);
    var drawn: ?usize = null;
    var ctx: PadContext = .{ .cmp = cmp, .layouts = &self.layouts, .text = tab.doc.text.items };
    for (self.rows.items) |row| {
        const seg = row.line.seg;
        const line = lineIndex(result.b_lines, seg.line) orelse continue;
        const y = top + row.y;
        // A deletion before this line: its old lines fill the gap above.
        if (row.line.above > 0 and seg.start == seg.line) if (deletionAt(result.hunks, line)) |h| {
            _ = paintHunk(self, cr, &ctx, result, h, x, y);
        };
        if (cmp.hunkAt(line)) |h| {
            if (drawn == h) continue;
            drawn = h;
            // The hunk's top: this row, less the new lines above it in the hunk.
            const above = linesHeight(&self.layouts, ctx.text, result.b_lines[result.hunks[h].b..line]);
            const start_y = y + row.line.above - above - partialAbove(&self.layouts, ctx.text, seg);
            _ = paintHunk(self, cr, &ctx, result, h, x, start_y);
            continue;
        }
        // Unchanged: the same text, so the same layout, beside its twin.
        drawText(cr, row.line, x, y + row.line.above);
        if (seg.start == seg.line) if (cmp.oldLineOf(line)) |old| paintNumber(self, cr, row.line, old + 1, y + row.line.above);
        // A deletion at the very end pads below the last line.
        if (row.line.below > 0 and line + 1 == result.b_lines.len) if (deletionAt(result.hunks, line + 1)) |h| {
            _ = paintHunk(self, cr, &ctx, result, h, x, y + row.line.above + row.line.textHeight());
        };
    }
}

/// How far into its line a segment starts, in height: a wrapped line's later
/// pieces sit below its first.
fn partialAbove(layouts: *view.Layouts, text: []const u8, seg: lines.Segment) f64 {
    var total: f64 = 0;
    var s = lines.at(text, seg.line, lines.fold);
    while (s.start < seg.start) {
        if (layouts.line(text, s)) |l| total += l.height;
        s = lines.after(text, s, lines.fold) orelse break;
    }
    return total;
}

/// The old side of hunk `h` from `y` down: its lines tinted, then blank
/// space down to the taller side's height. Returns the bottom.
fn paintHunk(self: *App, cr: *c.cairo_t, ctx: *PadContext, result: diff.Diff, h: usize, x: f64, y: f64) f64 {
    const hunk = result.hunks[h];
    const geometry = self.editorLayout();
    const pane = geometry.old_view;
    const g = gap(ctx, h);
    var at = y;
    for (result.a_lines[hunk.a..][0..hunk.a_len], hunk.a..) |line, index| {
        var seg = lines.at(ctx.cmp.old, line.start, lines.fold);
        var first = true;
        while (true) {
            const l = self.layouts.line(ctx.cmp.old, seg) orelse break;
            if (at + l.height >= pane.y and at <= pane.y + pane.h) {
                fill(cr, pane.x, at, pane.w, l.height, tint(.removed));
                drawText(cr, l, x, at);
                if (first) paintNumber(self, cr, l, index + 1, at);
            }
            at += l.height;
            first = false;
            if (seg.terminated() or seg.next >= ctx.cmp.old.len) break;
            seg = lines.after(ctx.cmp.old, seg, lines.fold) orelse break;
        }
    }
    fill(cr, pane.x, at, pane.w, g.left_px, tint(.gap));
    return at + g.left_px;
}

fn paintNumber(self: *App, cr: *c.cairo_t, l: view.Line, number: usize, y: f64) void {
    if (!self.line_numbers) return;
    const gutter = self.editorLayout().old_gutter;
    if (gutter.w <= 0) return;
    const iter = p.pango_layout_get_iter(l.layout) orelse return;
    defer p.pango_layout_iter_free(iter);
    const baseline = @as(f64, @floatFromInt(p.pango_layout_iter_get_baseline(iter))) / 1024;
    var buf: [32]u8 = undefined;
    const label = std.fmt.bufPrint(&buf, "{d}", .{number}) catch return;
    const width = @import("ui").text.measureWidthF(label, .mono, ui.textSize(), @floatFromInt(@max(self.scale, 1))) catch 0;
    var color = theme.global.window_fg;
    color[3] *= 0.65;
    ui.setSource(cr, color);
    ui.drawTextFont(cr, label, gutter.x + gutter.w - 8 - width, y + baseline, ui.textSize(), .mono);
}

// The header ------------------------------------------------------------------

pub const Control = enum { previous, next, close };

fn controls(self: *App) [3]field.Rect {
    const header = self.editorLayout().compare_header;
    const h: f64 = 30;
    const y = header.y + (header.h - h) / 2;
    const close_w: f64 = 120;
    const step_w: f64 = 96;
    const right = header.x + header.w - 18;
    return .{
        .{ .x = @floatCast(right - close_w - 2 * step_w - 16), .y = @floatCast(y), .w = step_w, .h = h },
        .{ .x = @floatCast(right - close_w - step_w - 8), .y = @floatCast(y), .w = step_w, .h = h },
        .{ .x = @floatCast(right - close_w), .y = @floatCast(y), .w = close_w, .h = h },
    };
}

pub fn paintHeader(self: *App, cr: *c.cairo_t) void {
    const cmp = self.current().compare orelse return;
    const geometry = self.editorLayout();
    const header = geometry.compare_header;
    ui.setSource(cr, theme.global.app_bar);
    c.cairo_rectangle(cr, header.x, header.y, header.w, header.h);
    c.cairo_fill(cr);
    const baseline = header.y + header.h / 2 + ui.textSize() * 0.35;
    // Each pane's name over it.
    ui.setSource(cr, theme.global.window_fg);
    const rects = controls(self);
    const left_room = @max(0, geometry.old_view.x + geometry.old_view.w - geometry.old_view.x);
    clipped(cr, cmp.label, geometry.old_view.x + 4, baseline, header, left_room);
    var buf: [64]u8 = undefined;
    const added = if (cmp.result) |r| r.stat().added else 0;
    const removed = if (cmp.result) |r| r.stat().removed else 0;
    const summary = i18n.fmt(&buf, tr("On disk  +{added} −{removed}"), .{ .added = added, .removed = removed }) catch tr("On disk");
    clipped(cr, summary, geometry.viewport.x + 4, baseline, header, @max(0, @as(f64, rects[0].x) - geometry.viewport.x - 12));
    const labels = [_][]const u8{ tr("Previous"), tr("Next"), tr("Close compare") };
    for (rects, labels) |r, label| self.paintButton(cr, r, label, false);
}

/// Text cut to `width`: the header's names are long only when the window
/// is narrow.
fn clipped(cr: *c.cairo_t, text: []const u8, x: f64, baseline: f64, header: anytype, width: f64) void {
    if (width <= 0) return;
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_rectangle(cr, x, header.y, width, header.h);
    c.cairo_clip(cr);
    ui.drawText(cr, text, x, baseline, ui.textSize(), true);
}

pub fn headerHit(self: *App, x: f64, y: f64) ?Control {
    if (self.current().compare == null) return null;
    for (controls(self), [_]Control{ .previous, .next, .close }) |r, control| {
        if (x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h) return control;
    }
    return null;
}

pub fn act(self: *App, control: Control) void {
    const tab = self.current();
    const cmp = tab.compare orelse return;
    switch (control) {
        .close => {
            cmp.deinit();
            tab.compare = null;
            self.changed();
        },
        .previous, .next => {
            const result = cmp.result orelse return;
            const here = lineIndex(result.b_lines, tab.doc.lineStart(tab.doc.cursor)) orelse result.b_lines.len;
            const target = step(result.hunks, here, control == .next) orelse return;
            const line = result.hunks[target].b;
            const pos = if (line < result.b_lines.len) result.b_lines[line].start else tab.doc.text.items.len;
            tab.doc.move(pos, false);
            self.port().jumpTo(pos);
            self.changed();
        },
    }
}

/// The change after (or before) new line `line`, wrapping around.
pub fn step(hunks: []const diff.Hunk, line: usize, forward: bool) ?usize {
    if (hunks.len == 0) return null;
    if (forward) {
        for (hunks, 0..) |h, i| if (h.b > line) return i;
        return 0;
    }
    var i = hunks.len;
    while (i > 0) {
        i -= 1;
        if (hunks[i].b + @max(hunks[i].b_len, 1) <= line) return i;
    }
    return hunks.len - 1;
}

test "previous and next change wrap around" {
    const hunks = [_]diff.Hunk{ .{ .a = 1, .a_len = 1, .b = 1, .b_len = 1 }, .{ .a = 5, .a_len = 0, .b = 5, .b_len = 2 }, .{ .a = 9, .a_len = 2, .b = 10, .b_len = 0 } };
    try std.testing.expectEqual(@as(?usize, 0), step(&hunks, 0, true));
    try std.testing.expectEqual(@as(?usize, 1), step(&hunks, 1, true));
    try std.testing.expectEqual(@as(?usize, 2), step(&hunks, 6, true));
    try std.testing.expectEqual(@as(?usize, 0), step(&hunks, 12, true));
    try std.testing.expectEqual(@as(?usize, 1), step(&hunks, 9, false));
    try std.testing.expectEqual(@as(?usize, 2), step(&hunks, 0, false));
    try std.testing.expectEqual(@as(?usize, null), step(&.{}, 3, true));
}

test "the line starting at a byte is found in the line table" {
    const table = [_]diff.Line{ .{ .start = 0, .len = 2 }, .{ .start = 2, .len = 5 }, .{ .start = 7, .len = 1 } };
    try std.testing.expectEqual(@as(?usize, 1), lineIndex(&table, 2));
    try std.testing.expectEqual(@as(?usize, null), lineIndex(&table, 3));
    try std.testing.expectEqual(@as(?usize, null), lineIndex(&table, 8));
}
