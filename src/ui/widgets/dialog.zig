// Modal dialog chrome: the card, a header with an icon badge, title and
// subtitle, and an inset panel for the thing being acted on. The polkit
// prompt uses it; Files' delete confirmation has the same shape.
const std = @import("std");
const layout = @import("../layout.zig");
const theme = @import("../theme.zig");
const Renderer = @import("../paint.zig").Renderer;
const Rect = @import("field.zig").Rect;

const chrome = @import("../window_chrome.zig");

/// Position and pointer grab for a dialog embedded in its host's content.
/// Hosts send primary-button events and repaint when motion returns true.
pub const Placement = struct {
    dx: f32 = 0,
    dy: f32 = 0,
    grab: ?struct { x: f64, y: f64 } = null,

    pub fn box(self: Placement, centered: Rect, w: i32, h: i32) Rect {
        var result = centered;
        result.x = std.math.clamp(centered.x + self.dx, 8, @max(8, @as(f32, @floatFromInt(w)) - centered.w - 8));
        result.y = std.math.clamp(centered.y + self.dy, 8, @max(8, @as(f32, @floatFromInt(h)) - centered.h - 8));
        return result;
    }

    pub fn button(self: *Placement, centered: Rect, w: i32, h: i32, x: f64, y: f64, pressed: bool) bool {
        if (!pressed) {
            const grabbed = self.grab != null;
            self.grab = null;
            return grabbed;
        }
        const placed = self.box(centered, w, h);
        const px = x - placed.x;
        const py = y - placed.y;
        const close = closeBox(placed.w);
        if (px < 0 or px >= placed.w or py < 0 or py >= @as(f64, @floatFromInt((chrome.Metrics{}).titlebarHeight()))) return false;
        if (px >= close.x and px < close.x + close.w and py >= close.y and py < close.y + close.h) return false;
        self.grab = .{ .x = px, .y = py };
        return true;
    }

    pub fn motion(self: *Placement, centered: Rect, w: i32, h: i32, x: f64, y: f64) bool {
        const grab = self.grab orelse return false;
        const old = self.box(centered, w, h);
        self.dx = @as(f32, @floatCast(x - grab.x)) - centered.x;
        self.dy = @as(f32, @floatCast(y - grab.y)) - centered.y;
        const placed = self.box(centered, w, h);
        self.dx = placed.x - centered.x;
        self.dy = placed.y - centered.y;
        return placed.x != old.x or placed.y != old.y;
    }
};

/// Keep the app visible while giving the modal focus.
pub fn backdropColor() [4]f32 {
    return theme.global.dialog_backdrop;
}

/// An embedded confirmation with a question, a consequence and a row of actions.
/// Short windows give up space between lines before shrinking the action row.
pub const Confirmation = struct {
    frame: Rect,
    footer: Rect,

    pub const options = @import("widget_toolkit").dialog_footer.Options{ .arrangement = .fill, .gap = 10, .height = 38 };

    pub fn centered(width: i32, height: i32) Confirmation {
        const w: f32 = @floatFromInt(width);
        const h: f32 = @floatFromInt(height);
        const card_w = std.math.clamp(w - 16, 0, 420);
        const card_h = std.math.clamp(h - 16, 0, 170);
        const x = (w - card_w) / 2;
        const y = (h - card_h) / 2;
        const inset = @min(20, card_h / 10 + 3);
        return .{
            .frame = .{ .x = x, .y = y, .w = card_w, .h = card_h },
            .footer = .{ .x = x + inset, .y = y + card_h - inset - options.height, .w = @max(0, card_w - 2 * inset), .h = options.height },
        };
    }

    pub fn paint(self: Confirmation, cr: *anyopaque, title: []const u8, message: []const u8) void {
        const cairo = @import("../cairo.zig");
        const c = @import("c_gfx");
        cairo.setSource(cr, backdropColor());
        c.cairo_paint(@ptrCast(cr));
        var layer = cairo.Layer.beginVisible(cr, self.frame) orelse return;
        paintFrame(&layer.renderer, layer.local());
        layer.finish();

        const spacing = @min(36, (self.footer.y - self.frame.y) / 2.5);
        cairo.setSource(cr, theme.global.window_fg);
        cairo.drawEllipsis(cr, title, self.footer.x, self.frame.y + spacing, self.footer.w, cairo.textSize(), true);
        cairo.drawEllipsis(cr, message, self.footer.x, self.frame.y + 2 * spacing, self.footer.w, cairo.textSize(), false);
    }
};

pub const badge: f32 = 66;
/// Badge's right edge to the title.
pub const title_gap: f32 = 22;

