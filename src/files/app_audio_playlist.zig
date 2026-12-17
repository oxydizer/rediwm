//! The player's queue (its MPRIS TrackList: the playing track's folder, kept
//! live by the player), shown independently of Files' current directory.
//! Batch C of the layout consolidation: the queue replaces the sidebar's
//! upper content region instead of floating as a modal popover — input
//! routes by region, the keyboard follows an explicit focus, and the row
//! budget is the region's height, uncapped.
const std = @import("std");
const App = @import("app.zig").App;
const bar = @import("app_audio_bar.zig");
const ui = @import("ui");
const menu = ui.context_menu;
const scrollbar = ui.widgets.scrollbar;
const draw = @import("app_draw.zig");
const c = @import("c_gfx");
const tr = @import("i18n").tr;
const header = @import("header.zig");
const sidebar_paint = @import("app_sidebar_paint.zig");
const row_height = 32;
/// The card header band, the same height as the sidebar's own section
/// headers (`SidebarLayout.header_height`); the rows begin under it.
const heading = 32;

/// Playlist mode: the queue replaces the sidebar's upper content region.
/// Painting follows this whenever the section shows; input handlers add
/// their own dialog and menu guards on top.
pub fn mode(self: *App) bool {
    return self.audio_bar.playlist_open and bar.sectionVisible(self);
}

/// Input-ready playlist mode (dialogs and menus keep priority).
fn active(self: *App) bool {
    return mode(self) and self.dialog == null and self.menu == null;
}

fn count(self: *App) usize {
    return if (self.audio_bar.playlist) |list| list.count() else 0;
}

/// The queue's region: the sidebar's viewport, shared with painting,
/// clipping, hit testing, hover and damage. Null when nothing fits.
pub fn region(self: *App) ?header.Rect {
    if (!mode(self)) return null;
    const viewport = self.sidebarViewport();
    if (viewport.w <= 0 or viewport.h < heading) return null;
    return viewport;
}

/// Rows that fit the region; the space is the only cap.
pub fn rows(self: *App) usize {
    const area = region(self) orelse return 0;
    return @intFromFloat(@max(0, area.h - heading - 6) / row_height);
}

/// One queue row's box, in the sidebar's own row geometry (the Places
/// rows' margins): the shared hit, highlight and damage rectangle.
pub fn rowRect(self: *App, area: header.Rect, row: usize) header.Rect {
    const gutter: f64 = if (count(self) > rows(self)) scrollbar.gutter(self.scrollbar_width) else 0;
    return .{
        .x = area.x + 10,
        .y = area.y + heading + @as(f64, @floatFromInt(row * row_height)),
        .w = @max(0, self.sidebarContentWidth() - 20 - gutter),
        .h = row_height,
    };
}

/// The card's close button, in the slot where the Places header keeps its
/// bookmark lock: it restores the normal sidebar content without touching
/// playback.
pub fn closeRect(self: *App) ?header.Rect {
    if (!mode(self)) return null;
    const area = region(self) orelse return null;
    const right = @min(self.sidebarContentWidth() - 8, @as(f64, @floatFromInt(self.sidebarWidth())));
    if (right < 64) return null;
    return .{ .x = right - 24, .y = area.y + 4, .w = 24, .h = 24 };
}

/// The queue's box (the region with its side padding) for the highlight
/// glide, damage and empty-state text.
fn box(self: *App) menu.Rect {
    const area = region(self).?;
    return .{ .x = area.x + 6, .y = area.y, .w = @max(0, area.w - 12), .h = area.h };
}

fn damage(self: *App) void {
    if (!mode(self)) return;
    const bounds = box(self);
    self.addDamage(.{ .x = bounds.x - 8, .y = bounds.y - 8, .w = bounds.w + 16, .h = bounds.h + 16 });
}

/// Clamp the queue's scroll after a resize, a section change or a queue
/// replacement; the selection is clamped by `replaced`.
pub fn clampScroll(self: *App) void {
    if (!mode(self)) return;
    self.audio_bar.playlist_first = @min(self.audio_bar.playlist_first, count(self) -| rows(self));
}

fn scrollGeometry(self: *App) ?scrollbar.Geometry {
    const area = region(self) orelse return null;
    const visible = rows(self);
    if (visible == 0) return null;
    const gutter = scrollbar.gutter(self.scrollbar_width);
    return scrollbar.Geometry.compute(.vertical, .{ .x = @floatCast(area.x + area.w - gutter), .y = @floatCast(area.y + heading), .w = gutter, .h = @floatFromInt(visible * row_height) }, @floatFromInt(visible), @floatFromInt(count(self)), @floatFromInt(self.audio_bar.playlist_first));
}

