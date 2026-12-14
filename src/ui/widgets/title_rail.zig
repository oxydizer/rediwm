//! Vertical layout for the shared published-tab strip. All boxes are frame-local.
//! The painter uses the same layout translated to the rail buffer's origin.
const std = @import("std");
const tabs = @import("title_tabs.zig");
const chrome = @import("../window_chrome.zig");
const theme = @import("../theme.zig");
const paint_mod = @import("../paint.zig");
const Renderer = paint_mod.Renderer;
const Box = chrome.Rect;
const Rect = paint_mod.ClipRect;
const Icon = @import("../layout.zig").IconId;
const Color = [4]f32;

pub const compact_width = 52;
pub const expanded_width = 224;
pub const label_threshold = 70;
pub const Action = enum { none, close, maximize, restore, collapse, toggle };
pub const actions = [_]Action{ .close, .maximize, .restore, .collapse, .toggle };

fn number(value: anytype) f32 {
    return @floatFromInt(value);
}
pub fn rect(box: Box) Rect {
    return .{ .x = number(box.x), .y = number(box.y), .w = number(box.w), .h = number(box.h) };
}

pub const Layout = struct {
    x: i32,
    width: i32,
    height: i32,
    left: bool,
    wide: bool,
    density: f32,

    fn px(self: Layout, value: i32) i32 {
        return @intFromFloat(@round(number(value) * self.density));
    }
    fn step(self: Layout) i32 {
        return @max(1, @min(self.px(36), @divTrunc(self.height, 10)));
    }
    pub fn bounds(self: Layout) Box {
        return .{ .x = self.x, .y = 0, .w = self.width, .h = self.height };
    }
    pub fn control(self: Layout, kind: Action) Box {
        const step_px = self.step();
        const side = @min(self.px(30), step_px);
        const x = if (!self.wide) @divTrunc(self.width - side, 2) else if (self.left) self.px(6) else self.width - side - self.px(6);
        const index: i32 = switch (kind) {
            .close => 0,
            .maximize => 1,
            .restore => 2,
            .collapse => 3,
            .toggle, .none => 0,
        };
        return .{ .x = self.x + x, .y = if (kind == .toggle) self.height - step_px else @divTrunc(step_px - side, 2) + index * step_px + @min(5, @divTrunc(step_px, 6)), .w = side, .h = side };
    }
    pub fn action(self: Layout, x: f64, y: f64) Action {
        for (actions) |kind| if (self.control(kind).contains(x, y)) return kind;
        return .none;
    }
    fn divider(self: Layout) i32 {
        return 4 * self.step() + @min(12, @divTrunc(self.step(), 3));
    }
    pub fn icon(self: Layout) Box {
        const side = if (self.wide) @min(self.px(60), @min(self.step() * 2, @divTrunc(self.width, 3))) else @min(self.px(26), self.step());
        const x = if (self.wide) (if (self.left) self.control(.close).w + self.px(12) else self.px(12)) else @divTrunc(self.width - side, 2);
        return .{ .x = self.x + x, .y = if (self.wide) self.px(12) else self.divider() + self.px(8), .w = side, .h = side };
    }
    pub fn geometry(self: Layout, strip: tabs.Strip) tabs.Geometry {
        const pad = number(self.px(6));
        const x = number(self.x) + pad;
        const w = @max(1, number(self.width) - 2 * pad);
        const step_px = number(self.step());
        const top = number(self.divider()) + @min(10, step_px * 0.3) + if (strip.leading and !self.wide) step_px else @as(f32, 0);
        const bottom = number(self.height) - step_px * 1.65;
        const available = @max(0, bottom - top);
        const add_h = @min(if (self.wide) 30 * self.density else 40 * self.density, available * 0.39);
        const row_h = @min(if (self.wide) 34 * self.density else 40 * self.density, @max(1, available - add_h - 4));
        const count = @min(strip.tabs.len, @as(usize, @intFromFloat(@floor((available - add_h) / (row_h + 4)))));
        return .{
            .vertical = true,
            .compact = !self.wide,
            .x = x,
            .y = top,
            .width = w,
            .height = row_h,
            .count = count,
            .first = @min(strip.first, strip.tabs.len -| count),
            .leading = if (strip.leading) rect(self.icon()) else null,
            .previous = null,
            .next = null,
            .plus = .{ .x = x, .y = top + number(count) * (row_h + 4), .w = w, .h = add_h },
        };
    }
};

