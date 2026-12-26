// Pass 3 of the UI layout engine: walks the tree in paint order (parent
// before children, so later siblings/children overdraw earlier ones) and
// rasterizes it into a plain CPU pixel buffer — the same `[]u32`
// premultiplied-on-store ARGB8888 convention as chrome.zig/Taskbar.zig/
// ImageBuffer.zig, so the result hands straight to a `wlr.Buffer` the way
// those already do. There is no separate GPU "Renderer" type in this
// codebase to target; `Renderer` here fills that role for shell chrome.
const std = @import("std");

const layout = @import("layout.zig");

const log = std.log.scoped(.ui_paint);
const Widget = layout.Widget;
const RectStyle = layout.RectStyle;
const TextStyle = layout.TextStyle;
const IconStyle = layout.IconStyle;
const Relief = layout.Relief;
const paint_icons = @import("paint_icons.zig");
const paint_image = @import("paint_image.zig");
const paint_widgets = @import("paint_widgets.zig");
const relief = @import("relief.zig");
pub const iconDistance = paint_icons.iconDistance;
pub const sdSegment = paint_icons.sdSegment;
pub const sdCircle = paint_icons.sdCircle;
pub const sdBox = paint_icons.sdBox;
pub const sdRoundedBoxCentered = paint_icons.sdRoundedBoxCentered;
pub const sdBoxRot = paint_icons.sdBoxRot;
pub const paintImage = paint_image.paintImage;
pub const overPremultiplied = paint_image.overPremultiplied;
pub const max_footprint = paint_image.max_footprint;
pub const max_taps = paint_image.max_taps;
pub const Taps = paint_image.Taps;
pub const boxAverage = paint_image.boxAverage;
pub const boxSample = paint_image.boxSample;
pub const blendPremultipliedPixel = paint_image.blendPremultipliedPixel;
pub const paintRow = paint_widgets.paintRow;
pub const paintButton = paint_widgets.paintButton;
pub const paintCheckbox = paint_widgets.paintCheckbox;
pub const paintTextInput = paint_widgets.paintTextInput;
pub const paintToggle = paint_widgets.paintToggle;
pub const paintSlider = paint_widgets.paintSlider;
pub const paintPill = paint_widgets.paintPill;
pub const centeredTextX = paint_widgets.centeredTextX;
pub const labelWidth = paint_widgets.labelWidth;
pub const paintSegmented = paint_widgets.paintSegmented;
pub const paintSwatch = paint_widgets.paintSwatch;
pub const stepper_button_width = paint_widgets.stepper_button_width;
pub const paintStepper = paint_widgets.paintStepper;
pub const paintScrollContainer = paint_widgets.paintScrollContainer;
pub const intersectClip = paint_widgets.intersectClip;
pub const paintSelect = paint_widgets.paintSelect;
pub const paintOverlays = paint_widgets.paintOverlays;

pub const anim = @import("anim.zig");
pub const text_mod = @import("text.zig");
pub const sdf = @import("sdf.zig");
pub const theme = @import("theme.zig");
pub const ui_input = @import("input.zig");
pub const field_widget = @import("widgets/field.zig");
pub const button_widget = @import("widgets/button.zig");
pub const checkbox_widget = @import("widgets/checkbox.zig");
pub const scrollbar = @import("widgets/scrollbar.zig");

/// Columns whose horizontal taps `drawImageSmooth` keeps at once (on the stack).
const taps_strip = 64;

/// A logical-pixel clip rectangle, intersected as scroll containers nest.
pub const ClipRect = struct { x: f32, y: f32, w: f32, h: f32 };

/// A rounded box in logical pixels: the shape, or a limit on where its relief
/// may land, for `Renderer.paintShapeRelief`.
pub const ReliefBox = struct { x: f32, y: f32, w: f32, h: f32, radius: f32 = 0 };

/// Where such relief may land: only `within` one box, never `outside` another.
/// A knob's shadows stay within its track; a groove's skip the knob.
pub const ReliefLimits = struct { within: ?ReliefBox = null, outside: ?ReliefBox = null };

fn deviceBox(box: ReliefBox, scale: f32) relief.Shape {
    return .{ .x = box.x * scale, .y = box.y * scale, .w = box.w * scale, .h = box.h * scale, .radius = box.radius * scale };
}

/// Premultiplied 0xAARRGGBB pixels, row-major without padding.
pub const Image = struct { pixels: []const u32, width: i32, height: i32 };

pub fn fontFor(style: TextStyle) text_mod.Font {
    return @import("measure.zig").fontFor(style.family, style.weight);
}

/// Geometry + colors of one rounded-rect fill, so the general (edge and
/// corner) shading path can be shared by the spans on either side of the
/// interior fast path without repeating it.
pub const RoundedFill = struct {
    box_x: f32,
    box_y: f32,
    box_w: f32,
    box_h: f32,
    radius: f32,
    border: f32,
    fg: text_mod.Color,
    border_color: text_mod.Color,
    replace: bool = false,

    pub inline fn shade(fill: RoundedFill, pixels: []u32, index: usize, sx: f32, sy: f32) void {
        const outer = sdf.coverage(sdf.sdRoundedBox(sx, sy, fill.box_x, fill.box_y, fill.box_w, fill.box_h, fill.radius));
        if (outer <= 0) return;
        var color = fill.fg;
        if (fill.border > 0) {
            const inner = sdf.coverage(sdf.sdRoundedBox(sx, sy, fill.box_x + fill.border, fill.box_y + fill.border, fill.box_w - 2 * fill.border, fill.box_h - 2 * fill.border, @max(fill.radius - fill.border, 0)));
            color = lerpColor(fill.border_color, fill.fg, inner);
        }
        if (fill.replace) {
            var source: u32 = 0;
            blendPixel(&source, color, outer);
            pixels[index] = blendConstOver(pixels[index], source, 255 - byte(outer));
        } else blendPixel(&pixels[index], color, outer);
    }
};

