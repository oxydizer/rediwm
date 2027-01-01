//! What is on screen. Text reaches Pango one display segment at a time (see
//! lines.zig) and layouts are cached by content, so opening, scrolling and
//! editing cost the same for a megabyte as for a gigabyte: only the lines
//! near the viewport are ever laid out. The scroll position is a byte offset
//! (`Document.top`) plus a pixel offset into that line, never a pixel count
//! from the start of the file, which would need every line's height.
const std = @import("std");
const c = @import("c_gfx");
const pango = @import("pango.zig");
const Document = @import("document.zig").Document;
const lines = @import("lines.zig");
const a = std.heap.c_allocator;
const ui = @import("ui");

/// Documents up to this size are measured exactly, so their scrollbar and
/// scrolling behave as if the whole text were one layout. Larger ones
/// estimate their height from the lines seen so far.
const exact_limit: usize = 32 * 1024;
/// How far from the view, in viewports, a position is still looked up by
/// walking lines rather than by jumping the view to it.
const reach_views = 3;

pub const Line = struct {
    seg: lines.Segment,
    layout: *pango.Layout,
    /// The row's whole height: the text's, plus any padding.
    height: f64,
    /// Padding above and below the text (a compare lining two panes up:
    /// `Port.pad`); the text is drawn `above` into the row.
    above: f64 = 0,
    below: f64 = 0,

    pub fn textHeight(row: Line) f64 {
        return row.height - row.above - row.below;
    }

    /// The text laid out, for translating Pango indices.
    pub fn textLen(row: Line) usize {
        return row.seg.text_end - row.seg.start;
    }
    pub fn index(row: Line, pos: usize) c_int {
        return @intCast(@min(pos -| row.seg.start, row.textLen()));
    }
};

