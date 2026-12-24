// The shell's one text-field look, modeled on the start menu's search box:
// a rounded frame, an optional leading icon and an optional trailing
// accessory, all from `theme` tokens. The content is drawn by the caller into
// `Layout.text` — the widget tree's `.text_input` (paint.zig, with the
// dispatcher's animated caret) or a secret (`paintSecret`) — so screens laid
// out by hand, like the lock and the polkit dialog, share the look without
// joining a widget tree.
const std = @import("std");
const layout = @import("../layout.zig");
const theme = @import("../theme.zig");
const Renderer = @import("../paint.zig").Renderer;
const secret_input = @import("secret_input.zig");

pub const Rect = @import("../paint.zig").ClipRect;

pub const Size = enum { md, lg };

/// `.reveal` is a password's show/hide eye. Its click is the caller's to
/// handle: hit test `Layout.trailing`. `.accessory` reserves the same slot
/// for a caller-provided child widget, such as a search field's clear button.
pub const Trailing = enum { none, reveal, accessory };

pub const Options = struct {
    size: Size = .md,
    horizontal_padding: ?f32 = null,
    /// Draws a hidden secret as circles of this size and pitch instead of
    /// bullet glyphs. The caret and hint stay at the field's font size.
    secret_dots: ?secret_input.Dots = null,
    /// None by default; `.search` for search boxes.
    leading_icon: ?layout.IconId = null,
    leading_icon_size: ?f32 = null,
    leading_icon_color: ?[4]f32 = null,
    trailing: Trailing = .none,
};

pub const State = struct {
    focused: bool = false,
    trace_phase: ?f32 = null,
    trace_strength: f32 = 1,
    disabled: bool = false,
    invalid: bool = false,
    /// A secret is shown in the clear, and the `.reveal` eye is open.
    revealed: bool = false,
    /// Keyboard focus on the trailing accessory rather than the text.
    trailing_focused: bool = false,
    /// The caller draws the caret itself (an animated overlay) at
    /// `Layout.caret`; the painter only reports where it goes.
    external_caret: bool = false,
};

pub const Metrics = struct {
    height: f32,
    font_size: f32,
    /// Frame edge to the leading icon (or to the text without one), and to
    /// the text's right end.
    pad: f32,
    icon: f32,
    /// Leading icon's right edge to the text.
    icon_gap: f32,
    /// Side of the trailing accessory's square.
    trailing: f32,
    radius: f32,
};

pub fn metrics(size: Size, tokens: theme.Theme) Metrics {
    return switch (size) {
        .md => .{ .height = 44, .font_size = tokens.font_size, .pad = 12, .icon = 16, .icon_gap = 20, .trailing = 32, .radius = tokens.field_radius },
        .lg => .{ .height = 56, .font_size = tokens.font_size + 5, .pad = 16, .icon = 20, .icon_gap = 14, .trailing = 40, .radius = tokens.field_radius + 2 },
    };
}

pub const Layout = struct {
    text: Rect,
    icon: ?Rect = null,
    trailing: ?Rect = null,
    font_size: f32,
    /// Set by `paintSecret` while the field shows a caret.
    caret: ?secret_input.Input.CaretPlace = null,
};

pub fn arrange(box: Rect, opts: Options, tokens: theme.Theme) Layout {
    const sizes = metrics(opts.size, tokens);
    var out: Layout = .{ .text = box, .font_size = sizes.font_size };
    const pad = opts.horizontal_padding orelse sizes.pad;
    var left = box.x + pad;
    var right = box.x + box.w - pad;
    if (opts.leading_icon != null) {
        const icon_size = @min(box.h, opts.leading_icon_size orelse sizes.icon);
        out.icon = .{ .x = left, .y = box.y + (box.h - icon_size) / 2, .w = icon_size, .h = icon_size };
        left += icon_size + sizes.icon_gap;
    }
    if (opts.trailing != .none) {
        const side = @min(sizes.trailing, box.h);
        const inset = (box.h - side) / 2;
        const trailing_x = box.x + box.w - inset - side;
        out.trailing = .{ .x = trailing_x, .y = box.y + inset, .w = side, .h = side };
        right = @min(right, trailing_x - 4);
    }
    out.text = .{ .x = left, .y = box.y, .w = @max(0, right - left), .h = box.h };
    return out;
}

/// Natural size of a field whose text is `text_w` wide, for measure.zig.
pub fn naturalSize(opts: Options, tokens: theme.Theme, text_w: f32) struct { w: f32, h: f32 } {
    const sizes = metrics(opts.size, tokens);
    const probe = arrange(.{ .x = 0, .y = 0, .w = 1000, .h = sizes.height }, opts, tokens);
    return .{ .w = text_w + 1000 - probe.text.w, .h = sizes.height };
}