pub fn paintFrame(renderer: *Renderer, box: Rect) void {
    const palette = renderer.palette orelse theme.global;
    // Raise an app card with the theme's soft surface tint. Composite it
    // here so the body stays opaque, including when the theme uses glass.
    const alpha = std.math.clamp(palette.surface[3], 0, 1);
    const background: [4]f32 = .{
        palette.surface[0] * alpha + palette.app_item[0] * (1 - alpha),
        palette.surface[1] * alpha + palette.app_item[1] * (1 - alpha),
        palette.surface[2] * alpha + palette.app_item[2] * (1 - alpha),
        1,
    };
    paintFrameWithBackground(renderer, box, background);
}

/// App dialogs can share the host's menu background without the shell tint.
pub fn paintFrameWithBackground(renderer: *Renderer, box: Rect, background: [4]f32) void {
    const palette = renderer.palette orelse theme.global;
    renderer.fillRect(box.x, box.y, box.w, box.h, .{ .color = background, .radius = palette.radius_lg, .border_width = 1, .border_color = palette.window_border, .relief = palette.dialog_frame_relief });
}

/// An embedded window header: identical height, tint and radius to chrome.
/// Clip the full rounded frame to the title band so its lower edge stays flat.
pub fn paintTitlebar(renderer: *Renderer, box: Rect) void {
    const palette = renderer.palette orelse theme.global;
    const height: f32 = @floatFromInt((chrome.Metrics{}).titlebarHeight());
    const old_clip = renderer.clip;
    renderer.clip = @import("../paint.zig").intersectClip(old_clip, .{ .x = box.x, .y = box.y, .w = box.w, .h = height });
    renderer.fillRect(box.x, box.y, box.w, box.h, .{
        .color = .{ palette.window_bg[0], palette.window_bg[1], palette.window_bg[2], 1 },
        .radius = palette.radius_lg,
        .border_width = 1,
        .border_color = palette.window_border,
    });
    renderer.fillRect(box.x + 1, box.y + height - 1, box.w - 2, 1, .{ .color = palette.window_divider });
    renderer.clip = old_clip;
}

/// Paint each band once, preserving antialiasing at the outer corners.
pub fn paintWindowFrame(renderer: *Renderer, box: Rect, background: ?[4]f32) void {
    paintTitlebar(renderer, box);
    const height: f32 = @floatFromInt((chrome.Metrics{}).titlebarHeight());
    const old_clip = renderer.clip;
    renderer.clip = @import("../paint.zig").intersectClip(old_clip, .{ .x = box.x, .y = box.y + height, .w = box.w, .h = @max(0, box.h - height) });
    if (background) |background_value| paintFrameWithBackground(renderer, box, background_value) else paintFrame(renderer, box);
    renderer.clip = old_clip;
}

pub fn closeBox(width: f32) Rect {
    const box = chrome.controlRect(@intFromFloat(width), .close);
    return .{ .x = @floatFromInt(box.x), .y = @floatFromInt(box.y), .w = @floatFromInt(box.w), .h = @floatFromInt(box.h) };
}

/// The app icon and title use the window's chrome metrics, leaving room for
/// its close control. Dialog bodies keep the app's own text sizes.
pub fn paintWindowTitle(renderer: *Renderer, box: Rect, title: []const u8, icon: layout.IconId, image: ?@import("../paint.zig").Image) void {
    const palette = renderer.palette orelse theme.global;
    const metrics: chrome.Metrics = .{};
    const x = box.x + @as(f32, @floatFromInt(metrics.length(chrome.title_inset)));
    const size: f32 = @floatFromInt(metrics.iconSize());
    const height: f32 = @floatFromInt(metrics.titlebarHeight());
    const y = box.y + @floor((height - size) / 2);
    if (image) |picture| renderer.drawImageCover(x, y, size, size, 0, picture) else renderer.drawIcon(x, y, size, size, .{ .id = icon, .color = palette.fg });
    const tx = x + size + @as(f32, @floatFromInt(metrics.length(chrome.title_icon_gap)));
    renderer.drawText(tx, box.y, @max(0, box.x + closeBox(box.w).x - tx - 8), height - 1, .{ .content = title, .font_size = palette.title_size, .weight = 600, .color = palette.fg });
}

pub const Header = struct {
    icon: layout.IconId,
    title: []const u8,
    subtitle: []const u8 = "",
    /// Body-sized heading and subtitle, with room for a second title line.
    compact: bool = false,
    /// Null is the palette's muted `dim`.
    subtitle_color: ?[4]f32 = null,
};

