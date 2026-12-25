//! Native taskbar mixer over the AudioManager's published state.
const std = @import("std");
const i18n = @import("i18n");
const ui = @import("ui");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const xkb = @import("xkbcommon");
const Input = @import("Input.zig");
const Output = @import("Output.zig");
const Taskbar = @import("Taskbar.zig");
const sn = @import("node.zig");
const scene = @import("scene_data.zig");
const gpa = @import("main.zig").gpa;
const glass = @import("glass.zig");
const popup_foreground = @import("popup_foreground.zig");
const PanelBuffer = @import("panel_buffer.zig").PanelBuffer;
const panel_present = @import("panel_present.zig");
const popup_style = @import("popup_style.zig");
const audio = @import("volume_snapshot.zig");
const media_presentation = @import("media").presentation;
const laser_scene = @import("effects/laser_scene.zig");
const material_scene = @import("effects/material_scene.zig");
const Widget = ui.layout.Widget;
const Theme = ui.theme.Theme;
const widgets = ui.widgets;
const anim = ui.anim;

const width: f32 = 388;
// Fixed controls (257) + twelve 5-unit root gaps (60) + vertical padding (24).
// The application scroll viewport and optional media section are added below.
const base_height: f32 = 341;
const media_extra_height: f32 = 224;
const stream_row_height: f32 = 52;
const stream_gap: f32 = 3;
const visible_stream_limit = 3;

fn logicalHeight(stream_count: usize, expanded: bool, caret: bool) f32 {
    const count: f32 = @floatFromInt(@min(stream_count, visible_stream_limit));
    const apps_height = if (count == 0) 40 else count * stream_row_height + (count - 1) * stream_gap;
    return base_height + apps_height + (if (expanded) media_extra_height else 0) + (if (caret) caret_height else 0);
}
test "popup height includes fixed rows, padding and bounded application viewport" {
    const expectEqual = std.testing.expectEqual;
    try expectEqual(@as(f32, 381), logicalHeight(0, false, false));
    try expectEqual(@as(f32, 393), logicalHeight(1, false, false));
    try expectEqual(@as(f32, 503), logicalHeight(3, false, false));
    try expectEqual(@as(f32, 503), logicalHeight(4, false, false));
    try expectEqual(@as(f32, 617), logicalHeight(1, true, false));
    try expectEqual(@as(f32, 629), logicalHeight(1, true, true));
}

const caret_height: f32 = 12;
const gap: i32 = 8;
const margin: i32 = 12;
const slide_distance: f32 = 20;

const Placement = struct {
    box: wlr.Box,
    tip: f32,
    factor: f32,
    scale: f32,
    top: bool,
    side: bool = false,
    logical_height: f32,

    fn get(output: *Output, expanded: bool, stream_count: usize) ?Placement {
        const bar = output.taskbar orelse return null;
        if (bar.fullscreen_hidden or bar.parked or output.idle_blanked or output.user_disabled) return null;
        const anchor = bar.itemBox(.volume) orelse return null;
        const side = bar.position.vertical();
        const bounds = if (side) output.taskbarPopupBounds() else output.cached_box;
        const top = output.server.config.compositor.taskbar_position == .top;
        const available_h = if (side) bounds.height else if (top) bounds.y + bounds.height - (anchor.y + anchor.height) else anchor.y - bounds.y;
        if (available_h <= gap + margin or bounds.width <= 2 * margin) return null;
        const logical_height = logicalHeight(stream_count, expanded, !side and !ui.theme.shellPalette().popup_blur);
        const factor = @min(1, @min(asFloat(bounds.width - 2 * margin) / width, asFloat(available_h - gap - margin) / logical_height));
        const panel_width: i32 = @intFromFloat(@max(1, @floor(width * factor)));
        const panel_height: i32 = @intFromFloat(@max(1, @floor(logical_height * factor)));
        const center = anchor.x + @divTrunc(anchor.width, 2);
        const left = std.math.clamp(center - @divTrunc(panel_width, 2), bounds.x + margin, bounds.x + bounds.width - panel_width - margin);
        const inset_y = output.taskbarPopupY(panel_height, gap);
        const y = if (top) @max(inset_y, anchor.y + anchor.height + gap) else @min(inset_y, anchor.y - panel_height - gap);
        return .{
            .box = output.sideTaskbarPopup(anchor.y + @divTrunc(anchor.height, 2), panel_width, panel_height, gap) orelse
                .{ .x = left, .y = y, .width = panel_width, .height = panel_height },
            .side = side,
            .tip = std.math.clamp(asFloat(center - left) / factor, 24, width - 24),
            .factor = factor,
            .scale = output.wlr_output.scale,
            .top = top,
            .logical_height = logical_height,
        };
    }

};

fn asFloat(value: i32) f32 {
    return @floatFromInt(value);
}

