//! Cairo rendering and caret hit testing for the single-line editor.

const std = @import("std");
const c = @import("c_gfx");
const header = @import("header.zig");
const shell_ui = @import("ui").cairo;
const ui_field = @import("ui").widgets.field;
const ui_theme = @import("ui").theme;
const Editor = @import("editor.zig").Editor;
const selection = @import("ui").text_selection;

pub const Hit = struct { caret: usize, character: usize };
const withAlpha = @import("app_draw.zig").withAlpha;
const drawText = shell_ui.drawText;
const measureText = shell_ui.measureText;
const fontMetrics = shell_ui.fontMetrics;
const setSource = shell_ui.setSource;

const TraceTarget = enum { header, filename };

/// The filename field only exists in the Open and Save choosers.
pub fn traceTarget(focus: @import("app_model.zig").Focus, search_visible: bool, mode: ?@import("chooser.zig").Mode) ?TraceTarget {
    return switch (focus) {
        .filename => if (mode) |value| if (value == .folder) null else .filename else null,
        .location_bar => if (!search_visible) .header else null,
        .search => if (search_visible) .header else null,
        else => null,
    };
}

pub const Paint = struct {
    font_size: f64,
    focused: bool,
    trace_phase: ?f32 = null,
    search: bool = false,
    compact: bool = false,
    hint: ?[]const u8 = null,
    preedit: []const u8 = "",
    ghost_suffix: []const u8 = "",
    ghost_slash: bool = false,
    text_area: ?header.Rect = null,
};

/// Header fields share their text area with the breadcrumb layout.
pub fn fieldOptions(search: bool, compact: bool) ui_field.Options {
    return .{
        // Dialog search fields keep their leading icon; the header's search
        // control is embedded at the left end of the bar.
        .leading_icon = if (search and !compact) .search else null,
        .horizontal_padding = if (compact) header.field_pad_x else null,
    };
}

/// Where an editor's text runs inside its field.
pub fn textArea(rect: header.Rect, search: bool, compact: bool) header.Rect {
    if (compact) return header.fieldContent(rect);
    const area = ui_field.arrange(.{ .x = @floatCast(rect.x), .y = @floatCast(rect.y), .w = @floatCast(rect.w), .h = @floatCast(rect.h) }, fieldOptions(search, compact), ui_theme.shellPalette()).text;
    return .{ .x = area.x, .y = area.y, .w = area.w, .h = area.h };
}

/// A whole text field: the shared frame (ui/widgets/field.zig), then the
/// editor's text, selection, any input-method preedit and the caret in the
/// theme's colors.
pub fn draw(cr: *c.cairo_t, edit: *Editor, rect: header.Rect, options: Paint) void {
    const compact = options.compact;
    const font_size = options.font_size;
    const focused = options.focused;
    // Preserve the original Files editor palette for both hosts.
    const palette = ui_theme.shellPalette();
    if (shell_ui.Layer.begin(cr, .{ .x = @floatCast(rect.x), .y = @floatCast(rect.y), .w = @floatCast(rect.w), .h = @floatCast(rect.h) })) |begun| {
        var layer = begun;
        _ = ui_field.paintFrame(&layer.renderer, layer.local(), fieldOptions(options.search, compact), .{ .focused = focused, .trace_phase = options.trace_phase });
        layer.finish();
    }
    const area = options.text_area orelse textArea(rect, options.search, compact);
    const text = edit.text.items;
    const sel = edit.selection();
    const metrics = fontMetrics(cr, font_size);
    const ink_h = metrics.ascent + metrics.descent;
    const top = area.y + (area.h - ink_h) / 2;
    const view_w = area.w;
    const preedit: []const u8 = if (focused) options.preedit else "";
    // A composition shows in place of the selection until it is committed.
    const composing = preedit.len > 0;
    const caret = if (composing) sel[0] else @min(edit.cursor, text.len);
    const suffix = if (composing) sel[1] else caret;
    const pen = measureText(cr, text[0..caret], font_size, false);
    const preedit_w = if (preedit.len > 0) measureText(cr, preedit, font_size, false) else 0;
    const text_w = if (composing) pen + preedit_w + measureText(cr, text[suffix..], font_size, false) else measureText(cr, text, font_size, false);
    if (focused) {
        const margin = @min(view_w / 4, 12);
        const end = pen + preedit_w;
        if (end - edit.scroll > view_w - margin) edit.scroll = end - view_w + margin;
        if (pen - edit.scroll < margin) edit.scroll = pen - margin;
        edit.scroll = @round(std.math.clamp(edit.scroll, 0, @max(0, text_w - view_w + margin)));
    }
    const x = area.x - if (focused) edit.scroll else 0;
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    const pad_y: f64 = if (compact) header.field_pad_y else 2;
    c.cairo_rectangle(cr, area.x, area.y + pad_y, view_w, area.h - 2 * pad_y);
    c.cairo_clip(cr);
    if (focused and !composing and sel[0] != sel[1]) {
        const left = measureText(cr, text[0..sel[0]], font_size, false);
        const right = measureText(cr, text[0..sel[1]], font_size, false);
        setSource(cr, palette.selectionColor());
        c.cairo_rectangle(cr, x + left, top, right - left, ink_h);
        c.cairo_fill(cr);
    }
    const hint = options.hint;
    const placeholder = hint != null and text.len == 0 and preedit.len == 0;
    setSource(cr, if (placeholder) withAlpha(palette.fg, 0.5) else palette.fg);
    if (preedit.len == 0) {
        drawText(cr, if (placeholder) hint.? else text, x, top + metrics.ascent, font_size, false);
    } else {
        // Compose at the caret: the preedit is not part of the text yet, so
        // the suffix is drawn after it and the composition is underlined.
        drawText(cr, text[0..caret], x, top + metrics.ascent, font_size, false);
        setSource(cr, palette.accent);
        drawText(cr, preedit, x + pen, top + metrics.ascent, font_size, false);
        c.cairo_rectangle(cr, x + pen, top + ink_h - 1, preedit_w, 1);
        c.cairo_fill(cr);
        setSource(cr, palette.fg);
        drawText(cr, text[suffix..], x + pen + preedit_w, top + metrics.ascent, font_size, false);
    }
    if (focused) {
        if (preedit.len == 0 and (options.ghost_suffix.len != 0 or options.ghost_slash)) {
            setSource(cr, withAlpha(palette.fg, 0.5));
            drawText(cr, options.ghost_suffix, x + pen, top + metrics.ascent, font_size, false);
            if (options.ghost_slash) drawText(cr, "/", x + pen + measureText(cr, options.ghost_suffix, font_size, false), top + metrics.ascent, font_size, false);
        }
        setSource(cr, palette.caretColor());
        c.cairo_rectangle(cr, x + pen, top, palette.caret_width, ink_h);
        c.cairo_fill(cr);
    }
}

