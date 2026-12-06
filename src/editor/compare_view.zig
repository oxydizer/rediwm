//! Drawing a compare: the old text beside the document, lined up by padding
//! (`compare.zig` says where and how much), changes tinted, a header with
//! the other version's label, previous and next change, and closing the
//! compare. The right pane is the document itself, edited as ever; this
//! file only adds what is around and beside it.

const std = @import("std");
const i18n = @import("i18n");
const tr = i18n.tr;
const c = @import("c_gfx");
const ui = @import("ui").cairo;
const theme = @import("ui").theme;
const field = @import("ui").widgets.field;
const pango = @import("pango.zig");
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
    var low: usize = 0;
    var high: usize = table.len;
    while (low < high) {
        const mid = (low + high) / 2;
        if (table[mid].start < start) low = mid + 1 else high = mid;
    }
    return if (low < table.len and table[low].start == start) low else null;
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
    for ([_]usize{ line, line + 1 }) |at| {
        if (deletionAt(hunks, at)) |h| {
            const measured = gap(ctx, h);
            if (measured.line == line) out[1] = measured;
        }
    }
    return out;
}

fn deletionAt(hunks: []const diff.Hunk, at: usize) ?usize {
    var low: usize = 0;
    var high: usize = hunks.len;
    while (low < high) {
        const mid = (low + high) / 2;
        if (hunks[mid].b < at) low = mid + 1 else high = mid;
    }
    while (low < hunks.len and hunks[low].b == at) : (low += 1) {
        if (hunks[low].b_len == 0) return low;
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
    const measured = measureGap(ctx, h);
    cmp.gaps.put(cmp.allocator, h, measured) catch {};
    return measured;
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
            if (layouts.line(text, seg)) |text_line| total += text_line.height;
            if (seg.terminated() or seg.next >= text.len) break;
            seg = lines.after(text, seg, lines.fold) orelse break;
        }
    }
    return total;
}

// Painting ------------------------------------------------------------------

const Tint = enum { removed, added, removed_words, added_words, gap };

fn tint(kind: Tint) [4]f32 {
    var color = switch (kind) {
        .removed, .removed_words => theme.global.danger,
        .added, .added_words => theme.global.app_git_added,
        .gap => theme.global.window_fg,
    };
    color[3] = switch (kind) {
        .gap => 0.04,
        .removed, .added => 0.16,
        .removed_words, .added_words => 0.38,
    };
    return color;
}

/// Fills the laid-out text between layout indices `lo` and `hi` of `l`,
/// drawn with its row's top at (`x`, `y`): one band per visual line, as the
/// selection is drawn.
fn fillRanges(cr: *c.cairo_t, text_line: view.Line, x: f64, y: f64, low: usize, high: usize, color: [4]f32) void {
    if (low >= high) return;
    const iter = pango.pango_layout_get_iter(text_line.layout) orelse return;
    defer pango.pango_layout_iter_free(iter);
    const text_len = text_line.textLen();
    var line_index: c_int = 0;
    while (true) : (line_index += 1) {
        var rect: pango.Rectangle = undefined;
        pango.pango_layout_iter_get_line_extents(iter, null, &rect);
        const line = pango.pango_layout_iter_get_line_readonly(iter);
        const first: usize = @intCast(pango.pango_layout_line_get_start_index(line));
        const next = pango.pango_layout_get_line_readonly(text_line.layout, line_index + 1);
        const end: usize = if (next) |following| @intCast(pango.pango_layout_line_get_start_index(following)) else text_len;
        if (low < end and high > first) {
            var ranges: ?[*]c_int = null;
            var count: c_int = 0;
            pango.pango_layout_line_get_x_ranges(line, @intCast(@max(low, first)), @intCast(@min(high, end)), &ranges, &count);
            if (ranges) |found_ranges| {
                defer pango.g_free(found_ranges);
                var index: usize = 0;
                while (index < @as(usize, @intCast(count))) : (index += 1) {
                    fill(cr, x + @as(f64, @floatFromInt(found_ranges[index * 2])) / 1024, y + @as(f64, @floatFromInt(rect.y)) / 1024, @as(f64, @floatFromInt(found_ranges[index * 2 + 1] - found_ranges[index * 2])) / 1024, @as(f64, @floatFromInt(rect.height)) / 1024, color);
                }
            }
        }
        if (pango.pango_layout_iter_next_line(iter) == 0) break;
    }
}