pub const Popup = struct {
    output: *Output,
    buffer_node: *sn.Buffer,
    node_data: scene.SceneData = undefined,
    effect: ?*glass.Effect = null,
    foreground: popup_foreground.Surface = .{},
    placement: Placement,
    slide: anim.Anim = .{},
    dispatcher: ui.input.Dispatcher = .{},
    snapshot: audio.Snapshot = .{},
    media_view: media_presentation.View = .{},
    media_revision: ?u64 = null,
    media_progress_refresh: bool = true,
    media_timer: ?*wl.EventSource = null,
    media_timer_armed: bool = false,
    media_timer_failed: bool = false,
    media_choices: [128]MediaChoice = undefined,
    media_choice_count: usize = 0,
    seek_target: ?media_presentation.SeekTarget = null,
    seek_fraction: ?f32 = null,
    tree: Tree = .{},
    dirty: bool = true,
    layout_dirty: bool = true,
    settings_pending: bool = false,
    pointer_down: bool = false,
    content_presented: bool = false,
    theme_rebuild_pending: bool = false,
    projector: laser_scene.Projector = .{},
    /// The background material behind the controls (`effects/popup_material.zig`).
    material: material_scene.Material = .{},

    fn create(output: *Output, placement: Placement) !*Popup {
        const self = try gpa.create(Popup);
        errdefer gpa.destroy(self);
        const node = try output.server.overlay_tree.createSceneBuffer(null);
        self.* = .{ .output = output, .buffer_node = node, .placement = placement };
        self.node_data = .{ .role = .{ .volume_popup = self } };
        scene.SceneData.attach(&self.node_data, &node.node);
        node.setFilterMode(.bilinear);
        self.slide.retargetTo(anim.nowMs(), 1, anim.curveFor(.panel_slide));
        if (trigger(output)) |trigger_box| _ = self.projector.begin(output, .popup, trigger_box, anim.nowMs());
        self.syncAudio();
        self.syncMedia();
        self.placement = Placement.get(output, self.media_view.player != null, self.snapshot.applications().len) orelse placement;
        if (self.tree.root.children.len == 0) self.rebuild(null);
        return self;
    }

    fn trigger(output: *Output) ?wlr.Box {
        const bar = output.taskbar orelse return null;
        return laser_scene.trayTrigger(
            bar.itemBox(.volume) orelse return null,
            Taskbar.trayHit(),
        );
    }

    pub fn close(self: *Popup) void {
        const output = self.output;
        self.removeMediaTimer();
        self.seek_target = null;
        self.seek_fraction = null;
        self.pointer_down = false;
        self.dispatcher.reset();
        output.volume_popup = null;
        output.server.input.open_volume = null;
        self.foreground.retire(self.buffer_node, self.projector.on());
        if (!self.projector.retire(self.buffer_node, self.effect, &self.material, anim.nowMs())) {
            self.projector.release();
            self.material.release();
            glass.Effect.detach(self.effect);
            self.buffer_node.node.destroy();
        }
        gpa.destroy(self);
        output.wlr_output.scheduleFrame();
    }

    pub fn requestPaint(self: *Popup) void {
        self.dirty = true;
        self.output.wlr_output.scheduleFrame();
    }

    pub fn themeChanged(self: *Popup) void {
        if (self.inputActive()) {
            self.theme_rebuild_pending = true;
        } else {
            self.rebuild(null);
        }
        self.requestPaint();
    }

    fn inputReady(self: *const Popup) bool {
        return self.content_presented;
    }

    fn inputActive(self: *Popup) bool {
        return self.pointer_down or ui.input.openSelect(&self.tree.root) != null;
    }

    fn rebuild(self: *Popup, next: ?*const audio.Snapshot) void {
        const media_focus = if (self.dispatcher.focused) |focused| blk: {
            if (self.media_view.player == null) break :blk null;
            for (&self.tree.media_buttons, 0..) |*button_widget, index| {
                if (focused == button_widget) break :blk @as(?usize, index);
            }
            break :blk if (focused == &self.tree.media_rows[5]) @as(?usize, 3) else null;
        } else null;
        var select_state: widgets.select.Saved = .{};
        widgets.select.capture(&self.tree.root, &select_state, self.dispatcher.focused);
        self.seek_target = null;
        self.seek_fraction = null;
        self.dispatcher.reset();
        if (next) |snapshot| self.snapshot = snapshot.*;
        self.tree.rebuild(self);
        self.tree.sync(self);
        if (widgets.select.restore(&self.tree.root, &select_state)) |focused| {
            // Bind before setting focus so the next pointer event preserves it.
            self.dispatcher.bindTree(&self.tree.root);
            self.dispatcher.setFocused(focused);
        }
        if (media_focus) |index| {
            if (self.media_view.player != null) {
                const focused = if (index == 3) &self.tree.media_rows[5] else &self.tree.media_buttons[index];
                if (ui.input.isTabFocusable(focused)) {
                    self.dispatcher.bindTree(&self.tree.root);
                    self.dispatcher.setFocused(focused);
                }
            }
        }
        self.layout_dirty = true;
    }

    fn syncAudio(self: *Popup) void {
        const manager = self.output.server.audio orelse return;
        var next: audio.Snapshot = .{ .generation = self.snapshot.generation };
        if (!next.refresh(manager)) return;
        const rebuild_tree = !self.snapshot.sameTopology(&next) or
            audio.defaultDevice(self.snapshot.outputs()) != audio.defaultDevice(next.outputs()) or
            audio.defaultDevice(self.snapshot.inputs()) != audio.defaultDevice(next.inputs());
        // Retain the displayed device mapping and intrinsic geometry until
        // the gesture ends. The next refresh consumes the latest snapshot.
        if (self.inputActive()) return;
        // The first audio snapshot can have the same topology as the empty
        // initial snapshot. No widget fields exist until the first rebuild.
        if (rebuild_tree or self.tree.root.children.len == 0) self.rebuild(&next) else {
            self.snapshot = next;
            self.tree.sync(self);
        }
        self.dirty = true;
    }

    /// Consume at most one owned player snapshot per backend generation.
    /// No borrowed registry data survives this event-loop iteration.
    fn syncMedia(self: *Popup) void {
        // Freeze the displayed authorization and option mapping during input.
        if (self.inputActive()) return;
        const server = self.output.server;
        if (self.media_revision) |revision| {
            if (revision == server.media_change_serial) return;
        }
        const previous = if (self.media_view.player) |*player| player.token else null;
        self.media_revision = server.media_change_serial;
        self.media_progress_refresh = true;
        const client = if (server.media_lifecycle) |lifecycle| lifecycle.active() else null;
        const registry = if (client) |active| active.playerRegistry() else null;
        const previous_choice_count = self.media_choice_count;
        var choices_changed = false;
        self.media_choice_count = 0;
        if (registry) |live| {
            for (live.entries[0..live.count]) |*entry| {
                if (!entry.state.can_control or entry.state.playback == .unknown) continue;
                const choice = &self.media_choices[self.media_choice_count];
                if (self.media_choice_count >= previous_choice_count or choice.token != entry.state.token)
                    choices_changed = true;
                choice.* = .{ .token = entry.state.token };
                const name = if (entry.identity.len != 0) entry.identity.slice() else entry.busName();
                @memcpy(choice.bytes[0..name.len], name);
                choice.len = name.len;
                self.media_choice_count += 1;
            }
        }
        self.media_view.refreshBest(registry);
        const current = if (self.media_view.player) |*player| player.token else null;
        if (self.tree.root.children.len != 0) {
            // Identical labels do not establish identical player identities.
            // Invalidate selector focus before capture can restore it against
            // a different ordered token mapping.
            if (choices_changed or previous_choice_count != self.media_choice_count or previous != current) {
                if (self.dispatcher.focused == &self.tree.media_rows[1]) {
                    self.dispatcher.setFocused(null);
                    self.dispatcher.type_select = .{};
                }
            }
            if (previous != current) {
                // Focus on a transport control belongs to the old player.
                if (self.dispatcher.focused) |focused| {
                    for (&self.tree.media_buttons) |*control| {
                        if (focused == control) self.dispatcher.setFocused(null);
                    }
                    if (focused == &self.tree.media_rows[5]) self.dispatcher.setFocused(null);
                }
                self.rebuild(null);
            } else {
                self.tree.syncMedia(self);
            }
        }
        self.dirty = true;
    }

    pub fn tick(self: *Popup, now_ms: i64) bool {
        if (self.theme_rebuild_pending and !self.inputActive()) {
            self.theme_rebuild_pending = false;
            self.rebuild(null);
            self.dirty = true;
        }
        self.syncMedia();
        self.syncAudio();
        const placement = Placement.get(self.output, self.media_view.player != null, self.snapshot.applications().len) orelse {
            self.close();
            return false;
        };
        if (!self.inputActive() and !std.meta.eql(placement, self.placement)) {
            self.placement = placement;
            self.layout_dirty = true;
            self.dirty = true;
        }
        self.syncMediaTimer(self.updateMediaProgress());
        const revision = ui.layout.paint_revision;
        const feedback = widgets.scroll_container.stepBars(&self.tree.root, now_ms);
        if (self.dirty or revision != ui.layout.paint_revision or
            self.foreground.active != popup_foreground.Surface.wanted(self.output.server)) self.render();
        _ = self.slide.sampleChanged(now_ms, anim.quantum_alpha);
        popup_style.configureGlass(
            &self.effect,
            self.output.server.glass_engine,
            self.buffer_node,
            self.placement.factor,
            popup_style.surfaceFor(self.output.server, self.projector.on()),
        );
        var moving = false;
        if (self.projector.on()) {
            if (trigger(self.output)) |trigger_box|
                self.projector.retrigger(trigger_box);
            moving = self.projector.present(
                self.buffer_node,
                self.placement.box,
                now_ms,
            );
        } else {
            panel_present.applyTaskbarSlide(
                self.buffer_node,
                self.placement.box,
                self.slide.value(now_ms),
                slide_distance,
                self.output.server.config.compositor.taskbar_position,
            );
            moving = !self.slide.settled(now_ms);
        }
        popup_style.syncMaterial(&self.material, self.output, self.buffer_node, self.placement.box, &self.projector);
        self.foreground.place(self.output.server, self.buffer_node, self.projector.reveal, self.effect);
        return !anim.clockOverridden() and
            (moving or feedback.pending());
    }

    fn removeMediaTimer(self: *Popup) void {
        if (self.media_timer) |timer| timer.remove();
        self.media_timer = null;
        self.media_timer_armed = false;
    }

    fn syncMediaTimer(self: *Popup, advancing: bool) void {
        if (!advancing or anim.clockOverridden()) {
            if (self.media_timer_armed) {
                self.media_timer.?.timerUpdate(0) catch {
                    self.removeMediaTimer();
                    self.media_timer_failed = true;
                };
                self.media_timer_armed = false;
            }
            return;
        }
        if (self.media_timer_armed or self.media_timer_failed) return;
        if (self.media_timer == null) {
            self.media_timer = self.output.server.wl_server.getEventLoop().addTimer(*Popup, mediaTimerTick, self) catch {
                self.media_timer_failed = true;
                return;
            };
        }
        self.media_timer.?.timerUpdate(250) catch {
            self.removeMediaTimer();
            self.media_timer_failed = true;
            return;
        };
        self.media_timer_armed = true;
    }

    fn mediaTimerTick(self: *Popup) c_int {
        self.media_timer_armed = false;
        // Let the frame consume a newer owned snapshot before extrapolating.
        if (self.media_revision == null or self.media_revision.? != self.output.server.media_change_serial) {
            self.output.wlr_output.scheduleFrame();
            return 0;
        }
        const advancing = self.updateMediaProgress();
        if (self.dirty) self.output.wlr_output.scheduleFrame();
        self.syncMediaTimer(advancing);
        return 0;
    }

    fn updateMediaProgress(self: *Popup) bool {
        if (self.pointer_down or ui.input.openSelect(&self.tree.root) != null) return false;
        const player = if (self.media_view.player) |*value| value else return false;
        const now = @import("media").nowMs();
        const position = player.estimatedPosition(now);
        const duration = player.duration_us;
        const fraction = player.progress(now) orelse 0;
        const seek = &self.tree.media_rows[5];
        const previous = self.tree.media_progress;
        const refresh = self.media_progress_refresh;
        self.media_progress_refresh = false;
        if (refresh or @abs(previous - fraction) >= 0.002 or (previous != fraction and (fraction == 0 or fraction == 1))) {
            self.tree.media_progress = fraction;
            self.dirty = true;
        }
        if (seek.kind == .slider and seek.kind.slider.value != self.tree.media_progress) {
            seek.kind.slider.value = self.tree.media_progress;
            self.dirty = true;
        }
        var elapsed_buffer: [32]u8 = undefined;
        var duration_buffer: [32]u8 = undefined;
        var combined: [72]u8 = undefined;
        const elapsed = media_presentation.formatTime(&elapsed_buffer, position) catch unreachable;
        const total = media_presentation.formatTime(&duration_buffer, if (duration != null and duration.? > 0) duration else null) catch unreachable;
        const display = if (duration != null and duration.? > 0)
            std.fmt.bufPrint(&combined, "{s} / {s}", .{ elapsed, total }) catch unreachable
        else
            std.fmt.bufPrint(&combined, "{s} / — ({s})", .{ elapsed, i18n.tr("Unknown") }) catch std.fmt.bufPrint(&combined, "{s} / —", .{elapsed}) catch unreachable;
        if (!std.mem.eql(u8, self.tree.media_time[0..self.tree.media_time_len], display)) {
            @memcpy(self.tree.media_time[0..display.len], display);
            self.tree.media_time_len = display.len;
            self.dirty = true;
        }
        return player.advancing(now);
    }

    fn render(self: *Popup) void {
        self.dirty = false;
        const placement = self.placement;
        const scale = placement.factor * placement.scale;
        const palette = ui.theme.shellPalette();
        const tail = if (placement.side or palette.popup_blur) 0 else caret_height;
        if (self.layout_dirty and !self.inputActive()) {
            ui.measure.measureAtScale(&self.tree.root, width, placement.logical_height - tail, scale);
            ui.arrange.arrange(&self.tree.root, 0, if (placement.top) tail else 0, width, placement.logical_height - tail);
            self.layout_dirty = false;
        }
        const buffer = PanelBuffer.create(placement.box.width, placement.box.height, placement.scale) catch return;
        defer buffer.base.drop();
        var renderer: ui.paint.Renderer = .{
            .pixels = buffer.pixels,
            .width = buffer.width,
            .height = buffer.height,
            .scale = scale,
            .palette = palette,
        };
        var cutouts: @import("ui").paint.ProjectionCutouts = .{};
        if (self.projector.on()) renderer.projection_cutouts = &cutouts;
        popup_style.background(&renderer, buffer, width, placement.logical_height, if (placement.side) 0 else caret_height, placement.tip, placement.top, popup_style.surfaceFor(self.output.server, self.projector.on()));
        const previous_dispatcher = ui.input.active_dispatcher;
        ui.input.active_dispatcher = &self.dispatcher;
        defer ui.input.active_dispatcher = previous_dispatcher;
        // A device dropdown is an opaque overlay that can cover other ink.
        // Keep its entire frame in painter order while the dropdown is open.
        const dropdown = if (self.dispatcher.focused) |focused| focused.kind == .select and focused.kind.select.open else false;
        const adaptive = popup_foreground.Surface.wanted(self.output.server);
        var frame: ?popup_foreground.Frame = if (adaptive and !dropdown)
            popup_foreground.Frame.init(placement.box.width, placement.box.height, placement.scale, placement.factor) catch null
        else
            null;
        defer if (frame) |*ink| ink.atlas.base.drop();
        if (frame) |*ink| ink.bind(&renderer);
        ui.paint.paint(&self.tree.root, &renderer);
        self.foreground.publish(self.buffer_node, buffer, if (frame) |*ink| ink else null, placement.scale, adaptive);
        self.projector.cutouts = cutouts;
        self.buffer_node.setBuffer(&buffer.base);
        self.buffer_node.setDestSize(placement.box.width, placement.box.height);
        // Input readiness follows published widget geometry, not animation.
        self.content_presented = true;
    }

    pub fn widgetAt(self: *Popup, sx: f64, sy: f64) ?[]const u8 {
        return if (ui.input.hitTest(&self.tree.root, self.coordinate(sx), self.coordinate(sy))) |widget| widget.name else null;
    }

    fn coordinate(self: *Popup, position: f64) f32 {
        return @as(f32, @floatCast(position)) / self.placement.factor;
    }

    fn closeDropdown(self: *Popup) bool {
        const menu = ui.input.openSelect(&self.tree.root) orelse return false;
        widgets.select.close(menu);
        self.requestPaint();
        return true;
    }

    fn applySettings(self: *Popup) void {
        if (!self.settings_pending) return;
        const output = self.output;
        self.close();
        output.toggleControlCenter();
        if (output.server.input.open_control_center) |cc| cc.selectPage(.audio);
    }

    fn mouseButton(self: *Popup, sx: f64, sy: f64, pressed: bool) void {
        // Ignore duplicate presses and releases not owned by this popup.
        if (pressed == self.pointer_down) return;
        if (pressed and !self.inputReady()) return;
        if (pressed) {
            self.pointer_down = true;
            self.syncMediaTimer(false);
        }
        const x = self.coordinate(sx);
        const y = self.coordinate(sy);
        if (pressed) {
            const old_output = self.tree.level_rows[0][1].kind == .slider;
            const old_value = if (old_output) self.tree.level_rows[0][1].kind.slider.value else 0;
            self.seek_target = null;
            self.seek_fraction = null;
            if (ui.input.hitTest(&self.tree.root, x, y)) |target| {
                if (target == &self.tree.media_rows[5] and self.media_view.player != null) {
                    self.seek_target = media_presentation.SeekTarget.capture(&self.media_view.player.?);
                }
            }
            self.dispatcher.pointerButtonDown(&self.tree.root, x, y);
            if (self.dispatcher.slider_drag) |target| {
                self.dispatcher.setFocused(target);
                // A click at the current position also unmutes above zero.
                if (target.kind.slider.id == output_id and target.kind.slider.value == old_value and old_value > 0 and
                    self.tree.level_rows[0][0].kind.button.selected) volumeChanged(self, output_id, old_value);
            }
        } else {
            self.dispatcher.pointerButtonUp(&self.tree.root, x, y);
            self.pointer_down = false;
            if (self.seek_target) |target| {
                if (self.seek_fraction) |fraction| submitSeek(self, &target, fraction);
            }
            self.seek_target = null;
            self.seek_fraction = null;
            if (!self.inputActive()) {
                self.syncMedia();
                self.tree.syncMedia(self);
            }
        }
        self.requestPaint();
        self.applySettings();
    }

    pub fn key(self: *Popup, sym: xkb.Keysym, shift: bool) void {
        if (sym != xkb.Keysym.Escape and !self.inputReady()) return;
        const key_event: ui.input.Key = switch (sym) {
            xkb.Keysym.Escape => {
                if (self.closeDropdown()) return;
                const input = &self.output.server.input;
                self.close();
                input.refreshPointer();
                return;
            },
            xkb.Keysym.Tab, xkb.Keysym.ISO_Left_Tab => {
                if (self.pointer_down) return;
                _ = self.closeDropdown();
                _ = self.dispatcher.focusNext(&self.tree.root, shift or sym == xkb.Keysym.ISO_Left_Tab);
                self.requestPaint();
                return;
            },
            xkb.Keysym.Left => .left,
            xkb.Keysym.Right => .right,
            xkb.Keysym.Up => .up,
            xkb.Keysym.Down => .down,
            xkb.Keysym.Home => .home,
            xkb.Keysym.End => .end,
            xkb.Keysym.Page_Up => .page_up,
            xkb.Keysym.Page_Down => .page_down,
            xkb.Keysym.Return, xkb.Keysym.KP_Enter => .enter,
            xkb.Keysym.space => .{ .char = " " },
            else => return,
        };
        // Do not let keyboard commands alter a pointer-owned gesture.
        if (self.pointer_down) return;
        const target = self.dispatcher.focused orelse return;
        switch (target.kind) {
            .select => _ = self.dispatcher.keyEvent(gpa, key_event, .{ .shift = shift }) catch return,
            .button => if (key_event == .enter or key_event == .char) widgets.button.press(target),
            .slider => |level| {
                const step: f32 = if (shift) 0.01 else 0.05;
                const value = switch (key_event) {
                    .left, .down => level.value - step,
                    .right, .up => level.value + step,
                    .home => 0,
                    .end => 1,
                    else => return,
                };
                setLevel(target, value);
            },
            else => return,
        }
        self.requestPaint();
        self.applySettings();
    }

    pub fn scroll(self: *Popup, sx: f64, sy: f64, delta: f64, discrete: i32, shift: bool) void {
        const amount = widgets.scroll_container.axisDeltaPx(delta, discrete);
        if (amount == 0 or self.pointer_down or !self.inputReady()) return;
        const x = self.coordinate(sx);
        const y = self.coordinate(sy);
        if ((discrete != 0 or shift) and ui.input.openSelect(&self.tree.root) == null) {
            if (ui.input.hitTest(&self.tree.root, x, y)) |target| {
                if (target.kind == .slider) {
                    const step: f32 = if (shift) 0.01 else 0.05;
                    setLevel(target, target.kind.slider.value + if (amount < 0) step else -step);
                    self.requestPaint();
                    return;
                }
            }
        }
        _ = self.dispatcher.scrollWheel(&self.tree.root, x, y, amount, null);
        self.requestPaint();
    }
};

