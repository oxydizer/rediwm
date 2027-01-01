//! Terminal grid painting, cell metrics, palette and selection text, shared
//! by the Files drawer and RediTerm. Cairo through the shared text
//! rasterizer and font fallback; no host state.
const std = @import("std");
const ui = @import("ui");
const theme = ui.theme;
const shell = ui.cairo;
const c = @import("c_gfx");
const model = @import("model.zig");
const search = @import("search.zig");
const glyphs = @import("glyphs.zig");
const lantern = @import("lantern.zig");
const tc = model.c;
const gpa = @import("memory").gpa;

/// Readable range for a terminal grid, in points. The UI text size is the
/// baseline; RediTerm's zoom is a point delta inside this range.
pub const font_min: f32 = 4;
pub const font_max: f32 = 72;
pub const font_zoom_step: f32 = 1;

pub fn zoomedFontSize(base: f32, delta: f32) f32 {
    return std.math.clamp(base + delta, font_min, font_max);
}

/// Delta after adding `step` points. A zero step returns to the UI text size.
pub fn zoomDelta(base: f32, delta: f32, step: f32) f32 {
    if (step == 0) return 0;
    return std.math.clamp(zoomedFontSize(base, delta) + step, font_min, font_max) - base;
}

pub const Metrics = struct {
    cell_w: f64 = 9,
    cell_h: f64 = 20,
    ascent: f64 = 15,
    /// Point size these cells were measured at. 0 paints at the current UI
    /// text size, which is what the Files drawer passes.
    size: f32 = 0,

    pub fn fontSize(self: Metrics) f32 {
        return if (self.size > 0) self.size else shell.textSize();
    }

    /// The exact shared mono advance and line height at the UI text size.
    pub fn measure(scale: f32) Metrics {
        return measureAt(scale, shell.textSize());
    }

    /// Same measurement at an explicit point size (RediTerm's zoom).
    pub fn measureAt(scale: f32, size: f32) Metrics {
        const vertical = ui.text.verticalMetrics(.mono, size, scale) catch null;
        return .{
            .size = size,
            .cell_w = @max(1, ui.text.measureWidthF("M", .mono, size, scale) catch 9),
            .ascent = if (vertical) |measured| measured.ascent else size,
            .cell_h = @ceil(if (vertical) |measured| measured.ascent + measured.descent + 2 else size + 5),
        };
    }

    pub fn reportCellPixels(self: Metrics, session: *tc.FT, density: f64) void {
        tc.ft_cell_pixels(session, @intFromFloat(@max(1, @round(self.cell_w * density))), @intFromFloat(@max(1, @round(self.cell_h * density))));
    }
};

pub const View = struct {
    /// The grid's area; cells start at its origin and are clipped to it.
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    metrics: Metrics,
    selection: ?model.Selection = null,
    focused: bool,
    /// Draw an outlined cursor while unfocused instead of none.
    hollow_cursor: bool = false,
    /// Animated cursor position within the grid, in logical pixels.
    cursor_position: ?CursorPosition = null,
    /// RediTerm's busy sweep (0..1), drawn in place of the focused cursor.
    busy: ?f32 = null,
    /// Input-method composition, drawn over the cells from the cursor in
    /// place of it; `preedit_caret` is the input method's caret as byte
    /// offsets [begin, end] (null: hidden).
    preedit: []const u8 = "",
    preedit_caret: ?[2]usize = null,
    /// The caller already painted the translucent default background.
    transparent_default_bg: bool = false,
    /// That background's alpha, which the preedit box keeps.
    background_alpha: f32 = 1,
    scheme: Scheme = .system,
    /// Scrollback search. Empty unless RediTerm's find bar is open; the
    /// Files drawer leaves these unset. Matches are painted under a selection.
    find_query: []const u8 = "",
    find_current: ?search.Span = null,
    find_scratch: ?*search.Scratch = null,
    /// RediTerm's lantern cursor, stepped for this frame.
    lantern: ?*const lantern.State = null,
};

pub const CursorPosition = struct { x: f64, y: f64 };

