//! Glyph layers for adaptive contrast (D1 of docs/plans/taskbar-adaptive-contrast.md).
//!
//! Under Clear Air a tray item is painted as two rasters of the same box: its
//! body (the hover pill) and, above it, its monochrome glyph alone. Only the
//! glyph layer names the bar's glass, so the pass draws it black or white while
//! the body keeps its colours. With no glass named, the pair composites to the
//! single raster painted otherwise (`over`), so nothing changes visibly.
//!
//! Pure: what `paint.zig` and `syncMaterial` decide, with no scene or server.
const std = @import("std");

/// Whether the bar paints glyph layers at all: taskbar materials on with Clear
/// Air chosen, the bar has glass, and the renderer adapts (GLES2; Vulkan is B1).
/// Transient states (parked, fullscreen, a conventional fallback) do not change
/// it: they only stop naming the glass, so the layers are not repainted for them.
pub fn wanted(material_enabled: bool, clear_air: bool, has_glass: bool, gles2: bool) bool {
    return material_enabled and clear_air and has_glass and gles2;
}

/// What a tray glyph shows now, as far as adaptation goes.
pub const Glyph = struct {
    /// A semantic colour: muted volume, offline network (its blink included).
    alert: bool = false,
    /// Transfers in any state but the plain idle arrow: the arc and dots keep
    /// their colours, so the item is painted as one raster.
    busy: bool = false,
};

/// Whether a tray item is painted as body and glyph layers.
pub fn adapts(layers: bool, glyph: Glyph) bool {
    return layers and !glyph.alert and !glyph.busy;
}

/// The fill under a tray glyph: the hover pill, `fill` (straight sRGB as
/// displayed) at `hover` strength, premultiplied for `setContrastUnder`.
pub fn hoverUnder(fill: [4]f32, hover: f32) [4]f32 {
    const a = std.math.clamp(fill[3] * hover, 0, 1);
    return .{
        std.math.clamp(fill[0], 0, 1) * a,
        std.math.clamp(fill[1], 0, 1) * a,
        std.math.clamp(fill[2], 0, 1) * a,
        a,
    };
}

/// Identifies a glyph raster from everything that draws it, so a repaint of the
/// body alone (a hover step, whose pill changes but whose glyph does not) keeps
/// the glyph raster. `parts` is a struct of integers, enums, bools and byte
/// slices (floats as their bits). Never 0, which stands for "none painted".
pub fn key(parts: anytype) u64 {
    var hasher = std.hash.Wyhash.init(0x6c61_7965_7273);
    std.hash.autoHashStrat(&hasher, parts, .Deep);
    const value = hasher.final();
    return if (value == 0) 1 else value;
}

/// A glyph pixel composited over a body pixel, both premultiplied ARGB8888,
/// rounded as the pass's 8-bit blend does: what the two layers show together.
pub fn over(glyph: u32, body: u32) u32 {
    const inverse: u32 = 255 - (glyph >> 24);
    var result: u32 = 0;
    inline for (.{ 24, 16, 8, 0 }) |shift| {
        const g = (glyph >> shift) & 255;
        const b = (body >> shift) & 255;
        const channel: u32 = @min(255, g + (b * inverse + 127) / 255);
        result |= channel << shift;
    }
    return result;
}

test "glyph layers only under Clear Air with glass on GLES2" {
    try std.testing.expect(wanted(true, true, true, true));
    try std.testing.expect(!wanted(false, true, true, true));
    try std.testing.expect(!wanted(true, false, true, true));
    try std.testing.expect(!wanted(true, true, false, true));
    try std.testing.expect(!wanted(true, true, true, false));
}

test "alerts and busy transfers keep one raster" {
    try std.testing.expect(adapts(true, .{}));
    try std.testing.expect(!adapts(false, .{}));
    try std.testing.expect(!adapts(true, .{ .alert = true }));
    try std.testing.expect(!adapts(true, .{ .busy = true }));
}

test "the hover pill under a glyph is premultiplied and follows the hover" {
    const fill: [4]f32 = .{ 1, 0.5, 0.25, 0.4 };
    try std.testing.expectEqual([4]f32{ 0, 0, 0, 0 }, hoverUnder(fill, 0));
    const half = hoverUnder(fill, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), half[3], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), half[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.05), half[2], 1e-6);
    // Premultiplied: no channel above alpha, at every hover step.
    var step: f32 = 0;
    while (step <= 1) : (step += 0.125) {
        const under = hoverUnder(.{ 1.5, 1, 1, 0.9 }, step);
        for (under[0..3]) |channel| try std.testing.expect(channel <= under[3] + 1e-6);
    }
}