pub fn toggle(output: *Output) void {
    const input = &output.server.input;
    if (input.open_volume) |other| {
        const same = other.output == output;
        other.close();
        if (same) return;
    }
    const placement = Placement.get(output, false, 0) orelse return;
    input.window_menu.close();
    if (input.open_wifi) |popup| popup.output.closeWifi();
    if (input.open_transfers) |popup| popup.output.closeTransfers();
    if (input.open_battery) |popup| popup.output.closeBattery();
    if (input.open_calendar) |calendar| calendar.output.closeCalendar();
    if (input.open_start_menu) |menu| if (Output.fromWlr(menu.wlr_output)) |owner| owner.closeStartMenu();
    if (input.open_power_menu) |menu| if (Output.fromWlr(menu.wlr_output)) |owner| owner.closePowerMenu();
    if (output.server.tray) |tray| tray.closeMenu();
    const popup = Popup.create(output, placement) catch return;
    output.volume_popup = popup;
    input.open_volume = popup;
    popup.requestPaint();
}

pub fn routeButton(input: *Input, code: u32, state: wl.Pointer.ButtonState) bool {
    const mask: u32 = if (code >= 272 and code < 304) @as(u32, 1) << @as(u5, @intCast(code - 272)) else 0;
    if (state == .released) {
        if (input.volume_buttons & mask == 0) return false;
        input.volume_buttons &= ~mask;
        if (code == Input.btn_left) if (input.open_volume) |popup| {
            if (popup.pointer_down) {
                const local = popup.projector.localPoint(popup.buffer_node, input.cursor.x, input.cursor.y);
                popup.mouseButton(local.x, local.y, false);
            }
        };
        input.refreshPointer();
        return true;
    }
    const popup = input.open_volume orelse return false;
    const hit = scene.hitTest(input.server, input.cursor.x, input.cursor.y);
    if (hit == .volume_popup) {
        input.volume_buttons |= mask;
        if (code == Input.btn_left) popup.mouseButton(hit.volume_popup.sx, hit.volume_popup.sy, true);
        return true;
    }
    if (popup.pointer_down) {
        input.volume_buttons |= mask;
        return true;
    }
    if (hit == .taskbar and (code == Input.btn_left or code == Input.btn_middle)) {
        const target = hit.taskbar;
        const item = target.bar.hitTest(target.sx, target.sy);
        if (item == .tray and item.tray == @backingInt(Taskbar.TrayKind.volume)) return false;
    }
    if (!popup.closeDropdown()) {
        popup.close();
        if (hit == .taskbar) return false;
        input.refreshPointer();
    }
    input.volume_buttons |= mask;
    return true;
}

