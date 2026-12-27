const std = @import("std");
const kit = @import("app_kit");
const ui = kit.ui;
const tr = kit.i18n.tr;
const form = @import("../utility.zig");
const Panel = form.Panel;
const box = form.box;
const eq = form.eq;
const App = @import("app.zig").App;
const rules = @import("rules.zig");
const filters = @import("conditions.zig");
const style = @import("../utility_style.zig");
const flow = @import("style.zig");
const put = style.put;
const number = style.number;

fn conditionIcon(kind: filters.Kind) ui.layout.IconId {
    return switch (kind) {
        .weekday => .file_modified,
        .time_range => .clock,
        .application => .maximize,
        .wifi => .wifi,
    };
}

fn toolbar(self: *App, panel: *Panel) void {
    const w = panel.w;
    const x = self.sidebar;
    panel.button(box(12, 10, 36, 33), "flows", "", .{ .icon = .chevron_left });
    panel.button(box(53, 10, 134, 33), "flows-menu", tr("My flows"), .{ .ghost = true, .trailing = .chevron_down });
    style.line(panel, box(x - 14, 14, 1, 26));
    panel.field(box(x, 10, w - x - 368, 33), "name", self.draft.name.get(), tr("Name this workflow"));
    panel.button(box(w - 364, 10, 34, 33), "folder", "", .{ .icon = .folder, .ghost = true, .selected = self.folder_open });
    panel.label(box(w - 314, 10, 70, 33), tr("Enabled"), .body);
    panel.toggle(box(w - 254, 10, 48, 33), "enabled", self.draft.enabled, self.draft.trigger != .manual);
    panel.button(box(w - 196, 10, 90, 33), "save", if (self.changed) tr("Save *") else tr("Save"), .{ .icon = .save });
    panel.button(box(w - 96, 10, 84, 33), "run", tr("Run"), .{ .primary = true, .enabled = self.job == null, .icon = .play });
}

fn palette(self: *App, panel: *Panel) void {
    const width = self.sidebar - 24;
    const half = (width - 4) / 2;
    const when = self.shelf == .triggers;
    panel.button(box(12, 66, half, 31), "triggers", tr("When"), .{ .primary = when });
    panel.button(box(16 + half, 66, half, 31), "actions", tr("Then"), .{ .primary = !when });
    panel.search(box(12, 107, width, 32), "search", self.search.get(), if (when) tr("Search triggers") else tr("Search actions"));
    const bottom = panel.h - flow.footer - 53;
    const height = @min(33, if (when) (bottom - 145 - 50) / 13 else (bottom - 145 - 25) / 12);
    var y: f32 = 145;
    var matches: usize = 0;
    inline for (.{ rules.Trigger, filters.Kind, rules.Kind }, 0..) |Group, group| {
        if ((group != 2) == when) {
            var heading = false;
            for (std.enums.values(Group)) |item| {
                if (self.search.len != 0 and !ui.fold.contains(item.label(), self.search.get(), .{})) continue;
                if (!heading) {
                    const label = switch (group) {
                        0 => tr("EVENTS"),
                        1 => tr("CONDITIONS"),
                        else => tr("ACTIONS"),
                    };
                    if (group == 1) style.line(panel, box(14, y, width - 4, 1));
                    put(panel, style.text(box(16, y, width, 25), label, style.fade(ui.theme.global.sidebarForeground(), 0.7), true));
                    heading = true;
                    y += 25;
                }
                const id = panel.fmt("{s}-{s}", .{ ([_][]const u8{ "when", "if", "add" })[group], @tagName(item) });
                const glyph: ui.layout.IconId = switch (group) {
                    0 => flow.triggerIcon(item),
                    1 => conditionIcon(item),
                    else => flow.actionIcon(item),
                };
                flow.nav(panel, box(10, y, width + 4, height - 1), id, glyph, item.label(), group == 0 and self.draft.trigger == item, true);
                y += height;
                matches += 1;
            }
        }
    }
    if (matches == 0) put(panel, style.detail(box(16, y, width, 32), tr("No matches")));
    style.line(panel, box(12, bottom, width, 1));
    panel.button(box(12, bottom + 10, half, 32), "new", tr("New flow"), .{ .icon = .plus, .enabled = self.store.data.value.workflows.len < rules.max_rules });
    panel.button(box(16 + half, bottom + 10, half, 32), "examples", tr("Examples"), .{ .icon = .layers });
}

