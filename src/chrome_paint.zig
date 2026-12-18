//! Chrome colors (borders and fill) and painting the window controls with SDF coverage.

const std = @import("std");
const sdf = @import("ui").sdf;
const col = @import("color.zig");
const geometry = @import("geometry.zig");
const theme = @import("ui").theme;
const text = @import("ui").text;
const window_chrome = @import("ui").window_chrome;
const button_glyph_scale = window_chrome.button_glyph_scale;
const Rect = window_chrome.Rect;

pub fn borderFill(hover: f32) Color {
    const amount = clamp01(hover);
    if (amount <= 0) return Color.border();
    if (amount >= 1) return Color.border_hover();
    return Color.lerp(Color.border(), Color.border_hover(), amount);
}

/// Straight border edges, matching the rasterized corner arcs.
pub fn borderColor(hover: f32) col.Premul {
    return borderFill(hover).straight().premultiply();
}

pub fn windowBorderFill(hover: f32, workspace_focus: bool) Color {
    return if (workspace_focus) Color.fromRgba(theme.global.workspace_active_border) else borderFill(hover);
}

pub fn windowBorderColor(hover: f32, workspace_focus: bool) col.Premul {
    return windowBorderFill(hover, workspace_focus).straight().premultiply();
}

/// Chrome backing beneath the border, shared by the header and client sides.
pub fn fillColor() col.Premul {
    return Color.chrome().straight().premultiply();
}

pub const Color = struct {
    r: f32,
    g: f32,
    b: f32,
    a: f32,

    // Decoration-specific colors leave the rest of the shell independent.
    pub fn chrome() Color {
        return fromRgba(theme.global.window_bg);
    }
    fn border() Color {
        return fromRgba(theme.global.window_border);
    }
    pub fn divider() Color {
        return fromRgba(theme.global.window_divider);
    }
    // .window:hover border, .win-btn:hover, .win-btn.close:hover and --text.
    fn border_hover() Color {
        return fromRgba(theme.global.window_border_hover);
    }
    pub fn text() Color {
        return fromRgba(theme.global.window_fg);
    }
    pub fn fromRgba(rgba: [4]f32) Color {
        return .{ .r = rgba[0], .g = rgba[1], .b = rgba[2], .a = rgba[3] };
    }

    pub const fromPremultiplied = @import("ui").blend.fromPremultiplied(Color);
    pub const over = @import("ui").blend.sourceOver(Color);

    pub fn lerp(from: Color, to: Color, amount: f32) Color {
        return .{
            .r = from.r + (to.r - from.r) * amount,
            .g = from.g + (to.g - from.g) * amount,
            .b = from.b + (to.b - from.b) * amount,
            .a = from.a + (to.a - from.a) * amount,
        };
    }

    pub fn scaled(color: Color, alpha: f32) Color {
        return .{ .r = color.r, .g = color.g, .b = color.b, .a = color.a * alpha };
    }

    fn straight(color: Color) col.Straight {
        return .{ .r = color.r, .g = color.g, .b = color.b, .a = color.a };
    }

    pub fn argb(color: Color) u32 {
        return color.straight().argb();
    }
};