pub fn routeMotion(input: *Input) bool {
    const popup = input.open_volume orelse return false;
    const hit = scene.hitTest(input.server, input.cursor.x, input.cursor.y);
    const revision = ui.layout.paint_revision;
    if (!popup.pointer_down and hit != .volume_popup) {
        popup.dispatcher.pointerLeave(&popup.tree.root);
        if (revision != ui.layout.paint_revision) popup.requestPaint();
        return false;
    }
    const local = popup.projector.localPoint(popup.buffer_node, input.cursor.x, input.cursor.y);
    popup.dispatcher.pointerMotion(&popup.tree.root, popup.coordinate(local.x), popup.coordinate(local.y));
    if (revision != ui.layout.paint_revision) popup.requestPaint();
    input.hovered_resize_edges = null;
    input.clearTaskbarHover();
    input.setHover(null, null);
    input.setDefaultCursor();
    input.seat.pointerClearFocus();
    return true;
}

const MediaChoice = struct {
    token: u64,
    bytes: [512]u8 = undefined,
    len: usize = 0,
};

// Clear interaction state before replacing a widget's tagged union.
fn resetRoleInput(dispatcher: *ui.input.Dispatcher, root: *Widget, widget: *Widget) void {
    const focused = dispatcher.focused;
    dispatcher.setHovered(null);
    if (focused == widget) dispatcher.setFocused(null);
    dispatcher.reset();
    dispatcher.bindTree(root);
    if (focused != widget) dispatcher.setFocused(focused);
}

test "media role replacement discards selector focus and open state" {
    var children = [_]Widget{
        .{ .kind = .{ .select = .{
            .labels = &.{"First", "Second"},
            .selected = 0,
        } } },
        .{ .kind = .{ .select = .{
            .labels = &.{"Other"},
            .selected = 0,
        } } },
    };
    var root: Widget = .{ .kind = .container, .children = &children };
    root.linkParents();
    const selector = &children[0];
    const other = &children[1];
    var dispatcher: ui.input.Dispatcher = .{};
    dispatcher.focus(&root, selector);
    dispatcher.setHovered(selector);
    selector.kind.select.open = true;
    resetRoleInput(&dispatcher, &root, selector);
    try std.testing.expect(dispatcher.focused == null);
    try std.testing.expect(dispatcher.hovered == null);
    try std.testing.expect(!selector.kind.select.open);
    try std.testing.expect(selector.parent == &root);

    selector.kind = .container;
    dispatcher.focus(&root, other);
    resetRoleInput(&dispatcher, &root, selector);
    try std.testing.expect(dispatcher.focused == other);
    selector.kind = .{ .select = .{
        .labels = &.{"First", "Second"},
        .selected = 0,
    } };
    try std.testing.expect(!selector.kind.select.open);
    try std.testing.expect(selector.parent == &root);
    try std.testing.expect(dispatcher.focused == other);
}

test "media tree follows player count and token selection" {
    const popup = try std.testing.allocator.create(Popup);
    defer std.testing.allocator.destroy(popup);
    // Tree construction with an empty audio snapshot needs no live output.
    popup.* = .{ .output = undefined, .buffer_node = undefined, .placement = undefined };
    popup.rebuild(null);
    const tree = &popup.tree;
    const full_count = tree.parts.len;
    try std.testing.expectEqual(full_count - 1, tree.root.children.len);

    popup.media_view.player = .{ .token = 11 };
    popup.media_choice_count = 1;
    popup.media_choices[0] = .{ .token = 11 };
    popup.rebuild(null);
    try std.testing.expectEqual(full_count, tree.root.children.len);
    const selector = &tree.media_rows[1];
    try std.testing.expect(selector.kind == .text);
    try std.testing.expect(selector.parent == tree.part(.media));

    popup.media_choice_count = 2;
    popup.media_choices[1] = .{ .token = 22 };
    tree.syncMedia(popup);
    try std.testing.expect(selector.kind == .select);
    try std.testing.expectEqual(@as(?usize, 0), selector.kind.select.selected);
    // Both display labels are empty: selection must use the token.
    std.mem.swap(MediaChoice, &popup.media_choices[0], &popup.media_choices[1]);
    tree.syncMedia(popup);
    try std.testing.expectEqual(@as(?usize, 1), selector.kind.select.selected);

    popup.dispatcher.focus(&tree.root, selector);
    popup.media_choice_count = 1;
    popup.media_choices[0] = .{ .token = 11 };
    tree.syncMedia(popup);
    try std.testing.expect(selector.kind == .text);
    try std.testing.expect(popup.dispatcher.focused == null);
    try std.testing.expect(selector.parent == tree.part(.media));

    popup.media_view.player = null;
    popup.media_choice_count = 0;
    popup.rebuild(null);
    try std.testing.expectEqual(full_count - 1, tree.root.children.len);
    try std.testing.expect(popup.dispatcher.focused == null);
    try std.testing.expect(tree.footer[0].parent == tree.part(.footer_rule));
}

