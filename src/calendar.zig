// Local-time calendar opened by the taskbar clock. Repaint only on interaction,
// output geometry changes, or the taskbar's existing minute tick.
const std = @import("std");
const wlr = @import("wlroots");
const sn = @import("node.zig");
const c = @import("c");
const Output = @import("Output.zig");
const gpa = @import("main.zig").gpa;
const PanelBuffer = @import("panel_buffer.zig").PanelBuffer;
const scene = @import("scene_data.zig");
const paint = @import("ui").paint;
const theme = @import("ui").theme;
const anim = @import("ui").anim;
const interaction_surface = @import("ui").interaction_surface;
const panel_present = @import("panel_present.zig");
const Anim = anim.Anim;
const glass = @import("glass.zig");
const popup_style = @import("popup_style.zig");
const popup_foreground = @import("popup_foreground.zig");
const laser_scene = @import("effects/laser_scene.zig");
const material_scene = @import("effects/material_scene.zig");
const Taskbar = @import("Taskbar.zig");
const slide_distance: f32 = 20;
const WorldClocks = @import("calendar_world_clocks.zig");
const view = @import("calendar_view.zig");
const surface_geometry = @import("shell_surface_geometry.zig");
const localNow = view.localNow;
const timeLocale = view.timeLocale;
pub const daysInMonth = view.daysInMonth;
pub const firstWeekday = view.firstWeekday;
const calendar_controls = @import("calendar_controls.zig");