/// Layouts of recently shown segments, keyed by their text, so editing one
/// line or scrolling by one line lays out one line. Nothing here depends on
/// where in the document a segment is, only on its bytes, the width and the font.
pub const Layouts = struct {
    const Entry = struct { layout: *pango.Layout, height: f64, used: u64, len: usize };
    const max_entries = 2048;
    const max_bytes = 1024 * 1024;
    map: std.AutoHashMapUnmanaged(u64, Entry) = .empty,
    surface: ?*c.cairo_surface_t = null,
    cr: ?*c.cairo_t = null,
    font: ?*pango.Font = null,
    family: u64 = 0,
    rendering: ui.text.FontRendering = .balanced,
    fractional: bool = false,
    size: f64 = 0,
    width: i32 = 0,
    scale: i32 = 0,
    /// Advanced once per painted frame; entries used this frame or the last survive a sweep.
    frame: u64 = 2,
    bytes: usize = 0,
    /// Sizes at which the cache next drops what the last frames did not use;
    /// doubled when that frees nothing, so one long walk is not swept per line.
    trim_count: usize = max_entries,
    trim_bytes: usize = max_bytes,
    sampled_bytes: f64 = 0,
    sampled_height: f64 = 0,
    /// Changes whenever cached heights stop being valid.
    epoch: usize = 1,

    pub fn deinit(layouts: *Layouts) void {
        layouts.flush();
        layouts.map.deinit(a);
        if (layouts.font) |font| pango.pango_font_description_free(font);
        if (layouts.cr) |cr| c.cairo_destroy(cr);
        if (layouts.surface) |surface| c.cairo_surface_destroy(surface);
    }

    fn flush(layouts: *Layouts) void {
        var iterator = layouts.map.valueIterator();
        while (iterator.next()) |entry| pango.g_object_unref(entry.layout);
        layouts.map.clearRetainingCapacity();
        layouts.bytes = 0;
        layouts.sampled_bytes = 0;
        layouts.sampled_height = 0;
        layouts.epoch +%= 1;
    }

    /// Sets how text is laid out; a change drops every cached layout.
    /// `wrap_width` is in logical pixels, null for no wrapping.
    pub fn configure(layouts: *Layouts, family: []const u8, size: f64, wrap_width: ?i32, scale: i32) void {
        const hash = std.hash.Wyhash.hash(0, family);
        const width: i32 = if (wrap_width) |w| @max(1, w) * 1024 else -1;
        const rendering = ui.theme.global.font_rendering;
        if (layouts.font != null and layouts.family == hash and layouts.size == size and layouts.width == width and layouts.scale == scale and layouts.rendering == rendering) return;
        layouts.flush();
        layouts.family = hash;
        layouts.size = size;
        layouts.width = width;
        layouts.scale = scale;
        layouts.rendering = rendering;
        const physical_size = ui.text.size26(@floatCast(size), @floatFromInt(scale));
        layouts.fractional = rendering.usesQuarterPixels(physical_size);
        var buf: [256:0]u8 = undefined;
        const name = std.fmt.bufPrintSentinel(&buf, "{s}", .{family}, 0) catch "monospace";
        if (layouts.font) |font| pango.pango_font_description_free(font);
        layouts.font = pango.pango_font_description_from_string(name);
        if (layouts.font) |font| pango.pango_font_description_set_absolute_size(font, size * 1024);
        if (layouts.cr) |cr| c.cairo_destroy(cr);
        if (layouts.surface) |surface| c.cairo_surface_destroy(surface);
        layouts.surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, 1, 1);
        layouts.cr = c.cairo_create(layouts.surface);
        c.cairo_scale(layouts.cr, @floatFromInt(scale), @floatFromInt(scale));
        const options = c.cairo_font_options_create();
        defer c.cairo_font_options_destroy(options);
        c.cairo_font_options_set_antialias(options, c.CAIRO_ANTIALIAS_GRAY);
        c.cairo_font_options_set_hint_style(options, if (rendering.usesLightHinting(physical_size)) c.CAIRO_HINT_STYLE_SLIGHT else c.CAIRO_HINT_STYLE_FULL);
        c.cairo_set_font_options(layouts.cr, options);
    }

    pub fn beginFrame(layouts: *Layouts) void {
        layouts.frame += 1;
    }

    fn sweep(layouts: *Layouts) void {
        var doomed: std.ArrayList(u64) = .empty;
        defer doomed.deinit(a);
        var iterator = layouts.map.iterator();
        while (iterator.next()) |entry| {
            if (entry.value_ptr.used + 1 < layouts.frame) doomed.append(a, entry.key_ptr.*) catch return;
        }
        for (doomed.items) |key| layouts.drop(key);
    }

    fn drop(layouts: *Layouts, key: u64) void {
        const removed = (layouts.map.fetchRemove(key) orelse return).value;
        layouts.bytes -= removed.len;
        pango.g_object_unref(removed.layout);
    }

    /// The layout of one segment of `text`, or null if memory ran out.
    pub fn line(layouts: *Layouts, text: []const u8, seg: lines.Segment) ?Line {
        const content = text[seg.start..seg.text_end];
        const key = std.hash.Wyhash.hash(0, content);
        if (layouts.map.getPtr(key)) |entry| {
            if (entry.len == content.len and std.mem.eql(u8, std.mem.span(pango.pango_layout_get_text(entry.layout)), content)) {
                entry.used = layouts.frame;
                return .{ .seg = seg, .layout = entry.layout, .height = entry.height };
            }
            layouts.drop(key);
        }
        const cr = layouts.cr orelse return null;
        const font = layouts.font orelse return null;
        if (layouts.map.count() >= layouts.trim_count or layouts.bytes >= layouts.trim_bytes) {
            layouts.sweep();
            layouts.trim_count = @max(max_entries, layouts.map.count() * 2);
            layouts.trim_bytes = @max(max_bytes, layouts.bytes * 2);
        }
        const layout = pango.pango_cairo_create_layout(cr) orelse return null;
        pango.pango_context_set_round_glyph_positions(pango.pango_layout_get_context(layout), @intFromBool(!layouts.fractional));
        pango.pango_layout_set_font_description(layout, font);
        pango.pango_layout_set_width(layout, layouts.width);
        pango.pango_layout_set_wrap(layout, 2);
        pango.pango_layout_set_text(layout, content.ptr, @intCast(content.len));
        pango.pango_cairo_update_layout(cr, layout);
        var extents: pango.Rectangle = undefined;
        pango.pango_layout_get_extents(layout, null, &extents);
        const height = @max(1, @as(f64, @floatFromInt(extents.height)) / 1024);
        layouts.map.put(a, key, .{ .layout = layout, .height = height, .used = layouts.frame, .len = content.len }) catch {
            pango.g_object_unref(layout);
            return null;
        };
        layouts.bytes += content.len;
        layouts.sampled_bytes += @floatFromInt(content.len + 1);
        layouts.sampled_height += height;
        return .{ .seg = seg, .layout = layout, .height = height };
    }

    /// Average height per byte of the text laid out so far.
    pub fn heightPerByte(layouts: *const Layouts) f64 {
        return if (layouts.sampled_bytes > 0) layouts.sampled_height / layouts.sampled_bytes else 0.25;
    }
};

