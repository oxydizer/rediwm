//! Window decoration geometry and close glyph shared by compositor chrome
//! and app dialogs. No compositor or Wayland dependencies.
const std = @import("std");
const theme = @import("theme.zig");
const sdf = @import("sdf.zig");
const sdRoundedBox = sdf.sdRoundedBox;
pub const title_inset: i32 = 18;
pub const title_icon_size: i32 = 22;
pub const title_icon_gap: i32 = 10;
const icon_scale: f32 = 1.11;
pub const button_glyph_scale: f32 = icon_scale * 1.1;
pub const control_radius: f32 = 4;
/// Round chrome uses half the shorter side: circles for controls, pills for tabs.
pub fn cornerRadius(round: bool, width: f32, height: f32, default_radius: f32) f32 {
    return if (round) @min(width, height) / 2 else default_radius;
}

pub const ControlKind = enum { minimize, maximize, close };

/// Where a control sits on the hover chip's glide axis.
pub fn controlSlot(kind: ControlKind) f32 {
    return switch (kind) {
        .minimize => 0,
        .maximize => 1,
        .close => 2,
    };
}

/// Position and tint follow one continuous slot coordinate, regardless
/// of whether the three button rectangles run horizontally or vertically.
pub const ControlChip = struct {
    box: @import("paint.zig").ClipRect,
    radius: f32,
    bevel: f32,
    fill: [4]f32,

    pub fn init(minimize: Rect, maximize: Rect, close: Rect, position: f32, density: f32) ControlChip {
        const pos = std.math.clamp(position, 0, 2);
        const from = if (pos >= 1) maximize else minimize;
        const to = if (pos >= 1) close else maximize;
        const amount = if (pos >= 1) pos - 1 else pos;
        const width = interpolate(from.w, to.w, amount);
        const height = interpolate(from.h, to.h, amount);
        const tokens = &theme.global;
        var close_fill = tokens.window_close_hover;
        close_fill[3] *= tokens.window_close_hover_alpha;
        return .{
            .box = .{ .x = interpolate(from.x, to.x, amount), .y = interpolate(from.y, to.y, amount), .w = width, .h = height },
            .radius = cornerRadius(tokens.chrome_round_buttons, width, height, control_radius * density),
            .bevel = tokens.chrome_button_bevel * density,
            .fill = @import("paint.zig").lerp4(tokens.surface_hover, close_fill, @max(0, pos - 1)),
        };
    }

    fn interpolate(from: i32, to: i32, amount: f32) f32 {
        const start: f32 = @floatFromInt(from);
        return start + (@as(f32, @floatFromInt(to)) - start) * amount;
    }
};

pub fn controlInk(position: f32, opacity: f32, kind: ControlKind) [4]f32 {
    const tokens = &theme.global;
    // Keep the theme's dim brightness without its blue tint on the controls.
    const dim = tokens.window_dim;
    const brightness = dim[0] * 0.2126 + dim[1] * 0.7152 + dim[2] * 0.0722;
    const weight = @max(0, 1 - @abs(position - controlSlot(kind))) * clamp01(opacity);
    return @import("paint.zig").lerp4(.{ brightness, brightness, brightness, dim[3] }, if (kind == .close) tokens.window_close_fg else tokens.window_fg, weight);
}

// Charcoal header with evenly spaced, unboxed window controls.
pub fn frameBorder() i32 {
    return outerBorder() + innerBorder();
}

pub fn outerBorder() i32 {
    return @intFromFloat(@round(std.math.clamp(theme.global.window_border_width, 1, 16)));
}

pub fn innerBorder() i32 {
    return @intFromFloat(@round(std.math.clamp(theme.global.window_inner_border_width, 0, 16)));
}
const btn_size: i32 = 34;
const close_size: i32 = 34;
// Preserve the original icon/control proportions when changing bar height.
const reference_titlebar_height: f32 = 55;
// Decoration density and the user-selected height are independent of output raster scale.
pub const Metrics = struct {
    density: f32 = 1,

    pub fn contentScale(self: Metrics) f32 {
        return self.density * theme.global.chrome_height / reference_titlebar_height;
    }

    pub fn length(self: Metrics, value: i32) i32 {
        return @max(1, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(value)) * self.contentScale()))));
    }

    pub fn iconSize(self: Metrics) i32 {
        return @max(1, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(title_icon_size)) * self.contentScale() * icon_scale))));
    }

    pub fn titleInset(self: Metrics) i32 {
        return self.length(title_inset);
    }

    pub fn titlebarHeight(self: Metrics) i32 {
        return @max(1, @as(i32, @intFromFloat(@round(theme.global.chrome_height * self.density))));
    }

    pub fn controlGap(self: Metrics) i32 {
        return @as(i32, @intFromFloat(@round(theme.global.chrome_control_gap * self.density)));
    }
};

