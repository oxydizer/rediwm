//! Clock content is Cairo artwork. Controls and their hit targets live in the
//! shared widget tree. Both use the boxes from layout.zig.
const std = @import("std");
const ui = @import("ui");
const c = @import("c_gfx");
const cairo = ui.cairo;
const theme = ui.theme;
const clock = @import("platform").clock;
const i18n = @import("i18n");
const tr = i18n.tr;
const app = @import("app.zig");
const App = app.App;
const controls = @import("controls.zig");
const box = controls.box;
const Rect = cairo.Rect;
const dialog = @import("dialog.zig");
const watch = @import("stopwatch.zig");

const Align = enum { left, center, right };
pub fn label(cr: *c.cairo_t, text: []const u8, area: Rect, size: f32, bold: bool, alignment: Align) void {
    ink(cr, text, area, size, bold, alignment, theme.global.window_fg);
}
fn ink(cr: *c.cairo_t, text: []const u8, area: Rect, size: f32, bold: bool, alignment: Align, color: [4]f32) void {
    if (text.len == 0 or !cairo.clipTouches(cr, area)) return;
    const space = if (alignment == .left) 0 else @max(0, area.w - cairo.measureText(cr, text, size, bold));
    const offset = switch (alignment) {
        .left => 0,
        .center => space / 2,
        .right => space,
    };
    const metrics = cairo.fontMetrics(cr, size);
    const baseline = area.y + area.h / 2 + (metrics.ascent - metrics.descent) / 2;
    cairo.setSource(cr, color);
    cairo.drawEllipsis(cr, text, area.x + offset, baseline, area.w, size, bold);
}

fn pill(cr: *c.cairo_t, area: Rect) void {
    var accent = theme.shellPalette().accent;
    accent[3] *= 0.33;
    cairo.setSource(cr, accent);
    cairo.roundedPath(cr, area.x, area.y, area.w, area.h, area.h / 2);
    c.cairo_fill(cr);
}

fn card(cr: *c.cairo_t, area: Rect, highlight: bool) void {
    const palette = theme.global;
    cairo.setSource(cr, palette.app_item);
    cairo.roundedPath(cr, area.x + 0.5, area.y + 0.5, area.w - 1, area.h - 1, 14);
    c.cairo_fill_preserve(cr);
    cairo.setSource(cr, if (highlight) theme.shellPalette().accent else palette.app_item_border);
    c.cairo_set_line_width(cr, 1);
    c.cairo_stroke(cr);
}

pub fn widgets(self: *App, cr: *c.cairo_t, panel: *controls.Panel) void {
    // The stopwatch readout and countdown ring do not share a layer with
    // controls. Their ticks can skip the full-window widget raster.
    for (panel.root.children) |*widget| {
        if (cairo.clipTouches(cr, controls.rect(widget))) break;
    } else return;
    var layer = cairo.Layer.begin(cr, controls.rect(&panel.root)) orelse return;
    defer layer.finish();
    ui.input.active_dispatcher = &panel.dispatcher;
    defer ui.input.active_dispatcher = null;
    if (panel == &self.panel) {
        for (app.pages, 0..) |page, index| {
            const widget = &panel.nodes[index];
            const area = controls.rect(widget);
            const x = if (self.geometry.compact) area.x + (area.w - 21) / 2 else area.x + 14;
            layer.renderer.drawIcon(x, area.y + (area.h - 21) / 2, 21, 21, .{ .id = page.icon, .color = theme.global.sidebarForeground() });
        }
    }
    ui.paint.paint(&panel.root, &layer.renderer);
}

fn ringing(self: *App, page: usize) bool {
    const state = &self.client.state;
    if (page == @backingInt(app.Page.timer)) return state.timer.mode == .done;
    if (page == @backingInt(app.Page.alarms)) {
        for (state.alarms[0..state.count]) |alarm| if (alarm.ringing) return true;
    }
    return false;
}

