//! Paints the tab strip of `title_tabs.zig` through the shared renderer. The
//! compositor's titlebar and an app's own in-window strip (`ui/tab_strip.zig`)
//! both draw with this, so the two look the same.
const std = @import("std");
const i18n = @import("i18n");
const theme = @import("../theme.zig");
const paint_mod = @import("../paint.zig");
const IconId = @import("../layout.zig").IconId;
const TextStyle = @import("../layout.zig").TextStyle;
const window_chrome = @import("../window_chrome.zig");
const button = @import("button.zig");
const progress_ring = @import("progress_ring.zig");
const title_tabs = @import("title_tabs.zig");
const Renderer = paint_mod.Renderer;
const Rect = button.Rect;
const Strip = title_tabs.Strip;
const key = title_tabs.key;

/// How far tabs step aside for a tab dropped between them.
const drop_gap: f32 = 14;

/// What the leading button shows: the application's icon when there is one.
pub const Leading = struct { image: ?paint_mod.Image = null, icon: IconId = .generic };

/// Paints `strip` laid out for a band `width` logical pixels wide, from y = 0
/// to the titlebar height. The band's own background is the caller's.
pub fn paint(renderer: *Renderer, width: i32, density: f32, strip: Strip, leading: Leading) void {
    if (strip.tabs.len == 0) return;
    const layout = title_tabs.geometry(width, density, strip);
    const band: f32 = @floatFromInt((window_chrome.Metrics{ .density = density }).titlebarHeight());
    const outer_clip = renderer.clip;
    defer renderer.clip = outer_clip;
    // The selected tab grows down past the band; only the band shows it.
    renderer.clip = paint_mod.intersectClip(outer_clip, .{ .x = 0, .y = 0, .w = @floatFromInt(width), .h = band });
    // The tab being dragged is painted last, over its neighbors.
    for ([_]bool{ false, true }) |dragged_pass| for (strip.tabs[layout.first..][0..layout.count], 0..) |tab, i| {
        if ((strip.drag.dragging() and tab.id == strip.drag.id) != dragged_pass) continue;
        var rect = strip.drag.rect(layout, i);
        // A tab being dragged in from another window opens a gap before its slot.
        if (strip.drop_index) |slot| if (layout.first + i >= slot) {
            rect.x += drop_gap * density;
        };
        const radius = window_chrome.cornerRadius(theme.global.chrome_round_buttons, rect.w, rect.h, theme.global.radius * density * 0.8);
        // The selected tab is the window's content color, grown down into the
        // content with an accent line, so it reads as the open page; the others
        // are bare text that lights up under the pointer.
        const hovered = strip.hover == key(.{ .tab = tab.id });
        const fill: [4]f32 = if (tab.active) theme.global.app_bg else if (hovered) scaled(theme.global.taskbar_hover, 2.0) else .{ 0, 0, 0, 0 };
        var shape = rect;
        if (tab.active) shape.h = band - rect.y + radius;
        const attention_color = switch (tab.attention_kind) {
            .success => theme.global.success orelse @as([4]f32, .{ 52.0 / 255.0, 168.0 / 255.0, 83.0 / 255.0, 1 }),
            .failure, .none => scaled(theme.global.danger, 2.5),
            .neutral => theme.global.info orelse @as([4]f32, .{ 96.0 / 255.0, 165.0 / 255.0, 250.0 / 255.0, 1 }),
        };
        // The retained native canvas is cropped under a compositor rim.
        // Keep the usual fill and hit rect, but place the attention stroke
        // wholly around the visible tab, not around the hidden frame band.
        const outline: ?Rect = if (tab.attention) (if (strip.attention_clip) |clip| title_tabs.attentionOutline(rect, clip) else shape) else null;
        const original_outline = if (outline) |box| std.meta.eql(box, shape) else false;
        renderer.fillRect(shape.x, shape.y, shape.w, shape.h, .{
            .color = fill,
            .radius = radius,
            .border_width = if (original_outline) 1 else 0,
            .border_color = attention_color,
        });
        if (!original_outline) if (outline) |box| {
            renderer.fillRect(box.x, box.y, box.w, box.h, .{
                .color = .{ 0, 0, 0, 0 },
                .radius = @min(radius, @min(box.w, box.h) / 2),
                .border_width = 1,
                .border_color = attention_color,
            });
        };
        if (tab.active) renderer.fillRect(rect.x + 8 * density, band - 2 * density, rect.w - 16 * density, 2 * density, .{ .color = theme.shellPalette().accent });
        var left = rect.x + 12 * density;
        var close = layout.close(i);
        close.x += rect.x - layout.tab(i).x;
        if (strip.segmentIcon(layout.first + i, layout.first)) |icon| {
            const side = @min(16 * density, rect.h - 6);
            if (left + side <= close.x - 3) {
                const y = rect.y + (rect.h - side) / 2;
                switch (icon) {
                    .image => |shown| renderer.drawImageCover(left, y, side, side, 0, shown.image),
                    else => renderer.drawIcon(left, y, side, side, .{ .id = .generic, .color = theme.global.window_fg }),
                }
                left += side + 5 * density;
            }
        }
        if (tab.progress.state != .hidden and left + 11 * density <= close.x - 3) {
            progress_ring.paint(renderer, left + 5.5 * density, rect.y + rect.h / 2, density, tab.progress, strip.spinner_phase);
            left += 16 * density;
        }
        const size = theme.global.taskbar_title_size * density;
        const color = if (tab.active) theme.global.window_fg else theme.global.window_dim;
        if (tab.modified) {
            const bullet: TextStyle = .{ .content = "\u{2022} ", .font_size = size, .color = color };
            renderer.drawText(left, rect.y, @max(0, close.x - left - 3), rect.h, bullet);
            left += renderer.textWidth(bullet);
        }
        renderer.drawText(left, rect.y, @max(0, close.x - left - 3), rect.h, .{
            .content = tab.title,
            .font_size = size,
            .color = color,
        });
        button.paint(renderer, close, .{ .variant = .chrome, .size = .sm, .icon = .close, .icon_scale = 0.39, .label = i18n.tr("Close tab") }, .{ .pointer = if (strip.hover == key(.{ .close = tab.id })) .hover else .idle });
    };
    separators(renderer, layout, density, strip);
    if (strip.drop_index) |slot| {
        const x = layout.x + @as(f32, @floatFromInt(slot -| layout.first)) * (layout.width + 4) - 2 * density + drop_gap * density / 2 - 1.5 * density;
        renderer.fillRect(x, layout.y + 4 * density, 3 * density, layout.height - 8 * density, .{ .color = theme.shellPalette().accent });
    }
    if (layout.leading) |box| {
        leadingBackground(renderer, box, strip.hover);
        const side = @min(20 * density, box.h - 6);
        const x = box.x + (box.w - side) / 2;
        const y = box.y + (box.h - side) / 2;
        if (leading.image) |image| {
            renderer.drawImageCover(x, y, side, side, 0, image);
        } else renderer.drawIcon(x, y, side, side, .{ .id = leading.icon, .color = theme.global.window_fg });
    }
    button.paint(renderer, layout.plus, .{ .variant = .ghost, .size = .sm, .icon = .plus, .label = i18n.tr("New tab"), .radius = navigationRadius(layout.plus) }, .{ .pointer = if (strip.hover == key(.plus)) .hover else .idle });
    arrows(renderer, layout, strip.hover);
}