test "popup input accepts presented content during opening and tracks active gestures" {
    const popup = try std.testing.allocator.create(Popup);
    defer std.testing.allocator.destroy(popup);
    popup.* = .{ .output = undefined, .buffer_node = undefined, .placement = undefined };
    try std.testing.expect(!popup.inputReady());
    popup.slide.retargetTo(0, 1, anim.curveFor(.panel_slide));
    popup.content_presented = true;
    try std.testing.expect(popup.inputReady());
    try std.testing.expect(!popup.inputActive());
    popup.pointer_down = true;
    try std.testing.expect(popup.inputActive());
    popup.pointer_down = false;
    var children = [_]Widget{.{ .kind = .{ .select = .{
        .labels = &.{"First", "Second"},
        .selected = 0,
        .open = true,
    } } }};
    popup.tree.root.children = &children;
    popup.tree.root.linkParents();
    try std.testing.expect(popup.inputActive());
    children[0].kind.select.open = false;
    try std.testing.expect(!popup.inputActive());
}

const output_id = 0;
const input_id = 1;

const Part = enum {
    header,
    top_rule,
    output_label,
    output_select,
    output_level,
    input_label,
    input_select,
    input_level,
    middle_rule,
    apps_label,
    apps,
    media,
    footer_rule,
    footer,
};

