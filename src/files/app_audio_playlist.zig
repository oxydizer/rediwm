//! The player's queue (its MPRIS TrackList: the playing track's folder, kept
//! live by the player), shown independently of Files' current directory.
const std = @import("std");
const App = @import("app.zig").App;
const bar = @import("app_audio_bar.zig");
const ui = @import("ui");
const menu = ui.context_menu;
const scrollbar = ui.widgets.scrollbar;
const draw = @import("app_draw.zig");
const c = @import("c_gfx");
const tr = @import("i18n").tr;
const row_height = 32;
const heading = 44;

fn active(self: *App) bool {
    return self.audio_bar.playlist_open and bar.sectionVisible(self) and self.dialog == null and self.menu == null;
}

fn count(self: *App) usize {
    return if (self.audio_bar.playlist) |list| list.count() else 0;
}

fn rows(self: *App) usize {
    const anchor = bar.rect(self) orelse return 1;
    const room: usize = @intFromFloat(@max(32, anchor.y - @as(f64, @floatFromInt(self.contentTop())) - heading - 24));
    return @max(1, @min(8, @min(count(self), room / row_height)));
}

/// The popover opens upward from the player section, inside the sidebar's
/// width. (Batch C replaces it with the persistent sidebar region.)
fn box(self: *App) menu.Rect {
    const anchor = bar.rect(self).?;
    const width = @max(0, anchor.w - 16);
    const height = heading + @as(f64, @floatFromInt(rows(self) * row_height)) + 6;
    return .{ .x = anchor.x + 8, .y = anchor.y - height - 4, .w = width, .h = height };
}

fn damage(self: *App) void {
    if (!active(self)) return;
    const bounds = box(self);
    self.addDamage(.{ .x = bounds.x - 8, .y = bounds.y - 8, .w = bounds.w + 16, .h = bounds.h + 16 });
}

fn scrollGeometry(self: *App) ?scrollbar.Geometry {
    const bounds = box(self);
    const gutter = scrollbar.gutter(self.scrollbar_width);
    return scrollbar.Geometry.compute(.vertical, .{ .x = @floatCast(bounds.x + bounds.w - gutter), .y = @floatCast(bounds.y + heading), .w = gutter, .h = @floatFromInt(rows(self) * row_height) }, @floatFromInt(rows(self)), @floatFromInt(count(self)), @floatFromInt(self.audio_bar.playlist_first));
}

fn rowAt(self: *App, x: f64, y: f64) ?usize {
    const bounds = box(self);
    const gutter: f64 = if (count(self) > rows(self)) scrollbar.gutter(self.scrollbar_width) else 0;
    if (x < bounds.x + 6 or x >= bounds.x + bounds.w - 6 - gutter or y < bounds.y + heading or y >= bounds.y + bounds.h - 6) return null;
    const index = self.audio_bar.playlist_first + @as(usize, @intFromFloat((y - bounds.y - heading) / row_height));
    return if (index < count(self)) index else null;
}

fn reveal(self: *App) void {
    const selected = self.audio_bar.playlist_selected;
    if (selected < self.audio_bar.playlist_first) self.audio_bar.playlist_first = selected;
    if (selected >= self.audio_bar.playlist_first + rows(self)) self.audio_bar.playlist_first = selected + 1 - rows(self);
    self.audio_bar.playlist_first = @min(self.audio_bar.playlist_first, count(self) -| rows(self));
}

pub fn toggle(self: *App) void {
    self.audio_bar.playlist_open = !self.audio_bar.playlist_open;
    self.audio_bar.playlist_drag.end();
    self.audio_bar.playlist_wheel = 0;
    self.cancelWheel();
    if (self.audio_bar.playlist_open) {
        if (current(self)) |i| self.audio_bar.playlist_selected = i;
        reveal(self);
    }
    // Opening fades in on the playing track. Closing forgets the highlight
    // unless a file menu is still using it.
    if (self.audio_bar.playlist_open or self.menu == null) self.menu_glide.reset();
    self.invalidate();
}

/// The status bar's playlist icon: the sidebar was hidden, so show it (the
/// reveal flag holds it open below the auto-hide width), open the playlist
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
    return active(self);
}

pub fn selectedRow(self: *App) ?usize {
    if (!active(self) or count(self) == 0) return null;
    return self.audio_bar.playlist_selected;
}

pub fn damageArea(self: *App) @import("header.zig").Rect {
    const bounds = box(self);
    return .{ .x = bounds.x - 8, .y = bounds.y - 8, .w = bounds.w + 16, .h = bounds.h + 16 };
}