fn trigger(self: *App, panel: *Panel, area: form.Rect) void {
    const x = area.x;
    const y = area.y;
    const w = area.w;
    const event = self.draft.trigger;
    const color = style.accent();
    const fg = ui.theme.global.window_fg;
    const left = @min(w * 0.49, 310);
    put(panel, style.rect(area, ui.theme.global.app_item_selected, color, 8));
    panel.row(box(x + 2, y + 2, left - 2, area.h - 4), "trigger", false, &.{
        style.badge(box(x + 16, y + 10, 41, 36), color),
        style.icon(x + 25, y + 28, 23, flow.triggerIcon(event), fg),
        style.text(box(x + 70, y, left - 74, area.h), event.label(), fg, true),
    });
    if (event == .manual) {
        put(panel, style.detail(box(x + left, y, w - left - 12, area.h), tr("Press Run to try this workflow")));
    } else {
        const extra: f32 = if (event == .application) 40 else 0;
        const width = @min(w - left - 16 - extra, if (event == .headphones) @as(f32, 220) else 355);
        panel.field(box(x + w - 16 - width - extra, y + 12, width, 32), "match", self.draft.match.get(), if (event == .headphones) tr("Any headphones") else event.hint());
        if (event == .application) panel.button(box(x + w - 49, y + 12, 33, 32), "choose-app", "", .{ .icon = .more });
    }
}

fn conditions(self: *App, panel: *Panel, x: f32, top: f32, w: f32) f32 {
    const count = self.draft.filter_count;
    const compact = panel.h < 630;
    const row: f32 = if (compact) 58 else 63;
    const gap: f32 = if (compact) 32 else 43;
    self.filter_visible = @min(filters.limit, @as(usize, @intFromFloat(@max(1, @floor((panel.h - top - 214) / row)))));
    self.filter_start = @min(self.filter_start, count -| self.filter_visible);
    if (count == 0) return top + 8;
    const end = @min(count, self.filter_start + self.filter_visible);
    const y = top + gap;
    const h = row * number(end - self.filter_start);
    const fg = ui.theme.global.window_fg;
    const connector = box(x + 17, top + (gap - 22) / 2, 56, 22);
    style.line(panel, box(x + 44, top, 2, connector.y - top));
    style.line(panel, box(x + 44, connector.y + connector.h, 2, connector.y - top));
    put(panel, style.rect(connector, ui.theme.global.app_item_selected, style.accent(), 6));
    var join = style.text(connector, tr("AND"), fg, true);
    join.kind.text.centered = true;
    put(panel, join);
    if (count > self.filter_visible) {
        put(panel, style.detail(box(x + w - 154, top + 2, 78, 28), panel.fmt("{d}–{d} / {d}", .{ self.filter_start + 1, end, count })));
        arrows(panel, x + w - 68, top + 2, "filter-up", "filter-down", self.filter_start > 0, end < count);
    }
    put(panel, style.rect(box(x, y, w, h), ui.theme.global.app_sidebar, style.muted(), 8));
    for (self.draft.filters_list[self.filter_start..end], self.filter_start..) |*item, i| {
        const level = y + (row - 32) / 2 + row * number(i - self.filter_start);
        if (i != 0) {
            const cy = level - (row - 32) / 2;
            style.line(panel, box(x + 16, cy, w / 2 - 56, 1));
            style.line(panel, box(x + w / 2 + 40, cy, w / 2 - 56, 1));
            panel.select(box(x + w / 2 - 40, cy - 12, 80, 24), panel.fmt("join-{d}", .{item.id}), &.{ tr("AND"), tr("OR") }, @backingInt(item.join));
        }
        const split = x + @min(288, w * 0.39);
        const right = x + w - 58;
        put(panel, style.icon(x + 20, level + 16, 20, conditionIcon(item.kind), fg));
        put(panel, style.text(box(x + 52, level, split - x - 58, 32), item.kind.label(), fg, true));
        panel.select(box(split, level, 96, 32), panel.fmt("negate-{d}", .{item.id}), &.{ tr("is"), tr("is not") }, @intFromBool(item.negate));
        const field = box(split + 108, level, right - split - 108, 32);
        if (item.kind == .weekday) {
            const days = [_][]const u8{ tr("Sunday"), tr("Monday"), tr("Tuesday"), tr("Wednesday"), tr("Thursday"), tr("Friday"), tr("Saturday") };
            panel.select(field, panel.fmt("day-{d}", .{item.id}), &days, filters.dayIndex(item.value.get()) orelse 0);
        } else {
            const app = item.kind == .application;
            panel.field(box(field.x, level, field.w - (if (app) @as(f32, 37) else 0), 32), panel.fmt("condition-{d}", .{item.id}), item.value.get(), item.kind.hint());
            if (app) panel.button(box(right - 32, level, 32, 32), panel.fmt("app-filter-{d}", .{item.id}), "", .{ .icon = .more });
        }
        panel.button(box(right + 9, level, 36, 32), panel.fmt("omit-{d}", .{item.id}), "", .{ .icon = .close, .ghost = true });
    }
    return y + h + (if (compact) @as(f32, 1) else 6);
}

