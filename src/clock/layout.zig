//! Each control has one layout shared by rendering and dispatch.
const std = @import("std");
const ui = @import("ui");
const tr = @import("i18n").tr;
const app = @import("app.zig");
const App = app.App;
const controls = @import("controls.zig");
const box = controls.box;
const Rect = controls.Rect;
const watch = @import("stopwatch.zig");

pub const Geometry = struct {
    sidebar: f32,
    body: Rect,
    heading: Rect,
    display: Rect = box(0, 0, 0, 0),
    compact: bool,
    chime: ?Rect = null,
    duration_y: f32 = 0,
};

pub fn subtitle(page: app.Page) []const u8 {
    return switch (page) {
        .world => tr("Track time across your locations"),
        .alarms => tr("Alarms follow your local time"),
        .timer => tr("Count down to an alert"),
        .stopwatch => tr("Measure elapsed time and lap splits"),
    };
}

pub fn build(self: *App) void {
    const panel = &self.panel;
    panel.begin(self);
    const width: f32 = @floatFromInt(self.w);
    const height: f32 = @floatFromInt(self.h);
    const density: f32 = @floatCast(self.density);
    var nav_width: f32 = 192;
    for (app.pages) |page| {
        const advance = ui.text.measureWidthF(page.label.get(), .manrope_bold, ui.cairo.textSize() * 1.07, density) catch 0;
        nav_width = @max(nav_width, @ceil(advance) + 82);
    }
    const compact = width < 714 or width - nav_width < 490;
    const sidebar: f32 = if (compact) 60 else @min(nav_width, width * 0.32);
    const inset: f32 = if (compact) 12 else 20;
    const left = sidebar + inset;
    const space = width - left - inset;
    const title_width = @min(275, space * 0.42);
    const subtitle_width = ui.text.measureWidthF(subtitle(self.page), .manrope, ui.cairo.textSize() * 1.07, density) catch 0;
    const add_width = buttonWidth(tr("Add"), 78, density);
    // The undo button comes and goes, so its room does not count here: the
    // page would change its layout with it.
    const search_room = space - title_width - add_width - 8;
    const stacked = self.page == .world and (space < 564 or controls.searchWidth(density) > search_room or subtitle_width + 12 > title_width or ui.cairo.textSize() > 15);
    const top: f32 = if (stacked) 130 else 96;
    self.geometry = .{
        .sidebar = sidebar,
        .compact = compact,
        .body = box(left, top, space, height - top - 12),
        .heading = box(left, 16, space, 60),
    };
    const nav_pad: f32 = if (compact) 6 else 12;
    for (app.pages, 0..) |page, index| {
        _ = panel.add(box(nav_pad, 24 + @as(f32, @floatFromInt(index)) * 48, sidebar - 2 * nav_pad, 44), .{ .row = .{
            .label = page.label.get(),
            .owner = self,
            .id = index,
            .on_click = controls.selectPage,
            .underlay = true,
            .selected = @backingInt(self.page) == index,
        } });
    }
    switch (self.page) {
        .world => {
            const right = width - inset;
            const undo = self.places.canUndo();
            const button_w = add_width;
            const undo_width: f32 = if (undo) 46 else 0;
            const field_x = if (stacked) left else left + title_width;
            const y: f32 = if (stacked) 78 else 26;
            if (!stacked) self.geometry.heading.w = field_x - left - 12;
            panel.fieldAt(self, box(field_x, y, right - field_x - button_w - undo_width - 8, 40), true);
            _ = panel.button(self, box(right - button_w - undo_width, y, button_w, 40), .add, tr("Add"), .plus, true);
            if (undo) {
                const button = panel.button(self, box(right - 38, y, 38, 40), .undo, tr("Undo"), null, false);
                button.kind.button.icon = .undo;
                button.kind.button.variant = .ghost;
            }
            makeList(self, self.places.rows().len, @max(86, ui.cairo.textSize() * 4.5 + 24), 8);
        },
        .alarms => {
            const button_w = buttonWidth(tr("Add alarm"), 124, density);
            const x = width - inset - button_w;
            self.geometry.heading.w = x - left - 12;
            const button = panel.button(self, box(x, 26, button_w, 40), .add_alarm, tr("Add alarm"), .plus, true);
            if (self.client.state.count == self.client.state.alarms.len) button.kind.button.state = .disabled;
            addChime(self);
            makeList(self, self.client.state.count, 98, 10);
        },
        .timer => {
            addChime(self);
            timer(self);
        },
        .stopwatch => stopwatch(self),
    }
    panel.finish();
}

/// Width of a header button with a plus sign.
fn buttonWidth(label: []const u8, minimum: f32, density: f32) f32 {
    return ui.measure.buttonWidth(.{ .label = label, .leading_icon = .plus }, minimum, density);
}

fn addChime(self: *App) void {
    const body = &self.geometry.body;
    body.h -= 42;
    const x = body.x + body.w - 44;
    self.geometry.chime = box(body.x, body.y + body.h + 8, body.w - 56, 28);
    _ = self.panel.add(box(x, body.y + body.h + 8, 44, 28), .{ .toggle = .{
        .owner = self,
        .on_change = controls.changeChime,
        .on = self.client.state.chime,
        .disabled = !self.client.ready,
    } });
}

