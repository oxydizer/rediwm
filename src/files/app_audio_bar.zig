//! The player section at the bottom of the sidebar: the same playback state,
//! link and commands as the old toolbar bar, arranged to fit the sidebar.
const std = @import("std");
const App = @import("app.zig").App;
const header = @import("header.zig");
const draw = @import("app_draw.zig");
const ui = @import("ui");
const c = @import("c_gfx");
const scrollbar = ui.widgets.scrollbar;
const playlist = @import("app_audio_playlist.zig");

pub const State = struct {
    drag: scrollbar.Drag = .{},
    appearance: scrollbar.Appearance = .{},
    preview: f32 = 0,
    playlist: ?@import("player_link.zig").Playlist = null,
    playlist_open: bool = false,
    playlist_selected: usize = 0,
    playlist_first: usize = 0,
    playlist_drag: scrollbar.Drag = .{},
    playlist_wheel: f64 = 0,
    /// Owner-approved: the section shows its controls or only its header
    /// row; playback continues either way. Persisted (`preferences.zig`).
    expanded: bool = true,
    /// Keyboard focus before the queue took it; restored when the queue
    /// closes (Batch C's explicit playlist focus).
    focus_restore: @import("app_model.zig").Focus = .file_view,
};

const tr = @import("i18n").tr;

/// Playing or paused: the section exists independently of the folder. A
/// chooser never starts the link, so it never shows one.
pub fn visible(self: *App) bool {
    return self.chooser == null and self.audio_link != null and self.audio_state.status != .none;
}

/// The section is on screen only while the sidebar column is.
pub fn sectionVisible(self: *App) bool {
    return visible(self) and self.sidebarWidth() > 0;
}

const header_row = 32;
const title_row = 22;
const slider_row = 30;
const time_row = 20;
const controls_row = 32;
const row_gap = 6;
const after_slider_gap = 4;
/// The collapsed header matches the status bar's height (footerHeight for a
/// non-chooser window, which is every window that can play): the two bands
/// sit side by side along the bottom edge.
pub const collapsed_height = 26;
/// The collapsed header's controls, one size smaller than the expanded
/// row's so they fit the slimmer band.
const collapsed_side = 24;

/// What the sidebar gives up at its bottom edge for the player section.
pub fn sectionHeight(self: *App) i32 {
    if (!sectionVisible(self)) return 0;
    return if (self.audio_bar.expanded) expanded_height else collapsed_height;
}

pub const expanded_height = header_row + row_gap + title_row + row_gap + slider_row + after_slider_gap + time_row + row_gap + controls_row;

/// The section's rect: anchored at the sidebar's bottom edge, beside the
/// status bar. Null while hidden, so hit tests and damage follow it.
pub fn rect(self: *App) ?header.Rect {
    const height = sectionHeight(self);
    if (height == 0) return null;
    return .{
        .x = 0,
        .y = @floatFromInt(self.h - self.sidebarFooter() - height),
        .w = @floatFromInt(self.sidebarWidth()),
        .h = @floatFromInt(height),
    };
}

/// Controls, in hit-test order; the value is the hover-key offset from 920.
pub const Id = enum(usize) { play = 0, stop = 1, slider = 2, playlist = 3, previous = 4, next = 5, repeat = 6, expand = 7 };
pub const count = std.enums.values(Id).len;

const control_side = 28;

