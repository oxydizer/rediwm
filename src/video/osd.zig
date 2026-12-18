//! A retained widget tree on a transparent strip above the video. Input is
//! in root coordinates; the child has an empty input region. Only redraw on
//! a released shm buffer, at most once per compositor frame callback.
const std = @import("std");
const wl = @import("wayland").client.wl;
const wp = @import("wayland").client.wp;
const ui = @import("ui");
const BufferPool = @import("app_kit").window_buffer.Pool;
const tr = @import("app_kit").i18n.tr;
const now = @import("clock.zig").now;
const Widget = ui.layout.Widget;
const inspection = @import("ui").client_inspection;
const subtitles = @import("subtitle_menu.zig");
const ns = std.time.ns_per_s;
const Item = enum(usize) { elapsed, seek, remaining, play, mute, volume, percent, open, subtitles, audio, fullscreen, notice };

pub const Osd = struct {
    surface: ?*wl.Surface = null,
    parent: *wl.Surface = undefined,
    sub: *wl.Subsurface = undefined,
    viewport: *wp.Viewport = undefined,
    pool: BufferPool = .{ .name = "video-controls" },
    callback: ?*wl.Callback = null,
    fractional: ?*wp.FractionalScaleV1 = null,
    density: f32 = 1,

    root: Widget = .{ .kind = .container },
    items: [std.enums.values(Item).len]Widget = undefined,
    dispatch: ui.input.Dispatcher = .{},
    menu: subtitles.Menu = .{},
    subtitle_action: ?subtitles.Action = null,
    audio_menu: bool = false,
    audio_pick: ?usize = null,
    position_dirty: bool = true,
    x: i32 = 0,
    y: i32 = 0,
    width: i32 = 0,
    height: i32 = 0,
    mouse_x: f32 = -1,
    mouse_y: f32 = -1,
    empty: bool = false,
    visible: bool = false,
    attached: bool = false,
    dirty: bool = true,
    hide_at: i64 = 0,
    click_at: ?i64 = null,
    click_x: f32 = 0,
    click_y: f32 = 0,
    video_press: bool = false,
    bar_press: bool = false,
    toggle: bool = false,
    fullscreen: bool = false,
    open: bool = false,
    toggle_subtitles: bool = false,
    relative: i64 = 0,
    steps: i32 = 0,
    seek_to: ?f32 = null,
    scrub_end: bool = false,
    volume: i32 = 100,
    muted: bool = false,
    wheel_remainder: f64 = 0,
    wheel_seek: bool = false,
    notice_until: ?i64 = null,
    second: i64 = -1,
    fraction: f32 = -1,
    was_paused: bool = false,
    elapsed_text: [24]u8 = undefined,
    remaining_text: [24]u8 = undefined,
    volume_text: [12]u8 = undefined,

    pub fn create(self: *Osd, compositor: *wl.Compositor, subcompositor: *wl.Subcompositor, viewporter: *wp.Viewporter, root: *wl.Surface, shm: *wl.Shm, scales: ?*wp.FractionalScaleManagerV1) !void {
        const surface = try compositor.createSurface();
        self.surface = surface;
        self.parent = root;
        self.sub = try subcompositor.getSubsurface(surface, root);
        self.sub.setDesync();
        self.viewport = try viewporter.getViewport(surface);
        self.pool.shm = shm;
        const empty = try compositor.createRegion();
        surface.setInputRegion(empty);
        empty.destroy();
        if (scales) |mgr| {
            // Listen on the mapped root: the strip learns its density even
            // while it is hidden.
            self.fractional = try mgr.getFractionalScale(root);
            self.fractional.?.setListener(*Osd, scaleEvent, self);
        }
        for (&self.items, 0..) |*w, id| {
            const item: Item = @fromBackingInt(@intCast(id));
            w.* = switch (item) {
                .elapsed, .remaining, .percent, .notice => .{ .kind = .{ .text = .{
                    .content = "",
                    .font_size = ui.cairo.statusSize(),
                    .color = ui.theme.global.window_fg,
                    .centered = item == .elapsed or item == .remaining,
                } } },
                .seek, .volume => .{ .kind = .{ .slider = .{ .value = 0, .min = 0, .max = if (item == .volume) 150 else 1, .owner = self, .id = id, .on_change = changed } } },
                else => .{ .kind = .{ .button = switch (item) {
                    .play => .{ .variant = .primary, .icon = .play, .icon_scale = 0.84 },
                    .mute => .{ .variant = .ghost, .icon = .volume, .label = tr("Mute") },
                    .open => .{ .leading_icon = .folder, .label = tr("Open File") },
                    .subtitles => .{ .leading_icon = .captions, .trailing_icon = .chevron_down, .alignment = .left, .label = tr("Subtitles") },
                    .audio => .{ .variant = .ghost, .icon = .music, .icon_scale = 0.65, .label = tr("Audio track") },
                    .fullscreen => .{ .variant = .ghost, .icon = .region, .icon_scale = 0.65, .label = tr("Fullscreen") },
                    else => unreachable,
                } } },
            };
            if (w.kind == .button) {
                w.kind.button.owner = self;
                w.kind.button.id = id;
                w.kind.button.on_click = clicked;
                w.kind.button.size = .sm;
            }
        }
        self.root.children = &self.items;
        self.root.linkParents();
        self.visible = self.empty;
        self.clearNotice();
    }

    fn scaleEvent(_: *wp.FractionalScaleV1, event: wp.FractionalScaleV1.Event, self: *Osd) void {
        self.density = std.math.clamp(@as(f32, @floatFromInt(event.preferred_scale.scale)) / 120, 0.25, 8);
        if (self.width > 0) self.layout();
        self.dirty = true;
    }

    pub fn deinit(self: *Osd) void {
        self.dispatch.reset();
        if (self.callback) |callback| callback.destroy();
        if (self.fractional) |scale| scale.destroy();
        self.pool.deinit();
        self.viewport.destroy();
        self.sub.destroy();
        self.surface.?.destroy();
    }

    fn get(self: *Osd, item: Item) *Widget {
        return &self.items[@backingInt(item)];
    }

    fn clicked(owner: ?*anyopaque, id: usize) void {
        const self: *Osd = @ptrCast(@alignCast(owner.?));
        switch (@as(Item, @fromBackingInt(@intCast(id)))) {
            .play => self.toggle = !self.toggle,
            .mute => self.muted = !self.muted,
            .open => self.open = true,
            .subtitles => self.subtitle_action = .menu,
            .audio => self.audio_menu = true,
            .fullscreen => self.fullscreen = true,
            else => unreachable,
        }
        self.dirty = true;
    }

    fn changed(owner: ?*anyopaque, id: usize, value: f32) void {
        const self: *Osd = @ptrCast(@alignCast(owner.?));
        if (id == @backingInt(Item.seek)) {
            self.seek_to = value;
            self.get(.seek).kind.slider.value = value;
        } else self.setVolume(@intFromFloat(@round(value)));
        self.dirty = true;
    }

    pub fn setVolume(self: *Osd, percent: i32) void {
        self.volume = std.math.clamp(percent, 0, 150);
        self.muted = false;
        self.reveal();
    }

    pub fn reveal(self: *Osd) void {
        if (!self.visible) self.dirty = true;
        self.visible = true;
        self.hide_at = now() + 3 * ns;
    }

    pub fn message(self: *Osd, msg: []const u8) void {
        self.closeMenu();
        self.cancelPress();
        self.setLabel(.notice, msg);
        self.notice_until = now() + 3 * ns;
        self.updateChildren();
        self.dirty = true;
        self.reveal();
    }

    pub fn clearNotice(self: *Osd) void {
        self.notice_until = null;
        self.updateChildren();
        self.dirty = true;
    }

    fn updateChildren(self: *Osd) void {
        self.root.children = if (self.notice_until != null) self.items[@backingInt(Item.play)..] else self.items[0..@backingInt(Item.notice)];
    }

    pub fn movieChanged(self: *Osd) void {
        self.closeMenu();
        self.subtitle_action = null;
        self.audio_menu = false;
        self.audio_pick = null;
        self.setSubtitlesEnabled(false);
        self.cancelPress();
        self.empty = false;
        self.toggle_subtitles = false;
        self.steps = 0;
        self.seek_to = null;
        self.scrub_end = false;
        self.click_at = null;
        self.relative = 0;
        self.toggle = false;
        self.clearNotice();
        self.reveal();
    }

    pub fn resize(self: *Osd, w: i32, h: i32) void {
        if (self.surface == null) return;
        self.width = @min(680, w -| @min(16, @divTrunc(w, 12)));
        self.height = @min(h, @as(i32, @intFromFloat(@ceil(58 + ui.cairo.statusSize() * 1.5))));
        self.x = @divTrunc(w - self.width, 2);
        self.y = @max(0, h - self.height - 8);
        self.position_dirty = true;
        self.layout();
        self.dirty = true;
    }

    fn place(self: *Osd, id: Item, x: f32, y: f32, w: f32, h: f32) void {
        ui.arrange.arrange(self.get(id), x, self.root.computed_y + y, @max(0, w), @max(0, h));
    }

    fn menuSpace(self: *const Osd) i32 {
        return if (self.menu.open) @min(self.y, self.menu.height() + 5) else 0;
    }

    pub fn top(self: *const Osd) i32 {
        return self.y - self.menuSpace();
    }

    fn layout(self: *Osd) void {
        const width: f32 = @floatFromInt(self.width);
        const height: f32 = @floatFromInt(self.height);
        self.root.computed_y = @floatFromInt(self.menuSpace());
        self.root.computed_width = width;
        self.root.computed_height = height;
        const pad: f32 = 7;
        const row = (height - 2 * pad) / 2;
        self.place(.notice, pad, pad, width - 2 * pad, row);
        const label_w = @min(width * 0.26, 6.1 * ui.cairo.statusSize());
        self.place(.elapsed, pad, pad, label_w, row);
        self.place(.seek, pad + label_w, pad, width - (pad + label_w) * 2, row);
        self.place(.remaining, width - pad - label_w, pad, label_w, row);
        const gap: f32 = if (width < 300) 2 else 6;
        const button_w = @min(row, (width - 2 * pad - 5 * gap) / 6);
        const play = @min(row + 4, button_w + 4);
        const y = pad + row;
        self.place(.play, pad, y + (row - play) / 2, play, play);
        self.get(.play).kind.button.radius = play / 2;
        self.place(.mute, pad + play + gap, y, button_w, row);
        const volume_x = pad + play + button_w + 2 * gap;
        const full_x = width - pad - button_w;
        const audio_x = full_x - gap - button_w;
        const open = self.get(.open);
        const subs = self.get(.subtitles);
        // Measure translated labels with their leading and trailing glyphs.
        for ([_]*Widget{ open, subs }) |w| {
            w.kind.button.icon = null;
            ui.measure.measureAtScale(w, width, row, self.density);
        }
        const labels_fit = audio_x - open.computed_width - subs.computed_width - volume_x - 3 * gap >= 80;
        if (!labels_fit) {
            open.kind.button.icon = .folder;
            subs.kind.button.icon = .captions;
        }
        const sub_w = if (labels_fit) subs.computed_width else button_w;
        const open_w = if (labels_fit) open.computed_width else button_w;
        const sub_x = audio_x - gap - sub_w;
        const open_x = sub_x - gap - open_w;
        const available = @max(0, open_x - gap - volume_x);
        const label: f32 = if (available >= 80) ui.cairo.statusSize() * 3.5 else 0;
        const vol_w = @min(120, @max(0, available - label - 4));
        self.place(.volume, volume_x, y, vol_w, row);
        self.place(.percent, volume_x + vol_w + 4, y, label, row);
        self.place(.open, open_x, y, open_w, row);
        self.place(.subtitles, sub_x, y, sub_w, row);
        self.place(.audio, audio_x, y, button_w, row);
        self.place(.fullscreen, full_x, y, button_w, row);
        if (self.menu.open) self.menu.layout(if (self.menu.audio) audio_x + button_w else sub_x + sub_w, width, self.root.computed_y + height);
    }

    /// Describe the retained dispatcher geometry in root-surface pixels.
    /// While a menu owns input, report its choices instead of the toolbar.
    pub fn snapshot(self: *const Osd, allocator: std.mem.Allocator, w: i32, h: i32) !inspection.Snapshot {
        var result: inspection.Snapshot = .{
            .width = w,
            .height = h,
            .scale = 1, // The root surface and all reported rects are logical.
            .folder = "",
            .list_view = false,
            .location_field = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
            .toolbar = &.{},
            .breadcrumbs = &.{},
            .sidebar_rows = &.{},
            .viewport = .{ .x = 0, .y = 0, .w = @floatFromInt(w), .h = @floatFromInt(h) },
            .entries = &.{},
            .entries_offset = 0,
            .entries_total = 0,
        };
        if (!self.visible or !self.attached or self.position_dirty) return result;
        const origin_x: f64 = @floatFromInt(self.x);
        const origin_y: f64 = @floatFromInt(self.top());
        if (self.menu.open) {
            var rows: std.ArrayList(inspection.MenuRow) = .empty;
            for (self.menu.root.children) |*row| {
                if (row.kind != .button or row.computed_width <= 0 or row.computed_height <= 0) continue;
                const action = row.kind.button;
                const id = if (!self.menu.audio)
                    @tagName(@as(subtitles.Action, @fromBackingInt(@intCast(action.id))))
                else if (self.menu.stream_indices[action.id] < 0)
                    "no_audio"
                else
                    try std.fmt.allocPrint(allocator, "stream_{d}", .{self.menu.stream_indices[action.id]});
                try rows.append(allocator, .{ .id = id, .rect = widgetRect(row, origin_x, origin_y), .enabled = action.state != .disabled and !std.mem.eql(u8, id, "no_audio") });
            }
            result.menu = .{ .kind = if (self.menu.audio) "audio_tracks" else "subtitles", .rows = try rows.toOwnedSlice(allocator) };
        } else {
            var controls: std.ArrayList(inspection.Control) = .empty;
            for (self.root.children) |*widget| {
                const id = switch (widget.kind) {
                    .button => |action| action.id,
                    .slider => |slider| slider.id,
                    else => continue,
                };
                if (widget.computed_width <= 0 or widget.computed_height <= 0) continue;
                const enabled = switch (widget.kind) {
                    .button => |action| action.state != .disabled,
                    .slider => |slider| !slider.disabled,
                    else => unreachable,
                };
                try controls.append(allocator, .{
                    .id = @tagName(@as(Item, @fromBackingInt(id))),
                    .rect = widgetRect(widget, origin_x, origin_y),
                    .enabled = enabled,
                });
            }
            result.toolbar = try controls.toOwnedSlice(allocator);
        }
        return result;
    }

    fn widgetRect(widget: *const Widget, x: f64, y: f64) inspection.Rect {
        return .{ .x = x + widget.computed_x, .y = y + widget.computed_y, .w = widget.computed_width, .h = widget.computed_height };
    }

    fn localX(self: *Osd) f32 {
        return self.mouse_x - @as(f32, @floatFromInt(self.x));
    }
    fn localY(self: *Osd) f32 {
        return self.mouse_y - @as(f32, @floatFromInt(self.top()));
    }

    fn inputRoot(self: *Osd) *Widget {
        return if (self.menu.open) &self.menu.root else &self.root;
    }

    pub fn setSubtitlesEnabled(self: *Osd, enabled: bool) void {
        self.get(.subtitles).kind.button.selected = enabled;
        self.dirty = true;
    }

    pub fn showMenu(self: *Osd, name: ?[]const u8, enabled: bool) void {
        self.cancelPress();
        self.click_at = null;
        self.menu.show(name, enabled);
        self.position_dirty = true;
        self.layout();
        self.reveal();
    }

    pub fn showAudioMenu(self: *Osd, tracks: []const subtitles.Track, selected: ?usize) void {
        self.cancelPress();
        self.click_at = null;
        self.menu.showAudio(tracks, selected);
        self.position_dirty = true;
        self.layout();
        self.reveal();
    }

    pub fn closeMenu(self: *Osd) void {
        if (!self.menu.open) return;
        self.cancelPress();
        self.menu.open = false;
        self.menu.root.children = &.{};
        self.position_dirty = true;
        self.layout();
        self.reveal();
    }

    pub fn menuNavigate(self: *Osd, back: bool) void {
        _ = self.dispatch.focusNext(&self.menu.root, back);
        self.dirty = true;
    }

    pub fn menuActivate(self: *Osd) void {
        if (self.dispatch.focused) |w| ui.widgets.button.press(w);
        self.takeMenuChoice();
    }

    fn takeMenuChoice(self: *Osd) void {
        if (self.menu.audio_choice) |track| {
            self.menu.audio_choice = null;
            self.audio_pick = track;
            self.closeMenu();
            return;
        }
        self.subtitle_action = self.menu.choice orelse return;
        self.menu.choice = null;
        self.closeMenu();
    }

    pub fn motion(self: *Osd, x: f32, y: f32) void {
        self.mouse_x = x;
        self.mouse_y = y;
        self.reveal();
        self.dispatch.pointerMotion(self.inputRoot(), self.localX(), self.localY());
        self.dirty = true;
    }

    pub fn leave(self: *Osd) void {
        self.closeMenu();
        self.cancelPress();
        self.mouse_x = -1;
        self.mouse_y = -1;
    }

    fn cancelPress(self: *Osd) void {
        if (self.surface == null) return;
        if (self.dragSeek()) self.scrub_end = true;
        if (self.dispatch.slider_drag) |w| ui.widgets.slider.endDrag(w);
        self.dispatch.pointerLeave(self.inputRoot());
        self.dispatch.setHovered(null);
        if (self.dispatch.pressed) |w| ui.input.setButtonOrRowState(w, .idle);
        self.dispatch.reset();
        self.video_press = false;
        self.bar_press = false;
        self.dirty = true;
    }

    pub fn seekValue(self: *Osd) f32 {
        return self.get(.seek).kind.slider.value;
    }

    pub fn dragSeek(self: *Osd) bool {
        return self.dispatch.slider_drag == self.get(.seek);
    }

    pub fn button(self: *Osd, down: bool) void {
        if (self.menu.open) {
            if (down and !self.menu.root.contains(self.localX(), self.localY())) {
                self.closeMenu();
            } else if (down) {
                self.dispatch.pointerButtonDown(&self.menu.root, self.localX(), self.localY());
            } else {
                self.dispatch.pointerButtonUp(&self.menu.root, self.localX(), self.localY());
                self.takeMenuChoice();
            }
            self.dirty = true;
            return;
        }
        const over = self.visible and self.root.contains(self.localX(), self.localY());
        self.reveal();
        if (down) {
            self.bar_press = over;
            self.video_press = !over;
            if (over) {
                self.dispatch.pointerButtonDown(&self.root, self.localX(), self.localY());
                // Grabbing the thumb at its existing value still pauses the
                // movie and freezes the target under the pointer.
                if (self.dragSeek()) self.seek_to = self.seekValue();
            }
        } else if (self.bar_press) {
            if (self.dragSeek()) {
                ui.widgets.slider.dragTo(self.get(.seek), self.localX());
                self.scrub_end = true;
            }
            self.dispatch.pointerButtonUp(&self.root, self.localX(), self.localY());
            self.bar_press = false;
        } else if (self.video_press) {
            self.video_press = false;
            if (!over) {
                const now_ms = now();
                if (self.click_at != null and now_ms <= self.click_at.? and @abs(self.mouse_x - self.click_x) <= 5 and @abs(self.mouse_y - self.click_y) <= 5) {
                    self.fullscreen = true;
                    self.click_at = null;
                } else {
                    if (self.click_at != null) self.toggle = !self.toggle;
                    self.click_at = now_ms + 300 * std.time.ns_per_ms;
                    self.click_x = self.mouse_x;
                    self.click_y = self.mouse_y;
                }
            }
        }
        self.dirty = true;
    }

    pub fn scroll(self: *Osd, notches: f64) void {
        if (self.menu.open) return;
        self.reveal();
        const seek = ui.input.hitTest(&self.root, self.localX(), self.localY()) == self.get(.seek);
        if (seek != self.wheel_seek) self.wheel_remainder = 0;
        self.wheel_seek = seek;
        self.wheel_remainder -= notches;
        const steps: i32 = @intFromFloat(@trunc(self.wheel_remainder));
        self.wheel_remainder -= @floatFromInt(steps);
        if (steps == 0) return;
        if (seek) self.relative += @as(i64, steps) * 5 else self.setVolume(self.volume + steps * 5);
    }

    pub fn tick(self: *Osd, now_ms: i64) ?i64 {
        if (self.click_at) |due| if (now_ms >= due) {
            self.toggle = !self.toggle;
            self.click_at = null;
        };
        var deadline = self.click_at;
        if (self.notice_until) |end| {
            if (now_ms >= end) self.clearNotice() else deadline = @min(deadline orelse end, end);
        }
        if (self.visible and !self.empty and !self.bar_press and !self.menu.open) {
            if (now_ms >= self.hide_at) {
                self.visible = false;
                self.clearNotice();
                self.dispatch.pointerLeave(&self.root);
            } else deadline = @min(deadline orelse self.hide_at, self.hide_at);
        }
        return deadline;
    }

    fn frame(callback: *wl.Callback, _: wl.Callback.Event, self: *Osd) void {
        callback.destroy();
        self.callback = null;
    }

    pub fn draw(self: *Osd, pos: i64, duration: i64, paused: bool) !?i64 {
        const surface = self.surface.?;
        if (!self.visible) {
            if (self.attached) {
                if (self.callback) |callback| callback.destroy();
                self.callback = null;
                surface.attach(null, 0, 0);
                surface.commit();
                self.attached = false;
            }
            return null;
        }
        if (self.width <= 0 or self.callback != null) return null;
        const now_ms = @divTrunc(now(), std.time.ns_per_ms);
        const seek = &self.get(.seek).kind.slider;
        if (!seek.dragging) seek.value = if (duration > 0) std.math.clamp(@as(f32, @floatFromInt(pos)) / @as(f32, @floatFromInt(duration)), 0, 1) else 0;
        const display_pos = if (seek.dragging) @as(i64, @intFromFloat(@as(f64, @floatFromInt(duration)) * seek.value)) else pos;
        const sec = @divTrunc(@max(0, display_pos), ns);
        self.get(.volume).kind.slider.value = @floatFromInt(if (self.muted) @as(i32, 0) else self.volume);
        const revision = ui.layout.paint_revision;
        const anim = ui.widgets.scroll_container.stepBars(&self.root, now_ms);
        const next = if (anim.deadline) |ms| ms * std.time.ns_per_ms else null;
        if (!self.dirty and revision == ui.layout.paint_revision and !anim.active and self.second == sec and self.fraction == seek.value and self.was_paused == paused) return next;
        const px: i32 = @intFromFloat(@ceil(@as(f32, @floatFromInt(self.width)) * self.density));
        const total_height = self.height + self.menuSpace();
        const py: i32 = @intFromFloat(@ceil(@as(f32, @floatFromInt(total_height)) * self.density));
        const buf = try self.pool.acquire(px, py) orelse return next;
        self.get(.play).kind.button.label = if (paused) tr("Play") else tr("Pause");
        self.get(.play).kind.button.icon = if (paused) .play else .pause;
        self.get(.mute).kind.button.icon = ui.layout.volumeIcon(@as(f32, @floatFromInt(self.volume)) / 100, self.muted);
        self.setLabel(.elapsed, timestamp(&self.elapsed_text, sec, false));
        self.setLabel(.remaining, timestamp(&self.remaining_text, @divTrunc(@max(0, duration - display_pos), ns), true));
        self.setLabel(.percent, std.fmt.bufPrint(&self.volume_text, "{d}%", .{if (self.muted) @as(i32, 0) else self.volume}) catch "");
        const pixels: [*]u32 = @ptrCast(@alignCast(buf.memory));
        var renderer = ui.paint.Renderer.init(pixels[0..@intCast(px * py)], px, py, self.density);
        @memset(renderer.pixels, 0);
        renderer.palette = ui.theme.shellPalette();
        renderer.fillRect(0, self.root.computed_y, self.root.computed_width, self.root.computed_height, .{
            .color = ui.theme.global.app_toolbar,
            .radius = 8,
            .border_width = 1,
            .border_color = ui.theme.global.app_item_border,
        });
        ui.input.active_dispatcher = &self.dispatch;
        defer ui.input.active_dispatcher = null;
        ui.paint.paint(&self.root, &renderer);
        if (self.menu.open) ui.paint.paint(&self.menu.root, &renderer);
        self.callback = try surface.frame();
        self.callback.?.setListener(*Osd, frame, self);
        self.pool.submit(buf);
        if (self.position_dirty) {
            self.sub.setPosition(self.x, self.top());
            self.viewport.setDestination(self.width, total_height);
        }
        surface.attach(buf.wl_buffer, 0, 0);
        surface.damageBuffer(0, 0, px, py);
        surface.commit();
        if (self.position_dirty) {
            self.parent.commit();
            self.position_dirty = false;
        }
        self.attached = true;
        self.dirty = false;
        self.second = sec;
        self.was_paused = paused;
        self.fraction = seek.value;
        return next;
    }

    fn setLabel(self: *Osd, id: Item, label: []const u8) void {
        const text = &self.get(id).kind.text;
        text.content = label;
        text.font_size = ui.cairo.statusSize();
        text.color = ui.theme.global.window_fg;
    }
};

fn timestamp(buf: []u8, sec: i64, remaining: bool) []const u8 {
    const prefix: []const u8 = if (remaining) "−" else "";
    const minutes = @divTrunc(sec, 60);
    if (minutes >= 60) return std.fmt.bufPrint(buf, "{s}{d}:{d:0>2}:{d:0>2}", .{ prefix, @divTrunc(minutes, 60), @as(u64, @intCast(@mod(minutes, 60))), @as(u64, @intCast(@mod(sec, 60))) }) catch "";
    return std.fmt.bufPrint(buf, "{s}{d}:{d:0>2}", .{ prefix, minutes, @as(u64, @intCast(@mod(sec, 60))) }) catch "";
}