/// Tints the changed words of a segment: `spans` are relative to its line's
/// start, the segment begins `offset` bytes into that line.
fn fillWords(cr: *c.cairo_t, line: view.Line, x: f64, y: f64, offset: usize, spans: []const diff.words.Span, color: [4]f32) void {
    const len = line.textLen();
    for (spans) |span| {
        const low = span.start -| offset;
        const high = @min(span.start + span.len -| offset, len);
        if (span.start + span.len <= offset or span.start >= offset + len) continue;
        fillRanges(cr, line, x, y, low, high, color);
    }
}

/// An old segment the old pane drew: where, for clicks and the selection.
pub const OldRow = struct { seg: lines.Segment, line: view.Line, y: f64 };

fn record(self: *App, seg: lines.Segment, laid: view.Line, y: f64) void {
    var line = laid;
    line.seg = seg;
    self.old_rows.append(std.heap.c_allocator, .{ .seg = seg, .line = line, .y = y }) catch {};
}

/// The old pane's selection on a segment drawn at `y`, before its text.
fn fillSelection(cr: *c.cairo_t, cmp: *const Compare, seg: lines.Segment, line: view.Line, x: f64, y: f64) void {
    const sel = cmp.oldSelection() orelse return;
    if (sel[1] <= seg.start or sel[0] > seg.text_end) return;
    var accent = theme.shellPalette().accent;
    accent[3] = 0.35;
    fillRanges(cr, line, x, y, sel[0] -| seg.start, @min(sel[1], seg.text_end) - seg.start, accent);
}

fn fill(cr: *c.cairo_t, x: f64, y: f64, w: f64, h: f64, color: [4]f32) void {
    if (w <= 0 or h <= 0) return;
    ui.setSource(cr, color);
    c.cairo_rectangle(cr, x, y, w, h);
    c.cairo_fill(cr);
}