fn rowAt(self: *App, x: f64, y: f64) ?usize {
    const area = region(self) orelse return null;
    if (y < area.y + heading or y >= area.y + heading + @as(f64, @floatFromInt(rows(self) * row_height))) return null;
    const first = rowRect(self, area, 0);
    if (x < first.x or x >= first.x + first.w) return null;
    const index = self.audio_bar.playlist_first + @as(usize, @intFromFloat((y - area.y - heading) / row_height));
    return if (index < count(self)) index else null;
}

fn reveal(self: *App) void {
    const selected = self.audio_bar.playlist_selected;
    if (selected < self.audio_bar.playlist_first) self.audio_bar.playlist_first = selected;
    if (selected >= self.audio_bar.playlist_first + rows(self)) self.audio_bar.playlist_first = selected + 1 - rows(self);
    clampScroll(self);
}

pub fn toggle(self: *App) void {
    self.audio_bar.playlist_open = !self.audio_bar.playlist_open;
    self.audio_bar.playlist_drag.end();
    self.audio_bar.playlist_wheel = 0;
    self.cancelWheel();
    if (self.audio_bar.playlist_open) {
        if (current(self)) |i| self.audio_bar.playlist_selected = i;
        // Keyboard focus follows the click that opened the queue; closing
        // restores what was there before.
        self.audio_bar.focus_restore = self.focus;
        self.focus = .playlist;
        reveal(self);
    } else if (self.focus == .playlist) {
        self.focus = self.audio_bar.focus_restore;
    }
    // Opening fades in on the playing track. Closing forgets the highlight
    // unless a file menu is still using it.
    if (self.audio_bar.playlist_open or self.menu == null) self.menu_glide.reset();
    self.invalidate();
}

/// The status bar's playlist icon: the sidebar was hidden, so show it (the
/// reveal flag holds it open below the auto-hide width), open the queue
/// and expand the player section. The section's own toggle handles the rest.
pub fn openFromStatus(self: *App) void {
    if (!bar.visible(self)) return;
    if (self.sidebarWidth() == 0) self.sidebar_media_reveal = true;
    if (!self.audio_bar.expanded) {
        self.audio_bar.expanded = true;
        self.clampSidebarScroll();
        self.savePreferences();
    }
    if (!self.audio_bar.playlist_open) toggle(self);
    self.invalidate();
}

pub fn isOpen(self: *App) bool {
    return mode(self);
}

pub fn selectedRow(self: *App) ?usize {
    if (!mode(self) or count(self) == 0) return null;
    return self.audio_bar.playlist_selected;
}

pub fn damageArea(self: *App) header.Rect {
    if (!mode(self)) return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    const area = region(self).?;
    return .{ .x = area.x, .y = area.y, .w = area.w, .h = area.h };
}

/// The highlight at fractional queue index `pos`, clipped to the visible rows.
pub fn highlightBox(self: *App, pos: f32) ?header.Rect {
    if (!mode(self) or count(self) == 0) return null;
    const area = region(self).?;
    const local = pos - @as(f32, @floatFromInt(self.audio_bar.playlist_first));
    var y = area.y + heading + @as(f64, local) * row_height;
    var h: f64 = row_height;
    const top = area.y + heading;
    const bottom = top + @as(f64, @floatFromInt(rows(self))) * row_height;
    if (y < top) {
        h -= top - y;
        y = top;
    }
    if (y + h > bottom) h = bottom - y;
    if (h < 1) return null;
    const first = rowRect(self, area, 0);
    return .{ .x = first.x, .y = y, .w = first.w, .h = h };
}

/// The playing track's place in the snapshot, if it is there.
fn current(self: *App) ?usize {
    const list = self.audio_bar.playlist orelse return null;
    for (0..list.count()) |i| {
        if (self.audio_state.isTrack(list.path(i))) return i;
    }
    return null;
}

/// The queue was replaced or the track changed: select the playing track,
/// or keep the selection in range.
pub fn replaced(self: *App) void {
    if (current(self)) |i| {
        self.audio_bar.playlist_selected = i;
    } else {
        self.audio_bar.playlist_selected = @min(self.audio_bar.playlist_selected, count(self) -| 1);
    }
    reveal(self);
}

/// A row: the playing track pauses or resumes, another one plays (MPRIS
/// TrackList GoTo). Queue selection never touches the file selection.
fn activate(self: *App, index: usize) void {
    const list = self.audio_bar.playlist orelse return;
    const link = self.audio_link orelse return;
    if (index >= list.count()) return;
    const path = list.path(index);
    if (self.audio_state.isTrack(path)) {
        link.playPause();
    } else {
        link.goTo(list.id(index));
        self.worker.recordOpened(path);
    }
    self.audio_bar.playlist_selected = index;
    damage(self);
}

