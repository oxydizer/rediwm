//! Battery details from the taskbar snapshot; no hardware reads or timers here.
const i18n = @import("i18n");
const std = @import("std");
const popup_style = @import("popup_style.zig");
const glass = @import("glass.zig");
const popup_foreground = @import("popup_foreground.zig");
const wlr = @import("wlroots");
const sn = @import("node.zig");
const Output = @import("Output.zig");
const gpa = @import("main.zig").gpa;
const scene = @import("scene_data.zig");
const PanelBuffer = @import("panel_buffer.zig").PanelBuffer;
const paint = @import("ui").paint;
const theme = @import("ui").theme;
const checkbox = @import("ui").widgets.checkbox;
const interaction_surface = @import("ui").interaction_surface;
const button_widget = @import("ui").widgets.button;
const Profile = @import("power_profiles.zig").Profile;
const anim = @import("ui").anim;
const panel_present = @import("panel_present.zig");
const Anim = anim.Anim;
const laser_scene = @import("effects/laser_scene.zig");
const material_scene = @import("effects/material_scene.zig");
const slide_distance: f32 = 20;

pub const ProfileRect = struct { x: f32, y: f32, w: f32, h: f32 };

pub fn profileRect(index: usize) ProfileRect {
    return .{ .x = 20, .y = 366 + @as(f32, @floatFromInt(index)) * 32, .w = 328, .h = 32 };
}