pub fn frameRadius() f32 {
    return theme.global.radius_lg;
}

pub const Rect = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,

    pub fn contains(rect: Rect, px: f64, py: f64) bool {
        return px >= @as(f64, @floatFromInt(rect.x)) and
            px < @as(f64, @floatFromInt(rect.x + rect.w)) and
            py >= @as(f64, @floatFromInt(rect.y)) and
            py < @as(f64, @floatFromInt(rect.y + rect.h));
    }

    pub fn centerX(rect: Rect) f32 {
        return @as(f32, @floatFromInt(rect.x)) + @as(f32, @floatFromInt(rect.w)) / 2;
    }

    pub fn centerY(rect: Rect) f32 {
        return @as(f32, @floatFromInt(rect.y)) + @as(f32, @floatFromInt(rect.h)) / 2;
    }
};

/// The control band's segments with border window controls, and the window
/// grid's cells: the same nine places, as on a keypad read top-left first.
/// The band has no `center`.
pub const Slot = enum { top_left, top, top_right, left, center, right, bottom_left, bottom, bottom_right };

/// The band segment under (`x`, `y`), in frame coordinates, for a frame of
/// `width` × `height` with a band `band` px wide inside its edge. The corners
/// are L-shaped and reach a quarter of each side; the rest of each side is its
/// middle segment. Null off the band. The caller checks the window outline.
pub fn bandSlotAt(width: i32, height: i32, band: i32, x: f64, y: f64) ?Slot {
    const w: f64 = @floatFromInt(width);
    const h: f64 = @floatFromInt(height);
    const b: f64 = @floatFromInt(band);
    if (band <= 0 or x < 0 or y < 0 or x >= w or y >= h) return null;
    const on_top = y < b;
    const on_bottom = y >= h - b;
    const on_left = x < b;
    const on_right = x >= w - b;
    if (!(on_top or on_bottom or on_left or on_right)) return null;
    const left_quarter = x < w / 4;
    const right_quarter = x >= w - w / 4;
    const top_quarter = y < h / 4;
    const bottom_quarter = y >= h - h / 4;
    if (left_quarter and top_quarter) return .top_left;
    if (right_quarter and top_quarter) return .top_right;
    if (left_quarter and bottom_quarter) return .bottom_left;
    if (right_quarter and bottom_quarter) return .bottom_right;
    if (on_top) return .top;
    if (on_bottom) return .bottom;
    return if (on_left) .left else .right;
}

test "band segments: L corners take a quarter of each side" {
    const width = 400;
    const height = 200;
    const band = 6;
    // Off the band: inside, outside, and with no band at all.
    try std.testing.expectEqual(@as(?Slot, null), bandSlotAt(width, height, band, 200, 100));
    try std.testing.expectEqual(@as(?Slot, null), bandSlotAt(width, height, band, -1, 100));
    try std.testing.expectEqual(@as(?Slot, null), bandSlotAt(width, height, 0, 0, 0));
    // Middle segments.
    try std.testing.expectEqual(@as(?Slot, .top), bandSlotAt(width, height, band, 200, 2));
    try std.testing.expectEqual(@as(?Slot, .bottom), bandSlotAt(width, height, band, 200, 197));
    try std.testing.expectEqual(@as(?Slot, .left), bandSlotAt(width, height, band, 3, 100));
    try std.testing.expectEqual(@as(?Slot, .right), bandSlotAt(width, height, band, 397, 100));
    // An L corner runs along both sides up to the quarter mark.
    try std.testing.expectEqual(@as(?Slot, .top_left), bandSlotAt(width, height, band, 99, 2));
    try std.testing.expectEqual(@as(?Slot, .top), bandSlotAt(width, height, band, 100, 2));
    try std.testing.expectEqual(@as(?Slot, .top_left), bandSlotAt(width, height, band, 3, 49));
    try std.testing.expectEqual(@as(?Slot, .left), bandSlotAt(width, height, band, 3, 50));
    try std.testing.expectEqual(@as(?Slot, .top_right), bandSlotAt(width, height, band, 397, 10));
    try std.testing.expectEqual(@as(?Slot, .bottom_left), bandSlotAt(width, height, band, 3, 190));
    try std.testing.expectEqual(@as(?Slot, .bottom_right), bandSlotAt(width, height, band, 350, 197));
}

