//! A colour picker: a saturation/value square for the current hue, a hue
//! strip, an opacity strip, the colour before and after (click "before" to go
//! back) and a row of suggested colours. Like the other standalone widgets
//! the host owns the state (`Picker`), lays it out in a box (`Layout.of`),
//! routes the pointer (`press`, `drag`, `release`) and keys (`key`), and
//! paints it with Cairo (`paint`). `Layout.hex` is the box for a hex field:
//! the host puts its shared text field there (no control is hand-drawn),
//! shows `formatHex` of the colour and feeds typed text through `parseHex`
//! and `set`. Colours are straight RGBA.
const std = @import("std");
const c = @import("c_gfx");
const cairo = @import("../cairo.zig");
const theme = @import("../theme.zig");

pub const Rgba = [4]f32;

/// Hue in turns (0..1), saturation, value, alpha: each 0..1.
pub const Hsva = struct { h: f32, s: f32, v: f32, a: f32 };

pub fn toHsva(color: Rgba) Hsva {
    const r = std.math.clamp(color[0], 0, 1);
    const g = std.math.clamp(color[1], 0, 1);
    const b = std.math.clamp(color[2], 0, 1);
    const high = @max(r, @max(g, b));
    const low = @min(r, @min(g, b));
    const span = high - low;
    var hue: f32 = 0;
    if (span > 0) {
        if (high == r) {
            hue = @mod((g - b) / span, 6);
        } else if (high == g) {
            hue = (b - r) / span + 2;
        } else hue = (r - g) / span + 4;
        hue /= 6;
    }
    return .{ .h = hue, .s = if (high > 0) span / high else 0, .v = high, .a = std.math.clamp(color[3], 0, 1) };
}

pub fn toRgba(value: Hsva) Rgba {
    const h = @mod(value.h, 1) * 6;
    const chroma = value.v * value.s;
    const x = chroma * (1 - @abs(@mod(h, 2) - 1));
    const m = value.v - chroma;
    const rgb: [3]f32 = switch (@as(u3, @intFromFloat(@min(@floor(h), 5)))) {
        0 => .{ chroma, x, 0 },
        1 => .{ x, chroma, 0 },
        2 => .{ 0, chroma, x },
        3 => .{ 0, x, chroma },
        4 => .{ x, 0, chroma },
        else => .{ chroma, 0, x },
    };
    return .{ rgb[0] + m, rgb[1] + m, rgb[2] + m, value.a };
}

/// The part of the picker under the pointer or with keyboard focus.
pub const Part = enum { square, hue, alpha, before, suggestion };

/// Most suggested colours a row holds.
pub const max_suggestions = 10;