fn icon(renderer: *Renderer, box: Rect, id: Icon, color: Color, size: f32) void {
    renderer.drawIcon(box.x + (box.w - size) / 2, box.y + (box.h - size) / 2, size, size, .{ .id = id, .color = color });
}
fn tile(renderer: *Renderer, box: Rect, active: bool, hover: bool) void {
    const tokens = &theme.global;
    renderer.fillRect(box.x, box.y, box.w, box.h, .{ .color = if (active) alpha(tokens.window_fg, 0.14) else if (hover) tokens.surface_hover else tokens.surface, .radius = tokens.radius, .border_width = 1, .border_color = if (active) alpha(tokens.window_fg, 0.28) else tokens.border });
}
fn alpha(color: Color, amount: f32) Color {
    return .{ color[0], color[1], color[2], amount };
}
fn pip(renderer: *Renderer, box: Rect) void {
    const accent = theme.global.accent_2;
    for (1..5) |i| {
        const halo = number(i);
        renderer.fillRect(box.x - halo, box.y - halo, box.w + 2 * halo, box.h + 2 * halo, .{ .color = alpha(accent, 0.035), .radius = halo + 1 });
    }
    renderer.fillRect(box.x, box.y, box.w, box.h, .{ .color = accent, .radius = 1 });
}
fn controls(renderer: *Renderer, layout: Layout, hover: Action, highlight: f32, maximized: bool, parked: bool) void {
    const tokens = &theme.global;
    for (actions) |kind| {
        const box = rect(layout.control(kind));
        const disabled = (kind == .restore and !maximized) or (kind == .maximize and maximized);
        const hot = hover == kind and !disabled;
        const fill = if (kind == .close) tokens.window_close_hover else tokens.surface_hover;
        if (hot) renderer.fillRect(box.x, box.y, box.w, box.h, .{ .color = alpha(fill, fill[3] * highlight), .radius = tokens.radius });
        const color = if (disabled) alpha(tokens.window_dim, 0.32) else if (hot) tokens.window_fg else tokens.window_dim;
        const size = @min(box.h * 0.52, 16 * layout.density);
        const cx = box.x + box.w / 2;
        const cy = box.y + box.h / 2;
        switch (kind) {
            .close => icon(renderer, box, .close, color, size),
            .maximize => renderer.fillRect(cx - size * 0.32, cy - size * 0.32, size * 0.64, size * 0.64, .{ .color = .{ 0, 0, 0, 0 }, .border_width = 1.25, .border_color = color, .radius = 1.5 }),
            .restore => {
                const side = size * 0.53;
                for ([_]f32{ -1.6, 1.6 }) |shift| renderer.fillRect(cx - side / 2 + shift, cy - side / 2 - shift, side, side, .{ .color = .{ 0, 0, 0, 0 }, .radius = 1, .border_width = 1.2, .border_color = color });
            },
            .collapse, .toggle => {
                for ([_]f32{ -1, 1 }) |dir| {
                    var half = box;
                    half.x += dir * size * (if (kind == .toggle) @as(f32, 0.26) else 0.14);
                    const points_left = if (kind == .collapse) layout.left == parked else (dir < 0) != layout.wide;
                    icon(renderer, half, if (points_left) .chevron_left else .chevron_right, color, size * 0.86);
                    if (kind == .toggle) {
                        renderer.fillRect(cx + dir * size * 0.68 - 0.65, cy - size * 0.4, 1.3, size * 0.8, .{ .color = color });
                        renderer.fillRect(cx + (if (layout.wide) dir * size * 0.33 else 0) - size * 0.16, cy - 0.6, size * 0.32, 1.2, .{ .color = color });
                    }
                }
            },
            .none => unreachable,
        }
    }
    const toggle = rect(layout.control(.toggle));
    if (layout.step() > 20) for (0..3) |i| renderer.fillRect(number(layout.width) / 2 - 7, toggle.y - 14 + number(i) * 4, 14, 1.5, .{ .color = alpha(tokens.window_dim, 0.58), .radius = 1 });
}

pub fn label(renderer: *Renderer, box: Rect, close: Rect, title: []const u8, hot: bool, active: bool, density: f32) void {
    const tokens = &theme.global;
    const left = if (close.x < box.x + box.w / 2) close.x + close.w + 6 else box.x + 11 * density;
    const end = if (close.x < box.x + box.w / 2) box.x + box.w - 8 else close.x - 3;
    renderer.drawText(left, box.y, @max(0, end - left), box.h, .{ .content = title, .font_size = tokens.taskbar_title_size * density, .color = if (active) tokens.window_fg else tokens.window_dim });
    if (hot) renderer.fillRect(close.x, close.y, close.w, close.h, .{ .color = tokens.window_close_hover, .radius = 5 });
    icon(renderer, close, .close, if (hot) tokens.window_fg else tokens.window_dim, 11 * density);
}