pub const Row = struct { line: Line, y: f64 };

/// Remembers the exact height of a small document so the scrollbar does not
/// re-measure it on every query.
pub const Measure = struct {
    revision: usize = std.math.maxInt(usize),
    epoch: usize = 0,
    total: f64 = 0,
    top: usize = std.math.maxInt(usize),
    before: f64 = 0,
};

/// Scrollbar geometry in one unit: pixels for a small document, bytes for a
/// large one (whose pixel height is only an estimate that keeps improving, and
/// a drag in progress must not see its units change under it).
pub const Extent = struct { content: f64, viewport: f64, offset: f64 };

/// Space a row gets above and below its text.
pub const Padding = struct { above: f64 = 0, below: f64 = 0 };

/// Pads rows: a compare tab lines its two panes up this way
/// (`compare_view.zig`). Everything that walks rows sees padded heights, so
/// scrolling, hit tests and the scrollbar need nothing else.
pub const Pad = struct {
    context: *anyopaque,
    padding: *const fn (context: *anyopaque, seg: lines.Segment) Padding,
};

/// The view of one document: where it is scrolled to and how tall it is.
pub const Port = struct {
    doc: *Document,
    layouts: *Layouts,
    /// Height of the text area in logical pixels.
    height: f64,
    /// Pixels of the top line scrolled out of view.
    dy: *f64,
    pad: ?Pad = null,

    fn text(port: Port) []const u8 {
        return port.doc.text.items;
    }
    fn padded(port: Port, line: ?Line) ?Line {
        var padded_line = line orelse return null;
        const pad = port.pad orelse return padded_line;
        const extra = pad.padding(pad.context, padded_line.seg);
        padded_line.above = extra.above;
        padded_line.below = extra.below;
        padded_line.height += extra.above + extra.below;
        return padded_line;
    }
    fn lineAt(port: Port, pos: usize) ?Line {
        return port.padded(port.layouts.line(port.text(), port.doc.segmentAt(pos)));
    }
    fn nextLine(port: Port, row: Line) ?Line {
        return port.padded(port.layouts.line(port.text(), lines.after(port.text(), row.seg, lines.fold) orelse return null));
    }
    fn prevLine(port: Port, row: Line) ?Line {
        return port.padded(port.layouts.line(port.text(), lines.before(port.text(), row.seg, lines.fold) orelse return null));
    }
    /// The first visible line, snapping `doc.top` onto a segment start.
    fn topLine(port: Port) ?Line {
        const text_line = port.lineAt(port.doc.top) orelse return null;
        port.doc.top = text_line.seg.start;
        return text_line;
    }

    /// Keeps `dy` inside the top line by moving the top line itself.
    fn normalize(port: Port) void {
        var cur = port.topLine() orelse return;
        var guard: usize = 0;
        while (guard < 100_000) : (guard += 1) {
            if (port.dy.* < 0) {
                const prev = port.prevLine(cur) orelse {
                    port.dy.* = 0;
                    break;
                };
                cur = prev;
                port.dy.* += prev.height;
            } else if (port.dy.* >= cur.height) {
                const next = port.nextLine(cur) orelse break;
                port.dy.* -= cur.height;
                cur = next;
            } else break;
        }
        port.doc.top = cur.seg.start;
    }

    /// Scrolls so the end of the text sits at the bottom of the view (or the
    /// start at the top, if everything fits).
    pub fn scrollToEnd(port: Port) void {
        var cur = port.lineAt(port.text().len) orelse return;
        var acc = cur.height;
        while (acc < port.height) {
            cur = port.prevLine(cur) orelse {
                port.doc.top = 0;
                port.dy.* = 0;
                return;
            };
            acc += cur.height;
        }
        port.doc.top = cur.seg.start;
        port.dy.* = acc - port.height;
    }

    /// Normalizes the position and pulls it back if it shows space past the end.
    pub fn clamp(port: Port) void {
        port.normalize();
        var cur = port.topLine() orelse return;
        var y = -port.dy.*;
        while (true) {
            y += cur.height;
            if (y >= port.height) return;
            cur = port.nextLine(cur) orelse break;
        }
        port.scrollToEnd();
    }

    pub fn scrollBy(port: Port, pixels: f64) void {
        port.dy.* += pixels;
        port.clamp();
    }

    /// A local scroll anchor, not a document-wide or scrollbar offset.
    pub const Anchor = struct { top: usize, dy: f64 };

    pub fn anchor(port: Port) Anchor {
        return .{ .top = port.doc.top, .dy = port.dy.* };
    }

    /// Measure the real logical pixels applied by a bounded scroll. Large
    /// documents intentionally use byte-based scrollbar extents, so never
    /// use those units for touchpad velocity. Walk only crossed segments,
    /// never from the start of the document. A failed or long walk refuses
    /// momentum without changing the already-delivered live scroll.
    pub fn displacementFrom(port: Port, before: Anchor) ?f64 {
        const after = port.anchor();
        var pixels = after.dy - before.dy;
        if (!std.math.isFinite(pixels)) return null;
        if (before.top == after.top) return pixels;
        var row = port.lineAt(before.top) orelse return null;
        if (row.seg.start != before.top) return null;
        for (0..512) |_| {
            if (!std.math.isFinite(row.height) or row.height <= 0) return null;
            if (row.seg.start < after.top) {
                pixels += row.height;
                const next = port.nextLine(row) orelse return null;
                if (next.seg.start <= row.seg.start or next.seg.start > after.top) return null;
                row = next;
            } else {
                const prev = port.prevLine(row) orelse return null;
                if (prev.seg.start >= row.seg.start or prev.seg.start < after.top or
                    !std.math.isFinite(prev.height) or prev.height <= 0) return null;
                pixels -= prev.height;
                row = prev;
            }
            if (!std.math.isFinite(pixels)) return null;
            if (row.seg.start == after.top) return pixels;
        }
        return null;
    }

    /// The lines intersecting the view, with their top edges relative to it.
    pub fn visible(port: Port, rows: *std.ArrayList(Row)) void {
        rows.clearRetainingCapacity();
        var cur = port.topLine() orelse return;
        var y = -port.dy.*;
        while (true) {
            rows.append(a, .{ .line = cur, .y = y }) catch return;
            y += cur.height;
            if (y >= port.height) return;
            cur = port.nextLine(cur) orelse return;
        }
    }

    /// The line containing `pos` and its top edge relative to the view, or
    /// null if it is more than a few viewports away.
    pub fn locate(port: Port, pos: usize) ?Row {
        const target = port.doc.segmentAt(pos).start;
        var cur = port.topLine() orelse return null;
        var y = -port.dy.*;
        const reach = port.height * reach_views;
        if (target >= cur.seg.start) {
            while (y <= reach) {
                if (cur.seg.start == target) return .{ .line = cur, .y = y };
                y += cur.height;
                cur = port.nextLine(cur) orelse return null;
            }
        } else {
            while (y >= -reach) {
                cur = port.prevLine(cur) orelse return null;
                y -= cur.height;
                if (cur.seg.start == target) return .{ .line = cur, .y = y };
            }
        }
        return null;
    }

    /// Scrolls so the line holding `pos` is about a third of the way down.
    pub fn jumpTo(port: Port, pos: usize) void {
        var cur = port.lineAt(pos) orelse return;
        const want = port.height / 3;
        var above: f64 = 0;
        while (above < want) {
            cur = port.prevLine(cur) orelse break;
            above += cur.height;
        }
        port.doc.top = cur.seg.start;
        port.dy.* = @max(0, above - want);
        port.clamp();
    }

    /// The byte offset nearest (x, y), both relative to the view's text origin.
    pub fn indexAt(port: Port, x: f64, y: f64) usize {
        return port.hitAt(x, y, true);
    }
    /// The character under a word-selection click, including its trailing
    /// half. An insertion hit there would select the following separator.
    pub fn characterAt(port: Port, x: f64, y: f64) usize {
        return port.hitAt(x, y, false);
    }
    fn hitAt(port: Port, x: f64, y: f64, insertion: bool) usize {
        var cur = port.topLine() orelse return 0;
        var top = -port.dy.*;
        var guard: usize = 0;
        while (y < top and guard < 10_000) : (guard += 1) {
            cur = port.prevLine(cur) orelse break;
            top -= cur.height;
        }
        while (y >= top + cur.height and guard < 10_000) : (guard += 1) {
            const next = port.nextLine(cur) orelse break;
            top += cur.height;
            cur = next;
        }
        // Padding answers like the edge of the text it pads.
        const local = std.math.clamp(y - top - cur.above, 0, @max(0, cur.textHeight() - 0.01));
        var idx: c_int = 0;
        var trailing: c_int = 0;
        _ = pango.pango_layout_xy_to_index(cur.layout, @intFromFloat(std.math.clamp(x * 1024, -1e9, 1e9)), @intFromFloat(local * 1024), &idx, &trailing);
        var offset = cur.seg.start + @as(usize, @intCast(@max(0, idx)));
        while (insertion and trailing > 0 and offset < cur.seg.text_end) : (trailing -= 1) offset += std.unicode.utf8ByteSequenceLength(port.text()[offset]) catch 1;
        return @min(offset, cur.seg.text_end);
    }

    /// The scrollable length and the current offset in the same units.
    pub fn extent(port: Port, memo: *Measure) Extent {
        const len = port.text().len;
        if (len <= exact_limit) {
            if (memo.revision != port.doc.revision or memo.epoch != port.layouts.epoch) {
                memo.* = .{ .revision = port.doc.revision, .epoch = port.layouts.epoch };
                var total: f64 = 0;
                var cur = port.lineAt(0);
                while (cur) |text_line| : (cur = port.nextLine(text_line)) total += text_line.height;
                memo.total = total;
            }
            if (memo.top != port.doc.top) {
                var before: f64 = 0;
                var cur = port.lineAt(0);
                while (cur) |text_line| : (cur = port.nextLine(text_line)) {
                    if (text_line.seg.start >= port.doc.top) break;
                    before += text_line.height;
                }
                memo.top = port.doc.top;
                memo.before = before;
            }
            return .{ .content = memo.total, .viewport = port.height, .offset = memo.before + port.dy.* };
        }
        const cur = port.lineAt(port.doc.top) orelse return .{ .content = 0, .viewport = 0, .offset = 0 };
        const fraction = std.math.clamp(port.dy.* / cur.height, 0, 1);
        const at = @as(f64, @floatFromInt(cur.seg.start)) + fraction * @as(f64, @floatFromInt(cur.seg.len()));
        return .{ .content = @floatFromInt(len + 1), .viewport = port.height / port.layouts.heightPerByte(), .offset = at };
    }

    /// Scrolls to `offset`, which is in the units `extent` reports.
    pub fn seek(port: Port, memo: *Measure, offset: f64) void {
        const scroll_extent = port.extent(memo);
        if (offset >= scroll_extent.content - scroll_extent.viewport - 0.5) return port.scrollToEnd();
        if (port.text().len <= exact_limit) {
            var acc: f64 = 0;
            var cur = port.lineAt(0);
            while (cur) |text_line| : (cur = port.nextLine(text_line)) {
                if (acc + text_line.height > offset or port.nextLine(text_line) == null) {
                    port.doc.top = text_line.seg.start;
                    port.dy.* = offset - acc;
                    break;
                }
                acc += text_line.height;
            }
        } else {
            const at = @min(@max(0, offset), @as(f64, @floatFromInt(port.text().len)));
            const cur = port.lineAt(@intFromFloat(at)) orelse return;
            const fraction = std.math.clamp((at - @as(f64, @floatFromInt(cur.seg.start))) / @as(f64, @floatFromInt(@max(1, cur.seg.len()))), 0, 1);
            port.doc.top = cur.seg.start;
            port.dy.* = fraction * cur.height;
        }
        port.clamp();
    }
};