fn sidebar(self: *App, cr: *c.cairo_t) void {
    const width = self.geometry.sidebar;
    const height: f32 = @floatFromInt(self.h);
    if (!cairo.clipTouches(cr, box(0, 0, width, height))) return;
    cairo.setSource(cr, theme.global.app_sidebar);
    c.cairo_rectangle(cr, 0, 0, width, height);
    c.cairo_fill(cr);
    cairo.setSource(cr, theme.global.app_item_border);
    c.cairo_rectangle(cr, width - 1, 0, 1, height);
    c.cairo_fill(cr);
    for (app.pages, 0..) |page, index| {
        const widget = &self.panel.nodes[index];
        const area = controls.rect(widget);
        if (widget.kind.row.selected) cairo.drawSidebarSelected(cr, area) else if (widget.kind.row.state != .idle or self.panel.dispatcher.focused == widget) cairo.drawSidebarHover(cr, area, 1);
        if (!self.geometry.compact) ink(cr, page.label.get(), box(area.x + 48, area.y, area.w - 58, area.h), cairo.textSize() * 1.07, widget.kind.row.selected, .left, theme.global.sidebarForeground());
        if (ringing(self, index)) {
            cairo.setSource(cr, theme.shellPalette().accent);
            c.cairo_arc(cr, area.x + area.w - 9, area.y + 10, 4, 0, std.math.pi * 2);
            c.cairo_fill(cr);
        }
    }
}

fn heading(self: *App, cr: *c.cairo_t) void {
    const area = self.geometry.heading;
    const explanation = @import("layout.zig").subtitle(self.page);
    label(cr, app.pages[@backingInt(self.page)].label.get(), box(area.x, area.y, area.w, 34), cairo.headingSize() * 2, true, .left);
    label(cr, explanation, box(area.x, area.y + 36, area.w, 23), cairo.textSize() * 1.07, false, .left);
    if (self.geometry.chime) |chime| label(cr, tr("Play a chime for timers and alarms"), chime, cairo.textSize(), false, .right);
}

fn city(self: *App, cr: *c.cairo_t, item: *controls.Widget, index: usize) void {
    const row = self.places.rows()[index];
    const area = controls.rect(item);
    const middle = area.y + area.h / 2;
    const dial: f32 = if (area.w >= 530) 74 else if (area.w >= 412) 54 else 0;
    const start = area.x + if (dial > 0) dial + @as(f32, 42) else @as(f32, 14);
    if (dial > 0 and row.available) ui.widgets.clock_face.paint(cr, .{ .x = area.x + 18, .y = middle - dial / 2, .w = dial, .h = dial }, .{ .hour = row.hour, .minute = row.minute });
    const end = item.children[0].computed_x - 5;
    const wide = area.w >= 530;
    const time_width: f32 = if (wide) 144 else 118;
    const time_x = end - time_width;
    const offset_width: f32 = if (wide) 86 else 0;
    const w = time_x - offset_width - start - 6;
    const detail = cairo.textSize() * 1.08;
    label(cr, row.city, box(start, middle - 26, w, 26), detail * 1.26, true, .left);
    var buf: [256]u8 = undefined;
    const name = if (!row.available) tr("Time zone unavailable") else if (row.abbreviation.len == 0) row.country else if (row.country.len == 0) row.abbreviation else std.fmt.bufPrint(&buf, "{s} ({s})", .{ row.country, row.abbreviation }) catch row.country;
    if (wide) {
        label(cr, name, box(start, middle + 2, w, 23), detail, false, .left);
        label(cr, row.offset, box(time_x - offset_width, middle - 14, offset_width, 28), detail, false, .center);
    } else {
        label(cr, name, box(start, middle, w, 20), cairo.statusSize(), false, .left);
        label(cr, row.offset, box(start, middle + 18, w, 20), cairo.statusSize(), false, .left);
    }
    const digits = if (row.available) row.time else "—";
    const size: f32 = @min(cairo.headingSize() * 2.45, if (wide) @as(f32, 30) else 24);
    fitted(cr, digits, box(time_x, middle - 34, time_width, 40), size, false);
    const date_size = detail;
    const date_width = @min(time_width, @as(f32, @floatCast(cairo.measureText(cr, row.date, date_size, false))) + 20);
    const date = box(time_x + (time_width - date_width) / 2, middle + 7, date_width, 24);
    if (row.other_day) pill(cr, date);
    label(cr, row.date, date, date_size, false, .center);
}