pub fn controlRect(frame_width: i32, kind: ControlKind) Rect {
    return controlRectScaled(frame_width, kind, 1);
}

pub fn controlRectScaled(frame_width: i32, kind: ControlKind, density: f32) Rect {
    return controlRectFor(frame_width, kind, .{ .density = density });
}

pub fn controlRectFor(frame_width: i32, kind: ControlKind, metrics: Metrics) Rect {
    const right_pad: i32 = @intFromFloat(@round(theme.global.chrome_control_right_pad * metrics.contentScale()));
    const close_x = frame_width - frameBorder() - right_pad - metrics.length(close_size);
    const max_x = close_x - metrics.controlGap() - metrics.length(btn_size);
    const min_x = max_x - metrics.controlGap() - metrics.length(btn_size);
    const centered_y = @divTrunc(metrics.titlebarHeight() - metrics.length(btn_size), 2);
    const shift_y: i32 = @intFromFloat(@round(theme.global.chrome_control_offset_y * metrics.density));
    const y = std.math.clamp(centered_y + shift_y, 0, @max(0, metrics.titlebarHeight() - metrics.length(btn_size) - frameBorder()));
    return switch (kind) {
        .close => .{
            .x = close_x,
            .y = y,
            .w = metrics.length(close_size),
            .h = metrics.length(close_size),
        },
        .maximize => .{
            .x = max_x,
            .y = y,
            .w = metrics.length(btn_size),
            .h = metrics.length(btn_size),
        },
        .minimize => .{
            .x = min_x,
            .y = y,
            .w = metrics.length(btn_size),
            .h = metrics.length(btn_size),
        },
    };
}

const close_half_length: f32 = 7.5;
const close_half_stroke: f32 = 0.95;

pub fn closeIconCoverage(px: f32, py: f32, btn: Rect, diag: f32, scale: f32) f32 {
    return closeCoverage(px, py, btn.centerX(), btn.centerY(), diag, scale);
}

/// Scale the same cross to an exact ink size in device pixels. The caller
/// supplies the pixel's offset from the painted center, not a rounded origin.
pub fn sizedCloseIconCoverage(dx: f32, dy: f32, span: f32) f32 {
    const diag = std.math.sqrt1_2;
    const scale = span / (2 * (close_half_length + close_half_stroke) * diag);
    return closeCoverage(dx / scale, dy / scale, 0, 0, diag, scale);
}

fn closeCoverage(px: f32, py: f32, cx: f32, cy: f32, diag: f32, scale: f32) f32 {
    const distance = @min(
        sdOrientedBox(px, py, cx, cy, close_half_length, close_half_stroke, diag, diag),
        sdOrientedBox(px, py, cx, cy, close_half_length, close_half_stroke, diag, -diag),
    );
    return edgeCoverage(distance, scale);
}

test "sized close cross is centered on both odd and even pixel grids" {
    for ([_]u32{ 21, 32 }) |size| {
        const center = @as(f32, @floatFromInt(size)) / 2;
        for (0..size) |row| for (0..size) |column| {
            const x = @as(f32, @floatFromInt(column)) + 0.5 - center;
            const y = @as(f32, @floatFromInt(row)) + 0.5 - center;
            const coverage = sizedCloseIconCoverage(x, y, center);
            try std.testing.expectApproxEqAbs(coverage, sizedCloseIconCoverage(-x, y, center), 1e-5);
            try std.testing.expectApproxEqAbs(coverage, sizedCloseIconCoverage(x, -y, center), 1e-5);
        };
    }
}

inline fn sdOrientedBox(px: f32, py: f32, cx: f32, cy: f32, half_w: f32, half_h: f32, cos_a: f32, sin_a: f32) f32 {
    const dx = px - cx;
    const dy = py - cy;
    const rx = cos_a * dx + sin_a * dy;
    const ry = -sin_a * dx + cos_a * dy;
    const qx = @abs(rx) - half_w;
    const qy = @abs(ry) - half_h;
    const outside_x = @max(qx, 0);
    const outside_y = @max(qy, 0);
    return @min(@max(qx, qy), 0) + @sqrt(outside_x * outside_x + outside_y * outside_y);
}

// Same ramp, but for a distance measured in logical pixels while sampling on a
// denser grid: the edge stays one device pixel wide however far it is scaled.
inline fn edgeCoverage(distance: f32, scale: f32) f32 {
    return clamp01(0.5 - distance * scale);
}

inline fn clamp01(value: f32) f32 {
    return @max(0, @min(1, value));
}