/// Positions the caret using the same pixel-scale advances as drawing.
pub fn placeCaret(edit: *Editor, area: header.Rect, font_size: f64, scale: f64, x: f64, extend: bool, dragging: bool) void {
    const hit = hitAt(edit, area, font_size, scale, x, dragging) orelse return;
    edit.move(hit.caret, extend);
}

/// Resolve insertion and character offsets from the same measured advances.
pub fn hitAt(edit: *Editor, area: header.Rect, font_size: f64, scale: f64, x: f64, dragging: bool) ?Hit {
    return hitAtWithPreedit(edit, area, font_size, scale, x, dragging, "");
}

pub fn hitAtWithPreedit(edit: *Editor, area: header.Rect, font_size: f64, scale: f64, x: f64, dragging: bool, preedit: []const u8) ?Hit {
    const surf = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, 1, 1) orelse return null;
    defer c.cairo_surface_destroy(surf);
    const cr = c.cairo_create(surf) orelse return null;
    defer c.cairo_destroy(cr);
    // Measure at the buffer scale, as renderEditor does: hinting moves
    // advances per ppem.
    c.cairo_scale(cr, scale, scale);
    if (dragging) edit.scroll = @max(0, edit.scroll + if (x < area.x) @as(f64, -24) else if (x > area.x + area.w) @as(f64, 24) else @as(f64, 0));
    var target = x - area.x + edit.scroll;
    const replaced = edit.selection();
    const insertion = replaced[0];
    var prefix: f64 = 0;
    var offset: usize = 0;
    var previous: f64 = 0;
    if (preedit.len != 0) {
        prefix = measureText(cr, edit.text.items[0..insertion], font_size, false);
        const width = measureText(cr, preedit, font_size, false);
        if (target >= prefix and target < prefix + width)
            return .{ .caret = insertion, .character = insertion };
        if (target >= prefix + width) {
            target -= width;
            offset = replaced[1];
            previous = prefix;
        }
    }
    const past = preedit.len != 0 and target >= prefix;
    while (offset < edit.text.items.len) {
        const next_offset = Editor.next(edit.text.items, offset);
        const pen = if (past)
            prefix + measureText(cr, edit.text.items[replaced[1]..next_offset], font_size, false)
        else
            measureText(cr, edit.text.items[0..next_offset], font_size, false);
        if (target < pen) return .{
            .caret = if (target < (previous + pen) / 2) offset else next_offset,
            .character = offset,
        };
        previous = pen;
        offset = next_offset;
    }
    return .{ .caret = offset, .character = offset };
}

