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
const surface_geometry = @import("shell_surface_geometry.zig");
const popup_style = @import("popup_style.zig");
const audio = @import("volume_snapshot.zig");
const media_presentation = @import("media").presentation;
const laser_scene = @import("effects/laser_scene.zig");
const material_scene = @import("effects/material_scene.zig");
const Widget = ui.layout.Widget;
const Theme = ui.theme.Theme;
const widgets = ui.widgets;
const anim = ui.anim;

const width = view.width;
const logicalHeight = view.logicalHeight;
test "popup height includes fixed rows, padding and bounded application viewport" {
    const expectEqual = std.testing.expectEqual;
    try expectEqual(@as(f32, 381), logicalHeight(0, false, false));
    try expectEqual(@as(f32, 393), logicalHeight(1, false, false));
    try expectEqual(@as(f32, 503), logicalHeight(3, false, false));
    try expectEqual(@as(f32, 503), logicalHeight(4, false, false));
    try expectEqual(@as(f32, 617), logicalHeight(1, true, false));
    try expectEqual(@as(f32, 629), logicalHeight(1, true, true));
}

const caret_height = view.caret_height;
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

    fn frame(self: Placement, buffer_width: i32, buffer_height: i32) ?surface_geometry.SurfaceFrame {
        const raster = surface_geometry.Raster.atDensity(buffer_width, buffer_height, self.scale) orelse return null;
        return surface_geometry.SurfaceFrame.init(raster, self.factor);
    }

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

test "classic volume frame keeps the existing pooled allocation and logical fit" {
    const t = std.testing;
    const geometry = @import("geometry.zig");
    var placement: Placement = .{
        .box = .{ .x = -33, .y = 14, .width = 289, .height = 277 },
        .tip = 100,
        .factor = 0.75,
        .scale = 1,
        .top = false,
        .logical_height = 381,
    };
    for ([_]f32{ 1, 1.25, 1.5, 2 }) |density| {
        placement.scale = density;
        const w = geometry.devicePixels(placement.box.width, density);
        const h = geometry.devicePixels(placement.box.height, density);
        const surface = placement.frame(w, h).?;
        try t.expectEqual(density * placement.factor, surface.paintScale());
        try t.expectEqual(w, surface.raster.width);
        try t.expectEqual(h, surface.raster.height);
        try t.expectEqual(@as(usize, @intCast(w * h)), surface.pixelCount().?);
        try t.expectEqual(@as(f32, 100), surface_geometry.SurfaceFrame.widgetCoordinate(75, placement.factor));
    }
}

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
        const media_focus = Media.transportFocus(self);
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
        Media.restoreTransportFocus(self, media_focus);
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

    fn syncMedia(self: *Popup) void {
        const client = MediaHooks.client(self);
        const registry = if (client) |active| active.playerRegistry() else null;
        Media.syncRegistry(self, self.output.server.media_change_serial, registry);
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
        return Media.updateMediaProgress(self);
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
        const frame_geometry = placement.frame(buffer.width, buffer.height) orelse return;
        var renderer: ui.paint.Renderer = .{
            .pixels = buffer.pixels,
            .width = frame_geometry.raster.width,
            .height = frame_geometry.raster.height,
            .scale = frame_geometry.paintScale(),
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
        return surface_geometry.SurfaceFrame.widgetCoordinate(@floatCast(position), self.placement.factor);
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
        output.openSettings(.{ .page = .audio });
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
                if (self.seek_fraction) |fraction| Media.submitSeek(self, &target, fraction);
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

const MediaChoice = volume_media.MediaChoice;
const resetRoleInput = volume_media.resetRoleInput;

test "media role replacement discards selector focus and open state" {
    var children = [_]Widget{
        .{ .kind = .{ .select = .{
            .labels = &.{ "First", "Second" },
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
        .labels = &.{ "First", "Second" },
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
        .labels = &.{ "First", "Second" },
        .selected = 0,
        .open = true,
    } } }};
    popup.tree.root.children = &children;
    popup.tree.root.linkParents();
    try std.testing.expect(popup.inputActive());
    children[0].kind.select.open = false;
    try std.testing.expect(!popup.inputActive());
}

const view = @import("volume_view.zig");
const Self = @This();
const volume_media = @import("volume_media.zig");
const Media = volume_media.For(Popup, MediaHooks);
const MediaHooks = struct {
    pub fn tree(popup: *Popup) *Tree {
        return &popup.tree;
    }
    pub fn client(popup: *Popup) ?*@import("media").Client {
        const lifecycle = popup.output.server.media_lifecycle orelse return null;
        return lifecycle.active();
    }
    pub fn rebuild(popup: *Popup) void {
        popup.rebuild(null);
    }
    pub fn dirty(popup: *Popup) void {
        popup.dirty = true;
    }
    pub fn requestPaint(popup: *Popup) void {
        popup.requestPaint();
    }
};
const Tree = view.Tree(Popup, struct {
    pub const media = true;
    pub const settings = true;
    pub const MediaAction = @import("media").Action;
    pub const MediaPresentation = Self.media_presentation;
    pub const muteDevice = Self.muteDevice;
    pub const deviceChanged = Self.deviceChanged;
    pub const volumeChanged = Self.volumeChanged;
    pub const muteStream = Self.muteStream;
    pub const streamVolumeChanged = Self.streamVolumeChanged;
    pub const mediaPrevious = Media.mediaPrevious;
    pub const mediaPlayPause = Media.mediaPlayPause;
    pub const mediaNext = Media.mediaNext;
    pub const mediaPlayerChanged = Media.mediaPlayerChanged;
    pub const paintMediaTitle = Media.paintMediaTitle;
    pub const mediaSeekChanged = Media.mediaSeekChanged;
    pub const paintMediaTime = Media.paintMediaTime;
    pub const paintMediaProgress = Media.paintMediaProgress;
    pub const resetRoleInput = Self.resetRoleInput;
    pub const updateMediaProgress = Self.Popup.updateMediaProgress;
    pub const openSettings = Self.openSettings;
    pub const paintStreamIcon = Self.paintStreamIcon;
});
const output_id = view.output_id;
const input_id = view.input_id;

fn paintStreamIcon(popup: *Popup, app_id: []const u8, widget: *const Widget, renderer: *ui.paint.Renderer) void {
    const size: i32 = @max(1, @as(i32, @intFromFloat(@ceil(widget.computed_width * renderer.scale))));
    if (app_id.len != 0) switch (popup.output.server.iconLookup(app_id, size)) {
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
    if (id == output_id) manager.setMasterVolumeFromSlider(value) else manager.setInputVolume(value);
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

fn openSettings(owner: ?*anyopaque, _: usize) void {
    fromOwner(owner).settings_pending = true;
}