/// Source-over blend of one constant premultiplied color at full coverage,
/// in integer lanes rather than `blendPixel`'s float round trip. The interior
/// of a translucent fill is thousands of identical blends per frame (the start
/// menu's own background is 336k of them), and this is the same
/// two-lanes-at-a-time trick pixman uses: `(x*inv + 128 + ((x*inv + 128) >> 8)) >> 8`
/// is exactly `round(x*inv/255)` for the 0..255*255 range the lanes can hold,
/// and no lane can carry into its neighbor because 255*255 < 65536.
///
/// `inv` must be `255 - alpha8` and `src` premultiplied by that same alpha8,
/// which is what keeps `src_c + dst_c*inv/255 <= 255` — i.e. what makes the
/// byte lanes unable to overflow into each other.
pub inline fn blendConstOver(dst: u32, src: u32, inv: u32) u32 {
    const rb = (dst & 0x00FF00FF) * inv + 0x00800080;
    const ag = ((dst >> 8) & 0x00FF00FF) * inv + 0x00800080;
    const rb_done = ((rb + ((rb >> 8) & 0x00FF00FF)) >> 8) & 0x00FF00FF;
    const ag_done = (ag + ((ag >> 8) & 0x00FF00FF)) & 0xFF00FF00;
    return src +% (rb_done | ag_done);
}

pub inline fn clampToInt(value: f32, low: i32, high: i32) i32 {
    return @intFromFloat(std.math.clamp(value, @as(f32, @floatFromInt(low)), @as(f32, @floatFromInt(high))));
}

/// Optional host route for monochrome ink. A route returning true has painted
/// the ink itself. The normal UI renderer does not require a scene or a host.
pub const InkRoute = struct {
    context: *anyopaque,
    text: *const fn (*anyopaque, *Renderer, ClipRect, TextStyle) bool,
    icon: *const fn (*anyopaque, *Renderer, ClipRect, IconStyle) bool,
};

// Masks the projector, not the control paint. Coordinates are normalized to
// the popup buffer so the cutouts follow the opening and closing animation.
pub const ProjectionCutouts = struct {
    pub const Face = extern struct { x: f32, y: f32, w: f32, h: f32, rx: f32, ry: f32 };
    count: usize = 0,
    faces: [128]Face = undefined,

    pub fn slice(self: *const ProjectionCutouts) []const Face {
        return self.faces[0..self.count];
    }
};