/// A button inside the region: the queue consumes it. Outside the region
/// nothing is consumed and nothing closes — the queue is a pane, not a
/// popup. An active queue-scrollbar drag captures until release.
pub fn button(self: *App, code: u32, pressed: bool) bool {
    if (!active(self)) return false;
    const x = self.mouse_x;
    const y = self.mouse_y;
    if (self.audio_bar.playlist_drag.active) {
        if (!pressed) {
            self.audio_bar.playlist_drag.end();
            damage(self);
        } else if (scrollGeometry(self)) |geo| {
            self.audio_bar.playlist_first = @intFromFloat(@round(self.audio_bar.playlist_drag.offsetAt(geo, @floatCast(x), @floatCast(y))));
            damage(self);
        }
        return true;
    }
    if (!pressed) return false;
    const area = region(self) orelse return false;
    if (!area.contains(x, y)) return false;
    // The press takes keyboard focus into the queue.
    if (self.focus != .playlist) {
        self.audio_bar.focus_restore = self.focus;
        self.focus = .playlist;
    }
    if (code != 0x110) return true;
    // The card's close button: the normal sidebar content returns.
    if (closeRect(self)) |close| {
        if (close.contains(x, y)) {
            if (self.audio_bar.playlist_open) toggle(self);
            return true;
        }
    }
    if (scrollGeometry(self)) |geo| {
        if (scrollbar.press(geo, @floatCast(x), @floatCast(y), @floatFromInt(self.audio_bar.playlist_first))) |press| {
            switch (press) {
                .grab => self.audio_bar.playlist_drag.begin(geo, @floatCast(x), @floatCast(y), @floatFromInt(self.audio_bar.playlist_first)),
                .page => |offset| self.audio_bar.playlist_first = @intFromFloat(@round(offset)),
            }
            damage(self);
            return true;
        }
    }
    if (rowAt(self, x, y)) |index| activate(self, index);
    return true;
}

/// Motion inside the region hovers the rows; outside it the rest of the
/// window handles the pointer. An active scrollbar drag captures.
pub fn motion(self: *App, x: f64, y: f64) bool {
    if (!active(self)) return false;
    if (self.audio_bar.playlist_drag.active) {
        if (scrollGeometry(self)) |geo| self.audio_bar.playlist_first = @intFromFloat(@round(self.audio_bar.playlist_drag.offsetAt(geo, @floatCast(x), @floatCast(y))));
        damage(self);
        return true;
    }
    const area = region(self) orelse return false;
    if (!area.contains(x, y)) return false;
    self.mouse_x = x;
    self.mouse_y = y;
    // The close button paints its hover from the pointer; keep its band
    // fresh without touching the rest of the window.
    if (closeRect(self)) |close| self.addDamage(.{ .x = close.x - 2, .y = close.y - 2, .w = close.w + 4, .h = close.h + 4 });
    if (rowAt(self, x, y)) |index| {
        if (index != self.audio_bar.playlist_selected) {
            self.audio_bar.playlist_selected = index;
            damage(self);
        }
    }
    return true;
}

/// Wheel over the queue's region scrolls the queue (the sidebar branch in
/// `app_scroll` routes here); the file view keeps its own scroll.
pub fn wheel(self: *App, delta: f64) bool {
    if (!active(self)) return false;
    self.audio_bar.playlist_wheel += delta / row_height;
    const whole = @trunc(self.audio_bar.playlist_wheel);
    self.audio_bar.playlist_wheel -= whole;
    const offset: f64 = @floatFromInt(self.audio_bar.playlist_first);
    const max: f64 = @floatFromInt(count(self) -| rows(self));
    self.audio_bar.playlist_first = @intFromFloat(std.math.clamp(offset + whole, 0, max));
    damage(self);
    return true;
}

/// Keys under the queue's focus. Only handled keys are consumed; the rest
/// fall through to the window (file shortcuts stay global).
pub fn key(self: *App, sym: u32) bool {
    if (!active(self) or self.focus != .playlist) return false;
    const total = count(self);
    switch (sym) {
        c.XKB_KEY_Escape => toggle(self),
        c.XKB_KEY_Return, c.XKB_KEY_space => {
            if (total == 0) return false;
            activate(self, self.audio_bar.playlist_selected);
        },
        c.XKB_KEY_Up => {
            if (total == 0) return false;
            self.audio_bar.playlist_selected -|= 1;
        },
        c.XKB_KEY_Down => {
            if (total == 0) return false;
            self.audio_bar.playlist_selected = @min(total - 1, self.audio_bar.playlist_selected + 1);
        },
        c.XKB_KEY_Home => {
            if (total == 0) return false;
            self.audio_bar.playlist_selected = 0;
        },
        c.XKB_KEY_End => {
            if (total == 0) return false;
            self.audio_bar.playlist_selected = total - 1;
        },
        else => return false,
    }
    if (active(self)) reveal(self);
    damage(self);
    return true;
}

