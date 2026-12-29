//! Classic taskbar logical geometry. Renderers and input hosts consume the same sizes.
const std = @import("std");
const ui = @import("ui");
const ui_theme = ui.theme;
const shape = @import("shape.zig");

pub const default_bar_height: i32 = 54;
/// Logical px between the bar and the output edge it sits on, kept small
/// enough that a bad theme can't push the bar off the screen.
pub const max_edge_gap: f32 = 64;
pub const edge_pad: i32 = 20;
// Anchor sizes at the original 54px bar / 8px item gap (a
// 42px-tall chip with a 23px icon tile). Every other taskbar-item size below
// is a function of the live bar height and item gap, scaled from these two
// anchors, so shrinking `taskbar_size` (down to `min_bar_height`) or growing
// `chip_gap` shrinks the pills/tiles/tray targets together instead of
// clipping or leaving them floating in oversized empty space.
pub const min_bar_height: i32 = 36;
pub const base_chip_size: i32 = 42;
pub const icon_scale: f32 = 0.8 * 1.1;
pub const base_tile_size: f32 = 26 * icon_scale;
pub const tile_radius: f32 = 4;

// Top/bottom breathing room around each chip pill. Tied to the same
// "Window item gap" slider that spaces pills horizontally (chipGap above),
// so one control changes both at once; capped so a large gap can't collapse
// the pill down to nothing.
pub const default_chip_vertical_margin: f32 = (@as(f32, @floatFromInt(default_bar_height)) - @as(f32, @floatFromInt(base_chip_size))) / 2;
pub const max_chip_vertical_margin: f32 = 16.0;
pub const min_chip_size: i32 = 18;
pub const min_tile_size: i32 = 10;
pub const icon_text_gap: i32 = 9;
pub const title_pad_right: i32 = 16;

pub const base_tray_hit: i32 = 34;
pub const min_tray_hit: i32 = 20;
pub const tray_radius: f32 = 5;
pub const tray_gap: i32 = 6;

pub const clock_gap: i32 = 16;
pub const chip_clock_gap: i32 = 16;

pub fn barHeight() i32 {
    return @intFromFloat(@round(ui_theme.global.taskbar_size));
}

pub fn edgeGap() i32 {
    return @intFromFloat(@round(std.math.clamp(ui_theme.global.taskbar_edge_gap, 0, max_edge_gap)));
}

/// What the bar claims from its output edge: its height and its gap.
pub fn reservedHeight() i32 {
    return barHeight() + edgeGap();
}

pub fn chipGap() i32 {
    return @intFromFloat(@round(ui_theme.global.chip_gap));
}

pub fn chipVerticalMargin() f32 {
    const margin_per_gap_px = default_chip_vertical_margin / 8.0; // original 8px gap anchor
    return @min(ui_theme.global.chip_gap * margin_per_gap_px, max_chip_vertical_margin);
}

pub fn chipSize() i32 {
    const raw = @as(f32, @floatFromInt(barHeight())) - 2 * chipVerticalMargin();
    return @max(min_chip_size, @as(i32, @intFromFloat(@round(raw))));
}

pub fn tileSize() i32 {
    const ratio = base_tile_size / @as(f32, @floatFromInt(base_chip_size));
    return @max(min_tile_size, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(chipSize())) * ratio))));
}

pub fn chipPad() i32 {
    return @divTrunc(chipSize() - tileSize(), 2);
}

pub fn trayHit() i32 {
    const ratio = @as(f32, @floatFromInt(base_tray_hit)) / @as(f32, @floatFromInt(base_chip_size));
    return @max(min_tray_hit, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(chipSize())) * ratio))));
}

// Same height as the chip row so the whole strip lines up.
pub fn buttonSize() i32 {
    return chipSize();
}

pub fn startButtonGap() i32 {
    return @intFromFloat(@round(ui_theme.global.start_button_gap));
}

/// Logical size the start button logo is drawn at.
pub fn startIconSize() i32 {
    const configured: i32 = @intFromFloat(@round(ui_theme.global.start_button_icon_size));
    return @max(8, @min(configured, buttonSize()));
}

/// Logical px a chip raster reaches past each side of its chip: room for a
/// raised chip's relief shadows (`chip_button.rasterPad`).
pub fn chipRasterPad() i32 {
    return @import("chip_button.zig").rasterPad(ui_theme.global);
}

/// What the theme's `taskbar_shape` means for items and pixels, worked out once
/// per change of the text, bar height or item margin: whether the bar is a
/// polygon and how far in its ends push the items. Reading it costs a hash of the
/// text, so it can sit in hit testing.
pub const PolygonInfo = struct { key: u64 = 0, active: bool = false, insets: shape.Insets = .{} };
pub const PolygonCache = struct {
    info: PolygonInfo = .{},

    pub fn resolve(self: *PolygonCache, shapes: bool, comptime polygonsReady: fn () bool) PolygonInfo {
        const text = ui_theme.global.taskbar_shape;
        if (text.len == 0 or !shapes) return .{};
        const margin = chipVerticalMargin();
        const height = barHeight();
        const key = std.hash.Wyhash.hash(@as(u64, @bitCast(@as(i64, height))) ^ (@as(u64, @as(u32, @bitCast(margin))) << 32), text) | 1;
        if (self.info.key == key) return self.info;
        const h: f64 = @floatFromInt(height);
        const active = shape.polygon(text, 1600, h) != null and polygonsReady();
        self.info = .{
            .key = key,
            .active = active,
            .insets = if (active) shape.polygonInsets(text, h, margin, h - margin) else .{},
        };
        return self.info;
    }
};