/// The highlight at fractional queue index `pos`, clipped to the visible rows.
pub fn highlightBox(self: *App, pos: f32) ?@import("header.zig").Rect {
    if (!active(self) or count(self) == 0) return null;
    const popup = box(self);
    const gutter: f64 = if (count(self) > rows(self)) scrollbar.gutter(self.scrollbar_width) else 0;
    const local = pos - @as(f32, @floatFromInt(self.audio_bar.playlist_first));
    var y = popup.y + heading + @as(f64, local) * row_height;
    var h: f64 = row_height;
    const top = popup.y + heading;
    const bottom = top + @as(f64, @floatFromInt(rows(self))) * row_height;
    if (y < top) {
        h -= top - y;
        y = top;
    }
    if (y + h > bottom) h = bottom - y;
    if (h < 1) return null;
    return .{ .x = popup.x + 6, .y = y, .w = popup.w - 12 - gutter, .h = h };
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
/// TrackList GoTo).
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

pub fn motion(self: *App, x: f64, y: f64) bool {
    if (!active(self)) return false;
    self.mouse_x = x;
    self.mouse_y = y;
    if (self.audio_bar.playlist_drag.active) {
        if (scrollGeometry(self)) |geo| self.audio_bar.playlist_first = @intFromFloat(@round(self.audio_bar.playlist_drag.offsetAt(geo, @floatCast(x), @floatCast(y))));
        damage(self);
    } else if (rowAt(self, x, y)) |index| {
        if (index != self.audio_bar.playlist_selected) {
            self.audio_bar.playlist_selected = index;
            damage(self);
        }
    }
    return true;
}

pub fn button(self: *App, code: u32, pressed: bool) bool {
    if (!active(self)) return false;
    if (!pressed) {
        self.audio_bar.playlist_drag.end();
        return true;
    }
    const x = self.mouse_x;
    const y = self.mouse_y;
    if (!box(self).contains(x, y)) {
        toggle(self);
        return true;
    }
    if (code != 0x110) return true;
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

pub fn key(self: *App, sym: u32) bool {
    if (!active(self)) return false;
    const total = count(self);
    switch (sym) {
        c.XKB_KEY_Escape => toggle(self),
        c.XKB_KEY_Return, c.XKB_KEY_space => activate(self, self.audio_bar.playlist_selected),
        c.XKB_KEY_Up => self.audio_bar.playlist_selected -|= 1,
        c.XKB_KEY_Down => self.audio_bar.playlist_selected = @min(total -| 1, self.audio_bar.playlist_selected + 1),
        c.XKB_KEY_Home => self.audio_bar.playlist_selected = 0,
        c.XKB_KEY_End => self.audio_bar.playlist_selected = total -| 1,
        else => {},
    }
    if (active(self)) reveal(self);
    damage(self);
    return true;
}

pub fn cursor(self: *App) ?[:0]const u8 {
    if (!active(self)) return null;
    return if (rowAt(self, self.mouse_x, self.mouse_y) != null) "pointer" else "default";
}

pub fn paint(self: *App, cr: *c.cairo_t) void {
    if (!active(self)) return;
    const popup = box(self);
    menu.frame(cr, popup, true);
    draw.setSource(cr, ui.theme.global.window_fg);
    draw.drawText(cr, tr("Playlist"), popup.x + 12, popup.y + 18, ui.cairo.textSize(), true);
    const list = self.audio_bar.playlist;
    const origin = if (list != null and list.?.count() > 0) std.fs.path.dirname(list.?.path(0)) orelse "" else "";
    draw.drawEllipsis(cr, origin, popup.x + 12, popup.y + 36, popup.w - 24, ui.cairo.statusSize(), false);
    const gutter: f64 = if (count(self) > rows(self)) scrollbar.gutter(self.scrollbar_width) else 0;
    if (self.menu_glide.frame.alpha > 0) if (highlightBox(self, self.menu_glide.frame.pos)) |hl| {
        c.cairo_save(cr);
        c.cairo_rectangle(cr, popup.x + 6, popup.y + heading, popup.w - 12 - gutter, @as(f64, @floatFromInt(rows(self) * row_height)));
        c.cairo_clip(cr);
        menu.highlight(cr, .{ .x = hl.x, .y = hl.y, .w = hl.w, .h = hl.h }, self.menu_glide.frame.alpha, true);
        c.cairo_restore(cr);
    };
    for (0..rows(self)) |row| {
        const index = self.audio_bar.playlist_first + row;
        if (index >= count(self)) break;
        const path = list.?.path(index);
        const row_box: menu.Rect = .{ .x = popup.x + 6, .y = popup.y + heading + @as(f64, @floatFromInt(row * row_height)), .w = popup.w - 12 - gutter, .h = row_height };
        c.cairo_save(cr);
        c.cairo_rectangle(cr, row_box.x, row_box.y, row_box.w, row_box.h);
        c.cairo_clip(cr);
        menu.row(cr, row_box, .{ .label = "", .icon = if (self.audio_state.isTrack(path)) .music else .play, .selected = false }, true);
        draw.setSource(cr, ui.theme.global.window_fg);
        draw.drawEllipsis(cr, std.fs.path.basename(path), row_box.x + 36, row_box.y + 21, row_box.w - 44, ui.cairo.textSize(), false);
        c.cairo_restore(cr);
    }
    if (count(self) == 0) draw.drawText(cr, tr("No audio files"), popup.x + 12, popup.y + heading + 21, ui.cairo.textSize(), false);
    if (scrollGeometry(self)) |g| ui.cairo.drawScrollbar(cr, scrollbar.look(g, .{}, self.scrollbar_width, ui.theme.shellPalette()));
}