/// A thin line in the gap before each segment but the first, where the tabs
/// of one application end and the next one's begin.
fn separators(renderer: *Renderer, layout: title_tabs.Geometry, density: f32, strip: Strip) void {
    if (strip.segments.len < 2 or layout.count == 0) return;
    for (strip.segments[1..]) |segment| {
        if (segment.start <= layout.first or segment.start >= layout.first + layout.count) continue;
        const slot: f32 = @floatFromInt(segment.start - layout.first);
        if (layout.vertical) {
            const y = layout.y + slot * layout.pitch() - 2.5 * density;
            renderer.fillRect(layout.x + 6 * density, y, layout.width - 12 * density, density, .{ .color = theme.global.taskbar_border });
        } else {
            // Tabs from the drop slot on step aside for a tab dragged in.
            const drop: f32 = if (strip.drop_index) |index| (if (segment.start >= index) drop_gap * density else 0) else 0;
            const x = layout.x + slot * layout.pitch() - 2.5 * density + drop;
            renderer.fillRect(x, layout.y + 6 * density, density, layout.height - 12 * density, .{ .color = theme.global.taskbar_border });
        }
    }
}

pub fn leadingBackground(renderer: *Renderer, box: Rect, hover: u64) void {
    button.paint(renderer, box, .{ .variant = .ghost, .size = .sm, .radius = navigationRadius(box) }, .{ .pointer = if (hover == key(.leading)) .hover else .idle });
}

pub fn arrows(renderer: *Renderer, layout: title_tabs.Geometry, hover: u64) void {
    if (layout.previous) |box| button.paint(renderer, box, .{ .variant = .ghost, .size = .sm, .icon = if (layout.vertical) .chevron_up else .chevron_left, .radius = navigationRadius(box) }, .{ .pointer = if (hover == key(.previous)) .hover else .idle });
    if (layout.next) |box| button.paint(renderer, box, .{ .variant = .ghost, .size = .sm, .icon = if (layout.vertical) .chevron_down else .chevron_right, .radius = navigationRadius(box) }, .{ .pointer = if (hover == key(.next)) .hover else .idle });
}

/// A straight color with its alpha multiplied, as a premultiplied scale would.
fn scaled(color: [4]f32, factor: f32) [4]f32 {
    return .{ color[0], color[1], color[2], @min(1, color[3] * factor) };
}

fn navigationRadius(rect: Rect) f32 {
    return window_chrome.cornerRadius(theme.global.chrome_round_buttons, rect.w, rect.h, theme.global.radius);
}

/// The tile a tab becomes under the pointer once it is dragged out of its
/// window: its application's icon and its title.
pub const tile_width = 200;
pub const tile_height = 34;

pub fn paintTile(renderer: *Renderer, title: []const u8, icon: ?paint_mod.Image, icon_side: f32) void {
    const palette = theme.shellPalette();
    renderer.palette = palette;
    var fill = palette.window_bg;
    fill[3] = 0.95;
    renderer.fillRect(0, 0, tile_width, tile_height, .{ .color = fill, .radius = 10, .border_width = 1.5, .border_color = palette.accent });
    const icon_y = (tile_height - icon_side) / 2;
    if (icon) |image| renderer.drawImageCover(12, icon_y, icon_side, icon_side, 0, image) else renderer.drawIcon(12, icon_y, icon_side, icon_side, .{ .id = .generic, .color = palette.window_fg });
    const text_x = 12 + icon_side + 8;
    renderer.drawText(text_x, 0, tile_width - text_x - 14, tile_height, .{
        .content = title,
        .font_size = theme.global.taskbar_title_size,
        .color = palette.window_fg,
    });
}

/// How opaque a moved window is while it would join the strip under it, so the
/// drop marker shows through.
pub const joining_opacity: f32 = 0.45;

/// Where the tile's corner is for a pointer at `x`, `y`.
pub fn tilePosition(x: f64, y: f64) [2]i32 {
    return .{ @floor(x - 24), @floor(y - tile_height / 2) };
}