pub const Cursor = struct {
    row: c_int,
    col: c_int,
    shape: c_int,

    pub fn get(session: *tc.FT) ?Cursor {
        var cursor: Cursor = undefined;
        return if (tc.ft_cursor(session, &cursor.row, &cursor.col, &cursor.shape)) cursor else null;
    }

    /// Where the cursor sits in the grid when it is not gliding.
    pub fn rest(self: Cursor, metrics: Metrics) CursorPosition {
        return .{
            .x = @as(f64, @floatFromInt(self.col)) * metrics.cell_w,
            .y = @as(f64, @floatFromInt(self.row)) * metrics.cell_h,
        };
    }

    /// What the focused cursor fills at `position`: a block, an underline or a bar.
    pub fn box(self: Cursor, metrics: Metrics, position: CursorPosition) lantern.Box {
        const underline = self.shape == 2;
        return .{
            .x = position.x,
            .y = position.y + if (underline) metrics.cell_h - 2 else 0,
            .w = if (self.shape == 3) 2 else metrics.cell_w,
            .h = if (underline) 2 else metrics.cell_h,
        };
    }
};

pub const Scheme = enum {
    system,
    light,
    dark,

    pub fn colors(self: Scheme) theme.TerminalPreset {
        return switch (self) {
            .system => .{
                .background = background(),
                .foreground = theme.global.terminal_fg orelse theme.global.window_fg,
                .cursor = theme.global.terminal_cursor orelse theme.shellPalette().caretColor(),
            },
            .light => theme.TerminalPreset.light,
            .dark => theme.TerminalPreset.dark,
        };
    }
};

pub fn applyPalette(session: *tc.FT) void {
    applyScheme(session, .system);
}

pub fn applyScheme(session: *tc.FT, scheme: Scheme) void {
    const tokens = theme.global;
    const colors = scheme.colors();
    setColor(session, tc.FT_DEFAULT_FG, colors.foreground);
    setColor(session, tc.FT_DEFAULT_BG, colors.background);
    setColor(session, tc.FT_CURSOR_COLOR, colors.cursor);
    const names = .{ "black", "red", "green", "yellow", "blue", "magenta", "cyan", "white", "bright_black", "bright_red", "bright_green", "bright_yellow", "bright_blue", "bright_magenta", "bright_cyan", "bright_white" };
    const defaults = [_][3]u8{
        .{ 24, 24, 24 },    .{ 205, 49, 49 },   .{ 13, 188, 121 }, .{ 229, 190, 11 },
        .{ 36, 114, 200 },  .{ 188, 63, 188 },  .{ 17, 168, 205 }, .{ 229, 229, 229 },
        .{ 102, 102, 102 }, .{ 241, 76, 76 },   .{ 35, 209, 139 }, .{ 245, 245, 67 },
        .{ 59, 142, 234 },  .{ 214, 112, 214 }, .{ 41, 184, 219 }, .{ 255, 255, 255 },
    };
    const light_inks = [_][3]u8{
        .{ 24, 24, 24 },  .{ 160, 36, 36 },  .{ 0, 104, 65 },  .{ 120, 88, 0 },
        .{ 24, 78, 155 }, .{ 123, 43, 123 }, .{ 0, 97, 118 },  .{ 87, 87, 87 },
        .{ 93, 93, 93 },  .{ 183, 47, 47 },  .{ 0, 120, 72 },  .{ 130, 91, 0 },
        .{ 31, 94, 174 }, .{ 149, 54, 149 }, .{ 0, 110, 132 }, .{ 106, 106, 106 },
    };
    inline for (names, 0..) |name, i| {
        const override = if (scheme == .system) @field(tokens, "terminal_" ++ name) else null;
        if (override) |color| setColor(session, i, color) else {
            const color = if (scheme == .light) light_inks[i] else defaults[i];
            tc.ft_palette(session, i, color[0], color[1], color[2]);
        }
    }
}

/// The theme's terminal background, as the palette's default background.
pub fn background() [4]f32 {
    return theme.global.terminal_bg orelse theme.global.app_bg;
}

fn setColor(session: *tc.FT, index: c_int, color: [4]f32) void {
    tc.ft_palette(session, index, @intFromFloat(std.math.clamp(color[0], 0, 1) * 255), @intFromFloat(std.math.clamp(color[1], 0, 1) * 255), @intFromFloat(std.math.clamp(color[2], 0, 1) * 255));
}
fn rgb(color: [3]u8) [4]f32 {
    return .{ @as(f32, @floatFromInt(color[0])) / 255, @as(f32, @floatFromInt(color[1])) / 255, @as(f32, @floatFromInt(color[2])) / 255, 1 };
}
fn cellBytes(cell: tc.FT_Cell, buffer: []u8) []const u8 {
    var len: usize = 0;
    for (cell.chars) |char| {
        if (char == 0 or char > 0x10ffff) break;
        var bytes: [4]u8 = undefined;
        const length = std.unicode.utf8Encode(@intCast(char), &bytes) catch continue;
        if (len + length > buffer.len) break;
        @memcpy(buffer[len..][0..length], bytes[0..length]);
        len += length;
    }
    if (len == 0 and buffer.len > 0) {
        buffer[0] = ' ';
        len = 1;
    }
    return buffer[0..len];
}