/// The window controls of one raster. Everything that does not depend on the
/// pixel (the chip's box and fill, the glyph inks) is worked out once, not for
/// every pixel of the control group.
pub const Controls = struct {
    min_btn: Rect,
    max_btn: Rect,
    close_btn: Rect,
    diag: f32,
    scale: f32,
    maximized: bool,
    glyph_scale: f32,
    // Every glyph lies within 7.6 glyph units of its button's center (the
    // close cross's corners), and its ramp reaches 0.5 / (scale * glyph_scale)
    // beyond that: farther away on either axis its coverage is zero. 9 units
    // leave room for rounding.
    glyph_reach: f32,
    chip: ?window_chrome.ControlChip,
    chip_alpha: f32 = 0,
    min_ink: Color,
    max_ink: Color,
    close_ink: Color,

    pub fn init(
        min_btn: Rect,
        max_btn: Rect,
        close_btn: Rect,
        chip_pos: f32,
        chip_alpha: f32,
        diag: f32,
        scale: f32,
        density: f32,
        maximized: bool,
    ) Controls {
        // Enlarge glyphs within the existing hover chips and hit targets.
        const glyph_scale = density * button_glyph_scale;
        return .{
            .min_btn = min_btn,
            .max_btn = max_btn,
            .close_btn = close_btn,
            .diag = diag,
            .scale = scale,
            .maximized = maximized,
            .glyph_scale = glyph_scale,
            .glyph_reach = 9 * glyph_scale + 0.5 / scale,
            .chip = if (chip_alpha > 0) window_chrome.ControlChip.init(min_btn, max_btn, close_btn, chip_pos, density) else null,
            .chip_alpha = clamp01(chip_alpha),
            .min_ink = Color.fromRgba(window_chrome.controlInk(chip_pos, chip_alpha, .minimize)),
            .max_ink = Color.fromRgba(window_chrome.controlInk(chip_pos, chip_alpha, .maximize)),
            .close_ink = Color.fromRgba(window_chrome.controlInk(chip_pos, chip_alpha, .close)),
        };
    }

    fn reaches(controls: *const Controls, btn: Rect, px: f32, py: f32) bool {
        return @abs(px - btn.centerX()) <= controls.glyph_reach and @abs(py - btn.centerY()) <= controls.glyph_reach;
    }

    fn paintChip(controls: *const Controls, base: Color, px: f32, py: f32) Color {
        var color = base;
        if (controls.chip) |chip| {
            const box = chip.box;
            const distance = if (chip.bevel > 0)
                sdf.sdBeveledBox(px, py, box.x, box.y, box.w, box.h, chip.bevel)
            else
                sdRoundedBox(px, py, box.x, box.y, box.w, box.h, chip.radius);
            const amount = edgeCoverage(distance, controls.scale);
            if (amount > 0) color = Color.fromRgba(chip.fill).scaled(amount * controls.chip_alpha).over(color);
        }
        return color;
    }

    fn paintCloseGlyph(controls: *const Controls, color: Color, px: f32, py: f32) Color {
        const btn = controls.close_btn;
        if (!controls.reaches(btn, px, py)) return color;
        const glyph_scale = controls.glyph_scale;
        const coverage_at_pixel = closeIconCoverage(btn.centerX() + (px - btn.centerX()) / glyph_scale, btn.centerY() + (py - btn.centerY()) / glyph_scale, btn, controls.diag, controls.scale * glyph_scale);
        return if (coverage_at_pixel > 0) controls.close_ink.scaled(coverage_at_pixel).over(color) else color;
    }

    /// Border mode keeps the Buttons mode Close chip and ink, without the other glyphs.
    pub fn paintCloseOnly(controls: *const Controls, base: Color, px: f32, py: f32) Color {
        return controls.paintCloseGlyph(controls.paintChip(base, px, py), px, py);
    }

    pub fn paint(controls: *const Controls, base: Color, px: f32, py: f32) Color {
        var color = controls.paintChip(base, px, py);
        const glyph_scale = controls.glyph_scale;
        if (controls.reaches(controls.min_btn, px, py)) {
            const btn = controls.min_btn;
            const min_cov = minimizeIconCoverage(btn.centerX() + (px - btn.centerX()) / glyph_scale, btn.centerY() + (py - btn.centerY()) / glyph_scale, btn, controls.scale * glyph_scale);
            if (min_cov > 0) color = controls.min_ink.scaled(min_cov).over(color);
        }
        if (controls.reaches(controls.max_btn, px, py)) {
            const btn = controls.max_btn;
            const max_cov = maximizeIconCoverage(btn.centerX() + (px - btn.centerX()) / glyph_scale, btn.centerY() + (py - btn.centerY()) / glyph_scale, btn, controls.scale * glyph_scale, controls.maximized);
            if (max_cov > 0) color = controls.max_ink.scaled(max_cov).over(color);
        }
        return controls.paintCloseGlyph(color, px, py);
    }
};