fn makeList(self: *App, count: usize, row_height: f32, gap: f32) void {
    if (count == 0) return;
    const body = self.geometry.body;
    const gutter = ui.widgets.scrollbar.gutter(ui.theme.global.scrollbar_width);
    const w = body.w + @min(gutter, (@as(f32, @floatFromInt(self.w)) - body.x - body.w));
    const list = self.panel.add(box(body.x, body.y, w, body.h), .{ .scroll_container = .{ .scroll_offset = self.offsets[@backingInt(self.page)] } });
    self.panel.list = list;
    list.width = .{ .fixed = w };
    list.height = .{ .fixed = body.h };
    list.direction = .column;
    list.padding.right = gutter;
    list.@"align" = .stretch;
    list.gap = gap;
    list.children = self.items[0..count];
    for (list.children, 0..) |*item, index| {
        item.* = .{ .kind = .container, .width = .{ .percent = 1 }, .height = .{ .fixed = row_height }, .justify = .end, .@"align" = .center, .padding = ui.layout.Edges.xy(10, 0), .gap = 8 };
        if (self.page == .stopwatch) continue;
        const children = &self.item_controls[index];
        var used: usize = 0;
        if (self.page == .alarms) {
            const alarm = self.client.state.alarms[index];
            if (alarm.ringing) {
                const narrow = body.w < 460;
                children[0] = .{ .kind = .{ .button = .{ .owner = self, .id = index, .on_click = controls.snooze, .label = tr("Snooze"), .size = .sm } }, .width = .{ .fixed = if (narrow) 66 else 84 }, .height = .{ .fixed = 34 } };
                children[1] = .{ .kind = .{ .button = .{ .owner = self, .id = index, .on_click = controls.dismiss, .label = tr("Dismiss"), .size = .sm, .variant = .primary } }, .width = .{ .fixed = if (narrow) 66 else 84 }, .height = .{ .fixed = 34 } };
                item.children = children[0..2];
                continue;
            }
            children[0] = .{ .kind = .{ .toggle = .{ .owner = self, .id = index, .on_change = controls.changeAlarm, .on = alarm.enabled or alarm.snoozed, .disabled = !self.client.ready } }, .width = .{ .fixed = 44 }, .height = .{ .fixed = 28 } };
            used = 1;
        }
        children[used] = .{ .kind = .{ .button = .{ .owner = self, .id = index, .on_click = controls.more, .icon = .more, .variant = .ghost, .icon_scale = 0.5 } }, .width = .{ .fixed = 34 }, .height = .{ .fixed = 36 } };
        item.children = children[0 .. used + 1];
    }
    ui.measure.measureAtScale(list, w, body.h, @floatCast(self.density));
    ui.arrange.arrange(list, body.x, body.y, w, body.h);
}

fn timer(self: *App) void {
    const body = self.geometry.body;
    const panel = &self.panel;
    const mode = self.client.state.timer.mode;
    const editing = mode == .idle;
    const controls_h: f32 = if (editing) 138 else 66;
    const size = @min(@min(body.h - controls_h, body.w), 308);
    const center = body.x + body.w / 2;
    const top = body.y + @max(0, (body.h - controls_h - size) / 2);
    self.geometry.display = box(center - size / 2, top, size, size);
    var y = top + size + 16;
    if (editing) {
        const w = @min(120, (body.w - 16) / 3);
        self.geometry.duration_y = y;
        for (self.duration, 0..) |value, index| {
            panel.stepper(self, box(center - w * 1.5 - 8 + @as(f32, @floatFromInt(index)) * (w + 8), y + 20, w, 36), index, value, if (index == 0) 99 else 59);
        }
        y += 76;
    }
    const primary = panel.button(self, box(center + 6, y, 132, 42), switch (mode) {
        .idle => .start,
        .running => .pause,
        .paused => .resume_countdown,
        .done => .restart,
    }, switch (mode) {
        .idle => tr("Start"),
        .running => tr("Pause"),
        .paused => tr("Resume"),
        .done => tr("Restart"),
    }, if (mode == .running) .pause else .play, true);
    if (!self.client.ready or (editing and self.timerSeconds() == 0)) primary.kind.button.state = .disabled;
    _ = panel.button(self, box(center - 138, y, 132, 42), if (mode == .done) .dismiss_timer else .reset, if (mode == .done) tr("Dismiss") else tr("Reset"), null, false);
}

fn stopwatch(self: *App) void {
    const body = &self.geometry.body;
    const center = body.x + body.w / 2;
    const height = @min(170, body.h * 0.36);
    self.geometry.display = box(body.x, body.y, body.w, height);
    const running = self.stopwatch.started_ns != null;
    const started = self.stopwatch.paused_ns > 0;
    const y = body.y + height + 10;
    const w = @min(116, (body.w - 20) / 3);
    const lap = self.panel.button(self, box(center - w * 1.5 - 10, y, w, 42), .lap, tr("Lap"), null, false);
    if (!running or self.stopwatch.count == watch.max_laps) lap.kind.button.state = .disabled;
    _ = self.panel.button(self, box(center - w / 2, y, w, 42), .toggle_watch, if (running) tr("Pause") else if (started) tr("Resume") else tr("Start"), if (running) .pause else .play, true);
    const reset = self.panel.button(self, box(center + w / 2 + 10, y, w, 42), .reset_watch, tr("Reset"), null, false);
    if (running or !started) reset.kind.button.state = .disabled;
    body.y += height + 86;
    body.h -= height + 86;
    makeList(self, self.stopwatch.count, 46, 4);
}