fn fitted(cr: *c.cairo_t, text: []const u8, area: Rect, preferred: f32, bold: bool) void {
    if (!cairo.clipTouches(cr, area)) return;
    // The digits of the app font can have different advances. Centre each
    // in a fixed cell so a changing hundredth never moves the whole readout.
    const number_end = std.mem.indexOfNone(u8, text, "0123456789:.") orelse text.len;
    const suffix = text[number_end..];
    var digit: f64 = 0;
    for ("0123456789") |*character| digit = @max(digit, cairo.measureText(cr, character[0..1], preferred, bold));
    const punctuation = cairo.measureText(cr, ":", preferred, bold);
    var width = cairo.measureText(cr, suffix, preferred, bold);
    for (text[0..number_end]) |character| width += if (std.ascii.isDigit(character)) digit else punctuation;
    const scale = @min(1, @as(f64, area.w) / @max(1, width));
    const size = preferred * scale;
    const metrics = cairo.fontMetrics(cr, size);
    const baseline = area.y + area.h / 2 + (metrics.ascent - metrics.descent) / 2;
    var x = area.x + (area.w - width * scale) / 2;
    cairo.setSource(cr, theme.global.window_fg);
    for (text[0..number_end]) |*character| {
        const advance = (if (std.ascii.isDigit(character.*)) digit else punctuation) * scale;
        const glyph = character[0..1];
        cairo.drawText(cr, glyph, x + (advance - cairo.measureText(cr, glyph, size, bold)) / 2, baseline, size, bold);
        x += advance;
    }
    if (suffix.len > 0) cairo.drawText(cr, suffix, x, baseline, size, bold);
}

fn alarmRow(self: *App, cr: *c.cairo_t, item: *controls.Widget, index: usize) void {
    const alarm = &self.client.state.alarms[index];
    const area = controls.rect(item);
    const x = area.x + 16;
    const width = item.children[0].computed_x - x - 6;
    var digits: [48]u8 = undefined;
    var next: [160]u8 = undefined;
    const time = dialog.timeLabel(&digits, alarm.hour, alarm.minute);
    const caption = if (alarm.label().len > 0) alarm.label() else tr("Alarm");
    const narrow = width < 300;
    const offset: f32 = if (narrow) 0 else 158;
    label(cr, time, box(x, area.y + if (narrow) @as(f32, 5) else 20, if (narrow) width else 152, if (narrow) 28 else 54), cairo.headingSize() * (if (narrow) @as(f32, 1.6) else 2.25), true, .left);
    const text_x = x + offset;
    const text_w = width - offset;
    const y = area.y + if (narrow) @as(f32, 32) else 12;
    label(cr, caption, box(text_x, y, text_w, 22), cairo.textSize() * 1.15, true, .left);
    var buf: [180]u8 = undefined;
    var days: []const u8 = tr("Once");
    if (alarm.days == 127) days = tr("Every day") else if (alarm.days != 0) {
        var writer = std.Io.Writer.fixed(&buf);
        for (dialog.weekdays, 0..) |day, i| {
            if (alarm.days & (@as(u8, 1) << @intCast(i)) != 0) writer.print("{s} ", .{day.get()}) catch break;
        }
        days = writer.buffered();
    }
    label(cr, days, box(text_x, y + 20, text_w, 22), cairo.textSize(), false, .left);
    const status = if (alarm.ringing) tr("Ringing") else dialog.nextLabel(&next, alarm.next_s);
    label(cr, status, box(text_x, y + 40, text_w, 22), cairo.statusSize(), false, .left);
}

fn lapRow(self: *App, cr: *c.cairo_t, area: Rect, index: usize) void {
    const lap = self.stopwatch.count - 1 - index;
    var buf: [80]u8 = undefined;
    const w = (area.w - 24) / 3;
    label(cr, i18n.fmt(&buf, tr("Lap {number}"), .{ .number = lap + 1 }) catch "", box(area.x + 12, area.y, w, area.h), cairo.textSize(), true, .left);
    label(cr, watch.formatElapsed(&buf, self.stopwatch.split(lap)), box(area.x + 12 + w, area.y, w, area.h), cairo.textSize(), false, .center);
    label(cr, watch.formatElapsed(&buf, self.stopwatch.laps[lap]), box(area.x + 12 + 2 * w, area.y, w, area.h), cairo.textSize(), true, .right);
}

fn list(self: *App, cr: *c.cairo_t) void {
    const body = self.geometry.body;
    if (!cairo.clipTouches(cr, body)) return;
    const scroll = self.panel.list orelse {
        const empty = switch (self.page) {
            .world => tr("Add a city to see its local time"),
            .alarms => tr("No alarms yet"),
            .stopwatch => tr("Press Lap to record a split"),
            .timer => return,
        };
        label(cr, empty, body, cairo.textSize() * 1.22, true, .center);
        return;
    };
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_rectangle(cr, body.x, body.y, body.w, body.h);
    c.cairo_clip(cr);
    for (scroll.children, 0..) |*item, index| {
        const area = controls.rect(item);
        if (!cairo.clipTouches(cr, area)) continue;
        card(cr, area, self.page == .alarms and self.client.state.alarms[index].ringing);
        switch (self.page) {
            .world => city(self, cr, item, index),
            .alarms => alarmRow(self, cr, item, index),
            .stopwatch => lapRow(self, cr, area, index),
            .timer => unreachable,
        }
    }
}