const Tree = struct {
    root: Widget = .{ .kind = .container },
    parts: [@typeInfo(Part).@"enum".field_names.len]Widget = undefined,
    header: [2]Widget = undefined,
    footer: [2]Widget = undefined,
    media_rows: [7]Widget = undefined,
    media_time: [72]u8 = undefined,
    media_time_len: usize = 0,
    media_progress: f32 = 0,
    media_buttons: [3]Widget = undefined,
    media_labels: [128][]const u8 = undefined,
    level_rows: [2][3]Widget = undefined,
    options: [2][audio.device_limit][]const u8 = undefined,
    stream_rows: [audio.stream_limit]Widget = undefined,
    stream_children: [audio.stream_limit][2]Widget = undefined,
    stream_controls: [audio.stream_limit][2]Widget = undefined,
    stream_levels: [audio.stream_limit][3]Widget = undefined,
    stream_widget_ids: [audio.stream_limit][2][32]u8 = undefined,
    stream_icons: [audio.stream_limit]StreamIcon = undefined,
    numbers: [2 + audio.stream_limit][5]u8 = undefined,
    status: [64]u8 = undefined,
    empty: [1]Widget = undefined,

    fn part(self: *Tree, index: Part) *Widget {
        return &self.parts[@backingInt(index)];
    }

    fn rebuild(self: *Tree, popup: *Popup) void {
        const palette = ui.theme.shellPalette();
        const font = palette.font_size;
        const snapshot = &popup.snapshot;
        const offset = if (self.root.children.len != 0)
            self.part(.apps).kind.scroll_container.scroll_offset
        else
            0;
        self.header = .{
            label(i18n.tr("Volume"), font + 6, palette.window_fg, 700, .{ .flex = 1 }, 28),
            label("", font - 1, palette.window_dim, 400, .auto, 28),
        };
        self.part(.header).* = row(&self.header, 28);
        self.part(.top_rule).* = divider(palette);
        self.part(.middle_rule).* = divider(palette);
        self.part(.footer_rule).* = divider(palette);
        self.part(.output_label).* = label(i18n.tr("Output"), font, palette.window_fg, 700, .{ .percent = 1 }, 19);
        self.part(.input_label).* = label(i18n.tr("Input"), font, palette.window_fg, 700, .{ .percent = 1 }, 19);
        self.part(.apps_label).* = label(i18n.tr("Applications"), font, palette.window_fg, 700, .{ .percent = 1 }, 22);
        self.buildDevice(popup, .output_select, .output_level, output_id, snapshot.outputs(), palette);
        self.buildDevice(popup, .input_select, .input_level, input_id, snapshot.inputs(), palette);
        const streams = snapshot.applications();
        for (streams, 0..) |*stream, index| self.buildStream(popup, stream, index, palette);
        self.empty[0] = label(if (snapshot.connected) i18n.tr("No active playback streams") else i18n.tr("Audio server unavailable"), font, palette.window_dim, 400, .{ .percent = 1 }, 40);
        self.part(.apps).* = .{
            .kind = .{ .scroll_container = .{ .scroll_offset = offset } },
            .direction = .column,
            .width = .{ .percent = 1 },
            .height = .{ .flex = 1 },
            .gap = stream_gap,
            .children = if (streams.len == 0) &self.empty else self.stream_rows[0..streams.len],
        };
        self.footer = .{
            button(popup, "audio_settings", i18n.tr("Audio Settings"), .settings, .{ .flex = 1 }, 0, openSettings),
            button(popup, "master_mute", "", null, .{ .flex = 1 }, output_id, muteDevice),
        };
        self.part(.footer).* = row(&self.footer, 34);
        const has_media = popup.media_view.player != null;
        if (has_media) self.buildMedia(popup, palette) else {
            // Compact the optional slot out of the contiguous root children.
            self.part(.media).* = self.part(.footer_rule).*;
            self.part(.footer_rule).* = self.part(.footer).*;
        }
        self.root = .{
            .kind = .container,
            .direction = .column,
            .gap = 5,
            .padding = ui.layout.Edges.xy(16, 12),
            .width = .{ .percent = 1 },
            .height = .{ .percent = 1 },
            .children = if (has_media) self.parts[0..] else self.parts[0 .. self.parts.len - 1],
        };
        self.root.linkParents();
    }

    fn buildMedia(self: *Tree, popup: *Popup, palette: Theme) void {
        const font = palette.font_size;
        self.media_buttons = .{
            button(popup, "media_previous", i18n.tr("Previous"), .skip_previous, .{ .flex = 1 }, 0, mediaPrevious),
            button(popup, "media_play_pause", i18n.tr("Play"), .play, .{ .flex = 1 }, 0, mediaPlayPause),
            button(popup, "media_next", i18n.tr("Next"), .skip_next, .{ .flex = 1 }, 0, mediaNext),
        };
        for (&self.media_buttons) |*control| control.kind.button.disabled_foreground = palette.window_dim;
        self.media_rows = .{
            divider(palette),
            .{
                .name = "media_player",
                .kind = .{ .select = .{
                    .owner = popup,
                    .id = 0,
                    .labels = self.media_labels[0..0],
                    .selected = null,
                    .placeholder = i18n.tr("Now Playing"),
                    .on_change = mediaPlayerChanged,
                } },
                .width = .{ .percent = 1 },
                .height = .{ .fixed = 34 },
            },
            .{ .kind = .container, .width = .{ .percent = 1 }, .height = .{ .fixed = 48 }, .underlay = .{ .owner = popup, .paint = paintMediaTitle } },
            label("", font - 1, palette.window_fg, 400, .{ .percent = 1 }, 20),
            row(&self.media_buttons, 34),
            slider(popup, "media_seek", 0, mediaSeekChanged),
            label("", font - 1, palette.window_dim, 400, .{ .percent = 1 }, 20),
        };
        self.media_rows[6].kind = .container;
        self.media_rows[6].underlay = .{ .owner = popup, .paint = paintMediaTime };
        self.media_rows[5].width = .{ .percent = 1 };
        self.part(.media).* = .{
            .kind = .container,
            .direction = .column,
            .gap = 5,
            .width = .{ .percent = 1 },
            .height = .{ .fixed = media_extra_height - 5 },
            .children = &self.media_rows,
        };
        self.syncMedia(popup);
    }

    fn syncMedia(self: *Tree, popup: *Popup) void {
        const player = if (popup.media_view.player) |*value| value else return;
        const player_row = &self.media_rows[1];
        const palette = ui.theme.shellPalette();
        if (popup.media_choice_count < 2) {
            if (player_row.kind != .text) {
                self.resetWidgetInput(popup, player_row);
                player_row.* = label("", palette.font_size, palette.window_fg, 600, .{ .percent = 1 }, 34);
                player_row.name = "media_player";
                player_row.parent = self.part(.media);
            }
            player_row.kind.text.content = if (player.identity.len != 0) player.identity.slice() else player.bus_name.slice();
        } else {
            if (player_row.kind != .select) {
                self.resetWidgetInput(popup, player_row);
                player_row.* = .{
                    .name = "media_player",
                    .kind = .{ .select = .{
                        .owner = popup,
                        .id = 0,
                        .labels = self.media_labels[0..0],
                        .selected = null,
                        .placeholder = i18n.tr("Now Playing"),
                        .on_change = mediaPlayerChanged,
                    } },
                    .width = .{ .percent = 1 },
                    .height = .{ .fixed = 34 },
                    .parent = self.part(.media),
                };
            }
            const picker = &player_row.kind.select;
            picker.selected = null;
            for (popup.media_choices[0..popup.media_choice_count], 0..) |*choice, index| {
                self.media_labels[index] = choice.bytes[0..choice.len];
                if (choice.token == player.token) picker.selected = index;
            }
            picker.labels = self.media_labels[0..popup.media_choice_count];
            picker.disabled = false;
        }
        self.media_rows[3].kind.text.content = if (player.artist.len != 0)
            player.artist.slice()
        else
            player.album.slice();
        self.media_buttons[0].kind.button.state = if (player.eligible(.previous)) .idle else .disabled;
        const action: @import("media").Action = if (player.playback == .playing) .pause else .play;
        self.media_buttons[1].kind.button.label = if (player.playback == .playing) i18n.tr("Pause") else i18n.tr("Play");
        self.media_buttons[1].kind.button.leading_icon = if (player.playback == .playing) .pause else .play;
        self.media_buttons[1].kind.button.state = if (player.eligible(action)) .idle else .disabled;
        self.media_buttons[2].kind.button.state = if (player.eligible(.next)) .idle else .disabled;
        const seek = &self.media_rows[5];
        if (popup.seek_target == null) {
            const enabled = media_presentation.SeekTarget.capture(player) != null;
            if (enabled and seek.kind != .slider) {
                // A widget changes role in place, but cached dispatcher state
                // may still treat it as noninteractive. Drop that state first.
                self.resetWidgetInput(popup, seek);
                seek.* = slider(popup, "media_seek", 0, mediaSeekChanged);
                seek.width = .{ .percent = 1 };
                seek.parent = self.part(.media);
            } else if (!enabled and seek.kind == .slider) {
                // Never keep keyboard focus or hover/drag state on a widget
                // that is about to become read-only.
                self.resetWidgetInput(popup, seek);
                seek.* = .{
                    .name = "media_progress",
                    .kind = .container,
                    .width = .{ .percent = 1 },
                    .height = .{ .fixed = 24 },
                    .underlay = .{ .owner = popup, .paint = paintMediaProgress },
                };
                seek.parent = self.part(.media);
            }
            _ = popup.updateMediaProgress();
        }
        popup.layout_dirty = true;
    }

    fn resetWidgetInput(self: *Tree, popup: *Popup, widget: *Widget) void {
        resetRoleInput(&popup.dispatcher, &self.root, widget);
    }

    fn buildDevice(self: *Tree, popup: *Popup, select_part: Part, level_part: Part, id: usize, devices: []const audio.Device, palette: Theme) void {
        for (devices, 0..) |*device, index| self.options[id][index] = device.label();
        const input = id == input_id;
        self.part(select_part).* = .{
            .name = if (input) "input_device" else "output_device",
            .kind = .{ .select = .{
                .owner = popup,
                .id = id,
                .labels = self.options[id][0..devices.len],
                .selected = audio.defaultDevice(devices),
                .placeholder = if (devices.len != 0) i18n.tr("Select a device") else if (input) i18n.tr("No input device") else i18n.tr("No output device"),
                .disabled = devices.len == 0,
                .on_change = deviceChanged,
            } },
            .width = .{ .percent = 1 },
            .height = .{ .fixed = 34 },
        };
        const control = &self.level_rows[id];
        control.* = .{
            button(popup, if (input) "input_mute" else "output_mute", "", null, .{ .fixed = 34 }, id, muteDevice),
            if (audio.defaultDevice(devices) != null)
                slider(popup, if (input) "input_volume" else "output_volume", id, volumeChanged)
            else
                .{ .kind = .container, .width = .{ .flex = 1 } },
            widgets.slider.valuePill("", palette.font_size - 1, palette.window_dim),
        };
        self.part(level_part).* = row(control, 32);
    }

    fn buildStream(self: *Tree, popup: *Popup, stream: *const audio.Stream, index: usize, palette: Theme) void {
        const font = palette.font_size;
        self.stream_icons[index] = .{ .output = popup.output, .app_id = stream.appId() };
        self.stream_levels[index] = .{
            button(popup, "stream_mute", "", null, .{ .fixed = 34 }, stream.index, muteStream),
            slider(popup, "stream_volume", stream.index, streamVolumeChanged),
            widgets.slider.valuePill("", font - 1, palette.window_dim),
        };
        // Pulse stream indexes identify live playback instances, not
        // positions in the list. Keep the hit-test names for input diagnostics.
        self.stream_levels[index][0].automation_id = std.fmt.bufPrint(&self.stream_widget_ids[index][0], "stream_mute_{d}", .{stream.index}) catch unreachable;
        self.stream_levels[index][1].automation_id = std.fmt.bufPrint(&self.stream_widget_ids[index][1], "stream_volume_{d}", .{stream.index}) catch unreachable;
        self.stream_controls[index] = .{
            label(if (stream.label().len != 0) stream.label() else i18n.tr("Playback stream"), font, palette.window_fg, 600, .{ .percent = 1 }, 20),
            row(&self.stream_levels[index], 28),
        };
        self.stream_children[index] = .{
            .{
                .kind = .container,
                .width = .{ .fixed = 24 },
                .height = .{ .fixed = 24 },
                .underlay = .{ .owner = &self.stream_icons[index], .paint = paintStreamIcon },
            },
            .{
                .kind = .container,
                .direction = .column,
                .width = .{ .flex = 1 },
                .height = .{ .fixed = 48 },
                .children = &self.stream_controls[index],
            },
        };
        self.stream_rows[index] = row(&self.stream_children[index], stream_row_height);
    }

    fn sync(self: *Tree, popup: *Popup) void {
        const snapshot = &popup.snapshot;
        self.header[1].kind.text.content = if (snapshot.connected)
            i18n.fmt(&self.status, i18n.tr("{count} playing"), .{ .count = snapshot.stream_count }) catch ""
        else
            i18n.tr("Audio unavailable");
        self.syncDevice(popup, output_id, snapshot.outputs());
        self.syncDevice(popup, input_id, snapshot.inputs());
        for (snapshot.applications(), 0..) |stream, index| {
            const controls = &self.stream_levels[index];
            controls[0].kind.button.icon = ui.layout.volumeIcon(stream.volume, stream.muted);
            controls[0].kind.button.selected = stream.muted;
            if (popup.dispatcher.slider_drag != &controls[1]) controls[1].kind.slider.value = clampLevel(stream.volume);
            self.updatePercent(controls, index + 2);
        }
        // A changing stream count can change the intrinsic width of the status.
        popup.layout_dirty = true;
    }

    fn syncDevice(self: *Tree, popup: *Popup, id: usize, devices: []const audio.Device) void {
        const selected = audio.defaultDevice(devices);
        const control = &self.level_rows[id];
        const mute = &control[0].kind.button;
        const active = selected != null;
        const muted = if (selected) |index| devices[index].muted else false;
        if (active and mute.state == .disabled) mute.state = .idle;
        if (!active) mute.state = .disabled;
        mute.selected = muted;
        mute.icon = if (id == input_id)
            (if (muted) .mic_muted else .mic)
        else
            ui.layout.volumeIcon(if (selected) |index| devices[index].volume else 0, muted);
        if (selected) |index| {
            if (popup.dispatcher.slider_drag != &control[1]) control[1].kind.slider.value = clampLevel(devices[index].volume);
            self.updatePercent(control, id);
        } else control[2].kind.text.content = "—";
        if (id == output_id) {
            const footer = &self.footer[1].kind.button;
            footer.label = if (muted) i18n.tr("Unmute output") else i18n.tr("Mute output");
            if (active and footer.state == .disabled) footer.state = .idle;
            if (!active) footer.state = .disabled;
        }
    }

    fn updatePercent(self: *Tree, controls: *[3]Widget, index: usize) void {
        const percent: u8 = @intFromFloat(@round(controls[1].kind.slider.value * 100));
        controls[2].kind.text.content = std.fmt.bufPrint(&self.numbers[index], "{d}%", .{percent}) catch unreachable;
    }
};