pub fn cursor(self: *App) ?[:0]const u8 {
    if (!active(self)) return null;
    const area = region(self) orelse return null;
    if (!area.contains(self.mouse_x, self.mouse_y)) return null;
    if (closeRect(self)) |close| {
        if (close.contains(self.mouse_x, self.mouse_y)) return "pointer";
    }
    return if (rowAt(self, self.mouse_x, self.mouse_y) != null) "pointer" else "default";
}

pub fn paint(self: *App, cr: *c.cairo_t) void {
    if (!mode(self)) return;
    const area = region(self) orelse return;
    const content_width = self.sidebarContentWidth();
    // The queue wears the sidebar's own card: the same quiet fill and
    // hairline stroke as the other sections, the uppercase heading, and
    // rows laid out like the Places rows.
    sidebar_paint.drawSidebarCard(cr, 8, area.y, @max(0, content_width - 16), area.h);
    sidebar_paint.drawSidebarHeader(cr, tr("PLAYLIST"), @intFromFloat(area.y), content_width, true, false);
    if (closeRect(self)) |close| {
        if (ui.cairo.Layer.begin(cr, .{ .x = @floatCast(close.x), .y = @floatCast(close.y), .w = @floatCast(close.w), .h = @floatCast(close.h) })) |begun| {
            var layer = begun;
            ui.widgets.button.paint(&layer.renderer, layer.local(), .{
                .variant = .ghost,
                .icon = .close,
                .icon_scale = 16.0 / 24.0,
                .label = tr("Close playlist"),
            }, .{
                .pointer = if (self.dialog == null and self.menu == null and close.contains(self.mouse_x, self.mouse_y)) .hover else .idle,
            });
            layer.finish();
        }
    }
    const gutter: f64 = if (count(self) > rows(self)) scrollbar.gutter(self.scrollbar_width) else 0;
    if (self.menu_glide.frame.alpha > 0) if (highlightBox(self, self.menu_glide.frame.pos)) |hl| {
        c.cairo_save(cr);
        c.cairo_rectangle(cr, area.x + 10, area.y + heading, @max(0, content_width - 20 - gutter), @as(f64, @floatFromInt(rows(self) * row_height)));
        c.cairo_clip(cr);
        menu.highlight(cr, .{ .x = hl.x, .y = hl.y, .w = hl.w, .h = hl.h }, self.menu_glide.frame.alpha, true);
        c.cairo_restore(cr);
    };
    const metrics = draw.fontMetrics(cr, ui.cairo.textSize());
    for (0..rows(self)) |row| {
        const index = self.audio_bar.playlist_first + row;
        if (index >= count(self)) break;
        const path = self.audio_bar.playlist.?.path(index);
        const row_box = rowRect(self, area, row);
        c.cairo_save(cr);
        c.cairo_rectangle(cr, row_box.x, row_box.y, row_box.w, row_box.h);
        c.cairo_clip(cr);
        if (self.audio_state.isTrack(path)) {
            ui.cairo.drawSidebarSelected(cr, .{ .x = @floatCast(row_box.x), .y = @floatCast(row_box.y), .w = @floatCast(row_box.w), .h = @floatCast(row_box.h) });
        }
        if (ui.cairo.Layer.begin(cr, .{ .x = 21, .y = @floatCast(row_box.y + 3), .w = 24, .h = 24 })) |icon_layer| {
            var layer = icon_layer;
            layer.renderer.drawIcon(0, 0, 24, 24, .{
                .id = if (self.audio_state.isTrack(path)) .music else .play,
                .color = ui.theme.global.app_icon,
            });
            layer.finish();
        }
        draw.setSource(cr, ui.theme.global.sidebarForeground());
        draw.drawEllipsis(cr, std.fs.path.basename(path), 54, row_box.y + (30 - metrics.ascent - metrics.descent) / 2 + metrics.ascent, @max(0, row_box.w - 54 + 10), ui.cairo.textSize(), false);
        c.cairo_restore(cr);
    }
    if (count(self) == 0) {
        draw.setSource(cr, ui.theme.global.sidebarForeground());
        draw.drawText(cr, tr("No audio files"), 54, area.y + heading + (30 - metrics.ascent - metrics.descent) / 2 + metrics.ascent, ui.cairo.textSize(), false);
    }
    if (scrollGeometry(self)) |g| ui.cairo.drawScrollbar(cr, scrollbar.look(g, .{}, self.scrollbar_width, ui.theme.shellPalette()));
}