/// The controls' boxes in the section. Both states keep the same ends:
/// the playlist toggle at the left edge, the expand chevron at the right.
/// Expanded adds the title row, the seek slider, the time readout, then
/// Previous, Play, Next, Repeat and Stop on one row; collapsed keeps
/// play/pause beside the title between the toggles.
fn box(area: header.Rect, expanded: bool, id: Id) ?header.Rect {
    if (!expanded) {
        const y = area.y + (collapsed_height - collapsed_side) / 2;
        return switch (id) {
            .playlist => .{ .x = area.x + 10, .y = y, .w = collapsed_side, .h = collapsed_side },
            .play => .{ .x = area.x + 40, .y = y, .w = collapsed_side, .h = collapsed_side },
            .expand => .{ .x = area.x + area.w - collapsed_side - 10, .y = y, .w = collapsed_side, .h = collapsed_side },
            else => null,
        };
    }
    const header_y = area.y + (header_row - control_side) / 2;
    switch (id) {
        .playlist => return .{ .x = area.x + 10, .y = header_y, .w = control_side, .h = control_side },
        .expand => return .{ .x = area.x + area.w - control_side - 10, .y = header_y, .w = control_side, .h = control_side },
        .slider => return .{
            .x = area.x + 10,
            .y = area.y + header_row + row_gap + title_row + row_gap,
            .w = area.w - 20,
            .h = slider_row,
        },
        .previous, .next, .repeat, .stop, .play => {},
    }
    // The expanded controls row: Previous, Play, Next, Repeat, Stop, with a
    // 3 px pitch gap, centered; the sidebar's 160 px minimum holds them.
    const span = 5 * control_side + 4 * 3;
    if (area.w < span + 8) return null;
    const start = area.x + (area.w - span) / 2;
    const y = area.y + expanded_height - controls_row + (controls_row - control_side) / 2;
    const index: usize = switch (id) {
        .previous => 0,
        .play => 1,
        .next => 2,
        .repeat => 3,
        .stop => 4,
        else => return null,
    };
    return .{ .x = start + @as(f64, @floatFromInt(index * (control_side + 3))), .y = y, .w = control_side, .h = control_side };
}

fn control(self: *App, id: Id) ?ui.layout.Widget {
    const area = box(rect(self) orelse return null, self.audio_bar.expanded, id) orelse return null;
    return .{
        .kind = .{ .slider = .{ .owner = self, .value = fraction(self), .min = 0, .max = 1, .style = .settings, .feel = self.audio_bar.appearance, .on_change = previewChanged } },
        .computed_x = @floatCast(area.x),
        .computed_y = @floatCast(area.y),
        .computed_width = @floatCast(area.w),
        .computed_height = @floatCast(area.h),
    };
}

/// The control's hit rectangle, shared by hit tests, painting and tests.
pub fn controlRect(self: *App, id: Id) ?header.Rect {
    return box(rect(self) orelse return null, self.audio_bar.expanded, id);
}

/// Whether a control answers input; the snapshot publishes this beside each
/// control's rect so a disabled target fails explicitly in tests.
pub fn enabled(self: *App, id: Id) bool {
    return switch (id) {
        .slider => self.audio_state.length_us > 0,
        // The player's own CanGoNext/CanGoPrevious (MPRIS): Previous always
        // goes back a track, like every other controller's.
        .next => self.audio_state.can_next,
        .previous => self.audio_state.can_previous,
        else => true,
    };
}

fn fraction(self: *App) f32 {
    return if (self.audio_bar.drag.active) self.audio_bar.preview else @floatCast(self.audio_state.fraction(draw.nowMs()));
}

fn previewChanged(owner: ?*anyopaque, _: usize, value: f32) void {
    const self: *App = @ptrCast(@alignCast(owner orelse return));
    self.audio_bar.preview = value;
}

fn seek(self: *App, value: f32) void {
    const link = self.audio_link orelse return;
    const delta = (@as(f64, value) - self.audio_state.fraction(draw.nowMs())) * @as(f64, @floatFromInt(self.audio_state.length_us));
    link.seek(@intFromFloat(delta));
}

/// The title's box on the row under the header, or between the collapsed
/// header's play control and the expand chevron.
fn titleBox(self: *App) header.Rect {
    const area = rect(self).?;
    if (!self.audio_bar.expanded) {
        // Between the collapsed header's play control and expand chevron.
        const left = 10 + collapsed_side + 6 + collapsed_side + 6;
        return .{
            .x = area.x + left,
            .y = area.y + (collapsed_height - title_row) / 2,
            .w = @max(0, area.w - left - collapsed_side - 16),
            .h = title_row,
        };
    }
    return .{ .x = area.x + 10, .y = area.y + header_row + row_gap, .w = @max(0, area.w - 20), .h = title_row };
}