/// Paints the visible rows, then the cursor. ASCII runs of one style are
/// drawn together; other cells alone, so fallback shaping cannot move later
/// cells. The caller's clip (its damage) is kept, and rows and runs outside
/// it are skipped. Cell edges snap to device pixels, so a partial repaint
/// meets the untouched rows exactly and every clip stays a pixel region.
pub fn paintCells(cr: *c.cairo_t, session: *tc.FT, view: View) void {
    if (view.h <= 0 or view.w <= 0) return;
    c.cairo_save(cr);
    shell.pixelRect(cr, view.x, view.y, view.x + view.w, view.y + view.h);
    c.cairo_clip(cr);
    const clip = shell.ClipRects.read(cr);
    defer clip.deinit();
    const cw = view.metrics.cell_w;
    const ch = view.metrics.cell_h;
    const ascent = view.metrics.ascent;
    const font_size = view.metrics.fontSize();
    const rows = @min(tc.ft_rows(session), @as(i32, @intFromFloat(@ceil(view.h / ch))));
    if (view.find_scratch) |scratch| scratch.invalidate();
    var row: i32 = 0;
    while (row < rows) : (row += 1) {
        const top = view.y + @as(f64, @floatFromInt(row)) * ch;
        const bottom = view.y + @as(f64, @floatFromInt(row + 1)) * ch;
        if (!clip.touches(view.x, top, view.w, bottom - top)) continue;
        var row_marks: [512]u2 = @splat(0);
        const col_count: usize = @intCast(std.math.clamp(tc.ft_cols(session), 0, row_marks.len));
        if (view.find_scratch) |scratch| if (view.find_query.len > 0 and col_count > 0) {
            const line = tc.ft_line(session) - @as(i64, tc.ft_offset(session)) + @as(i64, row);
            search.markRow(gpa, session, view.find_query, line, view.find_current, scratch, row_marks[0..col_count]) catch {};
        };
        var inherit: tc.FT_PlaceholderPrev = std.mem.zeroes(tc.FT_PlaceholderPrev);
        var col: i32 = 0;
        while (col < tc.ft_cols(session)) {
            const pictured = imageAt(session, row, col, &inherit);
            var cell: tc.FT_Cell = undefined;
            if (!tc.ft_cell(session, row, col, &cell)) break;
            if (cell.width == 0) {
                if (pictured) |image| paintImage(cr, view, row, col, image);
                col += 1;
                continue;
            }
            const selected = if (view.selection) |selection| selection.contains(tc.ft_line(session) - tc.ft_offset(session) + row, col) else false;
            const reverse = cell.attrs & tc.FT_REVERSE != 0;
            const foreground = if (reverse) cell.bg else cell.fg;
            const fill = if (reverse) cell.fg else cell.bg;
            const first_col = col;
            const mark = rowMark(row_marks[0..col_count], first_col);
            var bytes: [16384]u8 = undefined;
            var len: usize = 0;
            const ascii_run = pictured == null and cell.width == 1 and cell.chars[0] >= 32 and cell.chars[0] < 127 and cell.chars[1] == 0;
            while (col < tc.ft_cols(session)) {
                if (col != first_col) {
                    const saved = inherit;
                    if (imageAt(session, row, col, &inherit)) |_| {
                        inherit = saved;
                        break;
                    }
                }
                var next: tc.FT_Cell = undefined;
                if (!tc.ft_cell(session, row, col, &next)) break;
                if (next.width == 0) {
                    col += 1;
                    continue;
                }
                const next_selected = if (view.selection) |selection| selection.contains(tc.ft_line(session) - tc.ft_offset(session) + row, col) else false;
                const next_mark = rowMark(row_marks[0..col_count], col);
                if (next.attrs != cell.attrs or !std.mem.eql(u8, &next.fg, &cell.fg) or !std.mem.eql(u8, &next.bg, &cell.bg) or !std.mem.eql(u8, &next.ul, &cell.ul) or selected != next_selected or next_mark != mark) break;
                if (col != first_col and (!ascii_run or next.width != 1 or next.chars[0] < 32 or next.chars[0] >= 127 or next.chars[1] != 0)) break;
                const chunk = cellBytes(next, bytes[len..]);
                len += chunk.len;
                col += @max(1, next.width);
                if (!ascii_run) break;
            }
            const trailing_image = if (cell.width == 2 and first_col + 1 < tc.ft_cols(session))
                imageAt(session, row, first_col + 1, &inherit)
            else
                null;
            const x = view.x + @as(f64, @floatFromInt(first_col)) * cw;
            const right = view.x + @as(f64, @floatFromInt(col)) * cw;
            const y = top;
            const width = right - x;
            if (!clip.touches(x, y, width, bottom - top)) continue;
            if (!view.transparent_default_bg or reverse or cell.attrs & tc.FT_BG_DEFAULT == 0) {
                shell.setSource(cr, rgb(fill));
                shell.pixelRect(cr, x, top, right, bottom);
                c.cairo_fill(cr);
            }
            if (mark != 0) {
                shell.setSource(cr, if (mark == 2) theme.shellPalette().selectionColor() else findMatchColor());
                shell.pixelRect(cr, x, top, right, bottom);
                c.cairo_fill(cr);
            }
            if (selected) {
                shell.setSource(cr, theme.shellPalette().selectionColor());
                shell.pixelRect(cr, x, top, right, bottom);
                c.cairo_fill(cr);
            }
            if (pictured) |image| if (!image.above) paintImage(cr, view, row, first_col, image);
            if (trailing_image) |image| if (!image.above) paintImage(cr, view, row, first_col + 1, image);
            const blank = std.mem.indexOfNone(u8, bytes[0..len], " ") == null;
            // Unicode placeholders contribute a tile without painting a glyph.
            const placeholder = pictured != null and cell.chars[0] == 0x10eeee;
            if (!placeholder and cell.attrs & tc.FT_CONCEAL == 0) {
                const inked = !blank or cell.attrs & (tc.FT_UNDERLINE | tc.FT_STRIKE) != 0;
                const tint = if (view.lantern) |state| if (inked and !colorGlyph(cell))
                    state.tint(row, x - view.x, right - view.x, rgb(foreground), rgb(fill), lanternColor(view.scheme))
                else
                    null else null;
                if (tint) |light| {
                    c.cairo_save(cr);
                    shell.pixelRect(cr, x, top, right, bottom);
                    c.cairo_clip(cr);
                    light.begin(cr);
                }
                defer if (tint) |light| {
                    light.end(cr, view.x);
                    c.cairo_restore(cr);
                };
                shell.setSource(cr, rgb(foreground));
                const shape = cell.width == 1 and cell.chars[1] == 0 and glyphs.handles(cell.chars[0]);
                if (shape) {
                    _ = glyphs.draw(cr, cell.chars[0], x, top, right, bottom, rgb(foreground));
                } else if (!blank) {
                    c.cairo_save(cr);
                    shell.pixelRect(cr, x, top, right, bottom);
                    c.cairo_clip(cr);
                    shell.drawStyledText(cr, bytes[0..len], x, y + ascent, font_size, if (cell.attrs & tc.FT_BOLD != 0) .mono_bold else .mono, cell.attrs & tc.FT_ITALIC != 0);
                    c.cairo_restore(cr);
                }
                if (cell.attrs & tc.FT_UNDERLINE != 0) {
                    paintUnderline(cr, view, cell.attrs, if (cell.attrs & tc.FT_UNDERLINE_COLOR != 0) rgb(cell.ul) else rgb(foreground), x, right, top, bottom);
                }
                if (cell.attrs & tc.FT_STRIKE != 0) {
                    c.cairo_rectangle(cr, x, y + ascent * 0.6, width, 1);
                    c.cairo_fill(cr);
                }
            }
            if (pictured) |image| if (image.above) paintImage(cr, view, row, first_col, image);
            if (trailing_image) |image| if (image.above) paintImage(cr, view, row, first_col + 1, image);
        }
    }
    if (view.lantern) |state| {
        // The light spills over the grid's edge into the window's padding.
        c.cairo_restore(cr);
        state.paintGlow(cr, view.x, view.y, lanternColor(view.scheme));
        c.cairo_save(cr);
        shell.pixelRect(cr, view.x, view.y, view.x + view.w, view.y + view.h);
        c.cairo_clip(cr);
    }
    if (!paintPreedit(cr, session, view)) if (Cursor.get(session)) |cursor| paintCursor(cr, session, view, cursor);
    c.cairo_restore(cr);
    if (view.lantern) |state| state.paintEmbers(cr, view.x, view.y, lanternColor(view.scheme));
}