pub const Picker = struct {
    hsva: Hsva = .{ .h = 0, .s = 0, .v = 0, .a = 1 },
    /// The colour when the picker opened, shown as "before".
    before: Rgba = .{ 0, 0, 0, 1 },
    /// The part being dragged.
    dragging: ?Part = null,
    /// The part arrow keys adjust.
    focus: Part = .square,

    pub fn init(start: Rgba) Picker {
        return .{ .hsva = toHsva(start), .before = start };
    }

    pub fn color(self: Picker) Rgba {
        return toRgba(self.hsva);
    }

    /// Follows a colour set elsewhere (typed), keeping the hue of greys.
    pub fn set(self: *Picker, value: Rgba) void {
        if (std.meta.eql(toRgba(self.hsva), value)) return;
        const next = toHsva(value);
        self.hsva = .{ .h = if (next.s > 0 and next.v > 0) next.h else self.hsva.h, .s = if (next.v > 0) next.s else self.hsva.s, .v = next.v, .a = next.a };
    }

    /// A press at (`x`, `y`). Returns whether the colour changed.
    pub fn press(self: *Picker, layout: Layout, x: f32, y: f32, suggestions: []const Rgba) bool {
        const part = layout.partAt(x, y, suggestions.len) orelse return false;
        self.focus = part;
        switch (part) {
            .square, .hue, .alpha => {
                self.dragging = part;
                return self.drag(layout, x, y);
            },
            .before => return self.take(self.before),
            .suggestion => {
                const index = layout.suggestionAt(x, y, suggestions.len) orelse return false;
                // A suggestion keeps the current opacity.
                var picked = suggestions[index];
                picked[3] = self.hsva.a;
                return self.take(picked);
            },
        }
    }

    /// Pointer motion while pressed. Returns whether the colour changed.
    pub fn drag(self: *Picker, layout: Layout, x: f32, y: f32) bool {
        const part = self.dragging orelse return false;
        const old = self.hsva;
        switch (part) {
            .square => {
                self.hsva.s = fraction(x, layout.square.x, layout.square.w);
                self.hsva.v = 1 - fraction(y, layout.square.y, layout.square.h);
            },
            .hue => self.hsva.h = @min(fraction(x, layout.hue.x, layout.hue.w), 0.9999),
            .alpha => self.hsva.a = fraction(x, layout.alpha.x, layout.alpha.w),
            else => {},
        }
        return !std.meta.eql(old, self.hsva);
    }

    pub fn release(self: *Picker) void {
        self.dragging = null;
    }

    pub const Key = enum { left, right, up, down, tab, back_tab };

    /// Arrow keys nudge the focused part (`fine`, Shift, by a tenth);
    /// Tab moves between the square, hue and opacity. Returns whether the
    /// colour changed.
    pub fn key(self: *Picker, k: Key, fine: bool) bool {
        const parts = [_]Part{ .square, .hue, .alpha };
        switch (k) {
            .tab, .back_tab => {
                const index = std.mem.indexOfScalar(Part, &parts, self.focus) orelse 0;
                self.focus = parts[if (k == .tab) (index + 1) % parts.len else (index + parts.len - 1) % parts.len];
                return false;
            },
            else => {},
        }
        const step: f32 = if (fine) 0.002 else 0.02;
        const sign: f32 = if (k == .left or k == .down) -1 else 1;
        const old = self.hsva;
        switch (self.focus) {
            .square => if (k == .left or k == .right) {
                self.hsva.s = std.math.clamp(self.hsva.s + sign * step, 0, 1);
            } else {
                self.hsva.v = std.math.clamp(self.hsva.v + sign * step, 0, 1);
            },
            .hue => self.hsva.h = @mod(self.hsva.h + sign * step, 1),
            .alpha => self.hsva.a = std.math.clamp(self.hsva.a + sign * step, 0, 1),
            else => {},
        }
        return !std.meta.eql(old, self.hsva);
    }

    fn take(self: *Picker, value: Rgba) bool {
        const old = self.hsva;
        self.set(value);
        return !std.meta.eql(old, self.hsva);
    }
};

fn fraction(at: f32, start: f32, length: f32) f32 {
    if (length <= 0) return 0;
    return std.math.clamp((at - start) / length, 0, 1);
}

pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn contains(self: Rect, x: f32, y: f32) bool {
        return x >= self.x and x < self.x + self.w and y >= self.y and y < self.y + self.h;
    }
};

/// Where each part sits in the picker's box.
pub const Layout = struct {
    box: Rect,
    square: Rect,
    hue: Rect,
    alpha: Rect,
    before: Rect,
    after: Rect,
    /// Where the host's hex field goes, beside before/after.
    hex: Rect,
    /// A row of its own; as many chips as fit are shown.
    suggestions: Rect,

    pub const padding: f32 = 12;
    pub const strip_height: f32 = 14;
    pub const gap: f32 = 10;
    pub const chip: f32 = 20;
    /// The box a picker is laid out best in, logical px.
    pub const preferred_width: f32 = 264;
    pub const preferred_height: f32 = 318;

    pub fn of(box: Rect) Layout {
        const inner_w = box.w - 2 * padding;
        const bottom_h: f32 = 30;
        const square_h = @max(40, box.h - 2 * padding - 2 * (strip_height + gap) - gap - bottom_h - gap - chip);
        const square: Rect = .{ .x = box.x + padding, .y = box.y + padding, .w = inner_w, .h = square_h };
        const hue: Rect = .{ .x = square.x, .y = square.y + square.h + gap, .w = inner_w, .h = strip_height };
        const alpha: Rect = .{ .x = square.x, .y = hue.y + strip_height + gap, .w = inner_w, .h = strip_height };
        const row_y = alpha.y + strip_height + gap;
        const half: f32 = 30;
        return .{
            .box = box,
            .square = square,
            .hue = hue,
            .alpha = alpha,
            .before = .{ .x = square.x, .y = row_y, .w = half, .h = bottom_h },
            .after = .{ .x = square.x + half, .y = row_y, .w = half, .h = bottom_h },
            .hex = .{ .x = square.x + 2 * half + gap, .y = row_y, .w = inner_w - 2 * half - gap, .h = bottom_h },
            .suggestions = .{ .x = square.x, .y = row_y + bottom_h + gap, .w = inner_w, .h = chip },
        };
    }

    pub const chip_gap: f32 = 4;

    /// How many of `count` suggestions are shown: never more than fit
    /// side by side without overlapping.
    pub fn shown(self: Layout, count: usize) usize {
        const fit: usize = @intFromFloat(@max(0, @floor((self.suggestions.w + chip_gap) / (chip + chip_gap))));
        return @min(count, max_suggestions, fit);
    }

    pub fn suggestionRect(self: Layout, index: usize) Rect {
        return .{ .x = self.suggestions.x + @as(f32, @floatFromInt(index)) * (chip + chip_gap), .y = self.suggestions.y, .w = chip, .h = chip };
    }

    pub fn suggestionAt(self: Layout, x: f32, y: f32, count: usize) ?usize {
        for (0..self.shown(count)) |index| if (self.suggestionRect(index).contains(x, y)) return index;
        return null;
    }

    pub fn partAt(self: Layout, x: f32, y: f32, suggestions: usize) ?Part {
        // A little slack round the strips, so their ends are easy to reach.
        const slack: Rect = .{ .x = self.square.x - 6, .y = self.square.y - 6, .w = self.square.w + 12, .h = self.square.h + 12 };
        if (slack.contains(x, y)) return .square;
        if (grow(self.hue, 6).contains(x, y)) return .hue;
        if (grow(self.alpha, 6).contains(x, y)) return .alpha;
        if (self.before.contains(x, y)) return .before;
        if (self.suggestionAt(x, y, suggestions) != null) return .suggestion;
        return null;
    }
};