pub fn arrows(panel: *Panel, x: f32, y: f32, up: []const u8, down: []const u8, before: bool, after: bool) void {
    panel.button(box(x, y, 32, 28), up, "", .{ .icon = .chevron_up, .enabled = before });
    panel.button(box(x + 36, y, 32, 28), down, "", .{ .icon = .chevron_down, .enabled = after });
}

fn actionRow(self: *App, panel: *Panel, i: usize, area: form.Rect) void {
    const block = &self.draft.blocks[i];
    const kind = block.kind;
    const id = block.id;
    const value = block.value.get();
    const x = area.x;
    const right = x + area.w;
    const y = area.y;
    const cy = y + area.h / 2;
    const color = flow.tone(kind);
    const fg = ui.theme.global.window_fg;
    put(panel, style.rect(box(x - 36, cy - 12, 24, 24), ui.theme.global.app_sidebar, style.muted(), 12));
    var index = style.text(box(x - 36, cy - 12, 24, 24), panel.fmt("{d}", .{i + 1}), fg, true);
    index.kind.text.centered = true;
    put(panel, index);
    style.card(panel, area);
    const left = @min(300, @max(204, area.w * 0.44));
    panel.row(box(x + 1, y + 1, left - 1, area.h - 2), panel.fmt("step-{d}", .{id}), false, &.{
        style.icon(x + 12, cy, 16, .drag_handle, style.muted()),
        style.badge(box(x + 41, cy - 16, 39, 32), color),
        style.icon(x + 50, cy, 21, flow.actionIcon(kind), color),
        style.text(box(x + 94, y, left - 99, area.h), if (kind == .volume) tr("Set volume") else kind.label(), fg, true),
    });
    const field = box(x + left, cy - 15, area.w - left - 58, 30);
    const choice = panel.fmt("cycle-{d}", .{id});
    const input = panel.fmt("value-{d}", .{id});
    if (self.more == id) {
        panel.button(field, panel.fmt("remove-{d}", .{id}), tr("Remove action"), .{ .icon = .trash });
    } else switch (kind) {
        .volume => panel.percent(field, input, rules.volume(value) catch 0),
        .dnd, .night_light => panel.toggle(box(right - 116, cy - 16, 50, 32), choice, eq(value, "on"), true),
        .power_profile => panel.select(field, choice, &.{ tr("Balanced"), tr("Performance"), tr("Power Saver") }, if (eq(value, "performance")) 1 else if (eq(value, "balanced")) 0 else 2),
        .music => {
            const mode: usize = if (eq(value, "Play")) 1 else if (eq(value, "Pause")) 2 else 0;
            const width = if (mode > 0) @min(175, field.w) else @min(116, field.w * 0.45);
            panel.select(box(right - 58 - width, field.y, width, 30), choice, &.{ if (value.len > 0 and mode == 0) tr("Song") else tr("Library"), tr("Play"), tr("Pause") }, mode);
            if (mode == 0) panel.field(box(field.x, field.y, field.w - width - 6, 30), input, value, tr("Drop a song"));
        },
        .launch, .theme => {
            panel.field(box(field.x, field.y, field.w - 40, 30), input, value, kind.hint());
            panel.button(box(right - 90, field.y, 32, 30), panel.fmt("choose-{d}", .{id}), "", .{ .icon = .more });
        },
        else => if (kind.editable()) panel.field(field, input, value, kind.hint()) else put(panel, style.detail(field, kind.hint())),
    }
    panel.button(box(right - 44, cy - 17, 36, 34), panel.fmt("more-{d}", .{id}), "", .{ .icon = if (self.more == id) .close else .more, .ghost = true });
}

