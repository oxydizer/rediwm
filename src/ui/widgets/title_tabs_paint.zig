//! Paints the tab strip of `title_tabs.zig` through the shared renderer. The
//! compositor's titlebar and an app's own in-window strip (`ui/tab_strip.zig`)
//! both draw with this, so the two look the same.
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
pub fn paint(r: *Renderer, width: i32, density: f32, strip: Strip, leading: Leading) void {
    if (strip.tabs.len == 0) return;
    const g = title_tabs.geometry(width, density, strip);
    const band: f32 = @floatFromInt((window_chrome.Metrics{ .density = density }).titlebarHeight());
    const outer_clip = r.clip;
    defer r.clip = outer_clip;
    // The selected tab grows down past the band; only the band shows it.
    r.clip = paint_mod.intersectClip(outer_clip, .{ .x = 0, .y = 0, .w = @floatFromInt(width), .h = band });
    // The tab being dragged is painted last, over its neighbours.
    for ([_]bool{ false, true }) |dragged_pass| for (strip.tabs[g.first..][0..g.count], 0..) |t, i| {
        if ((strip.drag.dragging() and t.id == strip.drag.id) != dragged_pass) continue;
        var rect = strip.drag.rect(g, i);
        // A tab being dragged in from another window opens a gap before its slot.
        if (strip.drop_index) |slot| if (g.first + i >= slot) {
            rect.x += drop_gap * density;
        };
        const radius = window_chrome.cornerRadius(theme.global.chrome_round_buttons, rect.w, rect.h, theme.global.radius * density * 0.8);
        // The selected tab is the window's content colour, grown down into the
        // content with an accent line, so it reads as the open page; the others
        // are bare text that lights up under the pointer.
        const hovered = strip.hover == key(.{ .tab = t.id });
        const fill: [4]f32 = if (t.active) theme.global.app_bg else if (hovered) scaled(theme.global.taskbar_hover, 2.0) else .{ 0, 0, 0, 0 };
        var shape = rect;
        if (t.active) shape.h = band - rect.y + radius;
        r.fillRect(shape.x, shape.y, shape.w, shape.h, .{
            .color = fill,
            .radius = radius,
            .border_width = if (t.attention) 1 else 0,
            .border_color = scaled(theme.global.danger, 2.5),
        });
        if (t.active) r.fillRect(rect.x + 8 * density, band - 2 * density, rect.w - 16 * density, 2 * density, .{ .color = theme.shellPalette().accent });
        var left = rect.x + 12 * density;
        var close = g.close(i);
        close.x += rect.x - g.tab(i).x;
        if (t.progress.state != .hidden and left + 11 * density <= close.x - 3) {
            progress_ring.paint(r, left + 5.5 * density, rect.y + rect.h / 2, density, t.progress, strip.spinner_phase);
            left += 16 * density;
        }
        const size = theme.global.taskbar_title_size * density;
        const color = if (t.active) theme.global.window_fg else theme.global.window_dim;
        if (t.modified) {
            const bullet: TextStyle = .{ .content = "\u{2022} ", .font_size = size, .color = color };
            r.drawText(left, rect.y, @max(0, close.x - left - 3), rect.h, bullet);
            left += r.textWidth(bullet);
        }
        r.drawText(left, rect.y, @max(0, close.x - left - 3), rect.h, .{
            .content = if (t.active and strip.notice != .none) (if (strip.notice == .opening) "Opening…" else "No new window; retry +") else t.title,
            .font_size = size,
            .color = color,
        });
        button.paint(r, close, .{ .variant = .chrome, .size = .sm, .icon = .close, .icon_scale = 0.39, .label = i18n.tr("Close tab") }, .{ .pointer = if (strip.hover == key(.{ .close = t.id })) .hover else .idle });
    };
    if (strip.drop_index) |slot| {
        const x = g.x + @as(f32, @floatFromInt(slot -| g.first)) * (g.width + 4) - 2 * density + drop_gap * density / 2 - 1.5 * density;
        r.fillRect(x, g.y + 4 * density, 3 * density, g.height - 8 * density, .{ .color = theme.shellPalette().accent });
    }
    if (g.leading) |box| {
        button.paint(r, box, .{ .variant = .ghost, .size = .sm, .radius = navigationRadius(box) }, .{ .pointer = if (strip.hover == key(.leading)) .hover else .idle });
        const side = @min(20 * density, box.h - 6);
        const x = box.x + (box.w - side) / 2;
        const y = box.y + (box.h - side) / 2;
        if (leading.image) |image| {
            r.drawImageCover(x, y, side, side, 0, image);
        } else r.drawIcon(x, y, side, side, .{ .id = leading.icon, .color = theme.global.window_fg });
    }
    button.paint(r, g.plus, .{ .variant = .ghost, .size = .sm, .icon = .plus, .label = i18n.tr("New tab"), .radius = navigationRadius(g.plus) }, .{ .pointer = if (strip.notice == .opening) .disabled else if (strip.hover == key(.plus)) .hover else .idle });
    if (g.previous) |box| button.paint(r, box, .{ .variant = .ghost, .size = .sm, .icon = .chevron_left, .radius = navigationRadius(box) }, .{ .pointer = if (strip.hover == key(.previous)) .hover else .idle });
    if (g.next) |box| button.paint(r, box, .{ .variant = .ghost, .size = .sm, .icon = .chevron_right, .radius = navigationRadius(box) }, .{ .pointer = if (strip.hover == key(.next)) .hover else .idle });
}

/// A straight colour with its alpha multiplied, as a premultiplied scale would.
fn scaled(color: [4]f32, factor: f32) [4]f32 {
    return .{ color[0], color[1], color[2], @min(1, color[3] * factor) };
}

fn navigationRadius(rect: Rect) f32 {
    return window_chrome.cornerRadius(theme.global.chrome_round_buttons, rect.w, rect.h, theme.global.radius);
}