pub const Popup = struct {
    output: *Output,
    buffer_node: *sn.Buffer,
    node_data: scene.SceneData = undefined,
    glass_effect: ?*glass.Effect = null,
    foreground: popup_foreground.Surface = .{},
    factor: f32 = 1,
    slide: Anim = .{},
    panel_box: wlr.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    focused: ?usize = null,
    projector: laser_scene.Projector = .{},
    /// The background material behind the controls (`effects/popup_material.zig`).
    material: material_scene.Material = .{},
    settings_button: @import("ui").layout.Widget = .{ .kind = .container },
    /// Pointer position in logical popup coordinates; null once the pointer
    /// has left. Drives the shared proximity glow.
    pointer: ?[2]f32 = null,
    hover_paint: popup_style.HoverPaint = .{},
    /// Glow state for the three profile rows and the settings button,
    /// re-derived at each paint against current geometry.
    glow: [4]interaction_surface.GlowEntry = @splat(.{}),

    pub fn create(output: *Output) !*Popup {
        const self = try gpa.create(Popup);
        errdefer gpa.destroy(self);
        const node = try output.server.overlay_tree.createSceneBuffer(null);
        self.* = .{ .output = output, .buffer_node = node };
        self.node_data = .{ .role = .{ .battery_popup = self } };
        self.slide.retargetTo(anim.nowMs(), 1, anim.curveFor(.panel_slide));
        scene.SceneData.attach(&self.node_data, &node.node);
        node.setFilterMode(.bilinear);
        if (trigger(output)) |trigger_box| _ = self.projector.begin(output, .popup, trigger_box, anim.nowMs());
        self.refresh();
        return self;
    }

    fn trigger(output: *Output) ?wlr.Box {
        const bar = output.taskbar orelse return null;
        return laser_scene.trayTrigger(bar.itemBox(.battery) orelse return null, @import("Taskbar.zig").trayHit());
    }

    pub fn tick(self: *Popup, now_ms: i64) bool {
        if (self.hover_paint.pending or self.foreground.active != popup_foreground.Surface.wanted(self.output.server)) self.refresh();
        _ = self.slide.sampleChanged(now_ms, anim.quantum_alpha);
        popup_style.configureGlass(&self.glass_effect, self.output.server.glass_engine, self.buffer_node, self.factor, popup_style.surfaceFor(self.output.server, self.projector.on()));
        // The trigger can move after opening (taskbar relayout): the beam follows.
        if (trigger(self.output)) |trigger_box| self.projector.retrigger(trigger_box);
        const moving = self.place(now_ms);
        return moving;
    }

    fn place(self: *Popup, now_ms: i64) bool {
        const moving = self.placeBuffer(now_ms);
        popup_style.syncMaterial(&self.material, self.output, self.buffer_node, self.panel_box, &self.projector);
        self.foreground.place(self.output.server, self.buffer_node, self.projector.reveal, self.glass_effect);
        return moving;
    }

    fn placeBuffer(self: *Popup, now_ms: i64) bool {
        if (self.projector.on()) return self.projector.present(self.buffer_node, self.panel_box, now_ms);
        panel_present.applyTaskbarSlide(self.buffer_node, self.panel_box, self.slide.value(now_ms), slide_distance, self.output.server.config.compositor.taskbar_position);
        return !self.slide.settled(now_ms);
    }

    pub fn destroy(self: *Popup) void {
        if (self.output.server.input.open_battery == self) self.output.server.input.open_battery = null;
        self.foreground.retire(self.buffer_node, self.projector.on());
        if (!self.projector.retire(self.buffer_node, self.glass_effect, &self.material, anim.nowMs())) {
            self.projector.release();
            self.material.release();
            self.buffer_node.node.destroy();
        }
        gpa.destroy(self);
    }

    pub fn press(self: *Popup, sx: f64, sy: f64) void {
        const x = sx / self.factor;
        const y = sy / self.factor;
        if (@import("ui").input.hitTest(&self.settings_button, @floatCast(x), @floatCast(y)) != null) {
            self.openSettings();
            return;
        }
        for (0..std.meta.tags(Profile).len) |index| {
            const row = profileRect(index);
            if (x < row.x or x >= row.x + row.w or y < row.y or y >= row.y + row.h) continue;
            self.focused = index;
            self.activate();
            self.refresh();
            return;
        }
    }

    pub fn pointerMotion(self: *Popup, sx: f64, sy: f64) void {
        self.pointer = .{ @floatCast(sx / self.factor), @floatCast(sy / self.factor) };
        if (self.glowMoved()) self.hover_paint.request(self.output);
    }

    pub fn pointerLeave(self: *Popup) void {
        self.pointer = null;
        if (self.glowMoved()) self.hover_paint.request(self.output);
    }

    fn glowMoved(self: *Popup) bool {
        return interaction_surface.resampleGlow(&self.glow, self.pointer);
    }

    pub fn navigate(self: *Popup, backward: bool) void {
        self.focused = if (self.focused) |focused| (focused + (if (backward) @as(usize, 3) else 1)) % 4 else if (backward) 3 else 0;
        self.refresh();
    }

    pub fn activate(self: *Popup) void {
        const index = self.focused orelse return;
        if (index == 3) return self.openSettings();
        if (self.output.server.power_profiles) |manager| manager.select(@fromBackingInt(@intCast(index)));
    }

    fn openSettings(self: *Popup) void {
        const output = self.output;
        const cc = output.server.input.open_control_center orelse (@import("control_center/ControlCenter.zig").create(output.server, output.wlr_output) catch return);
        cc.selectPage(.power);
        output.server.world.focus(cc.toplevel);
        output.closeBattery();
    }

    pub fn refresh(self: *Popup) void {
        self.hover_paint.pending = false;
        const bar = self.output.taskbar orelse return;
        const anchor = bar.itemBox(.battery) orelse return;
        var box: wlr.Box = undefined;
        self.output.server.output_layout.getBox(self.output.wlr_output, &box);
        const side = bar.position.vertical();
        if (side) box = self.output.taskbarPopupBounds();
        const available_h = @max(1, box.height - (if (side) @as(i32, 0) else @import("Taskbar.zig").reservedHeight()) - 24);
        self.factor = @min(1, @min(@as(f32, @floatFromInt(@max(1, box.width - 24))) / 368, @as(f32, @floatFromInt(available_h)) / 536));
        const width: i32 = @max(1, @as(i32, @intFromFloat(@round(368 * self.factor))));
        const height: i32 = @max(1, @as(i32, @intFromFloat(@round(536 * self.factor))));
        const left = std.math.clamp(anchor.x + @divTrunc(anchor.width, 2) - @divTrunc(width, 2), box.x + 12, @max(box.x + 12, box.x + box.width - width - 12));
        const tip = std.math.clamp(@as(f32, @floatFromInt(anchor.x + @divTrunc(anchor.width, 2) - left)) / self.factor, 24, 344);
        const scale = self.output.wlr_output.scale;
        const buf = PanelBuffer.create(width, height, scale) catch return;
        defer buf.base.drop();
        var renderer: paint.Renderer = .{ .pixels = buf.pixels, .width = buf.width, .height = buf.height, .scale = scale * self.factor };
        var cutouts: @import("ui").paint.ProjectionCutouts = .{};
        if (self.projector.on()) renderer.projection_cutouts = &cutouts;
        const palette = theme.shellPalette();
        renderer.palette = palette;
        const surface = popup_style.surfaceFor(self.output.server, self.projector.on());
        popup_style.background(&renderer, buf, 368, 536, if (side) 0 else 16, tip, self.output.server.config.compositor.taskbar_position == .top, surface);
        const adaptive = popup_foreground.Surface.wanted(self.output.server);
        var frame: ?popup_foreground.Frame = if (adaptive)
            popup_foreground.Frame.init(width, height, scale, self.factor) catch null
        else
            null;
        defer if (frame) |*ink| ink.atlas.base.drop();
        if (frame) |*ink| ink.bind(&renderer);
        const card_t = popup_style.cardPalette(palette);
        const state = bar.battery_state;
        var pct: [16]u8 = undefined;
        const percent = if (state.percent) |percent_value| std.fmt.bufPrint(&pct, "{d}%", .{percent_value}) catch "" else "—";
        label(&renderer, 24, 16, 100, 38, percent, 27, palette.window_fg, true);
        var estimate_buf: [192]u8 = undefined;
        const estimate = state.estimate(&estimate_buf);
        label(&renderer, 125, if (estimate != null) 14 else 18, 220, if (estimate != null) 24 else 36, state.status(), 16, palette.window_dim, false);
        if (estimate) |value| label(&renderer, 125, 38, 220, 20, value, 12, palette.window_dim, false);
        renderer.fillRect(20, 66, 328, 1, .{ .color = palette.border });
        ring(&renderer, state.percent orelse 0);
        centered(&renderer, 136, 52, percent, 36, palette.window_fg, true);
        centered(&renderer, 190, 28, state.status(), 14, palette.window_dim, false);
        var health: [16]u8 = undefined;
        var capacity: [24]u8 = undefined;
        var cycles: [16]u8 = undefined;
        const values = [_][]const u8{
            if (state.health) |h| std.fmt.bufPrint(&health, "{d}%", .{h}) catch "" else i18n.tr("Unavailable"),
            if (state.full_wh) |full_wh| std.fmt.bufPrint(&capacity, "{d:.1} Wh", .{full_wh}) catch "" else i18n.tr("Unavailable"),
            if (state.cycles) |cycles_value| std.fmt.bufPrint(&cycles, "{d}", .{cycles_value}) catch "" else i18n.tr("Unavailable"),
        };
        for ([_][]const u8{ i18n.tr("Health"), i18n.tr("Full capacity"), i18n.tr("Cycles") }, values, 0..) |name, value, i| {
            const x: f32 = 20 + @as(f32, @floatFromInt(i)) * 112;
            if (palette.popup_card_bg != null) popup_style.card(&renderer, x, 274, 104, 70) else renderer.fillRect(x, 274, 104, 70, .{ .color = palette.surface_hover, .radius = 9 });
            label(&renderer, x + 10, 284, 90, 22, name, 12, card_t.window_dim, false);
            label(&renderer, x + 10, 307, 90, 28, value, if (std.mem.eql(u8, value, i18n.tr("Unavailable"))) 11 else 19, card_t.window_fg, true);
        }
        renderer.fillRect(20, 356, 328, 1, .{ .color = palette.border });
        if (palette.popup_card_bg != null) popup_style.card(&renderer, 20, 366, 328, 96);
        renderer.palette = card_t;
        const manager = self.output.server.power_profiles;
        const service_up = if (manager) |service| service.isAvailable() else false;
        if (!service_up) {
            label(&renderer, 28, 378, 310, 28, i18n.tr("Power profiles unavailable"), palette.font_size, card_t.fg, true);
            label(&renderer, 28, 408, 310, 40, i18n.tr("No power profile service is running."), palette.font_size - 1, card_t.faint, false);
        }
        for (0..if (service_up) 3 else 0) |i| {
            const profile: Profile = @fromBackingInt(@intCast(i));
            const enabled = if (manager) |service| service.supports(profile) else false;
            const selected = if (manager) |service| service.active == profile else false;
            const row = profileRect(i);
            const y = row.y;
            const inset: f32 = if (palette.popup_card_bg != null) 4 else 0;
            if (self.focused == i) {
                renderer.fillRect(row.x + inset, y + inset, row.w - 2 * inset, row.h - 2 * inset, .{ .color = card_t.surface_hover, .radius = if (palette.popup_card_bg != null) palette.popup_card_radius else 5 });
            }
            const entry = &self.glow[i];
            entry.rect = .{ .x = row.x + inset, .y = y + inset, .w = row.w - 2 * inset, .h = row.h - 2 * inset };
            entry.radius = if (palette.popup_card_bg != null) palette.popup_card_radius else 5;
            entry.enabled = enabled;
            const sample = interaction_surface.glowEntrySample(entry, self.pointer);
            button_widget.paintProximityGlowAt(&renderer, entry.rect, entry.radius, sample.distance, sample.x, sample.y);
            if (selected) {
                checkbox.paint(&renderer, .{ .x = 28, .y = y, .w = 310, .h = 32 }, profile.label(), .{ .checked = true, .disabled = !enabled });
            } else {
                label(&renderer, 28 + checkbox.box_size + checkbox.gap, y, 282, 32, profile.label(), palette.font_size, if (enabled) card_t.fg else card_t.faint, false);
            }
        }
        // Rows without the profile service stay dark: no glow for controls
        // the popup is not painting.
        if (!service_up) {
            for (self.glow[0..3]) |*entry| entry.enabled = false;
        }
        const settings_entry = &self.glow[3];
        settings_entry.rect = .{ .x = 20, .y = 474, .w = 328, .h = 36 };
        settings_entry.enabled = true;
        const settings_sample = interaction_surface.glowEntrySample(settings_entry, self.pointer);
        self.settings_button = .{ .name = "power_settings", .kind = .{ .button = .{
            .label = i18n.tr("Power & Battery settings"),
            .state = if (self.focused == 3) .hover else .idle,
            .proximity_distance = settings_sample.distance,
            .proximity_x = settings_sample.x,
            .proximity_y = settings_sample.y,
        } }, .computed_x = 20, .computed_y = 474, .computed_width = 328, .computed_height = 36 };
        paint.paint(&self.settings_button, &renderer);
        self.foreground.publish(self.buffer_node, buf, if (frame) |*ink| ink else null, scale, adaptive);
        self.projector.cutouts = cutouts;
        self.buffer_node.setBuffer(&buf.base);
        self.buffer_node.setDestSize(width, height);
        self.panel_box = self.output.sideTaskbarPopup(anchor.y + @divTrunc(anchor.height, 2), width, height, 12) orelse
            .{ .x = left, .y = self.output.taskbarPopupY(height, 12), .width = width, .height = height };
        if (trigger(self.output)) |trigger_box| self.projector.retrigger(trigger_box);
        popup_style.configureGlass(&self.glass_effect, self.output.server.glass_engine, self.buffer_node, self.factor, surface);
        _ = self.place(anim.nowMs());
        self.output.wlr_output.scheduleFrame();
    }
};