pub const End = enum { left, right };
pub fn barRadius(info: PolygonInfo) f32 {
    if (info.active) return 0;
    return shape.effectiveRadius(ui_theme.global.taskbar_radius, barHeight());
}
pub fn endInset(info: PolygonInfo, end: End) i32 {
    if (info.active) return if (end == .left) info.insets.left else info.insets.right;
    return shape.cornerInset(barRadius(info), chipVerticalMargin());
}
pub fn startButtonLeft(info: PolygonInfo) i32 {
    return startButtonGap() + endInset(info, .left);
}
pub fn rightPad(info: PolygonInfo) i32 {
    return @max(edge_pad, endInset(info, .right) + startButtonGap());
}
pub fn firstChipX(info: PolygonInfo) i32 {
    return startButtonLeft(info) + buttonSize() + startButtonGap();
}
pub fn startButtonBox(comptime Box: type, bar_box: Box, start_x: i32, vertical_item: ?Box) Box {
    const size = buttonSize();
    if (vertical_item) |area| return .{ .x = area.x, .y = area.y + @divTrunc(area.height - size, 2), .width = size, .height = size };
    return .{ .x = bar_box.x + start_x, .y = bar_box.y + @divTrunc(bar_box.height - size, 2), .width = size, .height = size };
}

pub fn captureWidthFor(label_width: i32, side_width: ?i32) i32 {
    const padded = @max(trayHit(), label_width + 24);
    return if (side_width) |width| @max(1, @min(width - 8, padded)) else padded;
}

pub fn fitChipWidth(max_w: f32, count: usize, available: f32) f32 {
    if (count == 0) return max_w;
    const extra_gaps: usize = if (count > 1) count - 1 else 0;
    const gap_total = @as(f32, @floatFromInt(chipGap())) * @as(f32, @floatFromInt(extra_gaps));
    const each = (available - gap_total) / @as(f32, @floatFromInt(count));
    return @max(1, @min(max_w, each));
}

pub fn rowPitch() i32 {
    return barHeight() + chipGap();
}

pub fn preferredChipWidth(icons_only: bool) f32 {
    const minimum: f32 = @floatFromInt(chipSize());
    return if (icons_only) minimum else @max(minimum, ui_theme.global.chip_width);
}
pub fn tileX(width: f32, x: f32, icons_only: bool) f32 {
    const inset = if (icons_only) (width - @as(f32, @floatFromInt(tileSize()))) / 2 else @as(f32, @floatFromInt(chipPad()));
    return x + inset;
}
pub fn chipBox(width: f32, x: f32, bar_height: i32, origin_x: i32, origin_y: i32) ui.widgets.button.Rect {
    const chip_y: f32 = @floatFromInt(@divTrunc(bar_height - chipSize(), 2));
    return .{ .x = x - @as(f32, @floatFromInt(origin_x)), .y = chip_y - @as(f32, @floatFromInt(origin_y)), .w = width, .h = @floatFromInt(chipSize()) };
}

pub const AppKind = enum { file_explorer, notes, terminal, settings, text_doc, browser, other };
pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}

pub fn matchesAny(app_id: []const u8, title: []const u8, needles: []const []const u8) bool {
    for (needles) |needle| {
        if (containsIgnoreCase(app_id, needle) or containsIgnoreCase(title, needle)) return true;
    }
    return false;
}

pub fn classifyText(app_id: []const u8, title: []const u8) AppKind {
    if (matchesAny(app_id, title, &.{ "term", "foot", "alacritty", "kitty", "konsole", "xterm" })) return .terminal;
    if (matchesAny(app_id, title, &.{ "file", "explorer", "nautilus", "files", "dolphin" })) return .file_explorer;
    if (matchesAny(app_id, title, &.{"note"})) return .notes;
    if (matchesAny(app_id, title, &.{ "setting", "config" })) return .settings;
    if (matchesAny(app_id, title, &.{ "browser", "firefox", "chrom", "web" })) return .browser;
    if (matchesAny(app_id, title, &.{ "text", "doc", "edit", "gedit", "vim", "emacs", "write" })) return .text_doc;
    return .other;
}

pub fn monogram(app_id: []const u8, title: []const u8, storage: *[4]u8) []const u8 {
    const source = if (title.len > 0) title else if (app_id.len > 0) app_id else "?";
    const first = source[0];
    if (first < 0x80) {
        storage[0] = std.ascii.toUpper(first);
        return storage[0..1];
    }
    var end: usize = 1;
    while (end < source.len and end < 4 and (source[end] & 0xc0) == 0x80) : (end += 1) {}
    @memcpy(storage[0..end], source[0..end]);
    return storage[0..end];
}

pub fn chipTitle(app_id: []const u8, title: []const u8) []const u8 {
    if (title.len > 0) return title;
    if (app_id.len > 0) return app_id;
    return "";
}

test {
    _ = @import("geometry_model_tests.zig");
}