pub const Renderer = struct {
    projection_cutouts: ?*ProjectionCutouts = null,
    ink_route: ?InkRoute = null,
    // Optional palette for a panel without changing the process-wide theme.
    palette: ?theme.Theme = null,
    pixels: []u32,
    width: i32, // device px
    height: i32, // device px
    scale: f32 = 1,
    /// Current window modifier state, supplied by the application input host.
    alt_pressed: bool = false,
    /// Enable caret glide and glyph reveal when the host repaints the animation.
    animate_text_caret: bool = false,
    /// The host can retain its focus position while its window is inactive.
    keyboard_focus_active: bool = true,
    clip: ?ClipRect = null,
    // Repaint bounds must not change text layout or scroll-container geometry.
    damage_clip: ?ClipRect = null,

    /// Set by a caller painting into a buffer that is still all zeroes. The
    /// first fill over it needs no blending — source-over onto transparent is
    /// the source — so it can be stored outright. Any draw clears the flag.
    clean: bool = false,

    pub fn maskProjection(renderer: *const Renderer, x: f32, y: f32, w: f32, h: f32, radius: f32) void {
        const mask = renderer.projection_cutouts orelse return;
        if (mask.count == mask.faces.len or w <= 0 or h <= 0 or renderer.width <= 0 or renderer.height <= 0) return;
        const sx = renderer.scale / @as(f32, @floatFromInt(renderer.width));
        const sy = renderer.scale / @as(f32, @floatFromInt(renderer.height));
        const full: ClipRect = .{ .x = x, .y = y, .w = w, .h = h };
        const visible = if (renderer.clip) |clip| intersectClip(full, clip) else full;
        if (visible.w <= 0 or visible.h <= 0) return;
        const r = if (std.meta.eql(full, visible)) @max(0, @min(radius, @min(w, h) / 2)) else 0;
        mask.faces[mask.count] = .{ .x = visible.x * sx, .y = visible.y * sy, .w = visible.w * sx, .h = visible.h * sy, .rx = r * sx, .ry = r * sy };
        mask.count += 1;
    }

    pub fn effectiveClip(renderer: *const Renderer) ?ClipRect {
        if (renderer.damage_clip) |damage| return intersectClip(renderer.clip, damage);
        return renderer.clip;
    }

    pub fn textDamageClip(renderer: *const Renderer) ?text_mod.Rect {
        return renderer.textClip(renderer.damage_clip);
    }

    pub fn textClip(renderer: *const Renderer, clip: ?ClipRect) ?text_mod.Rect {
        const box = clip orelse return null;
        const x: i32 = @intFromFloat(@floor(box.x * renderer.scale));
        const y: i32 = @intFromFloat(@floor(box.y * renderer.scale));
        const right: i32 = @intFromFloat(@ceil((box.x + box.w) * renderer.scale));
        const bottom: i32 = @intFromFloat(@ceil((box.y + box.h) * renderer.scale));
        return .{ .x = x, .y = y, .w = right - x, .h = bottom - y };
    }

    pub fn init(pixels: []u32, width: i32, height: i32, scale: f32) Renderer {
        return .{ .pixels = pixels, .width = width, .height = height, .scale = scale };
    }

    /// This renderer with logical units `factor` times larger, so a screen
    /// laid out on a design canvas (the lock's `s`) can draw shared components
    /// at their own sizes. Clips carry over into the new units. Either renderer
    /// may draw first, so neither can assume clean pixels any more.
    pub fn zoomed(renderer: *Renderer, factor: f32) Renderer {
        renderer.clean = false;
        var out = renderer.*;
        out.scale = renderer.scale * factor;
        if (renderer.clip) |clip| out.clip = .{ .x = clip.x / factor, .y = clip.y / factor, .w = clip.w / factor, .h = clip.h / factor };
        if (renderer.damage_clip) |damage_clip| out.damage_clip = .{ .x = damage_clip.x / factor, .y = damage_clip.y / factor, .w = damage_clip.w / factor, .h = damage_clip.h / factor };
        return out;
    }

    /// A rounded fill, with the theme's neumorphic relief when the style asks
    /// for it and `relief_depth` is set (`relief.zig`). A raised fill's shadows
    /// go under it, around its edge; an inset fill's go over it, inside.
    pub fn fillRect(renderer: *Renderer, x: f32, y: f32, w: f32, h: f32, style: RectStyle) void {
        if (style.bevel > 0) return @import("widgets/highlight.zig").fillBeveled(renderer, .{ .x = x, .y = y, .w = w, .h = h }, style, style.bevel);
        if (style.relief == .flat or w <= 0 or h <= 0) return renderer.fillRectPlain(x, y, w, h, style);
        const spec = relief.Spec.from(renderer.palette orelse theme.global, renderer.scale);
        if (!spec.enabled()) return renderer.fillRectPlain(x, y, w, h, style);
        if (style.relief == .raised) renderer.paintRelief(x, y, w, h, style, spec, null, null);
        renderer.fillRectPlain(x, y, w, h, style);
        if (style.relief == .inset) renderer.paintRelief(x, y, w, h, style, spec, null, null);
    }

    /// The shadow pair of `style.relief` over the pixels it can touch: the
    /// fill's box grown by the shadows' reach when raised, the box itself when
    /// inset. Honors the clip, so a scroll container cuts a raised control's
    /// shadows at its edge. `within` and `outside` (device pixels) confine the
    /// shadows to one shape and keep them off another, antialiased at the edge.
    fn paintRelief(renderer: *Renderer, x: f32, y: f32, w: f32, h: f32, style: RectStyle, spec: relief.Spec, within: ?relief.Shape, outside: ?relief.Shape) void {
        const scale = renderer.scale;
        const raised = style.relief == .raised;
        const grow: f32 = if (raised) spec.reach() else 0;
        var dx0 = x * scale - grow;
        var dy0 = y * scale - grow;
        var dx1 = (x + w) * scale + grow;
        var dy1 = (y + h) * scale + grow;
        if (renderer.effectiveClip()) |clip| {
            dx0 = @max(dx0, clip.x * scale);
            dy0 = @max(dy0, clip.y * scale);
            dx1 = @min(dx1, (clip.x + clip.w) * scale);
            dy1 = @min(dy1, (clip.y + clip.h) * scale);
        }
        const x0: i32 = @intFromFloat(@floor(@max(0, dx0)));
        const y0: i32 = @intFromFloat(@floor(@max(0, dy0)));
        const x1: i32 = @intFromFloat(@ceil(@min(@as(f32, @floatFromInt(renderer.width)), dx1)));
        const y1: i32 = @intFromFloat(@ceil(@min(@as(f32, @floatFromInt(renderer.height)), dy1)));
        if (x0 >= x1 or y0 >= y1) return;

        renderer.clean = false;
        const shape: relief.Shape = .{ .x = x * scale, .y = y * scale, .w = w * scale, .h = h * scale, .radius = style.radius * scale };
        const dark = toColor(spec.dark);
        const light = toColor(spec.light);
        var py = y0;
        while (py < y1) : (py += 1) {
            const sy = @as(f32, @floatFromInt(py)) + 0.5;
            const row: usize = @intCast(py * renderer.width);
            var px = x0;
            while (px < x1) : (px += 1) {
                const sx = @as(f32, @floatFromInt(px)) + 0.5;
                var keep: f32 = 1;
                if (within) |limit| keep = sdf.coverage(sdf.sdRoundedBox(sx, sy, limit.x, limit.y, limit.w, limit.h, limit.radius));
                if (outside) |limit| keep *= 1 - sdf.coverage(sdf.sdRoundedBox(sx, sy, limit.x, limit.y, limit.w, limit.h, limit.radius));
                if (keep <= 0) continue;
                const pair = if (raised) relief.raised(spec, shape, sx, sy) else relief.inset(spec, shape, sx, sy);
                const index = row + @as(usize, @intCast(px));
                if (pair.dark > 0) blendPixel(&renderer.pixels[index], dark, pair.dark * keep);
                if (pair.light > 0) blendPixel(&renderer.pixels[index], light, pair.light * keep);
            }
        }
    }

    /// Whether `kind` would shade anything here: the theme has relief on and
    /// the control asked for it. A painter that lights its own pixels (the
    /// shaded toggle and slider) uses it to drop the hand-made lighting the
    /// relief would double.
    pub fn reliefActive(renderer: *const Renderer, kind: Relief) bool {
        if (kind == .flat) return false;
        return relief.Spec.from(renderer.palette orelse theme.global, renderer.scale).enabled();
    }

    /// The relief of `kind` for a shape some other painter fills itself. Call
    /// it once the pixels are down: a raised shape's shadows lie outside it and
    /// an inset one's inside, so neither touches the fill. Nothing is drawn
    /// while the theme's `relief_depth` is 0.
    pub fn paintShapeRelief(renderer: *Renderer, kind: Relief, shape: ReliefBox, limits: ReliefLimits) void {
        if (kind == .flat or shape.w <= 0 or shape.h <= 0) return;
        const spec = relief.Spec.from(renderer.palette orelse theme.global, renderer.scale);
        if (!spec.enabled()) return;
        const scale = renderer.scale;
        const within: ?relief.Shape = if (limits.within) |box| deviceBox(box, scale) else null;
        const outside: ?relief.Shape = if (limits.outside) |box| deviceBox(box, scale) else null;
        renderer.paintRelief(shape.x, shape.y, shape.w, shape.h, .{ .color = .{ 0, 0, 0, 0 }, .radius = shape.radius, .relief = kind }, spec, within, outside);
    }

    fn fillRectPlain(renderer: *Renderer, x: f32, y: f32, w: f32, h: f32, style: RectStyle) void {
        if (w <= 0 or h <= 0) return;
        const scale = renderer.scale;
        var dx0 = x * scale;
        var dy0 = y * scale;
        var dx1 = (x + w) * scale;
        var dy1 = (y + h) * scale;
        if (renderer.effectiveClip()) |clip| {
            dx0 = @max(dx0, clip.x * scale);
            dy0 = @max(dy0, clip.y * scale);
            dx1 = @min(dx1, (clip.x + clip.w) * scale);
            dy1 = @min(dy1, (clip.y + clip.h) * scale);
        }
        const x0: i32 = @intFromFloat(@floor(@max(0, dx0)));
        const y0: i32 = @intFromFloat(@floor(@max(0, dy0)));
        const x1: i32 = @intFromFloat(@ceil(@min(@as(f32, @floatFromInt(renderer.width)), dx1)));
        const y1: i32 = @intFromFloat(@ceil(@min(@as(f32, @floatFromInt(renderer.height)), dy1)));
        if (x0 >= x1 or y0 >= y1) return;

        const on_clear = renderer.clean;
        renderer.clean = false;

        const shape: RoundedFill = .{
            .box_x = x * scale,
            .box_y = y * scale,
            .box_w = w * scale,
            .box_h = h * scale,
            .radius = style.radius * scale,
            .border = style.border_width * scale,
            .fg = toColor(style.color),
            .border_color = toColor(style.border_color),
            .replace = style.replace,
        };

        // Interior fast path. Away from the corners the rounded-box SDF is just
        // the distance to the nearest straight edge, so every pixel at least
        // half a pixel inside the border inset is fully covered by `fg` — no
        // SDF, no border lerp, and for an opaque fill no blending at all. Only
        // the curved corners and edge feather need the general path. Two
        // intersecting rectangles cover the flat interior, including the wide
        // spans between the corners in the top and bottom bands.
        const cx = shape.box_x + shape.box_w / 2;
        const cy = shape.box_y + shape.box_h / 2;
        // Rows this far from center have no corner curvature and clear both the
        // outer and the inner (border) edge by half a pixel.
        const band = shape.box_h / 2 - @max(shape.radius, shape.border + 0.5);
        const span = shape.box_w / 2 - (shape.border + 0.5);
        var fast_x0 = x1;
        var fast_x1 = x1;
        if (span >= 0) {
            fast_x0 = @max(x0, clampToInt(@ceil(cx - span - 0.5), x0, x1));
            fast_x1 = @min(x1, clampToInt(@floor(cx + span - 0.5) + 1, x0, x1));
            if (fast_x1 < fast_x0) fast_x1 = fast_x0;
        }
        const corner_span = shape.box_w / 2 - @max(shape.radius, shape.border + 0.5);
        const corner_band = shape.box_h / 2 - (shape.border + 0.5);
        var corner_x0 = x1;
        var corner_x1 = x1;
        if (corner_span >= 0) {
            corner_x0 = clampToInt(@ceil(cx - corner_span - 0.5), x0, x1);
            corner_x1 = clampToInt(@floor(cx + corner_span - 0.5) + 1, x0, x1);
            if (corner_x1 < corner_x0) corner_x1 = corner_x0;
        }
        // Premultiplied fill color. The interior span is by construction
        // inside the border inset, so it is `fg` at full coverage whether or
        // not the fill has a border, and an opaque fill's premultiplied form
        // is just the color itself.
        const alpha8 = byte(shape.fg.a);
        const inv_alpha = 255 - alpha8;
        const premul_fg = (alpha8 << 24) | (byte(shape.fg.r * shape.fg.a) << 16) |
            (byte(shape.fg.g * shape.fg.a) << 8) | byte(shape.fg.b * shape.fg.a);
        const store_interior = on_clear or style.replace or style.color[3] >= 1;

        var py = y0;
        while (py < y1) : (py += 1) {
            const sy = @as(f32, @floatFromInt(py)) + 0.5;
            const row: usize = @intCast(py * renderer.width);
            const fast = band >= 0 and @abs(sy - cy) <= band;
            const corner_fast = corner_band >= 0 and @abs(sy - cy) <= corner_band;
            const skip_from = if (fast) fast_x0 else if (corner_fast) corner_x0 else x1;
            const skip_to = if (fast) fast_x1 else if (corner_fast) corner_x1 else x1;

            var px = x0;
            while (px < skip_from) : (px += 1) shape.shade(renderer.pixels, row + @as(usize, @intCast(px)), @as(f32, @floatFromInt(px)) + 0.5, sy);
            if (skip_to > skip_from) {
                const from = row + @as(usize, @intCast(skip_from));
                const to = row + @as(usize, @intCast(skip_to));
                if (store_interior) {
                    @memset(renderer.pixels[from..to], premul_fg);
                } else {
                    for (renderer.pixels[from..to]) |*pixel| pixel.* = blendConstOver(pixel.*, premul_fg, inv_alpha);
                }
                px = skip_to;
            }
            while (px < x1) : (px += 1) shape.shade(renderer.pixels, row + @as(usize, @intCast(px)), @as(f32, @floatFromInt(px)) + 0.5, sy);
        }
    }

    pub fn textWidth(renderer: *const Renderer, style: TextStyle) f32 {
        return @floatFromInt(text_mod.measureWidth(style.content, fontFor(style), style.font_size, renderer.scale) catch 0);
    }

    pub fn drawTextCentered(renderer: *Renderer, x: f32, y: f32, w: f32, h: f32, style: TextStyle) void {
        const inset = @max(0, (w - renderer.textWidth(style)) / 2);
        renderer.drawText(x + inset, y, w - inset, h, style);
    }

    pub fn drawText(renderer: *Renderer, x: f32, y: f32, w: f32, h: f32, style: TextStyle) void {
        renderer.clean = false;
        if (style.content.len == 0 or w <= 0 or h <= 0) return;
        const font = fontFor(style);
        const rect = text_mod.Rect{
            .x = @intFromFloat(@round(x)),
            .y = @intFromFloat(@round(y)),
            .w = @intFromFloat(@round(w)),
            .h = @intFromFloat(@round(h)),
        };
        if (style.highlight_query.len > 0) {
            const pal = renderer.palette orelse theme.global;
            // Use the same face, scale and hinted advances as the label. Keep
            // highlights inside its box, including when the label ellipsizes.
            const fractional = !style.sensitive and text_mod.rendering.usesQuarterPixels(text_mod.size26(style.font_size, renderer.scale));
            const label_x = if (fractional) x else @as(f32, @floatFromInt(rect.x));
            const limit = text_mod.measureWidthF(style.content, font, style.font_size, renderer.scale) catch 0;
            const ellipsis = if (limit > w) text_mod.measureWidthF("…", font, style.font_size, renderer.scale) catch 0 else 0;
            const metrics = text_mod.verticalMetrics(font, style.font_size, renderer.scale) catch text_mod.VMetrics{ .ascent = style.font_size, .descent = 0 };
            const line_h = @min(h, metrics.ascent + metrics.descent);
            var words = std.mem.tokenizeAny(u8, style.highlight_query, " \t\r\n");
            while (words.next()) |word| {
                var offset: usize = 0;
                while (@import("fold.zig").indexOf(style.content[offset..], word, .{ .turkish = @import("i18n").isTurkish() })) |match| {
                    const start = offset + match.start;
                    const end = offset + match.end;
                    if (end <= offset) break;
                    offset = end;
                    const left = text_mod.measureWidthF(style.content[0..start], font, style.font_size, renderer.scale) catch continue;
                    const right = text_mod.measureWidthF(style.content[0..end], font, style.font_size, renderer.scale) catch continue;
                    const clipped_right = @min(right, w - ellipsis);
                    if (clipped_right > left) renderer.fillRect(label_x + left, y + (h - line_h) / 2, clipped_right - left, line_h, .{
                        .color = .{ pal.accent[0], pal.accent[1], pal.accent[2], 0.25 },
                        .radius = 2,
                    });
                }
            }
        }
        if (renderer.ink_route) |route| {
            // The match highlight belongs to the body, not the glyph mask.
            var ink = style;
            ink.highlight_query = "";
            if (!ink.sensitive and !(renderer.alt_pressed and ink.mnemonic_offset != null) and
                route.text(route.context, renderer, .{ .x = x, .y = y, .w = w, .h = h }, ink)) return;
        }
        var text_options: text_mod.DrawOptions = .{
            .rect = rect,
            .device_pen_x = x * renderer.scale,
            .device_right_x = (x + w) * renderer.scale,
            .sensitive = style.sensitive,
            .device_clip = renderer.textClip(renderer.effectiveClip()),
        };
        if (renderer.alt_pressed) {
            if (style.mnemonic_offset) |byte_offset| {
                const pal = renderer.palette orelse theme.global;
                text_options.accelerator = .{
                    .byte_offset = byte_offset,
                    .color = toColor(pal.accent),
                };
            }
        }
        text_mod.drawOpts(renderer.pixels, renderer.width, renderer.height, style.content, toColor(style.color), renderer.scale, font, style.font_size, text_options) catch |err| {
            log.err("drawText: could not rasterize label: {}", .{err});
        };
    }

    /// A run laid out from `x - scroll_x` but painted only inside the box (or
    /// inside `clip`, when the caller wants a narrower window onto the same
    /// run — which is how selected text gets its own color without reshaping
    /// anything). Never ellipsizes: a scrolling field shows its overflow by
    /// moving, not by cutting.
    ///
    /// Unlike `drawText`, this also offsets the run horizontally and disables
    /// ellipsizing so the entire text remains reachable by scrolling.
    pub const ScrolledText = struct {
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        scroll_x: f32 = 0,
        /// Defaults to the box. Intersected with the renderer's own clip.
        clip: ?ClipRect = null,
        style: TextStyle,
    };

    pub fn drawTextScrolled(renderer: *Renderer, args: ScrolledText) void {
        renderer.clean = false;
        if (args.style.content.len == 0 or args.w <= 0 or args.h <= 0) return;

        var clip = args.clip orelse ClipRect{ .x = args.x, .y = args.y, .w = args.w, .h = args.h };
        clip = intersectClip(renderer.clip, intersectClip(.{ .x = args.x, .y = args.y, .w = args.w, .h = args.h }, clip));
        if (clip.w <= 0 or clip.h <= 0) return;

        text_mod.drawOpts(
            renderer.pixels,
            renderer.width,
            renderer.height,
            args.style.content,
            toColor(args.style.color),
            renderer.scale,
            fontFor(args.style),
            args.style.font_size,
            .{
                .rect = .{
                    .x = @intFromFloat(@round(args.x - args.scroll_x)),
                    .y = @intFromFloat(@round(args.y)),
                    // The pen box has to cover the whole run, not the visible
                    // window, or the baseline is computed against the wrong
                    // height and a narrowed clip would move the text.
                    .w = @intFromFloat(@round(args.w + args.scroll_x)),
                    .h = @intFromFloat(@round(args.h)),
                },
                .clip = .{
                    .x = @intFromFloat(@floor(clip.x)),
                    .y = @intFromFloat(@floor(clip.y)),
                    .w = @intFromFloat(@ceil(clip.w)),
                    .h = @intFromFloat(@ceil(clip.h)),
                },
                .device_pen_x = (args.x - args.scroll_x) * renderer.scale,
                .device_clip = renderer.textDamageClip(),
                .ellipsize = false,
                .sensitive = args.style.sensitive,
            },
        ) catch |err| {
            log.err("drawTextScrolled: could not rasterize label: {}", .{err});
        };
    }

    /// `pixels` scaled to cover the box, center-cropped (CSS `object-fit:
    /// cover`), and clipped to a rounded rect: an avatar.
    pub fn drawImageCover(renderer: *Renderer, x: f32, y: f32, w: f32, h: f32, radius: f32, image: Image) void {
        renderer.drawImageSampled(x, y, w, h, radius, image, false);
    }

    /// `drawImageCover` for an image that animates in size or sits at a
    /// fractional position (the dock's hover zoom): every pixel is the area
    /// average of the source it covers, so edges neither stair-step nor crawl
    /// from frame to frame.
    pub fn drawImageSmooth(renderer: *Renderer, x: f32, y: f32, w: f32, h: f32, radius: f32, image: Image) void {
        renderer.drawImageSampled(x, y, w, h, radius, image, true);
    }

    pub fn drawImageSampled(renderer: *Renderer, x: f32, y: f32, w: f32, h: f32, radius: f32, image: Image, comptime smooth: bool) void {
        renderer.clean = false;
        if (w <= 0 or h <= 0 or image.width <= 0 or image.height <= 0) return;
        const scale = renderer.scale;
        var dx0 = x * scale;
        var dy0 = y * scale;
        var dx1 = (x + w) * scale;
        var dy1 = (y + h) * scale;
        if (renderer.effectiveClip()) |clip| {
            dx0 = @max(dx0, clip.x * scale);
            dy0 = @max(dy0, clip.y * scale);
            dx1 = @min(dx1, (clip.x + clip.w) * scale);
            dy1 = @min(dy1, (clip.y + clip.h) * scale);
        }
        const x0: i32 = @intFromFloat(@floor(@max(0, dx0)));
        const y0: i32 = @intFromFloat(@floor(@max(0, dy0)));
        const x1: i32 = @intFromFloat(@ceil(@min(@as(f32, @floatFromInt(renderer.width)), dx1)));
        const y1: i32 = @intFromFloat(@ceil(@min(@as(f32, @floatFromInt(renderer.height)), dy1)));
        if (x0 >= x1 or y0 >= y1) return;

        const src_w: f32 = @floatFromInt(image.width);
        const src_h: f32 = @floatFromInt(image.height);
        // Source pixels per device pixel, equal on both axes; the longer
        // source side overflows and is cropped evenly.
        const k = @min(src_w / (w * scale), src_h / (h * scale));
        const off_x = (src_w - w * scale * k) / 2;
        const off_y = (src_h - h * scale * k) / 2;
        // Source pixels one device pixel spans, at least one so that enlarging
        // blends neighbors (bilinear) rather than repeating them.
        const footprint = std.math.clamp(k, 1, max_footprint);
        const stride: usize = @intCast(image.width);
        if (smooth) {
            // A column shares its horizontal taps: work them out once per strip
            // of columns, not once per pixel.
            var across: [taps_strip]Taps = undefined;
            var strip = x0;
            while (strip < x1) : (strip += taps_strip) {
                const strip_end = @min(x1, strip + taps_strip);
                for (across[0..@intCast(strip_end - strip)], 0..) |*taps, i| {
                    const sx = @as(f32, @floatFromInt(strip + @as(i32, @intCast(i)))) + 0.5;
                    taps.* = Taps.init(off_x + (sx - x * scale) * k, footprint / 2, image.width);
                }
                var py = y0;
                while (py < y1) : (py += 1) {
                    const sy = @as(f32, @floatFromInt(py)) + 0.5;
                    const down = Taps.init(off_y + (sy - y * scale) * k, footprint / 2, image.height);
                    var px = strip;
                    while (px < strip_end) : (px += 1) {
                        const sx = @as(f32, @floatFromInt(px)) + 0.5;
                        const cov = sdf.coverage(sdf.sdRoundedBox(sx, sy, x * scale, y * scale, w * scale, h * scale, radius * scale));
                        if (cov <= 0) continue;
                        const sample = boxAverage(image, across[@intCast(px - strip)], down);
                        blendPremultipliedPixel(&renderer.pixels[@intCast(py * renderer.width + px)], sample, cov);
                    }
                }
            }
            return;
        }
        var py = y0;
        while (py < y1) : (py += 1) {
            const sy = @as(f32, @floatFromInt(py)) + 0.5;
            const source_y = off_y + (sy - y * scale) * k;
            var px = x0;
            while (px < x1) : (px += 1) {
                const sx = @as(f32, @floatFromInt(px)) + 0.5;
                const cov = sdf.coverage(sdf.sdRoundedBox(sx, sy, x * scale, y * scale, w * scale, h * scale, radius * scale));
                if (cov <= 0) continue;
                const source_x = off_x + (sx - x * scale) * k;
                const sample = image.pixels[
                    @as(usize, @intFromFloat(std.math.clamp(@floor(source_y), 0, src_h - 1))) * stride +
                        @as(usize, @intFromFloat(std.math.clamp(@floor(source_x), 0, src_w - 1)))
                ];
                blendPremultipliedPixel(&renderer.pixels[@intCast(py * renderer.width + px)], sample, cov);
            }
        }
    }

    // A small, self-contained SDF glyph set (see layout.IconId's doc
    // comment) — not every id gets bespoke ink; unhandled ones fall back to
    // a filled dot rather than nothing, so a missing case reads as "wrong
    // icon" instead of "invisible".
    pub fn drawIcon(renderer: *Renderer, x: f32, y: f32, w: f32, h: f32, style: IconStyle) void {
        renderer.clean = false;
        if (w <= 0 or h <= 0) return;
        if (renderer.ink_route) |route| {
            if (route.icon(route.context, renderer, .{ .x = x, .y = y, .w = w, .h = h }, style)) return;
        }
        const scale = renderer.scale;
        var dx0 = x * scale;
        var dy0 = y * scale;
        var dx1 = (x + w) * scale;
        var dy1 = (y + h) * scale;
        if (renderer.effectiveClip()) |clip| {
            dx0 = @max(dx0, clip.x * scale);
            dy0 = @max(dy0, clip.y * scale);
            dx1 = @min(dx1, (clip.x + clip.w) * scale);
            dy1 = @min(dy1, (clip.y + clip.h) * scale);
        }
        const x0: i32 = @intFromFloat(@floor(@max(0, dx0)));
        const y0: i32 = @intFromFloat(@floor(@max(0, dy0)));
        const x1: i32 = @intFromFloat(@ceil(@min(@as(f32, @floatFromInt(renderer.width)), dx1)));
        const y1: i32 = @intFromFloat(@ceil(@min(@as(f32, @floatFromInt(renderer.height)), dy1)));
        if (x0 >= x1 or y0 >= y1) return;

        const cx = (x + w / 2) * scale;
        const cy = (y + h / 2) * scale;
        const half = @min(w, h) / 2 * scale * 0.55;
        const thickness = @max(1.0, (style.stroke_width orelse (@min(w, h) * 0.14)) * scale);
        const col = toColor(style.color);
        const mask = @import("shell_icons.zig").get(style.id, @intFromFloat(@round(@min(w, h) * scale)));
        const side = @min(w, h) * scale;
        const left = cx - side / 2;
        const top = cy - side / 2;
        // Sample the glyph's own (unrotated) coordinate frame at the point
        // that would land on this destination pixel after rotating by
        // `style.rotation`, i.e. rotate the sample backward.
        const rot = style.rotation;
        const cos_r = @cos(-rot);
        const sin_r = @sin(-rot);

        var py = y0;
        while (py < y1) : (py += 1) {
            var px = x0;
            while (px < x1) : (px += 1) {
                var sx = @as(f32, @floatFromInt(px)) + 0.5;
                var sy = @as(f32, @floatFromInt(py)) + 0.5;
                if (rot != 0) {
                    const dx = sx - cx;
                    const dy = sy - cy;
                    sx = cx + dx * cos_r - dy * sin_r;
                    sy = cy + dx * sin_r + dy * cos_r;
                }
                const cov = if (mask) |bitmap|
                    bitmap.sample((sx - left) / side * @as(f32, @floatFromInt(bitmap.size)) - 0.5, (sy - top) / side * @as(f32, @floatFromInt(bitmap.size)) - 0.5)
                else
                    sdf.coverage(iconDistance(style.id, sx, sy, cx, cy, half, thickness));
                if (cov <= 0) continue;
                blendPixel(&renderer.pixels[@intCast(py * renderer.width + px)], col, cov);
            }
        }
    }
};