/// Draw a run's underline in device pixels, within its cells. Curls have
/// one wave per cell. Curls, dots and dashes take their phase from the grid
/// so neighboring runs and partial repaints join without a seam.
fn paintUnderline(cr: *c.cairo_t, view: View, attrs: u16, color: [4]f32, x: f64, right: f64, top: f64, bottom: f64) void {
    const factor: f64 = shell.scaleOf(cr);
    var left = x;
    var upper = top;
    var end = right;
    var lower = bottom;
    var origin = view.x;
    var baseline = top + view.metrics.ascent;
    c.cairo_user_to_device(cr, &left, &upper);
    c.cairo_user_to_device(cr, &end, &lower);
    c.cairo_user_to_device(cr, &origin, &baseline);
    left = @round(left);
    end = @round(end);
    upper = @round(upper);
    lower = @round(lower);
    if (end <= left or lower <= upper) return;
    const size: f64 = view.metrics.fontSize();
    const thickness = @max(1, @round(factor * @max(1, size / 14)));
    const curly = attrs & tc.FT_UNDERLINE_CURLY != 0;
    const period = view.metrics.cell_w * factor;
    // Peak to peak of the curl's center line.
    const wave = @max(2 * thickness, @round(period / 3));
    const height = if (curly) wave + thickness else if (attrs & tc.FT_UNDERLINE_DOUBLE != 0) 3 * thickness else thickness;
    // One logical pixel under the baseline, raised where the cell is too short.
    const y = @max(upper, @min(@round(baseline) + @max(1, @round(factor)), lower - height));

    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_identity_matrix(cr);
    shell.setSource(cr, color);
    if (attrs & (tc.FT_UNDERLINE_DOTTED | tc.FT_UNDERLINE_DASHED) != 0) {
        const length = if (attrs & tc.FT_UNDERLINE_DASHED != 0) 3 * thickness else thickness;
        const step = length + thickness;
        const anchor = @round(origin);
        var mark = anchor + @floor((left - anchor) / step) * step;
        while (mark < end) : (mark += step) {
            const start = @max(left, mark);
            const stop = @min(end, mark + length);
            if (start < stop) c.cairo_rectangle(cr, start, y, stop - start, thickness);
        }
        c.cairo_fill(cr);
        return;
    }
    if (!curly) {
        c.cairo_rectangle(cr, left, y, end - left, thickness);
        if (attrs & tc.FT_UNDERLINE_DOUBLE != 0) c.cairo_rectangle(cr, left, y + 2 * thickness, end - left, thickness);
        c.cairo_fill(cr);
        return;
    }
    c.cairo_rectangle(cr, left, upper, end - left, lower - upper);
    c.cairo_clip(cr);
    const crest = y + thickness / 2;
    const trough = crest + wave;
    const half = period / 2;
    // Bezier handles for a half cosine: 1 - 2/pi of the half period.
    const handle = half * (1 - 2.0 / std.math.pi);
    var cell = @floor((left - origin) / period) - 1;
    const last = @ceil((end - origin) / period) + 1;
    c.cairo_move_to(cr, origin + cell * period, crest);
    while (cell < last) : (cell += 1) {
        const start = origin + cell * period;
        c.cairo_curve_to(cr, start + handle, crest, start + half - handle, trough, start + half, trough);
        c.cairo_curve_to(cr, start + half + handle, trough, start + period - handle, crest, start + period, crest);
    }
    c.cairo_set_line_width(cr, thickness);
    c.cairo_stroke(cr);
}