/// Draws one laid-out segment's text at `y` (its row's top) in a pane.
fn drawText(cr: *c.cairo_t, line: view.Line, x: f64, y: f64) void {
    ui.setSource(cr, theme.global.window_fg);
    const iter = pango.pango_layout_get_iter(line.layout) orelse return;
    defer pango.pango_layout_iter_free(iter);
    while (true) {
        var rect: pango.Rectangle = undefined;
        pango.pango_layout_iter_get_line_extents(iter, null, &rect);
        c.cairo_move_to(cr, x + @as(f64, @floatFromInt(rect.x)) / 1024, y + @as(f64, @floatFromInt(pango.pango_layout_iter_get_baseline(iter))) / 1024);
        pango.pango_cairo_show_layout_line(cr, pango.pango_layout_iter_get_line_readonly(iter));
        if (pango.pango_layout_iter_next_line(iter) == 0) break;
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
        if (cmp.hunkAt(line) != null) {
            fill(cr, right.x, y + row.line.above, right.w, row.line.textHeight(), tint(.added));
            if (cmp.words(tab.doc.text.items, line)) |w| {
                fillWords(cr, row.line, self.textOriginX() - tab.scroll_x, y + row.line.above, row.line.seg.start - row.line.seg.line, w.b, tint(.added_words));
            }
        }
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
    self.old_rows.clearRetainingCapacity();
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
        if (cmp.oldLineOf(line)) |old| {
            const old_start = result.a_lines[old].start;
            const old_seg = lines.at(cmp.old, old_start + (seg.start - seg.line), lines.fold);
            fillSelection(cr, cmp, old_seg, row.line, x, y + row.line.above);
            record(self, old_seg, row.line, y + row.line.above);
            if (seg.start == seg.line) paintNumber(self, cr, row.line, old + 1, y + row.line.above);
        }
        drawText(cr, row.line, x, y + row.line.above);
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
    var segment = lines.at(text, seg.line, lines.fold);
    while (segment.start < seg.start) {
        if (layouts.line(text, segment)) |text_line| total += text_line.height;
        segment = lines.after(text, segment, lines.fold) orelse break;
    }
    return total;
}

/// The old side of hunk `h` from `y` down: its lines tinted, then blank
/// space down to the taller side's height. Returns the bottom.
fn paintHunk(self: *App, cr: *c.cairo_t, ctx: *PadContext, result: diff.Diff, h: usize, x: f64, y: f64) f64 {
    const hunk = result.hunks[h];
    const geometry = self.editorLayout();
    const pane = geometry.old_view;
    const measured = gap(ctx, h);
    var at = y;
    for (result.a_lines[hunk.a..][0..hunk.a_len], hunk.a..) |line, index| {
        var seg = lines.at(ctx.cmp.old, line.start, lines.fold);
        var first = true;
        // The new line paired with this one, for its changed words.
        const k = index - hunk.a;
        const words = if (k < hunk.b_len) ctx.cmp.words(ctx.text, hunk.b + k) else null;
        while (true) {
            const text_line = self.layouts.line(ctx.cmp.old, seg) orelse break;
            if (at + text_line.height >= pane.y and at <= pane.y + pane.h) {
                fill(cr, pane.x, at, pane.w, text_line.height, tint(.removed));
                if (words) |w| fillWords(cr, text_line, x, at, seg.start - seg.line, w.a, tint(.removed_words));
                fillSelection(cr, ctx.cmp, seg, text_line, x, at);
                record(self, seg, text_line, at);
                drawText(cr, text_line, x, at);
                if (first) paintNumber(self, cr, text_line, index + 1, at);
            }
            at += text_line.height;
            first = false;
            if (seg.terminated() or seg.next >= ctx.cmp.old.len) break;
            seg = lines.after(ctx.cmp.old, seg, lines.fold) orelse break;
        }
    }
    fill(cr, pane.x, at, pane.w, measured.left_px, tint(.gap));
    return at + measured.left_px;
}

fn paintNumber(self: *App, cr: *c.cairo_t, line: view.Line, number: usize, y: f64) void {
    if (!self.line_numbers) return;
    const gutter = self.editorLayout().old_gutter;
    if (gutter.w <= 0) return;
    const iter = pango.pango_layout_get_iter(line.layout) orelse return;
    defer pango.pango_layout_iter_free(iter);
    const baseline = @as(f64, @floatFromInt(pango.pango_layout_iter_get_baseline(iter))) / 1024;
    var buf: [32]u8 = undefined;
    const label = std.fmt.bufPrint(&buf, "{d}", .{number}) catch return;
    const width = @import("ui").text.measureWidthF(label, .mono, ui.textSize(), @floatFromInt(@max(self.scale, 1))) catch 0;
    var color = theme.global.window_fg;
    color[3] *= 0.65;
    ui.setSource(cr, color);
    ui.drawTextFont(cr, label, gutter.x + gutter.w - 8 - width, y + baseline, ui.textSize(), .mono);
}

// Selecting in the old pane -------------------------------------------------

/// The current tab's compare. A window can be without tabs for a moment
/// (its last one closing) while pointer and key events still arrive.
fn currentCompare(self: *App) ?*Compare {
    if (self.tabs.items.len == 0) return null;
    return self.current().compare;
}

/// Whether (`x`, `y`) is over the old pane's text.
pub fn overOld(self: *App, x: f64, y: f64) bool {
    if (currentCompare(self) == null) return false;
    const pane = self.editorLayout().old_view;
    return x >= pane.x and x < pane.x + pane.w and y >= pane.y and y < pane.y + pane.h;
}

/// The byte of the old text under (`x`, `y`), from what the pane last drew.
/// Above or below every drawn row, the nearest row's edge.
pub fn oldIndexAt(self: *App, x: f64, y: f64) ?usize {
    const cmp = currentCompare(self) orelse return null;
    const rows = self.old_rows.items;
    if (rows.len == 0) return null;
    var best = rows[0];
    for (rows) |row| {
        if (y >= row.y) best = row;
        if (y >= row.y and y < row.y + row.line.textHeight()) break;
    }
    const pane = self.editorLayout().old_view;
    const local_x = x - (pane.x + 4 - self.current().scroll_x);
    const local_y = std.math.clamp(y - best.y, 0, @max(0, best.line.textHeight() - 0.01));
    var idx: c_int = 0;
    var trailing: c_int = 0;
    _ = pango.pango_layout_xy_to_index(best.line.layout, @intFromFloat(std.math.clamp(local_x * 1024, -1e9, 1e9)), @intFromFloat(local_y * 1024), &idx, &trailing);
    var offset = best.seg.start + @as(usize, @intCast(@max(0, idx)));
    const old = cmp.old;
    while (trailing > 0 and offset < best.seg.text_end) : (trailing -= 1) offset += std.unicode.utf8ByteSequenceLength(old[offset]) catch 1;
    return @min(offset, best.seg.text_end);
}

/// A press over the old pane: the old selection starts there. The document
/// keeps its own selection; keys other than copy go back to it.
pub fn pressOld(self: *App, x: f64, y: f64) void {
    const cmp = currentCompare(self) orelse return;
    const at = oldIndexAt(self, x, y) orelse return;
    if (self.shift and cmp.sel_anchor != null) {
        cmp.sel_head = at;
    } else {
        cmp.sel_anchor = at;
        cmp.sel_head = at;
    }
    self.old_dragging = true;
    self.dirty = true;
}

pub fn dragOld(self: *App, x: f64, y: f64) void {
    const cmp = currentCompare(self) orelse return;
    if (oldIndexAt(self, x, y)) |at| cmp.sel_head = at;
    self.dirty = true;
}

/// Drops the old pane's selection: the document has the keyboard again.
pub fn leaveOld(self: *App) void {
    const cmp = currentCompare(self) orelse return;
    if (cmp.sel_anchor == null) return;
    cmp.sel_anchor = null;
    self.dirty = true;
}

/// The old pane's selected text, when it has one.
pub fn oldSelectionText(self: *App) ?[]const u8 {
    const cmp = currentCompare(self) orelse return null;
    const sel = cmp.oldSelection() orelse return null;
    return cmp.old[sel[0]..sel[1]];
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
    const cmp = currentCompare(self) orelse return;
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
    const added = if (cmp.result) |result| result.stat().added else 0;
    const removed = if (cmp.result) |result| result.stat().removed else 0;
    const summary = i18n.fmt(&buf, tr("On disk  +{added} −{removed}"), .{ .added = added, .removed = removed }) catch tr("On disk");
    clipped(cr, summary, geometry.viewport.x + 4, baseline, header, @max(0, @as(f64, rects[0].x) - geometry.viewport.x - 12));
    const labels = [_][]const u8{ tr("Previous"), tr("Next"), tr("Close compare") };
    for (rects, labels) |rect, label| self.paintButton(cr, rect, label, false);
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
    if (currentCompare(self) == null) return null;
    for (controls(self), [_]Control{ .previous, .next, .close }) |rect, control| {
        if (x >= rect.x and x < rect.x + rect.w and y >= rect.y and y < rect.y + rect.h) return control;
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