pub const Calendar = struct {
    output: *Output,
    buffer_node: *sn.Buffer,
    glass_effect: ?*glass.Effect = null,
    sample_effect: ?*glass.Effect = null,
    foreground: popup_foreground.LayerSet = .{},
    close_raster: ?*PanelBuffer = null,
    clear_air: bool = false,
    node_data: scene.SceneData = undefined,
    world_clocks: WorldClocks = .{},
    year: i32,
    month: i32,
    factor: f32 = 1,
    slide: Anim = .{},
    panel_box: wlr.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    projector: laser_scene.Projector = .{},
    /// The background material behind the controls (`effects/popup_material.zig`).
    material: material_scene.Material = .{},
    /// Pointer position in logical popup coordinates; null once the pointer
    /// has left. Drives the shared proximity glow.
    pointer: ?[2]f32 = null,
    hover_paint: popup_style.HoverPaint = .{},
    /// Glow state for the previous-month, next-month and return-to-today
    /// controls, re-derived at each paint against current geometry.
    glow: [3]interaction_surface.GlowEntry = @splat(.{}),

    pub fn create(output: *Output) !*Calendar {
        const self = try gpa.create(Calendar);
        errdefer gpa.destroy(self);
        const node = try output.server.overlay_tree.createSceneBuffer(null);
        const local = localNow();
        self.* = .{ .output = output, .buffer_node = node, .year = local.tm_year + 1900, .month = local.tm_mon + 1 };
        self.world_clocks.load(output.server.io, output.server.environ);
        self.node_data = .{ .role = .{ .calendar = self } };
        self.slide.retargetTo(anim.nowMs(), 1, anim.curveFor(.panel_slide));
        scene.SceneData.attach(&self.node_data, &node.node);
        node.setFilterMode(.bilinear);
        if (trigger(output)) |trigger_box| _ = self.projector.begin(output, .popup, trigger_box, anim.nowMs());
        self.refresh();
        return self;
    }

    /// The clock's tile, where a projected calendar comes from.
    fn trigger(output: *Output) ?wlr.Box {
        const bar = output.taskbar orelse return null;
        return laser_scene.trayTrigger(bar.itemBox(.clock) orelse return null, Taskbar.trayHit());
    }

    pub fn tick(self: *Calendar, now_ms: i64) bool {
        if (self.hover_paint.pending or self.clear_air != self.clearAir()) self.refresh();
        _ = self.slide.sampleChanged(now_ms, anim.quantum_alpha);
        popup_style.configureGlass(&self.glass_effect, self.output.server.glass_engine, self.buffer_node, self.factor, popup_style.surfaceFor(self.output.server, self.projector.on()));
        // The trigger can move after opening (taskbar relayout): the beam follows.
        if (trigger(self.output)) |trigger_box| self.projector.retrigger(trigger_box);
        const moving = self.place(now_ms);
        return moving;
    }

    fn place(self: *Calendar, now_ms: i64) bool {
        const moving = self.placeBuffer(now_ms);
        popup_style.syncMaterial(&self.material, self.output, self.buffer_node, self.panel_box, &self.projector);
        const contrast = self.contrastSerial();
        self.foreground.place(self.buffer_node, self.projector.reveal, contrast);
        return moving;
    }

    fn clearAir(self: *const Calendar) bool {
        const look = material_scene.current(self.output.server) orelse return false;
        return look.preset == .clear;
    }

    fn contrastSerial(self: *Calendar) u64 {
        // Keep visual glass where it already exists. Clear Air with no
        // visible blur still needs a sample; that effect never composites.
        if (self.foreground.count == 0 or !self.clear_air or self.glass_effect != null) {
            glass.Effect.detach(self.sample_effect);
            self.sample_effect = null;
            return if (self.clear_air) glass.Effect.serial(self.glass_effect) else 0;
        }
        if (self.sample_effect == null)
            self.sample_effect = glass.Engine.attach(self.output.server.glass_engine, self.buffer_node, &self.buffer_node.node, .contrast_sample);
        return glass.Effect.serial(self.sample_effect);
    }

    fn placeBuffer(self: *Calendar, now_ms: i64) bool {
        if (self.projector.on()) return self.projector.present(self.buffer_node, self.panel_box, now_ms);
        panel_present.applyTaskbarSlide(self.buffer_node, self.panel_box, self.slide.value(now_ms), slide_distance, self.output.server.config.compositor.taskbar_position);
        return !self.slide.settled(now_ms);
    }

    pub fn destroy(self: *Calendar) void {
        if (self.output.server.input.open_calendar == self) self.output.server.input.open_calendar = null;
        // A projected calendar runs back into the clock after it is gone.
        // Retirement keeps the ordinary raster and no live glyph leaves.
        if (self.close_raster) |raster| {
            self.buffer_node.setBuffer(&raster.base);
            raster.base.drop();
            self.close_raster = null;
        }
        self.foreground.deinit();
        glass.Effect.detach(self.sample_effect);
        self.sample_effect = null;
        if (!self.projector.retire(self.buffer_node, self.glass_effect, &self.material, anim.nowMs())) {
            self.projector.release();
            self.material.release();
            self.buffer_node.node.destroy();
        }
        self.world_clocks.deinit();
        gpa.destroy(self);
    }

    pub fn navigate(self: *Calendar, delta: i32) void {
        view.navigate(self, delta);
        self.refresh();
    }

    pub fn press(self: *Calendar, sx: f64, sy: f64) void {
        const control = calendar_controls.at(sx / self.factor, sy / self.factor) orelse return;
        switch (control) {
            .previous_month => self.navigate(-1),
            .next_month => self.navigate(1),
            .today => {
                const local = localNow();
                self.year = local.tm_year + 1900;
                self.month = local.tm_mon + 1;
                self.refresh();
            },
        }
    }

    pub fn pointerMotion(self: *Calendar, sx: f64, sy: f64) void {
        self.pointer = .{ @floatCast(sx / self.factor), @floatCast(sy / self.factor) };
        if (self.glowMoved()) self.hover_paint.request(self.output);
    }

    pub fn pointerLeave(self: *Calendar) void {
        self.pointer = null;
        if (self.glowMoved()) self.hover_paint.request(self.output);
    }

    fn glowMoved(self: *Calendar) bool {
        return interaction_surface.resampleGlow(&self.glow, self.pointer);
    }

    pub fn refresh(self: *Calendar) void {
        self.hover_paint.pending = false;
        var box: wlr.Box = undefined;
        self.output.server.output_layout.getBox(self.output.wlr_output, &box);
        const prefs = self.output.server.config.region;
        const locale = timeLocale(gpa, prefs.formats) orelse return;
        defer c.freelocale(locale);
        const side = self.output.server.config.compositor.taskbar_position.vertical();
        if (side) box = self.output.taskbarPopupBounds();
        const tail: f32 = if (side) 0 else 16;
        const available_h = @max(1, box.height - (if (side) @as(i32, 0) else @import("Taskbar.zig").reservedHeight()) - 24);
        const geometry = view.Geometry.measure(self.year, self.month, prefs, self.world_clocks.len, @floatFromInt(available_h), tail);
        const body_height = geometry.body_height;
        const full_height = body_height + tail;
        const fit = surface_geometry.LogicalFit.measure(@floatFromInt(@max(1, box.width - 24)), @floatFromInt(available_h), 368, full_height);
        self.factor = fit.factor;
        const width = fit.width;
        const height = fit.height;
        // Centered over the clock wherever the taskbar puts it, kept on the
        // output; the pointer aims at the clock. Without one (hidden clock, no
        // taskbar) it keeps to the right edge.
        const right = box.x + box.width - width - 12;
        const clock = if (self.output.taskbar) |bar| bar.itemBox(.clock) else null;
        const left = if (clock) |anchor|
            std.math.clamp(anchor.x + @divTrunc(anchor.width - width, 2), box.x + 12, @max(box.x + 12, right))
        else
            right;
        const tip: f32 = if (clock) |anchor|
            std.math.clamp(@as(f32, @floatFromInt(anchor.x + @divTrunc(anchor.width, 2) - left)) / self.factor, 24, 344)
        else
            316;
        const scale = self.output.wlr_output.scale;
        const buf = PanelBuffer.create(@max(1, width), @max(1, height), scale) catch return;
        defer buf.base.drop();
        const raster = surface_geometry.Raster.atDensity(buf.width, buf.height, scale) orelse return;
        const surface_frame = surface_geometry.SurfaceFrame.init(raster, self.factor) orelse return;
        var renderer: paint.Renderer = .{ .pixels = buf.pixels, .width = raster.width, .height = raster.height, .scale = surface_frame.paintScale() };
        var cutouts: @import("ui").paint.ProjectionCutouts = .{};
        if (self.projector.on()) renderer.projection_cutouts = &cutouts;
        var tokens = theme.shellPalette();
        const surface = popup_style.surfaceFor(self.output.server, self.projector.on());
        const clear_air = self.clearAir();
        self.clear_air = clear_air;
        var foreground: ?popup_foreground.Frame = if (clear_air and self.output.server.glass_engine != null)
            (popup_foreground.Frame.init(@max(1, width), @max(1, height), scale, self.factor) catch null)
        else
            null;
        defer if (foreground) |*frame| frame.atlas.base.drop();
        const glyphs = if (foreground) |*frame| frame else null;
        const popup_surface = clear_air or surface.projected or tokens.popup_bg != null or tokens.popup_blur;
        renderer.palette = tokens;
        if (popup_surface or side) {
            popup_style.background(&renderer, buf, 368, full_height, if (side) 0 else 16, tip, self.output.server.config.compositor.taskbar_position == .top, surface);
            tokens.text_secondary = tokens.window_fg;
            tokens.faint = tokens.window_dim;
        } else {
            const fill = [4]f32{ tokens.window_bg[0], tokens.window_bg[1], tokens.window_bg[2], tokens.calendar_opacity };
            renderer.fillRect(0, 0, 368, body_height, .{ .color = fill, .radius = tokens.calendar_radius, .border_width = 1, .border_color = tokens.calendar_border });
            // The pointer joins the bottom border and points toward the clock.
            for (0..@intCast(buf.height)) |iy| {
                const y = (@as(f32, @floatFromInt(iy)) + 0.5) / renderer.scale;
                if (y < body_height - 1) continue;
                for (0..@intCast(buf.width)) |ix| {
                    const x = (@as(f32, @floatFromInt(ix)) + 0.5) / renderer.scale;
                    const distance = (@abs(x - tip) + y - body_height - 16) / @sqrt(@as(f32, 2));
                    const coverage = std.math.clamp(0.5 - distance * renderer.scale, 0, 1);
                    if (coverage == 0) continue;
                    const inner = std.math.clamp((-distance - 1) * renderer.scale + 0.5, 0, 1);
                    const border_mix = tokens.calendar_border[3] * (1 - inner);
                    const alpha = (fill[3] + (1 - fill[3]) * border_mix) * coverage;
                    var pixel: u32 = @as(u32, @intFromFloat(@round(alpha * 255))) << 24;
                    for (0..3) |channel| {
                        const value = fill[channel] + (tokens.calendar_border[channel] - fill[channel]) * border_mix;
                        pixel |= @as(u32, @intFromFloat(@round(value * alpha * 255))) << @as(u5, @intCast(16 - channel * 8));
                    }
                    buf.pixels[iy * @as(usize, @intCast(buf.width)) + ix] = pixel;
                }
            }
            if (self.output.server.config.compositor.taskbar_position == .top) buf.flipVertical();
        }
        view.draw(self, &renderer, glyphs, prefs, locale, geometry, tokens);
        self.publishForeground(buf, glyphs, @max(1, width), @max(1, height), scale);
        self.projector.cutouts = cutouts;
        self.buffer_node.setBuffer(&buf.base);
        self.buffer_node.setDestSize(@max(1, width), @max(1, height));
        const trigger_y = if (clock) |anchor| anchor.y + @divTrunc(anchor.height, 2) else box.y + box.height;
        self.panel_box = self.output.sideTaskbarPopup(trigger_y, @max(1, width), @max(1, height), 12) orelse
            .{ .x = left, .y = self.output.taskbarPopupY(height, 12), .width = @max(1, width), .height = @max(1, height) };
        if (trigger(self.output)) |trigger_box| self.projector.retrigger(trigger_box);
        popup_style.configureGlass(&self.glass_effect, self.output.server.glass_engine, self.buffer_node, self.factor, surface);
        _ = self.place(anim.nowMs());
        self.output.wlr_output.scheduleFrame();
    }

    fn publishForeground(self: *Calendar, body: *PanelBuffer, frame: ?*const popup_foreground.Frame, width: i32, height: i32, scale: f32) void {
        if (self.close_raster) |previous| previous.base.drop();
        self.close_raster = null;
        const split = frame orelse {
            self.foreground.deinit();
            return;
        };
        const published = self.publishSplit(body, split, width, height, scale);
        if (!published) {
            self.foreground.deinit();
            split.composite(body, body);
        }
    }

    fn publishSplit(self: *Calendar, body: *PanelBuffer, frame: *const popup_foreground.Frame, width: i32, height: i32, scale: f32) bool {
        const parent = self.buffer_node.node.parent orelse return false;
        const close = if (self.projector.on()) PanelBuffer.createUnpooled(width, height, scale) catch return false else null;
        self.foreground.publish(parent, frame) catch {
            if (close) |raster| raster.base.drop();
            return false;
        };
        if (close) |raster| frame.composite(body, raster);
        self.close_raster = close;
        return true;
    }
};