/// The lantern shines in the cursor's color, or in the theme's accent where
/// the cursor is a gray: that would only smudge the text.
fn lanternColor(scheme: Scheme) [4]f32 {
    const cursor = scheme.colors().cursor;
    const spread = @max(cursor[0], cursor[1], cursor[2]) - @min(cursor[0], cursor[1], cursor[2]);
    return if (spread < 0.1) theme.shellPalette().accent else cursor;
}

/// Emoji bring their own colors, which a tint would flatten to a silhouette.
fn colorGlyph(cell: tc.FT_Cell) bool {
    const char = cell.chars[0];
    if (char >= 0x1f000 and char < 0x20000) return true;
    if (cell.width == 2 and char >= 0x2300 and char < 0x2c00) return true;
    return std.mem.indexOfScalar(u32, &cell.chars, 0xfe0f) != null;
}

fn rowMark(marks: []const u2, col: i32) u2 {
    if (col < 0 or col >= marks.len) return 0;
    return marks[@intCast(col)];
}

fn findMatchColor() [4]f32 {
    const accent = theme.shellPalette().accent;
    return .{ accent[0], accent[1], accent[2], 0.22 };
}

/// The cell [row, col] a preedit starts at: the cursor's, even hidden,
/// while the view is at the bottom of the history.
pub fn preeditCell(session: *tc.FT) ?[2]c_int {
    if (tc.ft_offset(session) != 0) return null;
    var row: c_int = 0;
    var col: c_int = 0;
    var shape: c_int = 0;
    _ = tc.ft_cursor(session, &row, &col, &shape);
    return .{ row, col };
}