pub fn minimizeIconCoverage(px: f32, py: f32, btn: Rect, scale: f32) f32 {
    // A 12px dash at the lower edge of the glyph area.
    const cx = btn.centerX();
    const cy = btn.centerY() + 5;
    return edgeCoverage(sdRoundedBox(px, py, cx - 6, cy - 0.85, 12, 1.7, 0.85), scale);
}

pub fn maximizeIconCoverage(px: f32, py: f32, btn: Rect, scale: f32, maximized: bool) f32 {
    // A 10px outlined square, balanced against the dash and close glyph.
    const cx = btn.centerX();
    const cy = btn.centerY();
    if (!maximized) return outlineSquare(px, py, cx, cy, scale);
    // The lower-left window shows only its left and bottom edges, leaving
    // a clear gap around the complete upper-right window.
    const lower = edgeCoverage(@min(
        sdRoundedBox(px, py, cx - 7, cy - 3, 1.5, 10, 0.5),
        sdRoundedBox(px, py, cx - 7, cy + 5.5, 10, 1.5, 0.5),
    ), scale);
    return @max(lower, outlineSquare(px - 2, py + 2, cx, cy, scale));
}

pub fn outlineSquare(px: f32, py: f32, cx: f32, cy: f32, scale: f32) f32 {
    const outer = edgeCoverage(sdRoundedBox(px, py, cx - 5, cy - 5, 10, 10, 1), scale);
    const inner = edgeCoverage(sdRoundedBox(px, py, cx - 3.5, cy - 3.5, 7, 7, 0.5), scale);
    return clamp01(outer - inner);
}

pub const closeIconCoverage = window_chrome.closeIconCoverage;

// Shared with ui/paint.zig, which must not depend on the compositor.
pub const sdQuad = sdf.sdQuad;

pub const sdRoundedBox = sdf.sdRoundedBox;

pub const coverage = sdf.coverage;

// Same ramp, but for a distance measured in logical pixels while sampling on a
// denser grid: the edge stays one device pixel wide however far it is scaled.
pub inline fn edgeCoverage(distance: f32, scale: f32) f32 {
    return clamp01(0.5 - distance * scale);
}

pub fn devicePixels(logical: i32, scale: f32) i32 {
    return geometry.devicePixels(logical, scale);
}

pub inline fn clamp01(value: f32) f32 {
    return @max(0, @min(1, value));
}

test "Border Close paints the same pixels as Buttons Close" {
    const metrics: window_chrome.Metrics = .{};
    const min = window_chrome.controlRectFor(400, .minimize, metrics);
    const max = window_chrome.controlRectFor(400, .maximize, metrics);
    const close = window_chrome.controlRectFor(400, .close, metrics);
    const slot = window_chrome.controlSlot(.close);
    const transparent = Color.fromRgba(@splat(0));
    for ([_]f32{ 1, 1.25, 1.5, 2 }) |scale| for ([_]f32{ 0, 0.5, 1 }) |alpha| {
        const buttons = Controls.init(min, max, close, slot, alpha, std.math.sqrt1_2, scale, metrics.contentScale(), false);
        const border = Controls.init(close, close, close, slot, alpha, std.math.sqrt1_2, scale, metrics.contentScale(), false);
        const width: usize = @intCast(devicePixels(close.w, scale));
        for (0..width) |y| for (0..width) |x| {
            const px = @as(f32, @floatFromInt(close.x)) + (@as(f32, @floatFromInt(x)) + 0.5) / scale;
            const py = @as(f32, @floatFromInt(close.y)) + (@as(f32, @floatFromInt(y)) + 0.5) / scale;
            try std.testing.expectEqual(buttons.paint(transparent, px, py).argb(), border.paintCloseOnly(transparent, px, py).argb());
        };
    };
}
