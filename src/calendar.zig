// Local-time calendar opened by the taskbar clock. Repaint only on interaction,
// output geometry changes, or the taskbar's existing minute tick.
const std = @import("std");
const wlr = @import("wlroots");
const sn = @import("node.zig");
const i18n = @import("i18n");
const c = @import("c");
const Output = @import("Output.zig");
const gpa = @import("main.zig").gpa;
const PanelBuffer = @import("panel_buffer.zig").PanelBuffer;
const scene = @import("scene_data.zig");
const paint = @import("ui").paint;
const theme = @import("ui").theme;
const anim = @import("ui").anim;
const interaction_surface = @import("ui").interaction_surface;
const button_widget = @import("ui").widgets.button;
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
const clock_row_height: f32 = 23;
const clock_section_height: f32 = 29;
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
        const index = std.math.clamp(self.year * 12 + self.month - 1 + delta, 12, 9999 * 12 + 11);
        self.year = @divFloor(index, 12);
        self.month = @mod(index, 12) + 1;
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
        const start: usize = @backingInt(prefs.first_day_of_week);
        const first = monthOffset(self.year, self.month, prefs);
        const days = daysInMonth(self.year, self.month);
        const rows = @max(5, @divTrunc(first + days + 6, 7));
        const month_height: f32 = @floatFromInt(204 + rows * 38);
        const side = self.output.server.config.compositor.taskbar_position.vertical();
        if (side) box = self.output.taskbarPopupBounds();
        const tail: f32 = if (side) 0 else 16;
        const available_h = @max(1, box.height - (if (side) @as(i32, 0) else @import("Taskbar.zig").reservedHeight()) - 24);
        // Drop extra city rows on short outputs before shrinking the whole
        // panel, while keeping at least one city if the list isn't empty.
        const available_rows = @floor((@as(f32, @floatFromInt(available_h)) -
            month_height - tail - clock_section_height) / clock_row_height);
        const city_count = @min(self.world_clocks.len, @as(usize, @intFromFloat(@max(1, available_rows))));
        const body_height = month_height + if (city_count == 0) @as(f32, 0) else clock_section_height + @as(f32, @floatFromInt(city_count)) * clock_row_height;
        const full_height = body_height + tail;
        self.factor = @min(1, @min(@as(f32, @floatFromInt(@max(1, box.width - 24))) / 368, @as(f32, @floatFromInt(available_h)) / full_height));
        const width: i32 = @intFromFloat(@round(368 * self.factor));
        const height: i32 = @intFromFloat(@round(full_height * self.factor));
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
        var renderer: paint.Renderer = .{ .pixels = buf.pixels, .width = buf.width, .height = buf.height, .scale = scale * self.factor };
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
        // The return-to-today header lights before its labels are drawn.
        const today_entry = &self.glow[2];
        today_entry.rect = .{ .x = 8, .y = 8, .w = 352, .h = 84 };
        today_entry.radius = 8;
        today_entry.enabled = true;
        const today_sample = interaction_surface.glowEntrySample(today_entry, self.pointer);
        button_widget.paintProximityGlowAt(&renderer, today_entry.rect, today_entry.radius, today_sample.distance, today_sample.x, today_sample.y);
        const timestamp = c.time(null);
        const local = localAt(timestamp);
        var time: [64]u8 = undefined;
        var date: [192]u8 = undefined;
        label(&renderer, glyphs, 24, 17, 320, 44, std.mem.trimStart(u8, formatDate(&time, prefs.timeFormat(), &local, locale), " "), 36, tokens.window_fg, true);
        label(&renderer, glyphs, 24, 65, 320, 25, formatDate(&date, i18n.trc("date", "%A, %B %-d, %Y"), &local, locale), 16, tokens.window_dim, false);
        renderer.fillRect(20, 102, 328, 1, .{ .color = tokens.app_divider });
        var title: [128]u8 = undefined;
        var viewed = local;
        viewed.tm_year = self.year - 1900;
        viewed.tm_mon = self.month - 1;
        label(&renderer, glyphs, 24, 116, 238, 32, formatDate(&title, i18n.trc("date", "%B %Y"), &viewed, locale), 16, tokens.text_secondary, true);
        for ([_]calendar_controls.Control{ .previous_month, .next_month }, 0..) |control, index| {
            const entry = &self.glow[index];
            const rect = control.rect();
            entry.rect = .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h };
            entry.radius = 6;
            entry.enabled = true;
            const sample = interaction_surface.glowEntrySample(entry, self.pointer);
            button_widget.paintProximityGlowAt(&renderer, entry.rect, entry.radius, sample.distance, sample.x, sample.y);
        }
        label(&renderer, glyphs, 282, 116, 24, 32, "‹", 26, tokens.text_secondary, false);
        label(&renderer, glyphs, 324, 116, 24, 32, "›", 26, tokens.text_secondary, false);
        for (0..7) |i| centered(&renderer, glyphs, @floatFromInt(i), 158, weekdayHeading(locale, (i + start) % 7), 10, tokens.window_dim);
        const previous = daysInMonth(if (self.month == 1) self.year - 1 else self.year, if (self.month == 1) 12 else self.month - 1);
        for (0..@intCast(rows * 7)) |i| {
            const day_of_month = @as(i32, @intCast(i)) - first + 1;
            const current = day_of_month >= 1 and day_of_month <= days;
            const day = if (day_of_month < 1) previous + day_of_month else if (day_of_month > days) day_of_month - days else day_of_month;
            const x: f32 = @floatFromInt(i % 7);
            const y: f32 = 188 + @as(f32, @floatFromInt(i / 7)) * 38;
            const today = current and self.year == local.tm_year + 1900 and self.month == local.tm_mon + 1 and day == local.tm_mday;
            if (today) renderer.fillRect(20 + x * 47 + 5, y, 37, 37, .{ .color = tokens.accent, .radius = 6 });
            var number: [4]u8 = undefined;
            var tone = if (today) tokens.on_accent else if (current) tokens.text_secondary else tokens.faint;
            if (!today and !current and glyphs != null) tone[3] *= 0.65;
            centered(&renderer, if (today) null else glyphs, x, y, std.fmt.bufPrint(&number, "{d}", .{day}) catch "", 14, tone);
        }
        if (city_count != 0) {
            renderer.fillRect(20, month_height, 328, 1, .{ .color = tokens.app_divider });
            label(&renderer, glyphs, 24, month_height + 5, 320, 20, i18n.tr("World Clock"), 12, tokens.window_dim, true);
            for (self.world_clocks.entries[0..city_count], 0..) |*entry, i| {
                const y = month_height + 25 + @as(f32, @floatFromInt(i)) * clock_row_height;
                var utc: c.struct_tm = undefined;
                const shifted: c.time_t = @intCast(@as(i64, timestamp) + entry.zone.offset(timestamp));
                if (c.gmtime_r(&shifted, &utc) == null) continue;
                var digits: [64]u8 = undefined;
                const value = std.mem.trimStart(u8, formatDate(&digits, prefs.timeFormat(), &utc, locale), " ");
                label(&renderer, glyphs, 24, y, 210, clock_row_height, entry.name[0..entry.name_len], 14, tokens.text_secondary, false);
                // The contrast atlas clips to the ink's width from the left
                // edge, so position the whole label instead of aligning inside it.
                const style: @import("ui").layout.TextStyle = .{
                    .content = value,
                    .font_size = 14,
                    .color = tokens.window_fg,
                    .weight = 700,
                };
                const time_width = @min(104, renderer.textWidth(style) + 2);
                drawLabel(&renderer, glyphs, 344 - time_width, y, time_width, clock_row_height, style);
            }
        }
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

