//! Window decoration geometry and close glyph shared by compositor chrome
//! and app dialogs. No compositor or Wayland dependencies.
const std = @import("std");
const theme = @import("theme.zig");
const anim = @import("anim.zig");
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

/// The hover chip's motion, on the slot axis of `controlSlot`.
pub const ChipGlide = struct {
    pos: anim.Anim = .{},
    alpha: anim.Anim = .{ .property = .opacity },

    /// The chip fades in where the pointer lands, then glides to whichever
    /// button the pointer visits next; leaving every button only fades it,
    /// in place.
    pub fn retarget(self: *ChipGlide, now_ms: i64, control: ?ControlKind) void {
        const fade = anim.curveFor(.titlebar_chip_fade);
        const slot = controlSlot(control orelse return self.alpha.retargetTo(now_ms, 0, fade));
        if (self.alpha.value(now_ms) <= 0.01) {
            self.pos.cancel(slot);
        } else {
            self.pos.retargetTo(now_ms, slot, anim.curveFor(.titlebar_chip));
        }
        self.alpha.retargetTo(now_ms, 1, fade);
    }

    /// Whether the picture changed since the last sample.
    pub fn sample(self: *ChipGlide, now_ms: i64, scale: f32) bool {
        // Both samplers must run: they track their own last value. One slot
        // is roughly 32 logical px, a button's pitch.
        const moved = self.pos.sampleChanged(now_ms, anim.rasterPixelQuantum(scale) / 32);
        const faded = self.alpha.sampleChanged(now_ms, anim.rasterAlphaQuantum());
        return moved or faded;
    }

    pub fn settled(self: *const ChipGlide, now_ms: i64) bool {
        return self.pos.settled(now_ms) and self.alpha.settled(now_ms);
    }
};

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
/// Both compositor hosts reserve the same logical ring depths. App
/// dialogs use frameBorder() because they never have a control band.
pub const RimWidths = struct {
    outer: i32,
    inner: i32,
    band: i32,

    pub fn depth(self: RimWidths) i32 {
        return self.outer + self.inner + self.band;
    }
    pub fn ring(self: RimWidths) i32 {
        return self.outer + self.inner;
    }
};

pub fn controlBandWidth(enabled: bool) i32 {
    return if (enabled) @intFromFloat(@round(std.math.clamp(theme.global.window_band_width, 4, 12))) else 0;
}

pub fn rimWidths(border_controls: bool) RimWidths {
    return .{ .outer = outerBorder(), .inner = innerBorder(), .band = controlBandWidth(border_controls) };
}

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

/// Actual compositor frame extents in logical pixels. The Classic header
/// includes the top ring; side rails add their width on exactly one side.
/// Both hosts use the same client/outer geometry conversion.
pub const FrameInsets = struct {
    left: i32 = 0,
    top: i32 = 0,
    right: i32 = 0,
    bottom: i32 = 0,

    pub fn classic(border: i32, titlebar: i32, footer: i32, rail_extra: i32, rail_left: bool) FrameInsets {
        return .{
            .left = border + if (rail_left) rail_extra else @as(i32, 0),
            .top = titlebar,
            .right = border + if (rail_left) @as(i32, 0) else rail_extra,
            .bottom = footer,
        };
    }

    pub fn symmetric(depth: i32) FrameInsets {
        return .{ .left = depth, .top = depth, .right = depth, .bottom = depth };
    }

    pub fn horizontal(self: FrameInsets) i32 {
        return self.left + self.right;
    }

    pub fn vertical(self: FrameInsets) i32 {
        return self.top + self.bottom;
    }

    /// The caller supplies the actual committed client allocation.
    pub fn outerBox(self: FrameInsets, client: anytype) ?@TypeOf(client) {
        if (client.width <= 0 or client.height <= 0) return null;
        var outer = client;
        outer.x = std.math.sub(i32, client.x, self.left) catch return null;
        outer.y = std.math.sub(i32, client.y, self.top) catch return null;
        outer.width = std.math.add(i32, client.width, std.math.add(i32, self.left, self.right) catch return null) catch return null;
        outer.height = std.math.add(i32, client.height, std.math.add(i32, self.top, self.bottom) catch return null) catch return null;
        return if (outer.width > 0 and outer.height > 0) outer else null;
    }

    pub fn clientBox(self: FrameInsets, outer: anytype) ?@TypeOf(outer) {
        var client = outer;
        client.x = std.math.add(i32, outer.x, self.left) catch return null;
        client.y = std.math.add(i32, outer.y, self.top) catch return null;
        client.width = std.math.sub(i32, outer.width, std.math.add(i32, self.left, self.right) catch return null) catch return null;
        client.height = std.math.sub(i32, outer.height, std.math.add(i32, self.top, self.bottom) catch return null) catch return null;
        return if (client.width > 0 and client.height > 0) client else null;
    }
};

test "Classic and native shared frame extents preserve client geometry" {
    const t = std.testing;
    const Box = struct { x: i32, y: i32, width: i32, height: i32 };
    const client: Box = .{ .x = -300, .y = 70, .width = 400, .height = 260 };
    const header = FrameInsets.classic(8, 46, 8, 0, false);
    try t.expectEqualDeep(Box{ .x = -308, .y = 24, .width = 416, .height = 314 }, header.outerBox(client).?);
    for ([_]FrameInsets{ header, FrameInsets.symmetric(8), FrameInsets.classic(8, 46, 8, 60, true), FrameInsets.classic(8, 46, 8, 60, false) }) |frame| {
        try t.expectEqualDeep(client, frame.clientBox(frame.outerBox(client).?).?);
    }
    try t.expect(FrameInsets.symmetric(8).clientBox(Box{ .x = 0, .y = 0, .width = 16, .height = 20 }) == null);
    try t.expect(header.outerBox(Box{ .x = std.math.minInt(i32), .y = 0, .width = 1, .height = 1 }) == null);
}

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

pub fn closeIconCoverage(px: f32, py: f32, btn: Rect, diag: f32, scale: f32) f32 {
    // Match the other controls with a compact, 12px diagonal cross.
    const cx = btn.centerX();
    const cy = btn.centerY();
    const distance = @min(
        sdOrientedBox(px, py, cx, cy, 7.5, 0.95, diag, diag),
        sdOrientedBox(px, py, cx, cy, 7.5, 0.95, diag, -diag),
    );
    return edgeCoverage(distance, scale);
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