fn grow(rect: Rect, by: f32) Rect {
    return .{ .x = rect.x - by, .y = rect.y - by / 2, .w = rect.w + 2 * by, .h = rect.h + by };
}

/// Paints the picker in `layout` with the theme `pal` (its card, borders and
/// focus ring).
pub fn paint(cr: *c.cairo_t, layout: Layout, picker: Picker, suggestions: []const Rgba, pal: theme.Theme, focused: bool) void {
    const radius = pal.radius;
    const card = pal.popup_bg orelse pal.app_bg;
    const edge = pal.popup_border orelse pal.app_divider;
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    // Card.
    cairo.roundedPath(cr, layout.box.x, layout.box.y, layout.box.w, layout.box.h, pal.radius_lg);
    cairo.setSource(cr, card);
    c.cairo_fill_preserve(cr);
    cairo.setSource(cr, edge);
    c.cairo_set_line_width(cr, 1);
    c.cairo_stroke(cr);

    const hsva = picker.hsva;
    const current = picker.color();
    // Square: the hue, whitened to the left, darkened to the bottom.
    const sq = layout.square;
    cairo.roundedPath(cr, sq.x, sq.y, sq.w, sq.h, radius);
    c.cairo_save(cr);
    c.cairo_clip(cr);
    const pure = toRgba(.{ .h = hsva.h, .s = 1, .v = 1, .a = 1 });
    c.cairo_set_source_rgb(cr, pure[0], pure[1], pure[2]);
    c.cairo_paint(cr);
    gradient(cr, sq.x, sq.y, sq.x + sq.w, sq.y, .{ 1, 1, 1, 1 }, .{ 1, 1, 1, 0 });
    gradient(cr, sq.x, sq.y, sq.x, sq.y + sq.h, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 1 });
    c.cairo_restore(cr);
    outline(cr, sq, radius, pal, focused and picker.focus == .square);
    marker(cr, sq.x + hsva.s * sq.w, sq.y + (1 - hsva.v) * sq.h, current);

    // Hue strip.
    const hue = layout.hue;
    {
        const pattern = c.cairo_pattern_create_linear(hue.x, 0, hue.x + hue.w, 0) orelse return;
        defer c.cairo_pattern_destroy(pattern);
        for (0..7) |i| {
            const at: f32 = @as(f32, @floatFromInt(i)) / 6;
            const stop = toRgba(.{ .h = @min(at, 0.9999), .s = 1, .v = 1, .a = 1 });
            c.cairo_pattern_add_color_stop_rgb(pattern, at, stop[0], stop[1], stop[2]);
        }
        cairo.roundedPath(cr, hue.x, hue.y, hue.w, hue.h, hue.h / 2);
        c.cairo_set_source(cr, pattern);
        c.cairo_fill(cr);
    }
    outline(cr, hue, hue.h / 2, pal, focused and picker.focus == .hue);
    marker(cr, hue.x + hsva.h * hue.w, hue.y + hue.h / 2, pure);

    // Opacity strip over a checkerboard.
    const alpha = layout.alpha;
    cairo.roundedPath(cr, alpha.x, alpha.y, alpha.w, alpha.h, alpha.h / 2);
    c.cairo_save(cr);
    c.cairo_clip(cr);
    checker(cr, alpha, pal);
    gradient(cr, alpha.x, 0, alpha.x + alpha.w, 0, .{ current[0], current[1], current[2], 0 }, .{ current[0], current[1], current[2], 1 });
    c.cairo_restore(cr);
    outline(cr, alpha, alpha.h / 2, pal, focused and picker.focus == .alpha);
    marker(cr, alpha.x + hsva.a * alpha.w, alpha.y + alpha.h / 2, current);

    // Before | after.
    for ([_]Rect{ layout.before, layout.after }, [_]Rgba{ picker.before, current }) |rect, value| {
        c.cairo_save(cr);
        c.cairo_rectangle(cr, rect.x, rect.y, rect.w, rect.h);
        c.cairo_clip(cr);
        cairo.roundedPath(cr, layout.before.x, layout.before.y, layout.before.w + layout.after.w, layout.before.h, radius);
        c.cairo_clip(cr);
        checker(cr, rect, pal);
        cairo.setSource(cr, value);
        c.cairo_paint(cr);
        c.cairo_restore(cr);
    }
    outline(cr, .{ .x = layout.before.x, .y = layout.before.y, .w = layout.before.w + layout.after.w, .h = layout.before.h }, radius, pal, false);

    // Suggestions.
    for (suggestions[0..layout.shown(suggestions.len)], 0..) |suggestion, index| {
        const rect = layout.suggestionRect(index);
        cairo.roundedPath(cr, rect.x, rect.y, rect.w, rect.h, rect.w / 2);
        cairo.setSource(cr, .{ suggestion[0], suggestion[1], suggestion[2], 1 });
        c.cairo_fill_preserve(cr);
        cairo.setSource(cr, edge);
        c.cairo_set_line_width(cr, 1);
        c.cairo_stroke(cr);
    }
}