fn label(renderer: *paint.Renderer, frame: ?*popup_foreground.Frame, x: f32, y: f32, w: f32, h: f32, value: []const u8, size: f32, color: [4]f32, bold: bool) void {
    const style: @import("ui").layout.TextStyle = .{ .content = value, .font_size = size, .color = color, .weight = if (bold) 700 else 400 };
    drawLabel(renderer, frame, x, y, w, h, style);
}
fn drawLabel(renderer: *paint.Renderer, frame: ?*popup_foreground.Frame, x: f32, y: f32, w: f32, h: f32, style: @import("ui").layout.TextStyle) void {
    if (frame) |split| split.draw(renderer, .{ .x = x, .y = y, .w = w, .h = h }, style) else renderer.drawText(x, y, w, h, style);
}
fn centered(renderer: *paint.Renderer, frame: ?*popup_foreground.Frame, column: f32, y: f32, value: []const u8, size: f32, color: [4]f32) void {
    const width = @import("ui").text.measureWidthF(value, .manrope, size, renderer.scale) catch 0;
    label(renderer, frame, 20 + column * 47 + (47 - width) / 2, y, width + 1, 37, value, size, color, false);
}
fn localNow() c.struct_tm {
    return localAt(c.time(null));
}
fn localAt(timestamp: c.time_t) c.struct_tm {
    var raw = timestamp;
    var local: c.struct_tm = std.mem.zeroes(c.struct_tm);
    _ = c.localtime_r(&raw, &local);
    return local;
}
fn timeLocale(allocator: std.mem.Allocator, name: []const u8) c.locale_t {
    const terminated = allocator.dupeSentinel(u8, name, 0) catch return null;
    defer allocator.free(terminated);
    // Locale objects are private to this paint. Reloading formats updates an
    // already-open calendar without changing libc's process-wide locale.
    return c.newlocale(c.LC_TIME_MASK, terminated, null) orelse c.newlocale(c.LC_TIME_MASK, "C", null);
}