pub fn motion(self: *App, x: f64, y: f64) bool {
    if (!self.audio_bar.drag.active) return false;
    var widget = control(self, .slider) orelse {
        self.audio_bar.drag.end();
        return false;
    };
    self.mouse_x = x;
    self.mouse_y = y;
    ui.widgets.slider.setFromPointer(&widget, @floatCast(x));
    if (rect(self)) |area| self.addDamage(area);
    return true;
}

pub fn release(self: *App) bool {
    if (!self.audio_bar.drag.active) return false;
    const value = self.audio_bar.preview;
    self.audio_bar.drag.end();
    seek(self, value);
    if (rect(self)) |area| self.addDamage(area);
    return true;
}

pub fn step(self: *App, now: i64) void {
    const seekable = sectionVisible(self) and self.audio_state.length_us > 0;
    const hovered = hit(self, self.mouse_x, self.mouse_y) == @backingInt(Id.slider);
    if (self.audio_bar.appearance.step(now, false, hovered, self.audio_bar.drag.active, seekable)) {
        if (rect(self)) |area| self.addDamage(area);
    }
}

pub fn deadline(self: *App) ?i64 {
    if (!sectionVisible(self)) return null;
    return if (self.audio_bar.appearance.active) draw.nowMs() + 16 else self.audio_bar.appearance.deadline;
}

pub fn hit(self: *App, x: f64, y: f64) ?usize {
    if (self.dialog != null or self.menu != null or self.drag_origin != null or self.selection_band != null) return null;
    for (0..count) |index| {
        const id: Id = @fromBackingInt(@intCast(index));
        if (!enabled(self, id)) continue;
        const widget = control(self, id) orelse continue;
        if (widget.contains(@floatCast(x), @floatCast(y))) return index;
    }
    return null;
}

pub fn click(self: *App, x: f64, y: f64) bool {
    const index = hit(self, x, y) orelse return false;
    const link = self.audio_link orelse return false;
    switch (@as(Id, @fromBackingInt(@intCast(index)))) {
        .play => link.playPause(),
        .stop => link.stopPlayback(),
        .playlist => playlist.toggle(self),
        .next => link.next(),
        .previous => link.previous(),
        .repeat => link.setLoop(self.audio_state.loop.following()),
        .expand => {
            self.audio_bar.expanded = !self.audio_bar.expanded;
            self.clampSidebarScroll();
            self.savePreferences();
            // Growing or shrinking moves the whole sidebar column.
            self.invalidate();
        },
        .slider => {
            self.audio_bar.preview = fraction(self);
            self.audio_bar.drag.active = true;
            _ = motion(self, x, y);
            if (rect(self)) |area| self.addDamage(area);
        },
    }
    return true;
}