/// Frame, leading icon and trailing accessory. Returns where the content goes.
pub fn paintFrame(renderer: *Renderer, box: Rect, opts: Options, state: State) Layout {
    const palette = renderer.palette orelse theme.global;
    const sizes = metrics(opts.size, palette);
    const out = arrange(box, opts, palette);
    var field_bg = palette.field_bg;
    if (state.disabled) field_bg[3] *= 0.6;
    const border = if (state.invalid)
        palette.danger
    else if (state.focused and !state.disabled)
        palette.fieldFocusColor()
    else
        palette.field_border;
    renderer.maskProjection(box.x, box.y, box.w, box.h, sizes.radius);
    renderer.fillRect(box.x, box.y, box.w, box.h, .{ .color = field_bg, .radius = sizes.radius, .border_width = 1, .border_color = border, .relief = if (state.disabled) .flat else palette.field_relief });
    if (state.focused and !state.disabled and !state.invalid) {
        if (state.trace_phase) |phase| paintTraceStrength(renderer, box, sizes.radius, phase, state.trace_strength);
    }
    if (out.icon) |icon| renderer.drawIcon(icon.x, icon.y, icon.w, icon.h, .{
        .id = opts.leading_icon.?,
        .color = if (state.disabled) palette.faint else opts.leading_icon_color orelse palette.dim,
    });
    if (out.trailing) |slot| switch (opts.trailing) {
        .none, .accessory => {},
        .reveal => {
            if (state.trailing_focused) renderer.fillRect(slot.x, slot.y, slot.w, slot.h, .{
                .color = palette.surface_hover,
                .radius = @max(0, sizes.radius - 2),
                .border_width = 1,
                .border_color = palette.fieldFocusColor(),
            });
            renderer.drawIcon(slot.x + (slot.w - sizes.icon) / 2, slot.y + (slot.h - sizes.icon) / 2, sizes.icon, sizes.icon, .{
                .id = if (state.revealed) .eye else .eye_off,
                .color = if (state.disabled) palette.faint else if (state.trailing_focused) palette.fg else palette.dim,
            });
        },
    };
    return out;
}

pub const trace_inset = 0.85;

pub fn traceCenter(box: Rect, radius: f32, phase: f32) ?@import("field_trace.zig").Point {
    const inset = trace_inset;
    if (box.w <= 2 * inset or box.h <= 2 * inset) return null;
    const p = @import("field_trace.zig").point(box.w - 2 * inset, box.h - 2 * inset, @max(0, radius - inset), phase);
    return .{ .x = box.x + inset + p.x, .y = box.y + inset + p.y };
}

/// A trace halo uses the focus color; the dot blends that same color toward white.
pub fn traceColor(focus: [4]f32, lift: f32, opacity: f32) [4]f32 {
    return .{
        std.math.lerp(focus[0], 1, lift),
        std.math.lerp(focus[1], 1, lift),
        std.math.lerp(focus[2], 1, lift),
        focus[3] * opacity,
    };
}

pub fn paintTrace(renderer: *Renderer, box: Rect, radius: f32, phase: f32) void {
    paintTraceStrength(renderer, box, radius, phase, 1);
}

pub fn paintTraceStrength(renderer: *Renderer, box: Rect, radius: f32, phase: f32, strength: f32) void {
    const gain = std.math.clamp(strength, 0, 1.4);
    if (gain == 0) return;
    const focus = (renderer.palette orelse theme.global).fieldFocusColor();
    const center = traceCenter(box, radius, phase) orelse return;
    const x = center.x;
    const y = center.y;
    const clip = renderer.clip;
    defer renderer.clip = clip;
    renderer.clip = @import("../paint.zig").intersectClip(clip, box);
    renderer.fillRect(x - 1.85, y - 1.85, 3.7, 3.7, .{ .radius = 1.85, .color = traceColor(focus, 0, 0.24 * gain) });
    renderer.fillRect(x - 0.95, y - 0.95, 1.9, 1.9, .{ .radius = 0.95, .color = traceColor(focus, 0.55, @min(1, 0.75 * gain)) });
}

/// A password or other secret: bullets unless `state.revealed`, rasterized
/// through the uncached sensitive text path. The caret is static unless
/// `state.external_caret` hands it to the caller.
pub fn paintSecret(renderer: *Renderer, box: Rect, opts: Options, state: State, input: *const secret_input.Input, placeholder: []const u8) Layout {
    var out = paintFrame(renderer, box, opts, state);
    out.caret = input.paint(renderer, out.text.x, out.text.y, out.text.w, out.text.h, out.font_size, .{
        .hidden = !state.revealed,
        .caret = state.focused and !state.disabled,
        .placeholder = placeholder,
        .draw_caret = !state.external_caret,
        .dots = opts.secret_dots,
    });
    return out;
}