fn testLayouts() Layouts {
    var layouts: Layouts = .{};
    layouts.configure("monospace", 13, null, 1);
    return layouts;
}

fn bigText(allocator: std.mem.Allocator, lines_n: usize) !std.ArrayList(u8) {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(allocator);
    for (0..lines_n) |i| try text.print(allocator, "line {d}: the quick brown fox jumps over the lazy dog\n", .{i});
    return text;
}

test "scrolling a large document only ever walks a few lines" {
    var source = try bigText(std.testing.allocator, 200_000);
    defer source.deinit(std.testing.allocator);
    var doc = try Document.init(source.items);
    defer doc.deinit();
    var layouts = testLayouts();
    defer layouts.deinit();
    var dy: f64 = 0;
    const port: Port = .{ .doc = &doc, .layouts = &layouts, .height = 400, .dy = &dy };
    var rows: std.ArrayList(Row) = .empty;
    defer rows.deinit(a);
    port.visible(&rows);
    try std.testing.expect(rows.items.len > 10 and rows.items.len < 60);
    const line_h = rows.items[0].line.height;
    port.scrollBy(line_h * 1000.5);
    port.visible(&rows);
    try std.testing.expectEqual(@as(usize, 1000), std.mem.count(u8, doc.text.items[0..doc.top], "\n"));
    try std.testing.expectApproxEqAbs(line_h / 2, dy, 0.01);
    port.scrollBy(-line_h * 10_000);
    try std.testing.expectEqual(@as(usize, 0), doc.top);
    try std.testing.expectEqual(@as(f64, 0), dy);
    port.scrollToEnd();
    port.visible(&rows);
    const last = rows.items[rows.items.len - 1];
    try std.testing.expectApproxEqAbs(@as(f64, 400), last.y + last.line.height, 0.01);
    try std.testing.expect(last.line.seg.start == doc.text.items.len);
    // Far positions are reached by jumping, near ones by walking.
    port.jumpTo(doc.text.items.len / 2);
    const mid = port.locate(doc.text.items.len / 2).?;
    try std.testing.expect(mid.y >= 0 and mid.y < 400);
    try std.testing.expect(port.locate(0) == null);
    port.scrollBy(line_h * 3);
    layouts.beginFrame();
    layouts.beginFrame();
    port.visible(&rows);
    try std.testing.expect(rows.items.len < 60);
}