pub inline fn toColor(rgba: [4]f32) text_mod.Color {
    return .{ .r = rgba[0], .g = rgba[1], .b = rgba[2], .a = rgba[3] };
}

pub inline fn lerpColor(from: text_mod.Color, to: text_mod.Color, amount: f32) text_mod.Color {
    return .{
        .r = from.r + (to.r - from.r) * amount,
        .g = from.g + (to.g - from.g) * amount,
        .b = from.b + (to.b - from.b) * amount,
        .a = from.a + (to.a - from.a) * amount,
    };
}

pub inline fn lerp4(from: [4]f32, to: [4]f32, amount: f32) [4]f32 {
    return .{ from[0] + (to[0] - from[0]) * amount, from[1] + (to[1] - from[1]) * amount, from[2] + (to[2] - from[2]) * amount, from[3] + (to[3] - from[3]) * amount };
}

// Re-exported so callers don't need a second import just for the blend
// primitive text.zig already had (see text.zig's own use in glyph drawing).
pub const blendPixel = text_mod.blendPixel;

pub fn paint(widget: *const Widget, renderer: *Renderer) void {
    paintTree(widget, renderer);
    paintOverlays(widget, renderer);
}

fn paintLabel(widget: *const Widget, style: TextStyle, renderer: *Renderer) void {
    if (style.pill) return paintPill(widget, style, renderer);
    const x = widget.computed_x;
    const y = widget.computed_y;
    const width = widget.computed_width;
    if (style.wrap) {
        var lines = @import("measure.zig").TextLines.init(style, width, renderer.scale);
        var top = y;
        while (top + lines.line_height <= y + widget.computed_height + 0.01) : (top += lines.line_height) {
            const line = lines.next() orelse break;
            var line_style = style;
            line_style.content = line;
            renderer.drawText(x, top, width, lines.line_height, line_style);
        }
    } else if (style.centered) {
        renderer.drawTextCentered(x, y, width, widget.computed_height, style);
    } else {
        const inset = if (style.right_aligned) @max(0, width - renderer.textWidth(style)) else 0;
        renderer.drawText(x + inset, y, width - inset, widget.computed_height, style);
    }
}

