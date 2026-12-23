//! Draws a multi-line field's text (`text_area.zig`) in a Cairo app client:
//! selection, wrapped lines, IME preedit at the caret, the caret and a
//! placeholder. The frame around it is the caller's (`field.paintFrame`),
//! as for single-line fields. Text goes through `cairo.zig`, so it matches
//! every other label of the app.

const std = @import("std");
const c = @import("c_gfx");
const cairo = @import("cairo.zig");
const text_area = @import("text_area.zig");
const fonts = @import("text.zig");

/// Where the text goes, in user units.
pub const Rect = struct { x: f64, y: f64, w: f64, h: f64 };

/// Measures with the app's text at `size`, on `cr`'s device scale.
pub const CairoMeasure = struct {
    cr: *anyopaque,
    size: f64,

    pub fn measure(self: *const CairoMeasure) text_area.Measure {
        return .{ .context = self, .width = width };
    }
    fn width(context: *const anyopaque, bytes: []const u8) f64 {
        const self: *const CairoMeasure = @ptrCast(@alignCast(context));
        return cairo.measureText(self.cr, bytes, self.size, false);
    }
};

/// During input, use the output scale directly. During painting the
/// Cairo context supplies it, keeping glyphs and caret geometry in sync.
pub const ScaledFont = struct {
    scale: f32,
    size: f64,
    font: fonts.Font = .manrope,

    pub fn metrics(self: *const ScaledFont) cairo.FontMetrics {
        return cairo.fontMetricsAtScale(self.font, self.size, self.scale);
    }
    pub fn pitch(self: *const ScaledFont) f64 {
        const vertical = self.metrics();
        return @ceil((vertical.ascent + vertical.descent) * 1.3);
    }

    pub fn measure(self: *const ScaledFont) text_area.Measure {
        return .{ .context = self, .width = width };
    }
    fn width(context: *const anyopaque, bytes: []const u8) f64 {
        const self: *const ScaledFont = @ptrCast(@alignCast(context));
        return fonts.measureWidthF(bytes, self.font, @floatCast(self.size), self.scale) catch 0;
    }
};

/// Line pitch for text at `size`.
pub fn lineHeight(cr: *anyopaque, size: f64) f64 {
    return (ScaledFont{ .scale = cairo.scaleOf(cr), .size = size }).pitch();
}

/// Hosts opting into glide request another frame while active. Crossing
/// a visual line snaps so the caret never sweeps back across wrapped text.
pub const CaretGlide = struct {
    caret: @import("input.zig").Caret = .{},
    line: usize = 0,
    active: bool = false,

    fn sample(self: *CaretGlide, line: usize, x: f64) f64 {
        const now = @import("anim.zig").nowMs();
        if (self.line != line) self.caret.noteJump(now);
        self.line = line;
        self.caret.track(now, @floatCast(x));
        self.active = self.caret.moving(now);
        return self.caret.offset(now);
    }
};

pub const Options = struct {
    size: f64,
    font: fonts.Font = .manrope,
    focused: bool,
    /// Byte offsets; equal for no selection.
    selection: [2]usize = .{ 0, 0 },
    cursor: usize = 0,
    glide: ?*CaretGlide = null,
    /// Composition in progress, drawn at the caret and underlined.
    preedit: []const u8 = "",
    /// Byte range of a composition already in the text, underlined; equal for
    /// none. For callers that lay out the composed text themselves.
    composition: [2]usize = .{ 0, 0 },
    /// Shown dimmed while the text is empty.
    placeholder: ?[]const u8 = null,
    /// Vertical scroll in pixels, from `text_area.scrollToLine`.
    scroll: f64 = 0,
    fg: [4]f32,
    selection_color: [4]f32,
    caret_color: [4]f32,
    caret_width: f64 = 1.5,
    accent: [4]f32,
};