test "kinetic document displacement is pixels across segments even with byte scrollbar units" {
    var source = try bigText(std.testing.allocator, 40_000);
    defer source.deinit(std.testing.allocator);
    var doc = try Document.init(source.items);
    defer doc.deinit();
    var layouts = testLayouts();
    defer layouts.deinit();
    var dy: f64 = 0;
    const port: Port = .{ .doc = &doc, .layouts = &layouts, .height = 400, .dy = &dy };
    try std.testing.expect(source.items.len > exact_limit);
    const start = port.anchor();
    port.scrollBy(127.5);
    try std.testing.expect(doc.top > start.top);
    try std.testing.expectApproxEqAbs(@as(f64, 127.5), port.displacementFrom(start).?, 0.01);
    const mid = port.anchor();
    port.scrollBy(-39.25);
    try std.testing.expectApproxEqAbs(@as(f64, -39.25), port.displacementFrom(mid).?, 0.01);
    const before_clamp = port.anchor();
    port.scrollBy(-1000);
    try std.testing.expectEqual(@as(usize, 0), doc.top);
    try std.testing.expectApproxEqAbs(@as(f64, -88.25), port.displacementFrom(before_clamp).?, 0.01);
    // A distant jump is never treated as an applied finger delta.
    port.jumpTo(doc.text.items.len / 2);
    try std.testing.expect(port.displacementFrom(start) == null);
}