pub fn layout(self: *App, panel: *Panel) void {
    panel.status_inset = 191;
    self.sidebar = @round(std.math.clamp(panel.w / 4, 224, 295));
    toolbar(self, panel);
    palette(self, panel);
    const inset: f32 = if (panel.w < 940) 16 else 32;
    const x = self.sidebar + inset;
    const w = panel.w - x - inset;
    var top: f32 = flow.top + 8;
    if (self.folder_open) {
        panel.field(box(x, top, w, 31), "collection", self.draft.collection.get(), tr("Collection name · leave blank to group automatically"));
        top += 38;
    }
    flow.heading(panel, box(x - 5, top, 130, 30), tr("WHEN"), style.accent(), 1.2);
    var options: [std.enums.values(filters.Kind).len][]const u8 = undefined;
    for (std.enums.values(filters.Kind), 0..) |kind, i| options[i] = kind.label();
    panel.picker(box(x + w - 156, top, 156, 29), "add-condition", tr("+  Add condition"), &options, self.draft.filter_count < filters.limit);
    trigger(self, panel, box(x + 6, top + 39, w - 12, 56));
    top = conditions(self, panel, x + 6, top + 95, w - 12);
    self.filter_bottom = top;
    flow.heading(panel, box(x - 5, top, 130, 35), tr("THEN"), style.accent(), 1.2);
    const compact = panel.h < 630;
    const row: f32 = if (compact) 43 else 55;
    const heading: f32 = if (compact) 33 else 37;
    const drop: f32 = if (compact) 33 else 40;
    const space = panel.h - top - heading - drop - flow.footer - 12;
    self.visible = @min(rules.max_steps, @as(usize, @intFromFloat(@max(1, @floor(space / row)))));
    self.start = @min(self.start, self.draft.len -| self.visible);
    const end = @min(self.start + self.visible, self.draft.len);
    if (self.draft.len > self.visible) arrows(panel, x + w - 68, top + 3, "scroll-up", "scroll-down", self.start > 0, end < self.draft.len);
    top += heading;
    if (end > 0) style.line(panel, box(x + 14, top, 2, row * number(end - self.start)));
    for (self.start..end) |i| actionRow(self, panel, i, box(x + 39, top + row * number(i - self.start), w - 45, row - (if (compact) @as(f32, 5) else 9)));
    const bottom = top + row * number(end - self.start) + 6;
    panel.button(box(x + 5, bottom, w - 10, drop), "append", tr("Drop an action here"), .{ .enabled = self.draft.len < rules.max_steps, .icon = .plus, .ghost = true });
    panel.button(box(panel.w - 144, panel.h - 33, 136, 30), "history", tr("Run history"), .{ .ghost = true, .icon = .undo });
    if (self.selected < self.store.data.value.workflows.len) panel.button(box(panel.w - 191, panel.h - 33, 37, 30), "delete", "", .{ .icon = .trash, .ghost = true });
    if (panel.status.len == 0) {
        for (self.log.entries()) |entry| {
            if (!eq(self.draft.name.get(), entry.name)) continue;
            put(panel, style.icon(16, panel.h - 18, 18, flow.statusIcon(entry.status), flow.statusColor(entry.status)));
            const zone = @import("../clock/timezone.zig").Zone.local();
            defer zone.deinit();
            const stamp = @import("library.zig").timeLabel(panel, zone, entry.time);
            panel.label(box(43, panel.h - 36, panel.w - 260, 36), panel.fmt("{s}   ·   {s}   ·   {s}", .{ tr("Last run"), entry.status.label(), stamp }), .body);
            return;
        }
        put(panel, style.detail(box(16, panel.h - 36, panel.w - 235, 36), tr("Choose a trigger, then click or drag actions into order")));
    }
}