/// `#rrggbb`, or `#rrggbbaa` when not opaque.
pub fn formatHex(value: Rgba, buf: *[9]u8) []const u8 {
    const digits = "0123456789abcdef";
    var opaque_value = true;
    buf[0] = '#';
    for (value, 0..) |part, i| {
        const byte: u8 = @intFromFloat(@round(std.math.clamp(part, 0, 1) * 255));
        if (i == 3) opaque_value = byte == 255;
        buf[1 + 2 * i] = digits[byte >> 4];
        buf[2 + 2 * i] = digits[byte & 15];
    }
    return if (opaque_value) buf[0..7] else buf[0..9];
}

/// A typed hex colour: `#rgb`, `#rgba`, `#rrggbb` or `#rrggbbaa`, the `#`
/// optional, spaces around ignored. Null until it is one.
pub fn parseHex(text: []const u8) ?Rgba {
    var digits = std.mem.trim(u8, text, " \t");
    if (digits.len > 0 and digits[0] == '#') digits = digits[1..];
    const short = digits.len == 3 or digits.len == 4;
    if (!short and digits.len != 6 and digits.len != 8) return null;
    var out: Rgba = .{ 0, 0, 0, 1 };
    const channels = if (short) digits.len else digits.len / 2;
    for (0..channels) |i| {
        const byte: u8 = if (short) blk: {
            const nibble = std.fmt.charToDigit(digits[i], 16) catch return null;
            break :blk nibble * 17;
        } else std.fmt.parseInt(u8, digits[2 * i .. 2 * i + 2], 16) catch return null;
        out[i] = @as(f32, @floatFromInt(byte)) / 255;
    }
    return out;
}

fn gradient(cr: *c.cairo_t, x0: f32, y0: f32, x1: f32, y1: f32, from: Rgba, to: Rgba) void {
    const pattern = c.cairo_pattern_create_linear(x0, y0, x1, y1) orelse return;
    defer c.cairo_pattern_destroy(pattern);
    c.cairo_pattern_add_color_stop_rgba(pattern, 0, from[0], from[1], from[2], from[3]);
    c.cairo_pattern_add_color_stop_rgba(pattern, 1, to[0], to[1], to[2], to[3]);
    c.cairo_set_source(cr, pattern);
    c.cairo_paint(cr);
}