/// Badge at `x`, `y`; title and subtitle beside it, within `w`.
pub fn paintHeader(renderer: *Renderer, x: f32, y: f32, w: f32, header: Header) void {
    const palette = renderer.palette orelse theme.global;
    const accent = palette.accent;
    renderer.fillRect(x, y, badge, badge, .{ .color = .{ accent[0], accent[1], accent[2], accent[3] * palette.dialog_badge_alpha }, .radius = palette.dialog_badge_radius });
    // The accent lifted toward white so the glyph reads on its own tint.
    const glyph: [4]f32 = .{ accent[0] + (1 - accent[0]) * palette.dialog_glyph_lift, accent[1] + (1 - accent[1]) * palette.dialog_glyph_lift, accent[2] + (1 - accent[2]) * palette.dialog_glyph_lift, accent[3] };
    renderer.drawIcon(x + 15, y + 14, 36, 36, .{ .id = header.icon, .color = glyph });
    const tx = x + badge + title_gap;
    const title_width = @max(0, w - badge - title_gap);
    if (header.compact) {
        paintTwoLines(renderer, .{ .x = tx, .y = y, .w = title_width, .h = badge }, .{
            .content = header.title,
            .font_size = palette.font_size,
            .weight = 600,
            .color = palette.fg,
        }, .{
            .content = header.subtitle,
            .font_size = palette.font_size,
            .color = header.subtitle_color orelse palette.dim,
        });
        return;
    }
    renderer.drawText(tx, y, title_width, 38, .{ .content = header.title, .font_size = palette.dialog_title_size, .weight = 600, .color = palette.fg });
    if (header.subtitle.len > 0) renderer.drawText(tx, y + 39, title_width, 26, .{ .content = header.subtitle, .font_size = palette.dialog_subtitle_size, .color = header.subtitle_color orelse palette.dim });
}

/// Centre up to two lines of text and an optional subtitle in a dialog row.
pub fn paintTwoLines(renderer: *Renderer, box: Rect, style: layout.TextStyle, subtitle: ?layout.TextStyle) void {
    var lines = @import("../measure.zig").TextLines.init(style, box.w, renderer.scale);
    const first = lines.next() orelse "";
    const second = lines.next();
    var count: f32 = 1;
    if (second != null) count += 1;
    if (subtitle != null) count += 1;
    const line_height = @min(box.h / count, lines.line_height + 4);
    var top = box.y + (box.h - line_height * count) / 2;
    var title = style;
    title.content = first;
    renderer.drawText(box.x, top, box.w, line_height, title);
    top += line_height;
    if (second) |line| {
        title.content = line;
        renderer.drawText(box.x, top, box.w, line_height, title);
        top += line_height;
    }
    if (subtitle) |caption| renderer.drawText(box.x, top, box.w, line_height, caption);
}

/// The panel holding what the dialog is about (an account, a file).
pub fn paintInset(renderer: *Renderer, box: Rect) void {
    const palette = renderer.palette orelse theme.global;
    renderer.fillRect(box.x, box.y, box.w, box.h, .{ .color = palette.surface, .radius = palette.dialog_inset_radius, .relief = palette.dialog_inset_relief });
}

test "header badge takes an accent tint and the frame opaque app colors" {
    var pixels: [200 * 100]u32 = @splat(0);
    var r = Renderer.init(&pixels, 200, 100, 1);
    var t: theme.Theme = .{};
    t.window_bg = .{ 1, 1, 1, 1 };
    t.app_item = .{ 0, 0, 0, 0.2 };
    t.radius_lg = 10;
    t.surface = .{ 1, 1, 1, 0 };
    t.accent = .{ 1, 0, 0, 1 };
    r.palette = t;
    paintFrame(&r, .{ .x = 0, .y = 0, .w = 200, .h = 100 });
    try std.testing.expectEqual(@as(u32, 0xff000000), pixels[50 * 200 + 100]);
    try std.testing.expectEqual(@as(u32, 0), pixels[0]);
    // The radius follows window chrome rather than the old fixed 18 px.
    try std.testing.expectEqual(@as(u32, 0xff000000), pixels[12 * 200 + 1]);
    paintHeader(&r, 10, 10, 180, .{ .icon = .lock, .title = "" });
    // Badge's straight top edge, clear of the glyph: red at 18% over black.
    const tint = pixels[12 * 200 + 40];
    try std.testing.expect((tint >> 16) & 0xff > 30 and (tint >> 16) & 0xff < 60);
    try std.testing.expectEqual(@as(u32, 0), tint & 0xffff);
}