test "the leading icon and trailing accessory take their room from the text" {
    const t: theme.Theme = .{};
    const box: Rect = .{ .x = 10, .y = 20, .w = 300, .h = 44 };

    const plain = arrange(box, .{}, t);
    try std.testing.expect(plain.icon == null and plain.trailing == null);
    try std.testing.expectEqual(@as(f32, 22), plain.text.x);
    try std.testing.expectEqual(@as(f32, 276), plain.text.w);

    // The start menu's search box: icon at 12, text 20 past it.
    const search = arrange(box, .{ .leading_icon = .search }, t);
    try std.testing.expectEqual(@as(f32, 22), search.icon.?.x);
    try std.testing.expectEqual(@as(f32, 34), search.icon.?.y);
    try std.testing.expectEqual(@as(f32, 58), search.text.x);
    try std.testing.expectEqual(@as(f32, 20), search.text.y);
    try std.testing.expectEqual(@as(f32, 44), search.text.h);

    const secret = arrange(box, .{ .trailing = .reveal }, t);
    const eye = secret.trailing.?;
    try std.testing.expectEqual(box.x + box.w - 6, eye.x + eye.w);
    try std.testing.expectEqual(box.y + 6, eye.y);
    try std.testing.expect(secret.text.x + secret.text.w <= eye.x);

    const accessory = arrange(box, .{ .trailing = .accessory }, t);
    try std.testing.expectEqualDeep(secret, accessory);
}

test "natural size adds the frame's chrome to the text" {
    const t: theme.Theme = .{};
    const plain = naturalSize(.{}, t, 100);
    try std.testing.expectEqual(@as(f32, 124), plain.w);
    try std.testing.expectEqual(@as(f32, 44), plain.h);
    const search = naturalSize(.{ .leading_icon = .search, .size = .lg }, t, 100);
    try std.testing.expectEqual(@as(f32, 100 + 16 + 20 + 14 + 16), search.w);
    try std.testing.expectEqual(@as(f32, 56), search.h);
}

test "focus colors the border with the accent in effect unless the theme sets one" {
    var pixels: [64 * 48]u32 = @splat(0);
    var r = Renderer.init(&pixels, 64, 48, 1);
    var t: theme.Theme = .{};
    t.accent = .{ 1, 0, 0, 1 };
    t.field_bg = .{ 0, 0, 0, 1 };
    r.palette = t;
    const box: Rect = .{ .x = 0, .y = 0, .w = 64, .h = 44 };
    _ = paintFrame(&r, box, .{}, .{ .focused = true });
    // Middle of the top edge: the 1px border, fully covered.
    try std.testing.expectEqual(@as(u32, 0xffff0000), pixels[32]);

    t.field_border_focus = .{ 0, 0, 1, 1 };
    r.palette = t;
    _ = paintFrame(&r, box, .{}, .{ .focused = true });
    try std.testing.expectEqual(@as(u32, 0xff0000ff), pixels[32]);

    _ = paintFrame(&r, box, .{}, .{ .focused = true, .invalid = true });
    const danger = pixels[32];
    try std.testing.expect((danger >> 16) & 0xff > (danger & 0xff));
}

test "field focus trace repaints with the palette and its focus override" {
    var pixels: [64 * 48]u32 = @splat(0);
    var renderer = Renderer.init(&pixels, 64, 48, 1);
    const box: Rect = .{ .x = 0, .y = 0, .w = 64, .h = 44 };
    var palette: theme.Theme = .{};
    palette.field_border_focus = null;
    palette.shell_border_focus = null;
    palette.accent = .{ 1, 0, 0, 1 };
    for ([_][4]f32{ .{ 1, 0, 0, 1 }, .{ 0, 0, 1, 1 } }, 0..) |color, i| {
        if (i == 1) palette.field_border_focus = color;
        renderer.palette = palette;
        @memset(&pixels, 0);
        paintTrace(&renderer, box, 4, 0.125);
        var red: u32 = 0;
        var blue: u32 = 0;
        for (pixels) |px| {
            red += (px >> 16) & 0xff;
            blue += px & 0xff;
        }
        try std.testing.expect(if (i == 0) red > blue else blue > red);
    }
}

test "field trace fades to no pixels and pulses without moving its center" {
    var pixels: [64 * 48]u32 = @splat(0);
    var renderer = Renderer.init(&pixels, 64, 48, 1);
    const box: Rect = .{ .x = 0, .y = 0, .w = 64, .h = 44 };
    var palette: theme.Theme = .{};
    palette.field_border_focus = .{ 1, 0, 0, 1 };
    renderer.palette = palette;
    var last_alpha: u32 = 0;
    for ([_]f32{ 0, 0.25, 1, 1.35 }) |strength| {
        @memset(&pixels, 0);
        paintTraceStrength(&renderer, box, 4, 0.125, strength);
        var alpha: u32 = 0;
        for (pixels) |px| alpha += px >> 24;
        if (strength == 0) {
            try std.testing.expectEqual(@as(u32, 0), alpha);
        } else {
            try std.testing.expect(alpha > last_alpha);
        }
        last_alpha = alpha;
    }
}