const StreamIcon = struct { output: *Output, app_id: []const u8 };

fn paintStreamIcon(owner: ?*anyopaque, widget: *const Widget, renderer: *ui.paint.Renderer) void {
    const icon: *const StreamIcon = @ptrCast(@alignCast(owner.?));
    const size: i32 = @max(1, @as(i32, @intFromFloat(@ceil(widget.computed_width * renderer.scale))));
    if (icon.app_id.len != 0) switch (icon.output.server.iconLookup(icon.app_id, size)) {
        .ready => |entry| {
            // No other requests can evict the entry during this synchronous paint.
            var image = widget.*;
            image.underlay = null;
            image.kind = .{ .image = .{ .pixels = entry.pixels, .width = entry.size, .height = entry.size } };
            ui.paint.paintTree(&image, renderer);
            return;
        },
        else => {},
    };
    renderer.drawIcon(widget.computed_x, widget.computed_y, widget.computed_width, widget.computed_height, .{
        .id = .music,
        .color = renderer.palette.?.window_dim,
    });
}

fn label(content: []const u8, size: f32, color: [4]f32, weight: u32, constraint: ui.layout.SizeConstraint, line_height: f32) Widget {
    return .{
        .kind = .{ .text = .{ .content = content, .font_size = size, .color = color, .weight = weight } },
        .width = constraint,
        .height = .{ .fixed = line_height },
    };
}

fn divider(palette: Theme) Widget {
    return .{ .kind = .{ .rect = .{ .color = palette.border } }, .width = .{ .percent = 1 }, .height = .{ .fixed = 1 } };
}

fn row(children: []Widget, row_height: f32) Widget {
    return .{
        .kind = .container,
        .direction = .row,
        .@"align" = .center,
        .gap = 8,
        .width = .{ .percent = 1 },
        .height = .{ .fixed = row_height },
        .children = children,
    };
}

fn button(popup: *Popup, name: []const u8, text: []const u8, icon: ?ui.layout.IconId, constraint: ui.layout.SizeConstraint, id: usize, on_click: *const fn (?*anyopaque, usize) void) Widget {
    return .{
        .name = name,
        .kind = .{ .button = .{ .label = text, .leading_icon = icon, .owner = popup, .id = id, .on_click = on_click } },
        .width = constraint,
        .height = .{ .percent = 1 },
    };
}

fn slider(popup: *Popup, name: []const u8, id: usize, on_change: *const fn (?*anyopaque, usize, f32) void) Widget {
    return .{
        .name = name,
        .kind = .{ .slider = .{ .owner = popup, .id = id, .min = 0, .max = 1, .step = 0.01, .value = 0, .style = .settings, .on_change = on_change } },
        .width = .{ .flex = 1 },
        .height = .{ .fixed = 24 },
        .underlay = .{ .owner = popup, .paint = paintSliderFocus },
    };
}

// Align the time fields to opposite edges. Each numeric field uses
// the widest digit advance, with a shared font-metric baseline.
// Return a UTF-8 boundary at or before the requested byte offset.
fn titleBoundary(title: []const u8, offset: usize) usize {
    var end = @min(offset, title.len);
    while (end > 0 and end < title.len and title[end] & 0xc0 == 0x80) end -= 1;
    return end;
}

test "media title split preserves UTF-8 boundaries" {
    try std.testing.expectEqual(@as(usize, 1), titleBoundary("aé中", 2));
    try std.testing.expectEqual(@as(usize, 3), titleBoundary("aé中", 5));
    try std.testing.expectEqual(@as(usize, 6), titleBoundary("aé中", 6));
}

fn paintMediaTitle(owner: ?*anyopaque, widget: *const Widget, renderer: *ui.paint.Renderer) void {
    const popup = fromOwner(owner);
    const player = if (popup.media_view.player) |*value| value else return;
    const title = if (player.title.len != 0) player.title.slice() else if (player.identity.len != 0) player.identity.slice() else player.bus_name.slice();
    const palette = renderer.palette.?;
    var style: ui.layout.TextStyle = .{ .content = title, .font_size = palette.font_size + 1, .color = palette.window_fg, .weight = 600 };
    const line_height = widget.computed_height / 2;
    if (renderer.textWidth(style) <= widget.computed_width) {
        renderer.drawText(widget.computed_x, widget.computed_y, widget.computed_width, line_height, style);
        return;
    }
    // Binary search the bounded metadata buffer, measuring shaped prefixes.
    var low: usize = 0;
    var high: usize = title.len;
    while (low < high) {
        const mid = low + (high - low + 1) / 2;
        style.content = title[0..titleBoundary(title, mid)];
        if (renderer.textWidth(style) <= widget.computed_width) low = mid else high = mid - 1;
    }
    var split = titleBoundary(title, low);
    if (split == 0) {
        style.content = title;
        renderer.drawText(widget.computed_x, widget.computed_y, widget.computed_width, line_height, style);
        return;
    }
    if (std.mem.lastIndexOfScalar(u8, title[0..split], ' ')) |space| {
        if (space > split / 2) split = space;
    }
    style.content = title[0..split];
    renderer.drawText(widget.computed_x, widget.computed_y, widget.computed_width, line_height, style);
    style.content = std.mem.trimStart(u8, title[split..], " ");
    renderer.drawText(widget.computed_x, widget.computed_y + line_height, widget.computed_width, line_height, style);
}

fn paintMediaTime(owner: ?*anyopaque, widget: *const Widget, renderer: *ui.paint.Renderer) void {
    const popup = fromOwner(owner);
    const display = popup.tree.media_time[0..popup.tree.media_time_len];
    const split = std.mem.indexOf(u8, display, " / ") orelse return;
    const palette = renderer.palette.?;
    var style: ui.layout.TextStyle = .{ .content = "", .font_size = palette.font_size, .color = palette.window_fg, .weight = 400 };
    var digit_width: f32 = 0;
    for ("0123456789", 0..) |_, index| {
        style.content = "0123456789"[index..][0..1];
        digit_width = @max(digit_width, renderer.textWidth(style));
    }
    style.content = ":";
    const colon_width = renderer.textWidth(style);
    const left = display[0..split];
    const right = display[split + 3 ..];
    const start = widget.computed_x;
    const edge = start + widget.computed_width;
    if (std.mem.eql(u8, left, "—")) {
        style.content = left;
        renderer.drawText(start, widget.computed_y, renderer.textWidth(style) + 2, widget.computed_height, style);
    } else {
        paintTimeDigits(renderer, widget, style, left, start, digit_width, colon_width);
    }
    if (right.len > 0 and right[0] >= '0' and right[0] <= '9') {
        var right_width: f32 = 0;
        for (right) |ch| right_width += if (ch == ':') colon_width else digit_width;
        paintTimeDigits(renderer, widget, style, right, edge - right_width, digit_width, colon_width);
    } else {
        style.content = right;
        const text_width = @min(widget.computed_width / 2, renderer.textWidth(style) + 2);
        renderer.drawText(edge - text_width, widget.computed_y, text_width, widget.computed_height, style);
    }
}