fn label(renderer: *paint.Renderer, x: f32, y: f32, w: f32, h: f32, value: []const u8, size: f32, color: [4]f32, bold: bool) void {
    renderer.drawText(x, y, w, h, .{ .content = value, .font_size = size, .color = color, .weight = if (bold) 700 else 400 });
}

fn centered(renderer: *paint.Renderer, y: f32, h: f32, value: []const u8, size: f32, color: [4]f32, bold: bool) void {
    const width = @import("ui").text.measureWidthF(value, if (bold) .manrope_bold else .manrope, size, renderer.scale) catch 0;
    label(renderer, (368 - width) / 2, y, width + 1, h, value, size, color, bold);
}

fn ring(renderer: *paint.Renderer, percent: u8) void {
    const color = if (percent <= 10) theme.global.danger else if (theme.global.popup_battery_ring) |color| color else if (percent <= 25) [4]f32{ 0.98, 0.8, 0.25, 1 } else [4]f32{ 32.0 / 255.0, 226.0 / 255.0, 157.0 / 255.0, 1 };
    for (0..@intCast(renderer.height)) |iy| {
        const y = (@as(f32, @floatFromInt(iy)) + 0.5) / renderer.scale - 168;
        if (@abs(y) > 96) continue;
        for (0..@intCast(renderer.width)) |ix| {
            const x = (@as(f32, @floatFromInt(ix)) + 0.5) / renderer.scale - 184;
            const distance = @abs(@sqrt(x * x + y * y) - 82) - 5;
            if (distance > 9) continue;
            const pixel = &renderer.pixels[iy * @as(usize, @intCast(renderer.width)) + ix];
            const coverage = std.math.clamp(0.5 - distance * renderer.scale, 0, 1);
            paint.blendPixel(pixel, .{ .r = 1, .g = 1, .b = 1, .a = 0.08 }, coverage);
            const angle = @mod(std.math.atan2(y, x) + std.math.pi / 2.0, 2 * std.math.pi);
            if (percent == 0 or angle > @as(f32, @floatFromInt(percent)) / 100 * (2 * std.math.pi)) continue;
            paint.blendPixel(pixel, .{ .r = color[0], .g = color[1], .b = color[2], .a = 0.12 }, std.math.clamp(1 - @max(0, distance) / 9, 0, 1));
            paint.blendPixel(pixel, .{ .r = color[0], .g = color[1], .b = color[2], .a = 1 }, coverage);
        }
    }
}

