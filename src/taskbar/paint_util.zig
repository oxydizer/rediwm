//! Taskbar paint helpers: colors, fills and signed-distance shapes.

const std = @import("std");
const ui_theme = @import("ui").theme;
const model = @import("geometry_model.zig");
const sdf = @import("ui").sdf;
const text = @import("ui").text;
const AppKind = model.AppKind;

// ---- Colors (design-system tokens shared with chrome.zig where noted) ----
pub const Color = struct {
    r: f32,
    g: f32,
    b: f32,
    a: f32,

    // Exact CSS tints; glass.c supplies the filtered backdrop underneath.
    pub fn bar_fill() Color {
        return fromRgba(ui_theme.taskbar(.taskbar_bg));
    }
    pub fn hairline() Color {
        return fromRgba(ui_theme.taskbar(.border_soft));
    }
    // The bar's own outline; unset it is the hairline `border_soft` always drew.
    pub fn outline() Color {
        return fromRgba(ui_theme.taskbar(.taskbar_outline) orelse ui_theme.taskbar(.border_soft));
    }
    pub fn chip_idle() Color {
        return fromRgba(ui_theme.taskbar(.taskbar_surface));
    }
    pub fn hover_fill() Color {
        return fromRgba(ui_theme.taskbar(.surface_hover));
    }
    pub fn active_fill() Color {
        return fromRgba(ui_theme.taskbar(.taskbar_hover)).scaled(2.8);
    }
    pub fn fromRgba(channels: [4]f32) Color {
        return .{ .r = channels[0], .g = channels[1], .b = channels[2], .a = channels[3] };
    }
    pub fn chip_title_idle() text.Color {
        return textColor(fromRgba(ui_theme.taskbar(.window_fg)));
    }
    pub fn tray_icon() Color {
        return fromRgba(ui_theme.taskbar(.window_fg));
    }
    pub fn tray_icon_hover() Color {
        return fromRgba(ui_theme.taskbar(.window_fg));
    }
    pub const glyph = Color{ .r = 1, .g = 1, .b = 1, .a = 0.96 };
    pub fn clock_time() text.Color {
        return textColor(fromRgba(ui_theme.taskbar(.window_fg)));
    }
    pub fn clock_date() text.Color {
        return textColor(fromRgba(ui_theme.taskbar(.window_dim)));
    }

    pub const fromPremultiplied = @import("ui").blend.fromPremultiplied(Color);
    pub const over = @import("ui").blend.sourceOver(Color);

    pub fn lerp(from: Color, to: Color, amount: f32) Color {
        const clamped = clamp01(amount);
        return .{
            .r = from.r + (to.r - from.r) * clamped,
            .g = from.g + (to.g - from.g) * clamped,
            .b = from.b + (to.b - from.b) * clamped,
            .a = from.a + (to.a - from.a) * clamped,
        };
    }

    pub fn scaled(color: Color, alpha: f32) Color {
        return .{ .r = color.r, .g = color.g, .b = color.b, .a = clamp01(color.a * alpha) };
    }

    pub fn argb(color: Color) u32 {
        return @import("ui").blend.argbFromStraight(.{ color.r, color.g, color.b, color.a });
    }
};

// ---- Tile fills, straight from the App Fills table (135deg gradients) ----
pub const Fill = union(enum) { solid: Color, gradient: struct { a: Color, b: Color } };

pub const TileStyle = struct { fill: Fill, hairline: bool };

pub fn hex(r: u8, g: u8, b: u8) Color {
    return .{ .r = @as(f32, @floatFromInt(r)) / 255.0, .g = @as(f32, @floatFromInt(g)) / 255.0, .b = @as(f32, @floatFromInt(b)) / 255.0, .a = 1 };
}

pub fn tileStyle(kind: AppKind) TileStyle {
    return switch (kind) {
        .file_explorer => .{ .fill = .{ .gradient = .{ .a = hex(0x22, 0xd3, 0xee), .b = hex(0x08, 0x91, 0xb2) } }, .hairline = false },
        .notes => .{ .fill = .{ .gradient = .{ .a = hex(0xfb, 0xbf, 0x24), .b = hex(0xd9, 0x76, 0x06) } }, .hairline = false },
        .terminal => .{ .fill = .{ .solid = hex(0x0d, 0x11, 0x17) }, .hairline = true },
        .settings, .other => .{ .fill = .{ .solid = Color{ .r = 1, .g = 1, .b = 1, .a = 0.08 } }, .hairline = true },
        .text_doc => .{ .fill = .{ .gradient = .{ .a = hex(0x60, 0xa5, 0xfa), .b = hex(0x25, 0x63, 0xeb) } }, .hairline = false },
        .browser => .{ .fill = .{ .gradient = .{ .a = hex(0x38, 0xbd, 0xf8), .b = hex(0x63, 0x66, 0xf1) } }, .hairline = false },
    };
}

pub fn textColor(color: Color) text.Color {
    return .{ .r = color.r, .g = color.g, .b = color.b, .a = color.a };
}

pub fn gradientColor(from: Color, to: Color, px: f32, py: f32, x: f32, y: f32, w: f32, h: f32) Color {
    // A 135deg (top-left to bottom-right) diagonal, which for a square tile
    // is just the averaged normalized projection onto both axes.
    const amount = clamp01(((px - x) / w + (py - y) / h) / 2);
    return Color.lerp(from, to, amount);
}

// ---- SDF primitives and per-app glyphs (26x26 tile, coords tile-centered) ----
pub fn sdCircle(px: f32, py: f32, cx: f32, cy: f32, radius: f32) f32 {
    return @sqrt((px - cx) * (px - cx) + (py - cy) * (py - cy)) - radius;
}

// Terminal and the unrecognized-client fallback are stamped as text
// afterward (">_" and a monogram) instead of hand-drawn vectors.
pub fn glyphSd(kind: AppKind, gx: f32, gy: f32) ?f32 {
    return switch (kind) {
        .file_explorer => @min(
            sdf.sdRoundedBox(gx, gy, -8, -3, 16, 9, 2),
            sdf.sdRoundedBox(gx, gy, -8, -6, 7, 4, 1),
        ),
        .notes => @min(
            @min(
                sdf.sdRoundedBox(gx, gy, -7, -6, 14, 2, 1),
                sdf.sdRoundedBox(gx, gy, -7, -1, 14, 2, 1),
            ),
            sdf.sdRoundedBox(gx, gy, -7, 4, 10, 2, 1),
        ),
        .settings => @min(
            @abs(sdCircle(gx, gy, 0, 0, 7)) - 1.6,
            sdCircle(gx, gy, 0, 0, 2),
        ),
        .text_doc => @min(
            @min(
                @abs(sdf.sdRoundedBox(gx, gy, -7, -9, 14, 18, 2)) - 1.4,
                sdf.sdRoundedBox(gx, gy, -4, -3, 8, 1.6, 0.8),
            ),
            sdf.sdRoundedBox(gx, gy, -4, 1, 8, 1.6, 0.8),
        ),
        .browser => @min(
            @min(
                @abs(sdCircle(gx, gy, 0, 0, 9)) - 1.6,
                sdf.sdRoundedBox(gx, gy, -9, -0.8, 18, 1.6, 0.8),
            ),
            sdf.sdRoundedBox(gx, gy, -0.8, -9, 1.6, 18, 0.8),
        ),
        .terminal, .other => null,
    };
}

pub fn edgeCoverage(distance: f32, scale: f32) f32 {
    return clamp01(0.5 - distance * scale);
}

pub fn clamp01(value: f32) f32 {
    return @max(0, @min(1, value));
}