/// The composition at the cursor's cell on one row: a box of whole cells
/// over the grid, moved left so its end stays in the grid. A hidden cursor
/// still has a place, so programs that hide it compose too.
fn paintPreedit(cr: *c.cairo_t, session: *tc.FT, view: View) bool {
    if (view.preedit.len == 0 or !view.focused) return false;
    const row, const col = preeditCell(session) orelse return false;
    const cw = view.metrics.cell_w;
    const ch = view.metrics.cell_h;
    const size = view.metrics.fontSize();
    const scale = shell.scaleOf(cr);
    const width = ui.text.measureWidthF(view.preedit, .mono, @floatCast(size), scale) catch return false;
    // Room for a caret after the last character.
    const room: f64 = if (view.preedit_caret != null) 2 else 0;
    const cells = @max(1, @ceil((width + room) / cw));
    const box_w = @min(view.w, cells * cw);
    const x = @max(view.x, @min(view.x + @as(f64, @floatFromInt(col)) * cw, view.x + view.w - box_w));
    const y = view.y + @as(f64, @floatFromInt(row)) * ch;
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    shell.pixelRect(cr, x, y, x + box_w, y + ch);
    c.cairo_clip(cr);
    const colors = view.scheme.colors();
    var fill = colors.background;
    fill[3] = view.background_alpha;
    shell.setSource(cr, fill);
    shell.pixelRect(cr, x, y, x + box_w, y + ch);
    c.cairo_set_operator(cr, c.CAIRO_OPERATOR_SOURCE);
    c.cairo_fill(cr);
    c.cairo_set_operator(cr, c.CAIRO_OPERATOR_OVER);
    const foreground = colors.foreground;
    shell.setSource(cr, foreground);
    shell.drawTextFont(cr, view.preedit, x, y + view.metrics.ascent, size, .mono);
    const underline = y + view.metrics.ascent + 1;
    c.cairo_rectangle(cr, x, underline, width, 1);
    c.cairo_fill(cr);
    const caret = view.preedit_caret orelse return true;
    if (caret[0] > caret[1] or caret[1] > view.preedit.len) return true;
    const begin = x + (ui.text.measureWidthF(view.preedit[0..caret[0]], .mono, @floatCast(size), scale) catch return true);
    shell.setSource(cr, colors.cursor);
    if (caret[0] == caret[1]) {
        c.cairo_rectangle(cr, begin, y, 2, ch);
    } else {
        // The segment being converted, as a heavier underline.
        const end = x + (ui.text.measureWidthF(view.preedit[0..caret[1]], .mono, @floatCast(size), scale) catch return true);
        c.cairo_rectangle(cr, begin, underline, end - begin, 2);
    }
    c.cairo_fill(cr);
    return true;
}

fn imageAt(session: *tc.FT, row: i32, col: i32, prev: *tc.FT_PlaceholderPrev) ?tc.FT_ImageCell {
    var next: tc.FT_PlaceholderPrev = std.mem.zeroes(tc.FT_PlaceholderPrev);
    var image: tc.FT_ImageCell = undefined;
    if (!tc.ft_image_cell(session, row, col, prev, &next, &image)) {
        prev.* = next;
        return null;
    }
    prev.* = next;
    return image;
}