test "calendar glow follows the month controls and the today header" {
    var cal: Calendar = .{ .output = undefined, .buffer_node = undefined, .year = 2026, .month = 12 };
    cal.glow[0].rect = .{ .x = 268, .y = 112, .w = 40, .h = 40 };
    cal.glow[1].rect = .{ .x = 310, .y = 112, .w = 40, .h = 40 };
    cal.glow[2].rect = .{ .x = 8, .y = 8, .w = 352, .h = 84 };

    // No pointer yet: keyboard navigation cannot light anything.
    try std.testing.expect(!cal.glowMoved());

    // Entry into the previous-month control repaints; repeating does not.
    cal.pointer = .{ 290, 132 };
    try std.testing.expect(cal.glowMoved());
    try std.testing.expectEqual(@as(f32, 0), cal.glow[0].sample.distance);
    try std.testing.expect(!cal.glowMoved());

    // Movement within the same control keeps repainting.
    cal.pointer = .{ 280, 140 };
    try std.testing.expect(cal.glowMoved());

    // The adjacent next-month control lights on its own edge.
    cal.pointer = .{ 330, 132 };
    try std.testing.expect(cal.glowMoved());
    try std.testing.expectEqual(@as(f32, 0), cal.glow[1].sample.distance);

    // The return-to-today header lights from across the popup.
    cal.pointer = .{ 184, 30 };
    try std.testing.expect(cal.glowMoved());
    try std.testing.expectEqual(@as(f32, 0), cal.glow[2].sample.distance);

    // Outside every control but within reach: distance samples, and the
    // stationary pointer between two motions inside the gap still repaints.
    cal.pointer = .{ 184, 104 };
    try std.testing.expect(cal.glowMoved());
    try std.testing.expect(cal.glow[2].sample.distance > 0);

    // Leave clears each lit sample exactly once.
    cal.pointer = null;
    try std.testing.expect(cal.glowMoved());
    try std.testing.expect(std.math.isInf(cal.glow[2].sample.distance));
    try std.testing.expect(!cal.glowMoved());
}

test {
    _ = @import("date_names.zig");
}