/// The checkerboard behind translucent colours, in the popup's own colours.
fn checker(cr: *c.cairo_t, rect: Rect, pal: theme.Theme) void {
    const cell: f32 = 6;
    cairo.setSource(cr, pal.popup_bg orelse pal.app_bg);
    c.cairo_rectangle(cr, rect.x, rect.y, rect.w, rect.h);
    c.cairo_fill(cr);
    var dim = pal.window_dim;
    dim[3] *= 0.45;
    cairo.setSource(cr, dim);
    var row: f32 = 0;
    while (row * cell < rect.h) : (row += 1) {
        var column: f32 = 0;
        while (column * cell < rect.w) : (column += 1) {
            if (@mod(row + column, 2) == 0) c.cairo_rectangle(cr, rect.x + column * cell, rect.y + row * cell, cell, cell);
        }
    }
    c.cairo_fill(cr);
}

fn outline(cr: *c.cairo_t, rect: Rect, radius: f32, pal: theme.Theme, focused: bool) void {
    cairo.roundedPath(cr, rect.x, rect.y, rect.w, rect.h, radius);
    cairo.setSource(cr, if (focused) pal.accent else pal.popup_border orelse pal.app_divider);
    c.cairo_set_line_width(cr, if (focused) 2 else 1);
    c.cairo_stroke(cr);
}

/// A ring showing `value`, white with a dark edge so it reads on any colour.
fn marker(cr: *c.cairo_t, x: f32, y: f32, value: Rgba) void {
    c.cairo_new_path(cr);
    c.cairo_arc(cr, x, y, 7, 0, 2 * std.math.pi);
    c.cairo_set_source_rgba(cr, value[0], value[1], value[2], 1);
    c.cairo_fill_preserve(cr);
    c.cairo_set_source_rgba(cr, 1, 1, 1, 1);
    c.cairo_set_line_width(cr, 2.5);
    c.cairo_stroke_preserve(cr);
    c.cairo_set_source_rgba(cr, 0, 0, 0, 0.45);
    c.cairo_set_line_width(cr, 1);
    c.cairo_new_path(cr);
    c.cairo_arc(cr, x, y, 8.5, 0, 2 * std.math.pi);
    c.cairo_stroke(cr);
}

test "HSV and RGB round-trip" {
    const samples = [_]Rgba{ .{ 1, 0, 0, 1 }, .{ 0.2, 0.6, 0.4, 0.5 }, .{ 0.9, 0.9, 0.2, 1 }, .{ 0.1, 0.2, 0.95, 0.25 }, .{ 0.5, 0.5, 0.5, 1 }, .{ 0, 0, 0, 0 } };
    for (samples) |sample| {
        const back = toRgba(toHsva(sample));
        for (sample, back) |want, got| try std.testing.expectApproxEqAbs(want, got, 0.0001);
    }
    try std.testing.expectApproxEqAbs(@as(f32, 1.0 / 3.0), toHsva(.{ 0, 1, 0, 1 }).h, 0.0001);
}

test "pressing and dragging the square, hue and opacity" {
    var picker = Picker.init(.{ 1, 0, 0, 1 });
    const layout = Layout.of(.{ .x = 0, .y = 0, .w = Layout.preferred_width, .h = Layout.preferred_height });
    const sq = layout.square;
    // Top left of the square is white, bottom is black.
    try std.testing.expect(picker.press(layout, sq.x, sq.y, &.{}));
    try std.testing.expectApproxEqAbs(@as(f32, 1), picker.color()[1], 0.001);
    try std.testing.expect(picker.drag(layout, sq.x + sq.w, sq.y + sq.h));
    try std.testing.expectApproxEqAbs(@as(f32, 0), picker.color()[0], 0.001);
    picker.release();
    try std.testing.expect(!picker.drag(layout, 0, 0));
    // Back to full red, then the hue strip turns it.
    _ = picker.press(layout, sq.x + sq.w, sq.y, &.{});
    picker.release();
    _ = picker.press(layout, layout.hue.x + layout.hue.w / 3, layout.hue.y + 4, &.{});
    picker.release();
    try std.testing.expectApproxEqAbs(@as(f32, 1), picker.color()[1], 0.01);
    _ = picker.press(layout, layout.alpha.x + layout.alpha.w / 2, layout.alpha.y + 4, &.{});
    picker.release();
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), picker.color()[3], 0.01);
    // A suggestion keeps the opacity; "before" restores everything.
    const suggestions = [_]Rgba{ .{ 0, 0, 1, 1 }, .{ 1, 1, 0, 1 } };
    const chip = layout.suggestionRect(1);
    try std.testing.expect(picker.press(layout, chip.x + 4, chip.y + 4, &suggestions));
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), picker.color()[3], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 1), picker.color()[1], 0.001);
    try std.testing.expect(picker.press(layout, layout.before.x + 4, layout.before.y + 4, &suggestions));
    try std.testing.expect(std.meta.eql(picker.color(), [4]f32{ 1, 0, 0, 1 }));
}