test "battery glow follows the settings button and clears on leave" {
    var popup: Popup = .{ .output = undefined, .buffer_node = undefined };
    // Geometry as the paint derives it: the settings button only.
    popup.glow[3].rect = .{ .x = 20, .y = 474, .w = 328, .h = 36 };
    popup.glow[3].enabled = true;

    // Keyboard focus never touches the pointer: nothing lights.
    try std.testing.expect(!popup.glowMoved());

    popup.pointer = .{ 184, 492 };
    try std.testing.expect(popup.glowMoved());
    try std.testing.expectEqual(@as(f32, 0), popup.glow[3].sample.distance);
    try std.testing.expect(!popup.glowMoved());

    // Movement inside the same control still repaints.
    popup.pointer = .{ 40, 492 };
    try std.testing.expect(popup.glowMoved());

    // Beyond reach is one inactive sample: no repaint from further motion.
    popup.pointer = .{ 184, 600 };
    try std.testing.expect(popup.glowMoved());
    try std.testing.expect(std.math.isInf(popup.glow[3].sample.distance));
    try std.testing.expect(!popup.glowMoved());
    popup.pointer = .{ 300, 620 };
    try std.testing.expect(!popup.glowMoved());

    // Leave clears nothing that is already dark.
    popup.pointer = null;
    try std.testing.expect(!popup.glowMoved());
}

test "battery glow skips disabled profile rows" {
    var popup: Popup = .{ .output = undefined, .buffer_node = undefined };
    popup.glow[0].rect = .{ .x = 24, .y = 370, .w = 320, .h = 24 };
    popup.glow[0].enabled = false;
    popup.pointer = .{ 184, 382 };
    try std.testing.expect(!popup.glowMoved());
    try std.testing.expect(std.math.isInf(popup.glow[0].sample.distance));
}