test "a three megabyte single line is folded and stays addressable" {
    const mib3 = try std.testing.allocator.alloc(u8, 3 * 1024 * 1024);
    defer std.testing.allocator.free(mib3);
    for (mib3, 0..) |*b, i| b.* = if (i % 11 == 10) ' ' else 'a' + @as(u8, @intCast(i % 26));
    var doc = try Document.init(mib3);
    defer doc.deinit();
    var layouts = testLayouts();
    defer layouts.deinit();
    var dy: f64 = 0;
    const port: Port = .{ .doc = &doc, .layouts = &layouts, .height = 300, .dy = &dy };
    port.jumpTo(1_500_000);
    var rows: std.ArrayList(Row) = .empty;
    defer rows.deinit(a);
    port.visible(&rows);
    try std.testing.expect(rows.items.len >= 1);
    // A piece may be shorter or longer than the fold by the look-back for a space.
    for (rows.items) |r| try std.testing.expect(r.line.seg.len() <= lines.fold + 300);
    const hit = port.indexAt(30, 20);
    try std.testing.expect(hit > 1_000_000 and hit < 2_000_000);
    var memo: Measure = .{};
    const e = port.extent(&memo);
    try std.testing.expect(e.content > e.viewport and e.offset > 0 and e.offset < e.content - e.viewport);
    port.seek(&memo, 0);
    try std.testing.expectEqual(@as(usize, 0), doc.top);
}