fn paintImage(cr: *c.cairo_t, view: View, row: i32, col: i32, image: tc.FT_ImageCell) void {
    const cw = view.metrics.cell_w;
    const ch = view.metrics.cell_h;
    const x = view.x + @as(f64, @floatFromInt(col)) * cw;
    const y = view.y + @as(f64, @floatFromInt(row)) * ch;
    // Use one transform for the whole placement, including when painting a
    // single damaged cell. Direct placements use one device pixel per pixel.
    var left = view.x + @as(f64, @floatFromInt(col - image.tile_col)) * cw;
    var top = view.y + @as(f64, @floatFromInt(row - image.tile_row)) * ch;
    var right = view.x + @as(f64, @floatFromInt(col - image.tile_col + image.columns)) * cw;
    var bottom = view.y + @as(f64, @floatFromInt(row - image.tile_row + image.rows)) * ch;
    c.cairo_user_to_device(cr, &left, &top);
    c.cairo_user_to_device(cr, &right, &bottom);
    left = @round(left);
    top = @round(top);
    const sw: f64 = @floatFromInt(image.src_w);
    const sh: f64 = @floatFromInt(image.src_h);
    const box_w = @round(right) - left;
    const box_h = @round(bottom) - top;
    const scale = if (image.fit) @min(box_w / sw, box_h / sh) else 1;
    const dw = @max(1, @round(sw * scale));
    const dh = @max(1, @round(sh * scale));
    if (image.fit) {
        left += @floor((box_w - dw) / 2);
        top += @floor((box_h - dh) / 2);
    }
    left += @as(f64, @floatFromInt(image.offset_x));
    top += @as(f64, @floatFromInt(image.offset_y));

    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    shell.pixelRect(cr, x, y, view.x + @as(f64, @floatFromInt(col + 1)) * cw, view.y + @as(f64, @floatFromInt(row + 1)) * ch);
    c.cairo_clip(cr);
    c.cairo_identity_matrix(cr);
    c.cairo_rectangle(cr, left, top, dw, dh);
    c.cairo_clip(cr);
    var x0: f64 = undefined;
    var y0: f64 = undefined;
    var x1: f64 = undefined;
    var y1: f64 = undefined;
    c.cairo_clip_extents(cr, &x0, &y0, &x1, &y1);
    if (x0 >= x1 or y0 >= y1) return;
    const surface = c.cairo_image_surface_create_for_data(@ptrCast(@constCast(image.pixels)), c.CAIRO_FORMAT_ARGB32, image.width, image.height, image.width * 4) orelse return;
    defer c.cairo_surface_destroy(surface);
    const crop = if (image.src_x == 0 and image.src_y == 0 and image.src_w == image.width and image.src_h == image.height)
        surface
    else
        c.cairo_surface_create_for_rectangle(surface, @floatFromInt(image.src_x), @floatFromInt(image.src_y), sw, sh) orelse return;
    defer if (crop != surface) c.cairo_surface_destroy(crop);
    c.cairo_translate(cr, left, top);
    c.cairo_scale(cr, dw / sw, dh / sh);
    c.cairo_set_source_surface(cr, crop, 0, 0);
    if (c.cairo_get_source(cr)) |pattern| {
        c.cairo_pattern_set_extend(pattern, c.CAIRO_EXTEND_PAD);
        c.cairo_pattern_set_filter(pattern, if (dw == sw and dh == sh) c.CAIRO_FILTER_NEAREST else c.CAIRO_FILTER_BILINEAR);
    }
    c.cairo_paint(cr);
}

fn paintCursor(cr: *c.cairo_t, session: *tc.FT, view: View, cursor: Cursor) void {
    if (!view.focused and !view.hollow_cursor) return;
    const cw = view.metrics.cell_w;
    const ch = view.metrics.cell_h;
    const rest = cursor.rest(view.metrics);
    const position = if (view.focused) view.cursor_position orelse rest else rest;
    const x = view.x + position.x;
    const y = view.y + position.y;
    shell.setSource(cr, view.scheme.colors().cursor);
    if (!view.focused) {
        c.cairo_set_line_width(cr, 1);
        c.cairo_rectangle(cr, x + 0.5, y + 0.5, cw - 1, ch - 1);
        c.cairo_stroke(cr);
        return;
    }
    if (view.busy) |phase| return paintBusyCursor(cr, session, view, cursor.shape, position, phase);

    const box = cursor.box(view.metrics, position);
    c.cairo_rectangle(cr, view.x + box.x, view.y + box.y, box.w, box.h);
    c.cairo_fill(cr);
    if (cursor.shape == 1) paintBlockGlyphs(cr, session, view, position);
}

/// The fill pours in from the top during the first half of `phase` and drains
/// out through the bottom during the second. An outline marks the cell while
/// it is empty; a bar cursor keeps its width over a faint track instead.
fn paintBusyCursor(cr: *c.cairo_t, session: *tc.FT, view: View, shape: c_int, position: CursorPosition, phase: f32) void {
    const cell_h = view.metrics.cell_h;
    const bar = shape == 3;
    const width = if (bar) 2 else view.metrics.cell_w;
    const x = view.x + position.x;
    const y = view.y + position.y;
    const color = view.scheme.colors().cursor;
    if (bar) {
        shell.setSource(cr, .{ color[0], color[1], color[2], color[3] * 0.35 });
        shell.pixelRect(cr, x, y, x + width, y + cell_h);
        c.cairo_fill(cr);
        shell.setSource(cr, color);
    } else {
        c.cairo_set_line_width(cr, 1);
        c.cairo_rectangle(cr, x + 0.5, y + 0.5, width - 1, cell_h - 1);
        c.cairo_stroke(cr);
    }
    const top = y + cell_h * @max(0, 2 * @as(f64, phase) - 1);
    const bottom = y + cell_h * @min(1, 2 * @as(f64, phase));
    if (bottom <= top) return;
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    shell.pixelRect(cr, x, top, x + width, bottom);
    c.cairo_clip_preserve(cr);
    c.cairo_fill(cr);
    // A glyph under the fill stays readable, as under a block cursor.
    if (!bar) paintBlockGlyphs(cr, session, view, position);
}

