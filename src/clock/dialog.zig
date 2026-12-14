//! Alarm editor and the confirmation for discarding a running stopwatch.
const std = @import("std");
const ui = @import("ui");
const c = @import("c_gfx");
const app = @import("app.zig");
const App = app.App;
const alerts = @import("alerts.zig");
const controls = @import("controls.zig");
const box = controls.box;
const footer = ui.widgets.dialog_footer;
const Footer = footer.Footer(app.Action);
const i18n = @import("i18n");
const tr = i18n.tr;

pub const weekdays = [_]i18n.Message{
    i18n.msg("Sun"), i18n.msg("Mon"), i18n.msg("Tue"), i18n.msg("Wed"),
    i18n.msg("Thu"), i18n.msg("Fri"), i18n.msg("Sat"),
};

pub fn edit(self: *App, alarm: ?alerts.Alarm) void {
    self.modal.deinit();
    self.dialog_kind = .alarm;
    const next = alerts.localTime(c.time(null) + 300);
    self.draft = alarm orelse .{ .hour = next.hour, .minute = next.minute };
    self.draft.enabled = true;
    self.draft.last_day = -1;
    self.menu.close();
    self.refresh();
    build(self);
    self.modal.focus(&self.modal.nodes[0]);
    self.invalidate();
}

pub fn cancel(self: *App) void {
    self.modal.deinit();
    self.dialog_kind = .none;
    self.preedit_len = 0;
    self.refresh();
    self.invalidate();
}

pub fn save(self: *App) void {
    if (self.draft.id != 0) {
        const state = &self.client.state;
        const index = state.index(self.draft.id);
        if (index == null or state.alarms[index.?].revision != self.draft.revision) {
            cancel(self);
            self.notice(tr("The file changed. Please try again."));
            return;
        }
    }
    if (self.send(.{ .save = self.draft })) cancel(self);
}

fn toggleDay(owner: ?*anyopaque, index: usize) void {
    const self = controls.from(owner);
    self.draft.days ^= @as(u8, 1) << @intCast(index);
    self.refresh();
    const weekday = &self.modal.nodes[3 + index];
    weekday.kind.button.selected = !weekday.kind.button.selected;
    self.invalidate();
}

pub fn build(self: *App) void {
    const panel = &self.modal;
    const editor = self.dialog_kind == .alarm;
    const width: f32 = @floatFromInt(self.w);
    const height: f32 = @floatFromInt(self.h);
    const w = @min(width - 24, 474);
    const h: f32 = if (editor) 374 else 176;
    const area = box(@round((width - w) / 2), @round((height - h) / 2), w, h);
    self.dialog_box = area;
    const x = area.x + 22;
    const y = area.y;
    const inner = w - 44;
    panel.begin(self);
    if (editor) {
        const half = (inner - 12) / 2;
        panel.stepper(self, box(x, y + 83, half, 38), 0, self.draft.hour, 23);
        panel.stepper(self, box(x + half + 12, y + 83, half, 38), 1, self.draft.minute, 59);
        panel.fieldAt(self, box(x, y + 136, inner, 40), false);
        const cell = (inner - 24) / 7;
        for (weekdays, 0..) |day, index| {
            const selected = self.draft.days & (@as(u8, 1) << @intCast(index)) != 0;
            _ = panel.add(box(x + @as(f32, @floatFromInt(index)) * (cell + 4), y + 216, cell, 34), .{ .button = .{ .label = day.get(), .owner = self, .id = index, .on_click = toggleDay, .selected = selected, .size = .sm } });
        }
    }
    const buttons = [_]Footer.Action{
        .{ .id = .cancel, .role = .cancel, .width = 106 },
        .{ .id = if (editor) .save else .close, .role = .primary, .width = 120, .destructive = !editor },
    };
    const footer_layout = Footer.layout(&buttons, footer.preferred, box(x, y + h - 58, inner, 36), .{ .height = 36 });
    for (footer_layout.displayed()) |entry| {
        const id = entry.action.id;
        const button = panel.button(self, entry.rect, id, switch (id) {
            .save => tr("Save"),
            .close => tr("Stop and close"),
            else => tr("Cancel"),
        }, null, id != .cancel);
        button.kind.button.destructive = entry.action.destructive;
    }
    panel.finish();
}

pub fn nextLabel(buf: []u8, epoch_s: i64) []const u8 {
    if (epoch_s == 0) return tr("Off");
    const time = alerts.localTime(epoch_s);
    var date: [64]u8 = undefined;
    var digits: [48]u8 = undefined;
    return i18n.fmt(buf, tr("Next · {date} at {time}"), .{
        .date = std.fmt.bufPrint(&date, "{d}-{d:0>2}-{d:0>2}", .{ time.year, time.month, time.day }) catch return "",
        .time = timeLabel(&digits, time.hour, time.minute),
    }) catch "";
}

pub fn timeLabel(buf: []u8, hour: u8, minute: u8) []const u8 {
    var time = std.mem.zeroes(c.struct_tm);
    time.tm_hour = hour;
    time.tm_min = minute;
    const len = c.strftime(buf.ptr, buf.len, ui.value_format.time_format, &time);
    return std.mem.trimStart(u8, buf[0..len], " ");
}

pub fn draw(self: *App, cr: *c.cairo_t) void {
    const cairo = ui.cairo;
    const paint = @import("paint.zig");
    cairo.setSource(cr, ui.widgets.dialog.backdropColor());
    c.cairo_paint(cr);
    const area = self.dialog_box;
    if (cairo.Layer.begin(cr, area)) |value| {
        var layer = value;
        ui.widgets.dialog.paintFrame(&layer.renderer, layer.local());
        layer.finish();
    }
    const left = area.x + 22;
    const top = area.y;
    const w = area.w - 44;
    if (self.dialog_kind == .alarm) {
        paint.label(cr, if (self.draft.id == 0) tr("Add alarm") else tr("Edit alarm"), box(left, top + 13, w, 34), cairo.headingSize() * 1.64, true, .left);
        for ([_][]const u8{ tr("Hour (0–23)"), tr("Minute") }, 0..) |name, index| {
            const step = controls.rect(&self.modal.nodes[index]);
            paint.label(cr, name, box(step.x, step.y - 26, step.w, 24), cairo.textSize(), false, .left);
        }
        paint.label(cr, if (self.draft.days == 0) tr("Once · Select days to repeat") else tr("Repeat on"), box(left, top + 185, w, 24), cairo.textSize(), false, .left);
        var buf: [200]u8 = undefined;
        const next = self.draft.next_s;
        paint.label(cr, nextLabel(&buf, next), box(left, top + 263, w, 32), cairo.textSize(), true, .left);
    } else {
        paint.label(cr, tr("Stop the stopwatch?"), box(left, top + 18, w, 36), cairo.headingSize() * 1.6, true, .left);
        paint.label(cr, tr("Closing Clock will discard the elapsed time and laps."), box(left, top + 58, w, 36), cairo.textSize(), false, .left);
    }
    paint.widgets(self, cr, &self.modal);
}