test "small documents measure exactly and seek by pixels" {
    var doc = try Document.init("one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\n");
    defer doc.deinit();
    var layouts = testLayouts();
    defer layouts.deinit();
    var dy: f64 = 0;
    const port: Port = .{ .doc = &doc, .layouts = &layouts, .height = 40, .dy = &dy };
    var memo: Measure = .{};
    var e = port.extent(&memo);
    const row = e.content / 9;
    try std.testing.expect(row > 5);
    port.seek(&memo, row * 2.5);
    e = port.extent(&memo);
    try std.testing.expectApproxEqAbs(row * 2.5, e.offset, 0.01);
    try std.testing.expectEqual(@as(usize, 8), doc.top);
    port.seek(&memo, 1e9);
    port.clamp();
    e = port.extent(&memo);
    try std.testing.expectApproxEqAbs(e.content - 40, e.offset, 0.01);
}

test "word hits use the character under either half of a glyph" {
    var doc = try Document.init("word next");
    defer doc.deinit();
    var layouts = testLayouts();
    defer layouts.deinit();
    var dy: f64 = 0;
    const port: Port = .{ .doc = &doc, .layouts = &layouts, .height = 100, .dy = &dy };
    const row = port.locate(0).?;
    var before: pango.Rectangle = undefined;
    var after: pango.Rectangle = undefined;
    pango.pango_layout_get_cursor_pos(row.line.layout, 3, &before, null);
    pango.pango_layout_get_cursor_pos(row.line.layout, 4, &after, null);
    const x = (@as(f64, @floatFromInt(before.x)) * 0.2 + @as(f64, @floatFromInt(after.x)) * 0.8) / 1024;
    const y = @as(f64, @floatFromInt(before.height)) / 2048;
    try std.testing.expectEqual(@as(usize, 4), port.indexAt(x, y));
    try std.testing.expectEqual(@as(usize, 3), port.characterAt(x, y));
}