fn timer(self: *App, cr: *c.cairo_t) void {
    const state = self.client.state.timer;
    const area = self.geometry.display;
    var buf: [48]u8 = undefined;
    const remaining: u64 = if (state.mode == .idle) self.timerSeconds() else @intCast(@divTrunc(state.remainingMs() + 999, 1000));
    const fraction: f64 = if (state.mode == .idle or state.duration_s == 0) 1 else @as(f64, @floatFromInt(remaining)) / @as(f64, @floatFromInt(state.duration_s));
    cairo.drawProgressRing(cr, .{ .x = area.x, .y = area.y, .w = area.w, .h = area.h }, fraction, theme.shellPalette().accent);
    const digits = box(area.x + area.w * 0.1, area.y, area.w * 0.8, area.h);
    fitted(cr, watch.formatDuration(&buf, remaining), digits, cairo.headingSize() * 4, true);
    if (state.mode == .idle) {
        var index: usize = 0;
        for (self.panel.root.children) |*widget| {
            if (widget.kind != .stepper) continue;
            const titles = [_][]const u8{ tr("Hours"), tr("Minutes"), tr("Seconds") };
            label(cr, titles[index], box(widget.computed_x, self.geometry.duration_y, widget.computed_width, 20), cairo.statusSize(), false, .center);
            index += 1;
        }
    } else {
        const caption = switch (state.mode) {
            .running => tr("Remaining"),
            .done => tr("Time’s up"),
            .paused => tr("Paused"),
            .idle => unreachable,
        };
        label(cr, caption, box(area.x, area.y + area.h * 0.66, area.w, 20), cairo.textSize(), true, .center);
    }
}

fn overlays(self: *App, cr: *c.cairo_t) void {
    const tooltip = ui.widgets.tooltip;
    const palette = theme.global;
    const style = tooltip.look(palette.app_toolbar, palette.window_fg, theme.shellPalette().accent, false);
    if (self.tip) |index| {
        const name = app.pages[index].label.get();
        const width = tooltip.width(@floatCast(cairo.measureText(cr, name, cairo.textSize(), false)));
        cairo.drawTooltip(cr, box(self.geometry.sidebar + 4, self.panel.nodes[index].computed_y + 4, width, tooltip.height(1)), &.{name}, style);
    }
    if (self.preedit_len > 0) if (self.composition()) |target| {
        const text = self.preedit[0..self.preedit_len];
        const width = @min(@as(f32, @floatFromInt(self.w - 12)), tooltip.width(@floatCast(cairo.measureText(cr, text, cairo.textSize(), false))));
        cairo.drawTooltip(cr, box(@min(@as(f32, @floatFromInt(target.caret.x)), @as(f32, @floatFromInt(self.w)) - width - 6), @floatFromInt(target.caret.y + target.caret.h), width, tooltip.height(1)), &.{text}, style);
    };
    const msg = if (self.message.len > 0) self.message else if (self.client.failed and (self.page == .timer or self.page == .alarms)) tr("Alert service unavailable or changes could not be saved") else return;
    const width = @min(@as(f32, @floatFromInt(self.w - 16)), tooltip.width(@floatCast(cairo.measureText(cr, msg, cairo.textSize(), false))));
    cairo.drawTooltip(cr, box((@as(f32, @floatFromInt(self.w)) - width) / 2, @floatFromInt(self.h - 46), width, tooltip.height(1)), &.{msg}, style);
}

pub fn render(self: *App, cr: *c.cairo_t) void {
    c.cairo_set_operator(cr, c.CAIRO_OPERATOR_SOURCE);
    cairo.setSource(cr, theme.global.app_bg);
    c.cairo_paint(cr);
    c.cairo_set_operator(cr, c.CAIRO_OPERATOR_OVER);
    sidebar(self, cr);
    heading(self, cr);
    if (self.page == .timer) timer(self, cr) else {
        if (self.page == .stopwatch) {
            var buf: [48]u8 = undefined;
            fitted(cr, watch.formatElapsed(&buf, self.stopwatch.elapsed(clock.monotonicNs())), self.geometry.display, cairo.headingSize() * 5.55, true);
        }
        list(self, cr);
    }
    widgets(self, cr, &self.panel);
    @import("menus.zig").draw(self, cr);
    if (self.dialog_kind != .none) dialog.draw(self, cr);
    overlays(self, cr);
    const active = self.active();
    if (active.editing() and active.dispatcher.caret.moving(ui.anim.nowMs())) self.animating = true;
}