pub fn paint(self: *App, cr: *c.cairo_t) void {
    const area = rect(self) orelse return;
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_rectangle(cr, area.x, area.y, area.w, area.h);
    c.cairo_clip(cr);
    const tokens = ui.theme.global;

    // The section is part of the sidebar column: its base follows the
    // sidebar's, and the player itself wears the same quiet card as the
    // Drives and Git sections, flush with the bottom edge.
    setSource(cr, tokens.app_sidebar);
    c.cairo_rectangle(cr, area.x, area.y, area.w, area.h);
    c.cairo_fill(cr);
    @import("app_sidebar_paint.zig").drawSidebarCard(cr, 8, area.y, @max(0, self.sidebarContentWidth() - 16), area.h);

    const foreground = tokens.sidebarForeground();
    const size = ui.cairo.statusSize();
    const metrics = draw.fontMetrics(cr, size);

    // The title: the track's file name (no title metadata exists; see the
    // layout consolidation plan).
    const title = titleBox(self);
    const baseline = title.y + (title.h + metrics.ascent - metrics.descent) / 2;
    setSource(cr, foreground);
    draw.drawEllipsis(cr, std.fs.path.basename(self.audio_state.file()), title.x, baseline, title.w, size, true);

    // Elapsed / total, centered under the slider.
    if (self.audio_bar.expanded) {
        var time_buf: [64]u8 = undefined;
        const duration: u64 = @intCast(@max(0, @divTrunc(self.audio_state.length_us, 1_000_000)));
        const elapsed: u64 = @intFromFloat(@as(f64, fraction(self)) * @as(f64, @floatFromInt(duration)));
        const time = std.fmt.bufPrint(&time_buf, "{d}:{d:0>2} / {d}:{d:0>2}", .{ @divTrunc(elapsed, 60), @mod(elapsed, 60), @divTrunc(duration, 60), @mod(duration, 60) }) catch "";
        const width = draw.measureText(cr, time, size, false);
        const time_y = area.y + header_row + row_gap + title_row + row_gap + slider_row + after_slider_gap;
        draw.drawEllipsis(cr, time, area.x + (area.w - width) / 2, time_y + (time_row + metrics.ascent - metrics.descent) / 2, area.w - 8, size, false);
    }

    const hovered = hit(self, self.mouse_x, self.mouse_y);
    const playing = self.audio_state.status == .playing;
    for (0..count) |index| {
        const id: Id = @fromBackingInt(@intCast(index));
        var widget = control(self, id) orelse continue;
        if (id == .slider) {
            if (!enabled(self, id) or widget.computed_width < 24) continue;
            // The thumb overhangs the track's ends by half its width.
            const overhang: f32 = 8;
            var layer = ui.cairo.Layer.begin(cr, .{ .x = widget.computed_x - overhang, .y = widget.computed_y, .w = widget.computed_width + 2 * overhang, .h = widget.computed_height }) orelse continue;
            defer layer.finish();
            widget.computed_x = overhang;
            widget.computed_y = 0;
            ui.paint.paintSlider(&widget, widget.kind.slider, &layer.renderer);
            continue;
        }
        const bounds = box(area, self.audio_bar.expanded, id).?;
        var layer = ui.cairo.Layer.begin(cr, .{ .x = @floatCast(bounds.x), .y = @floatCast(bounds.y), .w = @floatCast(bounds.w), .h = @floatCast(bounds.h) }) orelse continue;
        defer layer.finish();
        ui.widgets.button.paint(&layer.renderer, layer.local(), .{
            .variant = if (id == .play) .primary else .ghost,
            .size = .sm,
            .icon = switch (id) {
                .previous => .skip_previous,
                .next => .skip_next,
                .stop => .stop,
                .playlist => .view_list,
                .repeat => if (self.audio_state.loop == .track) .repeat_one else .repeat,
                .expand => if (self.audio_bar.expanded) .chevron_down else .chevron_up,
                else => if (playing) .pause else .play,
            },
            .label = switch (id) {
                .previous => tr("Previous"),
                .next => tr("Next"),
                .stop => tr("Stop"),
                .playlist => tr("Playlist"),
                .expand => if (self.audio_bar.expanded) tr("Collapse player") else tr("Expand player"),
                .repeat => switch (self.audio_state.loop) {
                    .none => tr("Repeat off"),
                    .playlist => tr("Repeat all"),
                    .track => tr("Repeat one"),
                },
                else => if (playing) tr("Pause") else tr("Play"),
            },
        }, .{
            .selected = (id == .playlist and self.audio_bar.playlist_open) or (id == .repeat and self.audio_state.loop != .none),
            .pointer = if (!enabled(self, id)) .disabled else if (hovered == index) .hover else .idle,
        });
    }
}

const setSource = @import("app_draw.zig").setSource;