/// Paints `text`, laid out in `layout` for `area.w`, inside `area`.
pub fn paint(cr_any: *anyopaque, area: Rect, text: []const u8, layout: *const text_area.Layout, options: Options) void {
    const cr: *c.cairo_t = @ptrCast(cr_any);
    const measurer: ScaledFont = .{ .scale = cairo.scaleOf(cr_any), .size = options.size, .font = options.font };
    const line_h = measurer.pitch();
    const metrics = measurer.metrics();
    const ink_h = metrics.ascent + metrics.descent;
    const pad = (line_h - ink_h) / 2;
    const measure = measurer.measure();

    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    cairo.pixelRect(cr_any, area.x, area.y, area.x + area.w, area.y + area.h);
    c.cairo_clip(cr);

    if (text.len == 0 and options.preedit.len == 0) {
        if (options.placeholder) |hint| {
            var faint = options.fg;
            faint[3] *= 0.5;
            cairo.setSource(cr_any, faint);
            cairo.drawTextFont(cr_any, hint, area.x, area.y + pad + metrics.ascent - options.scroll, options.size, options.font);
        }
    }

    const caret = layout.caret(text, options.cursor, measure);
    const first: usize = @intFromFloat(@max(0, @floor(options.scroll / line_h)));
    const sel = options.selection;
    for (layout.lines.items[@min(first, layout.lines.items.len)..], first..) |line, i| {
        const top = area.y + @as(f64, @floatFromInt(i)) * line_h - options.scroll;
        if (top > area.y + area.h) break;
        // Selection: the part of this line inside it, plus a sliver for a
        // selected line break.
        if (options.focused and sel[0] != sel[1] and sel[0] <= line.end and sel[1] >= line.start) {
            const from = std.math.clamp(sel[0], line.start, line.end);
            const to = std.math.clamp(sel[1], line.start, line.end);
            const left = measure.of(text[line.start..from]);
            var right = measure.of(text[line.start..to]);
            if (sel[1] > line.end and line.end < text.len and text[line.end] == '\n') right += options.size * 0.35;
            if (right > left) {
                cairo.setSource(cr_any, options.selection_color);
                c.cairo_rectangle(cr, area.x + left, top + pad, right - left, ink_h);
                c.cairo_fill(cr);
            }
        }
        cairo.setSource(cr_any, options.fg);
        const baseline = top + pad + metrics.ascent;
        const preedit_here = options.focused and options.preedit.len > 0 and i == caret.line;
        if (!preedit_here) {
            cairo.drawTextFont(cr_any, text[line.start..line.end], area.x, baseline, options.size, options.font);
            const from = std.math.clamp(options.composition[0], line.start, line.end);
            const to = std.math.clamp(options.composition[1], line.start, line.end);
            if (options.focused and to > from) {
                const left = measure.of(text[line.start..from]);
                cairo.setSource(cr_any, options.accent);
                c.cairo_rectangle(cr, area.x + left, top + pad + ink_h - 1, measure.of(text[line.start..to]) - left, 1);
                c.cairo_fill(cr);
            }
            continue;
        }
        // The composition sits at the caret; what follows moves right of it.
        const at = std.math.clamp(options.cursor, line.start, line.end);
        const before_w = measure.of(text[line.start..at]);
        const preedit_w = measure.of(options.preedit);
        cairo.drawTextFont(cr_any, text[line.start..at], area.x, baseline, options.size, options.font);
        cairo.setSource(cr_any, options.accent);
        cairo.drawTextFont(cr_any, options.preedit, area.x + before_w, baseline, options.size, options.font);
        c.cairo_rectangle(cr, area.x + before_w, top + pad + ink_h - 1, preedit_w, 1);
        c.cairo_fill(cr);
        cairo.setSource(cr_any, options.fg);
        cairo.drawTextFont(cr_any, text[at..line.end], area.x + before_w + preedit_w, baseline, options.size, options.font);
    }

    if (options.focused) {
        const preedit_w = if (options.preedit.len > 0) measure.of(options.preedit) else 0;
        const top = area.y + @as(f64, @floatFromInt(caret.line)) * line_h - options.scroll;
        cairo.setSource(cr_any, options.caret_color);
        const x = if (options.glide) |glide| glide.sample(caret.line, caret.x) else caret.x;
        c.cairo_rectangle(cr, area.x + x + preedit_w, top + pad, options.caret_width, ink_h);
        c.cairo_fill(cr);
    }
}

/// The caret's box in field coordinates (for the input method's cursor
/// rectangle), after `scroll`.
pub fn caretRect(cr_any: *anyopaque, area: Rect, text: []const u8, layout: *const text_area.Layout, cursor: usize, size: f64, scroll: f64) Rect {
    var measurer: CairoMeasure = .{ .cr = cr_any, .size = size };
    const caret = layout.caret(text, cursor, measurer.measure());
    const line_h = lineHeight(cr_any, size);
    return .{ .x = area.x + caret.x, .y = area.y + @as(f64, @floatFromInt(caret.line)) * line_h - scroll, .w = 1, .h = line_h };
}