fn paintTimeDigits(renderer: *ui.paint.Renderer, widget: *const Widget, base: ui.layout.TextStyle, digits: []const u8, start: f32, digit_width: f32, colon_width: f32) void {
    var x = start;
    var style = base;
    for (digits, 0..) |ch, index| {
        style.content = digits[index..][0..1];
        const cell = if (ch == ':') colon_width else digit_width;
        const inset = @max(0, (cell - renderer.textWidth(style)) / 2);
        renderer.drawText(x + inset, widget.computed_y, cell - inset + 2, widget.computed_height, style);
        x += cell;
    }
}

fn paintMediaProgress(owner: ?*anyopaque, widget: *const Widget, renderer: *ui.paint.Renderer) void {
    const popup = fromOwner(owner);
    const player = if (popup.media_view.player) |*value| value else return;
    if (player.duration_us == null or player.duration_us.? <= 0 or player.position_us == null) return;
    const palette = renderer.palette.?;
    const h: f32 = 4;
    const y = widget.computed_y + (widget.computed_height - h) / 2;
    renderer.fillRect(widget.computed_x, y, widget.computed_width, h, .{ .color = palette.slider_track, .radius = 2 });
    const filled = widget.computed_width * popup.tree.media_progress;
    if (filled > 0) renderer.fillRect(widget.computed_x, y, filled, h, .{ .color = palette.accent, .radius = 2 });
}

fn paintSliderFocus(owner: ?*anyopaque, widget: *const Widget, renderer: *ui.paint.Renderer) void {
    const popup = fromOwner(owner);
    if (popup.dispatcher.focused != widget) return;
    const palette = renderer.palette.?;
    var clear = palette.accent;
    clear[3] = 0;
    renderer.fillRect(widget.computed_x - 3, widget.computed_y, widget.computed_width + 6, widget.computed_height, .{
        .color = clear,
        .radius = palette.radius,
        .border_width = 1,
        .border_color = palette.accent,
    });
}

fn fromOwner(owner: ?*anyopaque) *Popup {
    return @ptrCast(@alignCast(owner.?));
}

fn clampLevel(value: f32) f32 {
    return std.math.clamp(value, 0, 1);
}

fn setLevel(target: *Widget, value: f32) void {
    const control = &target.kind.slider;
    const level = clampLevel(@round(value * 100) * 0.01);
    if (level == control.value) {
        if (control.on_change != volumeChanged or control.id != output_id or level == 0) return;
        if (!fromOwner(control.owner).tree.level_rows[output_id][0].kind.button.selected) return;
    }
    control.value = level;
    control.on_change(control.owner, control.id, level);
}

fn volumeChanged(owner: ?*anyopaque, id: usize, value: f32) void {
    const popup = fromOwner(owner);
    popup.tree.updatePercent(&popup.tree.level_rows[id], id);
    if (id == output_id) {
        const mute_button = &popup.tree.level_rows[id][0].kind.button;
        mute_button.icon = ui.layout.volumeIcon(value, mute_button.selected);
    }
    const manager = popup.output.server.audio orelse return;
    if (id == output_id) {
        manager.setMasterVolumeFromSlider(value);
        @import("audio/sounds.zig").emit(popup.output.server, "audio-volume-change");
    } else manager.setInputVolume(value);
}

fn muteDevice(owner: ?*anyopaque, id: usize) void {
    const popup = fromOwner(owner);
    const manager = popup.output.server.audio orelse return;
    manager.hardwareAction(if (id == output_id) .volume_mute else .mic_mute);
}

fn deviceChanged(owner: ?*anyopaque, id: usize, choice: usize) void {
    const popup = fromOwner(owner);
    const manager = popup.output.server.audio orelse return;
    const devices = if (id == output_id) popup.snapshot.outputs() else popup.snapshot.inputs();
    if (choice >= devices.len) return;
    // The highlight follows the published default, including a rejected request.
    popup.tree.part(if (id == output_id) .output_select else .input_select).kind.select.selected = audio.defaultDevice(devices);
    if (id == output_id) manager.setDefaultSink(devices[choice].name()) else manager.setDefaultSource(devices[choice].name());
}

fn streamVolumeChanged(owner: ?*anyopaque, id: usize, value: f32) void {
    const popup = fromOwner(owner);
    const manager = popup.output.server.audio orelse return;
    for (popup.snapshot.applications(), 0..) |stream, index| {
        if (stream.index != id) continue;
        popup.tree.updatePercent(&popup.tree.stream_levels[index], index + 2);
        popup.tree.stream_levels[index][0].kind.button.icon = ui.layout.volumeIcon(value, stream.muted);
        manager.setSinkInputVolume(stream.index, value);
        return;
    }
}

fn muteStream(owner: ?*anyopaque, id: usize) void {
    const popup = fromOwner(owner);
    const manager = popup.output.server.audio orelse return;
    for (popup.snapshot.applications()) |stream| {
        if (stream.index != id) continue;
        manager.setSinkInputMute(stream.index, !stream.muted);
        return;
    }
}

fn mediaPlayerChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    const popup = fromOwner(owner);
    if (index >= popup.media_choice_count) return;
    const lifecycle = popup.output.server.media_lifecycle orelse return;
    const client = lifecycle.active() orelse return;
    client.selectPlayer(popup.media_choices[index].token) catch |err| {
        std.log.scoped(.volume_popup).debug("media selection rejected: {}", .{err});
    };
    popup.media_revision = null;
    popup.requestPaint();
}

fn submitSeek(popup: *Popup, target: *const media_presentation.SeekTarget, fraction: f32) void {
    // A gesture changes the widget locally, not the authoritative position.
    // Reconcile even when submission fails or the backend revision is unchanged.
    popup.media_progress_refresh = true;
    const player = if (popup.media_view.player) |*value| value else return;
    _ = target.position(player, fraction) orelse return;
    const lifecycle = popup.output.server.media_lifecycle orelse return;
    const client = lifecycle.active() orelse return;
    const live = client.playerRegistry();
    const index = live.index(player.bus_name.slice()) orelse return;
    const current = media_presentation.Player.fromEntry(&live.entries[index]);
    const position = target.position(&current, fraction) orelse return;
    client.command(target.token, .{ .set_position = .{ .track = target.track.slice(), .position = position } }, null, mediaCompleted) catch |err| {
        std.log.scoped(.volume_popup).debug("media seek not submitted: {}", .{err});
    };
}

fn mediaSeekChanged(owner: ?*anyopaque, _: usize, fraction: f32) void {
    const popup = fromOwner(owner);
    if (popup.pointer_down) {
        if (popup.seek_target != null) popup.seek_fraction = fraction;
        return;
    }
    popup.media_progress_refresh = true;
    const player = if (popup.media_view.player) |*value| value else return;
    const target = media_presentation.SeekTarget.capture(player) orelse return;
    submitSeek(popup, &target, fraction);
    popup.tree.syncMedia(popup);
}

fn mediaTransport(owner: ?*anyopaque, action: @import("media").Action) void {
    const popup = fromOwner(owner);
    const player = if (popup.media_view.player) |*presented| presented else return;
    if (!player.eligible(action)) return;
    const lifecycle = popup.output.server.media_lifecycle orelse return;
    const client = lifecycle.active() orelse return;
    // Explicit owner token: never redirect a stale popup action to a new
    // player. Completion intentionally owns no popup pointer.
    client.command(player.token, .{ .playback = action }, null, mediaCompleted) catch |err| {
        std.log.scoped(.volume_popup).debug("media command not submitted: {}", .{err});
    };
}

fn mediaCompleted(_: ?*anyopaque, result: @import("media").Client.CommandResult) void {
    // A successful D-Bus reply is not playback state; await registry changes.
    if (result != .accepted) std.log.scoped(.volume_popup).debug("media command completion: {}", .{result});
}

fn mediaPrevious(owner: ?*anyopaque, _: usize) void {
    mediaTransport(owner, .previous);
}

fn mediaPlayPause(owner: ?*anyopaque, _: usize) void {
    const popup = fromOwner(owner);
    const player = if (popup.media_view.player) |*presented| presented else return;
    mediaTransport(owner, if (player.playback == .playing) .pause else .play);
}

fn mediaNext(owner: ?*anyopaque, _: usize) void {
    mediaTransport(owner, .next);
}

fn openSettings(owner: ?*anyopaque, _: usize) void {
    fromOwner(owner).settings_pending = true;
}