fn paintBlockGlyphs(cr: *c.cairo_t, session: *tc.FT, view: View, position: CursorPosition) void {
    const cw = view.metrics.cell_w;
    const ch = view.metrics.cell_h;
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_rectangle(cr, view.x + position.x, view.y + position.y, cw, ch);
    c.cairo_clip(cr);

    // A moving block can cover parts of two rows and two columns. Redraw
    // their glyphs at the grid baseline, including an overlapping wide cell.
    const first_col: i32 = @max(0, @as(i32, @intFromFloat(@floor(position.x / cw))) - 1);
    const end_col: i32 = @min(tc.ft_cols(session), @as(i32, @intFromFloat(@ceil((position.x + cw) / cw))));
    const end_row: i32 = @min(tc.ft_rows(session), @as(i32, @intFromFloat(@ceil((position.y + ch) / ch))));
    var row: i32 = @intFromFloat(@floor(position.y / ch));
    const grid_background = view.scheme.colors().background;
    shell.setSource(cr, grid_background);
    while (row < end_row) : (row += 1) {
        const top = view.y + @as(f64, @floatFromInt(row)) * ch;
        c.cairo_save(cr);
        c.cairo_rectangle(cr, view.x + position.x, top, cw, ch);
        c.cairo_clip(cr);
        var col = first_col;
        while (col < end_col) : (col += 1) {
            var cell: tc.FT_Cell = undefined;
            if (!tc.ft_cell(session, row, col, &cell) or cell.width == 0 or cell.chars[0] == 0 or cell.attrs & tc.FT_CONCEAL != 0) continue;
            var text: [24]u8 = undefined;
            const pen = view.x + @as(f64, @floatFromInt(col)) * cw;
            if (cell.width == 1 and cell.chars[1] == 0 and glyphs.draw(cr, cell.chars[0], pen, top, pen + cw, top + ch, grid_background)) continue;
            shell.drawStyledText(cr, cellBytes(cell, &text), pen, top + view.metrics.ascent, view.metrics.fontSize(), if (cell.attrs & tc.FT_BOLD != 0) .mono_bold else .mono, cell.attrs & tc.FT_ITALIC != 0);
        }
        c.cairo_restore(cr);
    }
}

/// The selected text, rows joined by newlines unless they wrapped, trailing
/// blanks trimmed. Bounded to the 1 MiB clipboard limit.
pub fn selectionText(allocator: std.mem.Allocator, session: *tc.FT, selection: model.Selection) ![]u8 {
    const ends = selection.ordered();
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(allocator);
    var line = @max(ends[0].line, tc.ft_line(session) - tc.ft_history(session));
    const last_line = @min(ends[1].line, tc.ft_line(session) + tc.ft_rows(session) - 1);
    while (line <= last_line) : (line += 1) {
        const start = if (line == ends[0].line) ends[0].col else 0;
        const end = if (line == ends[1].line) ends[1].col else tc.ft_cols(session);
        const begin = bytes.items.len;
        var text_end = begin;
        var col = start;
        while (col < end) : (col += 1) {
            var cell: tc.FT_Cell = undefined;
            if (!tc.ft_cell_at(session, line, col, &cell) or cell.width == 0) continue;
            if (cell.chars[0] == 0) {
                try bytes.append(allocator, ' ');
            } else {
                for (cell.chars) |char| {
                    if (char == 0 or char == std.math.maxInt(u32)) break;
                    var encoded: [4]u8 = undefined;
                    const len = std.unicode.utf8Encode(@intCast(char), &encoded) catch continue;
                    try bytes.appendSlice(allocator, encoded[0..len]);
                }
                text_end = bytes.items.len;
            }
            if (bytes.items.len > 1024 * 1024 - 32) return error.TooLarge;
        }
        if (!tc.ft_wrapped_at(session, line)) {
            while (bytes.items.len > begin and bytes.items[bytes.items.len - 1] == ' ') _ = bytes.pop();
            if (line < last_line) try bytes.append(allocator, '\n');
        } else if (line < last_line) bytes.shrinkRetainingCapacity(text_end);
    }
    return bytes.toOwnedSlice(allocator);
}