fn paintTabs(renderer: *Renderer, layout: Layout, strip: tabs.Strip) void {
    const geom = layout.geometry(strip);
    const tokens = &theme.global;
    for ([_]bool{ false, true }) |dragged| for (strip.tabs[geom.first..][0..geom.count], 0..) |entry, i| {
        if ((strip.drag.dragging() and strip.drag.id == entry.id) != dragged) continue;
        const box = strip.drag.rect(geom, i);
        const hot = strip.hover == tabs.key(.{ .close = entry.id });
        tile(renderer, box, entry.active, hot or strip.hover == tabs.key(.{ .tab = entry.id }));
        if (layout.wide) {
            var close = geom.close(i);
            close.y += box.y - geom.tab(i).y;
            var text = box;
            if (entry.progress.state != .hidden) text.x += 15;
            label(renderer, text, close, entry.title, hot, entry.active, layout.density);
        } else if (entry.progress.state == .hidden) {
            const index = i + geom.first;
            const letters = [_]u8{ @intCast('A' + (index / 26 -| 1)), @intCast('A' + index % 26) };
            renderer.drawTextCentered(box.x, box.y, box.w, box.h, .{ .content = if (index < 26) letters[1..] else &letters, .font_size = tokens.title_size * layout.density, .color = if (entry.active) tokens.window_fg else tokens.window_dim });
        }
        if (entry.progress.state != .hidden) @import("progress_ring.zig").paint(renderer, box.x + if (layout.wide) @as(f32, 15) else box.w / 2, box.y + box.h / 2, layout.density, entry.progress, strip.spinner_phase);
        if (entry.modified or entry.attention) renderer.fillRect(box.x + 5, box.y + 4, 4, 4, .{ .color = if (entry.attention) tokens.danger else tokens.window_fg, .radius = 2 });
        if (entry.active) pip(renderer, if (layout.wide) .{ .x = box.x + 3, .y = box.y + box.h * 0.2, .w = 2, .h = box.h * 0.6 } else .{ .x = box.x + box.w * 0.22, .y = box.y + box.h - 5, .w = box.w * 0.56, .h = 2 });
    };
    if (strip.drop_index) |slot| pip(renderer, .{ .x = geom.x, .y = geom.y + number(slot -| geom.first) * geom.pitch() - 3, .w = geom.width, .h = 2 });
    tile(renderer, geom.plus, false, strip.hover == tabs.key(.plus));
    icon(renderer, geom.plus, .plus, tokens.window_dim, 15 * layout.density);
}

pub const Look = struct { app: []const u8, title: []const u8, image: ?paint_mod.Image, hover: Action, highlight: f32, maximized: bool, parked: bool };
pub fn paint(renderer: *Renderer, strip: tabs.Strip, look: Look) void {
    var layout = strip.rail.?;
    layout.x = 0;
    const tokens = &theme.global;
    const w = number(layout.width);
    renderer.fillRect(0, 0, w, number(layout.height), .{ .color = tokens.window_bg });
    renderer.fillRect(if (layout.left) w - 1 else 0, 0, 1, number(layout.height), .{ .color = tokens.window_divider });
    renderer.fillRect(6, number(layout.divider()), w - 12, 1, .{ .color = tokens.window_divider });
    controls(renderer, layout, look.hover, look.highlight, look.maximized, look.parked);
    if (layout.wide or strip.tabs.len == 0 or strip.leading) {
        const box = rect(layout.icon());
        if (look.image) |image| renderer.drawImageSmooth(box.x, box.y, box.w, box.h, 0, image);
        if (layout.wide) {
            const x = box.x + box.w + 6;
            const end = if (layout.left) w - 8 else number(layout.control(.close).x) - 4;
            renderer.drawText(x, box.y, @max(0, end - x), 20, .{ .content = look.app, .font_size = tokens.taskbar_title_size * layout.density, .color = tokens.window_fg });
            const y = box.y + box.h + 6;
            const document = for (strip.tabs) |tab| {
                if (tab.active) break tab.title;
            } else look.title;
            renderer.drawText(box.x, y, @max(0, end - box.x), @max(0, @min(22, number(layout.divider()) - y)), .{ .content = document, .font_size = tokens.taskbar_title_size * layout.density, .color = tokens.window_dim });
        }
    }
    if (strip.tabs.len > 0) paintTabs(renderer, layout, strip);
}