test "keys nudge the focused part and a typed grey keeps the hue" {
    var picker = Picker.init(.{ 0, 0, 1, 1 });
    try std.testing.expect(picker.key(.down, false));
    try std.testing.expect(picker.color()[2] < 1);
    _ = picker.key(.tab, false);
    try std.testing.expectEqual(Part.hue, picker.focus);
    _ = picker.key(.back_tab, false);
    _ = picker.key(.back_tab, false);
    try std.testing.expectEqual(Part.alpha, picker.focus);
    try std.testing.expect(picker.key(.left, true));
    try std.testing.expectApproxEqAbs(@as(f32, 0.998), picker.color()[3], 0.0001);
    const hue = picker.hsva.h;
    picker.set(.{ 0.5, 0.5, 0.5, 1 });
    try std.testing.expectEqual(hue, picker.hsva.h);
}

test "hex text round-trips and short forms expand" {
    var buf: [9]u8 = undefined;
    try std.testing.expectEqualStrings("#ff8000", formatHex(.{ 1, 128.0 / 255.0, 0, 1 }, &buf));
    try std.testing.expectEqualStrings("#ff800080", formatHex(.{ 1, 128.0 / 255.0, 0, 128.0 / 255.0 }, &buf));
    try std.testing.expect(std.meta.eql(parseHex(" #ff800080 ").?, [4]f32{ 1, 128.0 / 255.0, 0, 128.0 / 255.0 }));
    try std.testing.expect(std.meta.eql(parseHex("f80").?, [4]f32{ 1, 136.0 / 255.0, 0, 1 }));
    try std.testing.expectEqual(@as(f32, 0), parseHex("#0000").?[3]);
    for ([_][]const u8{ "", "#", "#ff00f", "#gg0000", "#ff00000" }) |bad| try std.testing.expect(parseHex(bad) == null);
}

test "suggestions never overlap, and the hex box is clear of everything else" {
    const layout = Layout.of(.{ .x = 0, .y = 0, .w = Layout.preferred_width, .h = Layout.preferred_height });
    try std.testing.expectEqual(@as(usize, max_suggestions), layout.shown(max_suggestions));
    const narrow = Layout.of(.{ .x = 0, .y = 0, .w = 160, .h = Layout.preferred_height });
    const shown = narrow.shown(max_suggestions);
    try std.testing.expect(shown < max_suggestions);
    const last = narrow.suggestionRect(shown - 1);
    try std.testing.expect(last.x + last.w <= narrow.suggestions.x + narrow.suggestions.w);
    for (0..shown - 1) |i| try std.testing.expect(narrow.suggestionRect(i).x + Layout.chip < narrow.suggestionRect(i + 1).x);
    const hex = layout.hex;
    try std.testing.expect(hex.x >= layout.after.x + layout.after.w and hex.x + hex.w <= layout.box.x + layout.box.w);
    try std.testing.expect(layout.suggestions.y >= hex.y + hex.h);
    try std.testing.expect(layout.suggestions.y + layout.suggestions.h <= layout.box.y + layout.box.h);
    try std.testing.expectEqual(@as(?Part, null), layout.partAt(hex.x + hex.w / 2, hex.y + hex.h / 2, 0));
}

test "the picker paints" {
    const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, 280, 300).?;
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface).?;
    defer c.cairo_destroy(cr);
    const layout = Layout.of(.{ .x = 8, .y = 8, .w = Layout.preferred_width, .h = Layout.preferred_height });
    paint(cr, layout, Picker.init(.{ 0.2, 0.5, 0.9, 0.7 }), &.{ .{ 1, 0, 0, 1 }, .{ 0, 1, 0, 1 } }, .{}, true);
    try std.testing.expectEqual(@as(c_int, 0), @as(c_int, @intCast(c.cairo_status(cr))));
}