test "a glyph key changes with what draws the glyph, not with the hover pill" {
    const base = .{ .kind = @as(u8, 2), .press = @as(u32, @bitCast(@as(f32, 1))), .label = @as([]const u8, "EN") };
    const same = .{ .kind = @as(u8, 2), .press = @as(u32, @bitCast(@as(f32, 1))), .label = @as([]const u8, "EN") };
    const pressed = .{ .kind = @as(u8, 2), .press = @as(u32, @bitCast(@as(f32, 0.92))), .label = @as([]const u8, "EN") };
    const other = .{ .kind = @as(u8, 2), .press = @as(u32, @bitCast(@as(f32, 1))), .label = @as([]const u8, "DE") };
    try std.testing.expectEqual(key(base), key(same));
    try std.testing.expect(key(base) != key(pressed));
    try std.testing.expect(key(base) != key(other));
    try std.testing.expect(key(base) != 0);
}

test "over composites premultiplied pixels as the pass blends them" {
    // Transparent glyph: the body. Opaque glyph: the glyph.
    try std.testing.expectEqual(@as(u32, 0x80402010), over(0, 0x80402010));
    try std.testing.expectEqual(@as(u32, 0xff112233), over(0xff112233, 0x80402010));
    // Half-covered white over opaque black: half gray, opaque.
    try std.testing.expectEqual(@as(u32, 0xff808080), over(0x80808080, 0xff000000));
}

/// Custom artwork keeps its colours unless the theme explicitly opts in.
pub fn startAdapts(layers: bool, custom: bool, opt_in: bool) bool {
    return layers and (!custom or opt_in);
}

test "Start artwork adaptation is opt-in for custom logos" {
    try std.testing.expect(startAdapts(true, false, false));
    try std.testing.expect(!startAdapts(true, true, false));
    try std.testing.expect(startAdapts(true, true, true));
    try std.testing.expect(!startAdapts(false, true, true));
}

/// Titles adapt only on horizontal bars with a sufficiently translucent resting chip.
pub fn titleAdapts(layers: bool, vertical: bool, icons_only: bool, resting_alpha: f32) bool {
    return layers and !vertical and !icons_only and resting_alpha >= 0 and resting_alpha <= 0.25;
}

test "title adaptation respects orientation, layout and resting opacity" {
    try std.testing.expect(titleAdapts(true, false, false, 0));
    try std.testing.expect(titleAdapts(true, false, false, 0.25));
    try std.testing.expect(!titleAdapts(true, false, false, 0.251));
    try std.testing.expect(!titleAdapts(true, true, false, 0));
    try std.testing.expect(!titleAdapts(true, false, true, 0));
    try std.testing.expect(!titleAdapts(false, false, false, 0));
    try std.testing.expect(!titleAdapts(true, false, false, -0.1));
    try std.testing.expect(!titleAdapts(true, false, false, std.math.nan(f32)));
}

/// Raster inputs only; body hover, relief and backdrop are deliberately absent.
pub const TitleKey = struct {
    rect: [4]i32,
    box: [3]i32,
    scale: u32,
    title: []const u8,
    font_generation: u32,
    size: u32,
    color: [4]u32,
};

pub fn titleKey(inputs: TitleKey) u64 {
    return key(inputs);
}

test "title raster identity tracks text font color and device geometry" {
    const base: TitleKey = .{
        .rect = .{ 32, 8, 100, 38 },
        .box = .{ 10, 150, 54 },
        .scale = @bitCast(@as(f32, 1)),
        .title = "Terminal",
        .font_generation = 1,
        .size = @bitCast(@as(f32, 12)),
        .color = @splat(@bitCast(@as(f32, 1))),
    };
    const original = titleKey(base);
    try std.testing.expect(original != 0);
    try std.testing.expectEqual(original, titleKey(base));
    var changed = base;
    changed.title = "Terminal 2";
    try std.testing.expect(original != titleKey(changed));
    changed = base;
    changed.font_generation += 1;
    try std.testing.expect(original != titleKey(changed));
    changed = base;
    changed.scale = @bitCast(@as(f32, 1.5));
    try std.testing.expect(original != titleKey(changed));
    changed = base;
    changed.rect[2] -= 1;
    try std.testing.expect(original != titleKey(changed));
    changed = base;
    changed.color[3] = @bitCast(@as(f32, 0.5));
    try std.testing.expect(original != titleKey(changed));
    changed = base;
    changed.size = @bitCast(@as(f32, 14));
    try std.testing.expect(original != titleKey(changed));
}