const short_weekdays = [_]i18n.Message{ i18n.msg("Sun"), i18n.msg("Mon"), i18n.msg("Tue"), i18n.msg("Wed"), i18n.msg("Thu"), i18n.msg("Fri"), i18n.msg("Sat") };

/// In the interface language, like the date above it. An English interface
/// shows the names of the regional format.
fn weekdayHeading(locale: c.locale_t, day: usize) []const u8 {
    return if (std.mem.eql(u8, i18n.language(), "en")) weekdayName(locale, day) else short_weekdays[day].get();
}

fn weekdayName(locale: c.locale_t, day: usize) []const u8 {
    return std.mem.span(c.nl_langinfo_l(@as(c.nl_item, c.ABDAY_1) + @as(c.nl_item, @intCast(day)), locale));
}

fn formatDate(destination: []u8, pattern: []const u8, local: *const c.struct_tm, locale: c.locale_t) []const u8 {
    var terminated: [256]u8 = undefined;
    if (std.mem.indexOfScalar(u8, pattern, 0) != null) return "";
    const named = @import("date_names.zig").datePattern(&terminated, pattern, @intCast(local.tm_wday), @intCast(local.tm_mon)) catch return "";
    const length = c.strftime_l(destination.ptr, destination.len, named, local, locale);
    return destination[0..length];
}
pub fn daysInMonth(year: i32, month: i32) i32 {
    return switch (month) {
        2 => if (@mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0)) 29 else 28,
        4, 6, 9, 11 => 30,
        else => 31,
    };
}
fn monthOffset(year: i32, month: i32, prefs: @import("config").loader.RegionConfig) i32 {
    return @mod(firstWeekday(year, month) - @as(i32, @backingInt(prefs.first_day_of_week)), 7);
}
pub fn firstWeekday(year: i32, month: i32) i32 {
    const offsets = [_]i32{ 0, 3, 2, 5, 0, 3, 5, 1, 4, 6, 2, 4 };
    const y = year - @as(i32, if (month < 3) 1 else 0);
    return @mod(y + @divFloor(y, 4) - @divFloor(y, 100) + @divFloor(y, 400) + offsets[@intCast(month - 1)] + 1, 7);
}

test "calendar leap centuries and month alignment" {
    try std.testing.expectEqual(@as(i32, 29), daysInMonth(2000, 2));
    try std.testing.expectEqual(@as(i32, 28), daysInMonth(1900, 2));
    try std.testing.expectEqual(@as(i32, 29), daysInMonth(2024, 2));
    try std.testing.expectEqual(@as(i32, 4), firstWeekday(2025, 5));
    try std.testing.expectEqual(@as(i32, 0), firstWeekday(2026, 2));
    try std.testing.expectEqual(@as(i32, 6), firstWeekday(2026, 8));
    // February 2026 starts Sunday: Monday-first wraps into the last column.
    try std.testing.expectEqual(@as(i32, 6), monthOffset(2026, 2, .{ .first_day_of_week = .monday }));
    try std.testing.expectEqual(@as(i32, 0), monthOffset(2026, 8, .{ .first_day_of_week = .saturday }));
    // May 2026 needs six rows for Sunday-first, only five for Monday-first.
    for (0..7) |start| {
        const offset = monthOffset(2026, 5, .{ .first_day_of_week = @fromBackingInt(@intCast(start)) });
        try std.testing.expectEqual(@mod(@as(i32, 5) - @as(i32, @intCast(start)), 7), offset);
    }
}

test "calendar dates use a private regional locale and bounded translated patterns" {
    const locale = timeLocale(std.testing.allocator, "C") orelse return error.LocaleUnavailable;
    defer c.freelocale(locale);
    const tm = std.mem.zeroInit(c.struct_tm, .{ .tm_year = 126, .tm_mon = 9, .tm_mday = 20, .tm_wday = 2 });
    var buffer: [192]u8 = undefined;
    try std.testing.expectEqualStrings("Tuesday, October 20, 2026", formatDate(&buffer, "%A, %B %-d, %Y", &tm, locale));
    try std.testing.expectEqualStrings("20 de October de 2026", formatDate(&buffer, "%-d de %B de %Y", &tm, locale));
    try std.testing.expectEqualStrings("October 2026", formatDate(&buffer, "%B %Y", &tm, locale));
    try std.testing.expectEqualStrings("Sun", weekdayName(locale, 0));
    try std.testing.expectEqualStrings("Sat", weekdayName(locale, 6));
    try std.testing.expectEqualStrings("", formatDate(buffer[0..2], "%B", &tm, locale));
    try std.testing.expectEqualStrings("", formatDate(&buffer, "bad\x00format", &tm, locale));
    const fallback = timeLocale(std.testing.allocator, "rediwm_nonexistent_locale") orelse return error.LocaleUnavailable;
    defer c.freelocale(fallback);
    try std.testing.expectEqualStrings("October 2026", formatDate(&buffer, "%B %Y", &tm, fallback));
}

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