/// Apply a shared click decision without changing the editor's storage model.
pub fn press(edit: *Editor, area: header.Rect, font_size: f64, scale: f64, x: f64, mode: selection.Mode, count: u8, shift: bool) bool {
    const hit = hitAt(edit, area, font_size, scale, x, false) orelse return false;
    return applyHit(edit, hit, mode, count, shift);
}

pub fn applyHit(edit: *Editor, hit: Hit, mode: selection.Mode, count: u8, shift: bool) bool {
    const decision = selection.decide(edit.text.items, mode, count, hit.caret, if (mode == .filename) hit.character else hit.caret, shift);
    edit.applySelection(decision);
    return decision.startsDrag();
}

test "composition hit testing follows painted prefix and suffix" {
    const a = std.testing.allocator;
    var edit: Editor = .{};
    defer edit.deinit(a);
    try edit.set(a, "AV.雪");
    edit.move(1, false);
    const area: header.Rect = .{ .x = 20, .y = 0, .w = 300, .h = 30 };
    const composition = "été";
    for ([_]f64{ 1, 2 }) |scale| {
        const surf = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, 1, 1) orelse return error.TestUnexpectedResult;
        defer c.cairo_surface_destroy(surf);
        const cr = c.cairo_create(surf) orelse return error.TestUnexpectedResult;
        defer c.cairo_destroy(cr);
        c.cairo_scale(cr, scale, scale);
        const prefix = measureText(cr, "A", 14, false);
        const width = measureText(cr, composition, 14, false);
        const suffix = measureText(cr, "V", 14, false);
        edit.scroll = 3;
        const origin = area.x - edit.scroll;
        const inside = hitAtWithPreedit(&edit, area, 14, scale, origin + prefix + width / 2, false, composition).?;
        try std.testing.expectEqual(@as(usize, 1), inside.caret);
        const after = hitAtWithPreedit(&edit, area, 14, scale, origin + prefix + width + suffix * 0.75, false, composition).?;
        try std.testing.expectEqual(@as(usize, 1), after.character);
        try std.testing.expectEqual(@as(usize, 2), after.caret);
    }
}

test "Open and Save trace the filename keyboard focus, not other controls" {
    const expectEqual = std.testing.expectEqual;
    try expectEqual(@as(?TraceTarget, .filename), traceTarget(.filename, false, .open));
    try expectEqual(@as(?TraceTarget, .filename), traceTarget(.filename, false, .save));
    try expectEqual(@as(?TraceTarget, null), traceTarget(.filename, false, .folder));
    try expectEqual(@as(?TraceTarget, null), traceTarget(.filename, false, null));
    try expectEqual(@as(?TraceTarget, null), traceTarget(.chooser_filter, false, .open));
    try expectEqual(@as(?TraceTarget, null), traceTarget(.file_view, false, .save));
    try expectEqual(@as(?TraceTarget, .header), traceTarget(.location_bar, false, .open));
    try expectEqual(@as(?TraceTarget, .header), traceTarget(.search, true, .save));
    try expectEqual(@as(?TraceTarget, null), traceTarget(.search, false, .open));
}

test "Files toolbar and chooser render a moving trace only on the focused editor" {
    const render = struct {
        fn hash(focused: bool, phase: ?f32, search: bool, compact: bool) !u64 {
            const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, 200, 40) orelse return error.TestUnexpectedResult;
            defer c.cairo_surface_destroy(surface);
            const cr = c.cairo_create(surface) orelse return error.TestUnexpectedResult;
            defer c.cairo_destroy(cr);
            var edit: Editor = .{};
            draw(cr, &edit, .{ .x = 2, .y = 2, .w = 196, .h = 36 }, .{
                .font_size = 13,
                .focused = focused,
                .compact = compact,
                .search = search,
                .trace_phase = phase,
            });
            c.cairo_surface_flush(surface);
            const pixels = c.cairo_image_surface_get_data(surface) orelse return error.TestUnexpectedResult;
            const bytes: usize = @intCast(c.cairo_image_surface_get_stride(surface) * 40);
            return std.hash.Wyhash.hash(0, pixels[0..bytes]);
        }
    };
    const contexts = [_]struct { search: bool, compact: bool }{
        .{ .search = false, .compact = true },
        .{ .search = true, .compact = true },
        .{ .search = false, .compact = false },
    };
    for (contexts) |field| {
        const plain = try render.hash(true, null, field.search, field.compact);
        const start = try render.hash(true, 0, field.search, field.compact);
        try std.testing.expect(plain != start);
        try std.testing.expect(start != try render.hash(true, 0.5, field.search, field.compact));
        try std.testing.expectEqual(
            try render.hash(false, null, field.search, field.compact),
            try render.hash(false, 0.5, field.search, field.compact),
        );
    }
}