pub fn paintTree(widget: *const Widget, renderer: *Renderer) void {
    var recurse_children = true;
    switch (widget.kind) {
        .container => {},
        .rect => |style| renderer.fillRect(widget.computed_x, widget.computed_y, widget.computed_width, widget.computed_height, style),
        .text => |style| paintLabel(widget, style, renderer),
        .icon => |style| renderer.drawIcon(widget.computed_x, widget.computed_y, widget.computed_width, widget.computed_height, style),
        .image => |data| paintImage(widget, data, renderer),
        .battery => |spec| @import("widgets/battery.zig").paint(renderer, widget.computed_x, widget.computed_y, spec),
        .avatar => @import("widgets/avatar.zig").paint(renderer, widget.computed_x, widget.computed_y, @min(widget.computed_width, widget.computed_height), .{}),
        .row => |data| paintRow(widget, data, renderer),
        .button => |data| paintButton(widget, data, renderer),
        .checkbox => |data| paintCheckbox(widget, data, renderer),
        .text_input => |data| paintTextInput(widget, data, renderer),
        .secret_input => |data| {
            const focused = ui_input.isFocused(widget);
            _ = field_widget.paintSecret(renderer, .{
                .x = widget.computed_x,
                .y = widget.computed_y,
                .w = widget.computed_width,
                .h = widget.computed_height,
            }, data.field, .{ .focused = focused, .trace_phase = ui_input.activeDispatcher().field_trace_phase, .trace_strength = ui_input.activeDispatcher().field_trace_strength, .revealed = data.revealed }, data.input, data.placeholder);
        },
        .scroll_container => |state| {
            paintScrollContainer(widget, state, renderer);
            recurse_children = false;
        },
        .toggle => |data| paintToggle(widget, data, renderer),
        .slider => |data| paintSlider(widget, data, renderer),
        .select => |data| paintSelect(widget, data, renderer),
        .segmented => |data| paintSegmented(widget, data, renderer),
        .swatch => |data| paintSwatch(widget, data, renderer),
        .stepper => |data| paintStepper(widget, data, renderer),
        .arrangement => |data| @import("widgets/arrangement.zig").paint(widget, data, renderer),
    }
    if (recurse_children) {
        if (widget.underlay) |under| under.paint(under.owner, widget, renderer);
    }
    paint_widgets.paintInteractiveProximity(widget, renderer);
    if (recurse_children) {
        const clip = if (widget.grid_breakpoint != null) renderer.effectiveClip() else null;
        for (widget.children) |*child| {
            if (clip) |bounds| {
                const child_height = if (child.kind == .button) child.paintBounds().h else child.computed_height;
                if (child.computed_x + child.computed_width <= bounds.x or child.computed_x >= bounds.x + bounds.w or
                    child.computed_y + child_height <= bounds.y or child.computed_y >= bounds.y + bounds.h) continue;
            }
            paintTree(child, renderer);
        }
    }
}

pub inline fn byte(value: f32) u32 {
    return @intFromFloat(std.math.clamp(value, 0, 1) * 255 + 0.5);
}

test {
    _ = @import("paint_tests.zig");
}
