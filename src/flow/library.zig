//! Saved flows and examples share navigation and search with the run log.
const std = @import("std");
const kit = @import("app_kit");
const ui = kit.ui;
const tr = kit.i18n.tr;
const App = @import("app.zig").App;
const draft = @import("draft.zig");
const rules = @import("rules.zig");
const history = @import("history.zig");
const form = @import("../utility.zig");
const Panel = form.Panel;
const Rect = form.Rect;
const box = form.box;
const eq = form.eq;
const style = @import("../utility_style.zig");
const flow = @import("style.zig");
const put = style.put;
const number = style.number;
const arrows = @import("editor.zig").arrows;
const Zone = @import("../clock/timezone.zig").Zone;

pub const State = struct {
    query: form.Text = .{},
    collection: form.Text = .{},
    flow: form.Text = .{},
    date: usize = 0,
    status: usize = 0,
    selected: ?u64 = null,
    first: usize = 0,
    detail: usize = 0,
    folders: usize = 0,
    left: f32 = 0,
    split: f32 = 0,

    pub fn resetList(self: *State) void {
        self.selected = null;
        self.first = 0;
        self.detail = 0;
    }

    pub fn current(self: *const State, entries: []const history.Entry) ?history.Entry {
        for (entries) |entry| if (self.selected == entry.id) return entry;
        return null;
    }

    pub fn action(self: *State, panel: *Panel, id: []const u8, index: usize) !void {
        if (form.indexOf(id, "record-")) |key| {
            self.selected = key;
            self.detail = 0;
        } else if (eq(id, "list-up")) {
            self.first -|= 1;
        } else if (eq(id, "list-down")) {
            self.first += 1;
        } else if (eq(id, "detail-up")) {
            self.detail -|= 1;
        } else if (eq(id, "detail-down")) {
            self.detail += 1;
        } else if (eq(id, "period") or eq(id, "status-filter") or eq(id, "flow-filter")) {
            self.resetList();
            if (eq(id, "period")) self.date = index;
            if (eq(id, "status-filter")) self.status = index;
            if (eq(id, "flow-filter")) try self.flow.set(if (index == 0) "" else panel.find(id).?.kind.select.labels[index]);
        }
    }

    pub fn scroll(self: *State, x: f32, forward: bool) void {
        const offset = if (x < self.left) &self.folders else if (x > self.split) &self.detail else &self.first;
        if (forward) offset.* += 1 else offset.* -|= 1;
    }

    fn matches(self: *const State, name: []const u8) bool {
        return self.query.len == 0 or ui.fold.contains(name, self.query.get(), .{});
    }
};

pub fn recipeKey(i: usize) []const u8 {
    const recipe = draft.recipes[i];
    return if (recipe.conditions.len != 0) "weekend" else @tagName(recipe.trigger);
}

fn group(rule: rules.Rule) []const u8 {
    if (rule.collection.len != 0) return rule.collection;
    return switch (rule.trigger) {
        .headphones => tr("Audio"),
        .download, .screenshot, .usb => tr("Files"),
        else => tr("Desktop"),
    };
}

fn navigation(self: *App, panel: *Panel) void {
    const state = &self.library;
    const width = self.sidebar - 16;
    const items = self.store.data.value.workflows;
    panel.button(box(12, 15, width - 8, 40), "new", tr("New flow"), .{ .primary = true, .icon = .plus, .enabled = items.len < rules.max_rules });
    flow.nav(panel, box(8, 70, width, 39), "flows", .layers, tr("My flows"), self.page == .flows and state.collection.len == 0, false);
    flow.nav(panel, box(8, 112, width, 39), "history", .undo, tr("Run history"), self.page == .history, false);
    flow.nav(panel, box(8, 154, width, 39), "examples", .squares, tr("Examples"), self.page == .examples, false);
    style.line(panel, box(14, 207, width - 12, 1));
    const fg = ui.theme.global.sidebarForeground();
    put(panel, style.text(box(16, 214, width - 46, 34), tr("COLLECTIONS"), style.fade(fg, 0.7), true));
    panel.button(box(self.sidebar - 44, 214, 34, 34), "new-collection", "", .{ .ghost = true, .icon = .plus, .enabled = items.len < rules.max_rules });
    var folders: [rules.max_rules + 3][]const u8 = undefined;
    folders[0..3].* = .{ tr("Audio"), tr("Desktop"), tr("Files") };
    var count: usize = 3;
    for (items) |rule| {
        const name = group(rule);
        for (folders[0..count]) |existing| {
            if (eq(name, existing)) break;
        } else {
            folders[count] = name;
            count += 1;
        }
    }
    const visible: usize = @intFromFloat(std.math.clamp(@floor((panel.h - 352) / 36), 1, 24));
    state.folders = @min(state.folders, count -| visible);
    const colors = [_][4]f32{ flow.tone(.music), flow.tone(.theme), flow.tone(.volume) };
    for (folders[state.folders..@min(count, state.folders + visible)], state.folders..) |name, i| {
        const y = 250 + 36 * number(i - state.folders);
        panel.row(box(8, y, width, 35), panel.fmt("collection-{s}", .{name}), eq(state.collection.get(), name), &.{
            style.icon(22, y + 17, 20, .folder, colors[i % colors.len]),
            style.text(box(54, y, width - 52, 35), name, fg, false),
        });
    }
    flow.nav(panel, box(8, panel.h - 86, width, 39), "settings", .settings, tr("Settings"), self.page == .settings, false);
}

fn list(self: *App, panel: *Panel, area: Rect) void {
    const state = &self.library;
    const examples = self.page == .examples;
    const items = if (examples) &draft.recipes else self.store.data.value.workflows;
    const x = area.x;
    const w = area.w;
    panel.search(box(x, area.y, w, 35), "query", state.query.get(), if (examples) tr("Search examples") else tr("Search flows"));
    var matches: [rules.max_rules]usize = undefined;
    var count: usize = 0;
    for (items, 0..) |item, i| {
        if (state.collection.len != 0 and !eq(state.collection.get(), group(item))) continue;
        if (!state.matches(item.name) and !state.matches(item.trigger.label())) continue;
        matches[count] = i;
        count += 1;
    }
    const visible: usize = @intFromFloat(std.math.clamp(@floor((area.h - 86) / 63), 1, 36));
    state.first = @min(state.first, count -| visible);
    const end = @min(state.first + visible, count);
    const fg = ui.theme.global.window_fg;
    if (count == 0) put(panel, style.text(box(x, area.y + 62, w, 36), if (items.len == 0) tr("Choose New flow or open Examples to get started.") else tr("No matching flows"), ui.theme.global.window_fg, false));
    for (matches[state.first..end], 0..) |index, i| {
        const item = items[index];
        const y = area.y + 52 + number(i) * 63;
        const area_row = box(x, y, w, 56);
        style.card(panel, area_row);
        const id = if (examples) panel.fmt("example-{s}", .{recipeKey(index)}) else panel.fmt("open-{d}", .{item.identifier()});
        const status = if (examples) tr("Use example") else if (item.trigger == .manual) tr("Manual") else if (item.enabled) tr("Enabled") else tr("Disabled");
        const color = flow.tone(item.actions[0].kind);
        panel.row(area_row, id, !examples and self.selected == index, &.{
            style.badge(box(x + 12, y + 9, 38, 38), color),
            style.icon(x + 20, y + 28, 22, flow.triggerIcon(item.trigger), color),
            style.text(box(x + 65, y + 6, w - 220, 23), item.name, fg, true),
            style.detail(box(x + 65, y + 28, w - 220, 21), panel.fmt("{s}   ·   {s}  {d}", .{ item.trigger.label(), tr("Actions"), item.actions.len })),
            style.text(box(x + w - 129, y, 96, 56), status, fg, false),
            style.icon(x + w - 30, y + 28, 16, .chevron_right, style.muted()),
        });
    }
    if (count > visible) arrows(panel, x + w - 68, panel.h - 76, "list-up", "list-down", state.first > 0, end < count);
}

pub fn timeLabel(panel: *Panel, zone: Zone, epoch: i64) []const u8 {
    const local = zone.civil(epoch) orelse return "";
    var buf: [64]u8 = undefined;
    const n = kit.c.strftime(&buf, buf.len, ui.value_format.time_format, &local);
    const time = panel.fmt("{s}", .{std.mem.trimStart(u8, buf[0..n], " ")});
    const now = kit.c.time(null);
    const today = @divFloor(now + zone.offset(now), std.time.s_per_day);
    return if (@divFloor(epoch + zone.offset(epoch), std.time.s_per_day) == today) time else panel.fmt("{d}/{d}  {s}", .{ local.tm_mon + 1, local.tm_mday, time });
}

fn timeline(self: *App, panel: *Panel, area: Rect, zone: Zone) void {
    const state = &self.library;
    const entry = state.current(self.log.entries()) orelse return;
    const x = area.x + 14;
    const y = area.y + 14;
    const w = area.w - 28;
    const bottom = area.y + area.h - 53;
    const fg = ui.theme.global.window_fg;
    const color = flow.statusColor(entry.status);
    put(panel, style.badge(box(x, y, w, 78), color));
    const glyph_color = if (entry.steps.len > 0) flow.tone(entry.steps[0]) else color;
    put(panel, style.badge(box(x + 13, y + 16, 46, 46), glyph_color));
    put(panel, style.icon(x + 23, y + 39, 26, flow.triggerIcon(entry.trigger), glyph_color));
    flow.heading(panel, box(x + 73, y + 11, w - 82, 26), entry.name, fg, 1.35);
    put(panel, style.text(box(x + 73, y + 39, 76, 23), entry.status.label(), color, true));
    const stamp = timeLabel(panel, zone, entry.time);
    put(panel, style.detail(box(x + 150, y + 39, w - 156, 23), panel.fmt("{s}  ·  {d}.{d} s", .{ stamp, @divTrunc(entry.duration, 1000), @divTrunc(@mod(entry.duration, 1000), 100) })));
    style.line(panel, box(x, y + 91, w, 1));
    put(panel, style.text(box(x + 6, y + 97, w - 90, 33), tr("Run details"), fg, true));
    const top = y + 132;
    const row: f32 = if (area.h < 390) 52 else 60;
    const count = entry.steps.len + 1;
    const visible: usize = @intFromFloat(@max(1, @floor((bottom - top) / row)));
    state.detail = @min(state.detail, count -| visible);
    const end = @min(count, state.detail + visible);
    if (count > visible) arrows(panel, x + w - 68, y + 99, "detail-up", "detail-down", state.detail > 0, end < count);
    if (end > state.detail + 1) style.line(panel, box(x + 24, top + 15, 2, number(end - state.detail - 1) * row));
    for (state.detail..end) |i| {
        const level = top + number(i - state.detail) * row;
        const status: history.Status = if (i == 0) (if (entry.failed_step == null) entry.status else .succeeded) else entry.stepStatus(i - 1);
        const ink = flow.statusColor(status);
        put(panel, style.rect(box(x + 13, level + 3, 24, 24), ui.theme.global.app_sidebar, ink, 12));
        put(panel, style.icon(x + 17, level + 15, 16, flow.statusIcon(status), ink));
        put(panel, style.text(box(x + 53, level, w - 58, 23), if (i == 0) entry.trigger.label() else entry.steps[i - 1].label(), fg, true));
        if (status == .failed or (i == 0 and status == .skipped)) {
            put(panel, style.badge(box(x + 52, level + 23, w - 56, 25), ink));
            put(panel, style.detail(box(x + 62, level + 23, w - 74, 25), entry.reason));
        } else if (i == 0 and entry.event.path.len != 0) {
            put(panel, style.detail(box(x + 53, level + 22, w - 58, 21), std.fs.path.basename(entry.event.path)));
        } else if (status == .skipped) put(panel, style.detail(box(x + 53, level + 22, w - 58, 21), tr("Skipped")));
    }
    const saved = self.saved(entry.name);
    const retry = if (saved) |i| self.store.data.value.workflows[i].trigger == entry.trigger else false;
    panel.button(box(x, bottom, w / 2 - 6, 37), "edit-flow", tr("Edit flow"), .{ .icon = .edit, .enabled = saved != null });
    panel.button(box(x + w / 2 + 6, bottom, w / 2 - 6, 37), "retry", tr("Retry"), .{ .primary = true, .icon = .refresh, .enabled = retry and self.job == null });
}

fn runs(self: *App, panel: *Panel, area: Rect) void {
    const state = &self.library;
    const entries = self.log.entries();
    const zone = Zone.local();
    defer zone.deinit();
    const now = kit.c.time(null);
    const local = now + zone.offset(now);
    const midnight = local - @mod(local, std.time.s_per_day);
    const today = zone.resolve(midnight);
    const since: i64 = switch (state.date) {
        1 => today,
        2 => zone.resolve(midnight - 6 * std.time.s_per_day),
        else => 0,
    };
    var names: [history.limit + 1][]const u8 = undefined;
    names[0] = tr("All flows");
    var name_count: usize = 1;
    var selected: usize = 0;
    for (entries) |entry| {
        for (names[1..name_count]) |name| {
            if (eq(name, entry.name)) break;
        } else {
            if (eq(entry.name, state.flow.get())) selected = name_count;
            names[name_count] = entry.name;
            name_count += 1;
        }
    }
    if (selected == 0) state.flow.len = 0;
    const x = area.x;
    const w = area.w;
    const width = @min(205, w * 0.26);
    const level = area.y + 9;
    style.card(panel, box(x, area.y, w, 50));
    panel.select(box(x + 10, level, width, 32), "flow-filter", names[0..name_count], selected);
    panel.select(box(x + width + 22, level, width, 32), "status-filter", &.{ tr("All statuses"), tr("Succeeded"), tr("Failed"), tr("Skipped") }, state.status);
    panel.search(box(x + width * 2 + 34, level, w - width * 2 - 44, 32), "query", state.query.get(), tr("Search history"));
    const top = area.y + 66;
    const h = area.h - 66;
    const left = @round(w * 0.43);
    state.split = x + left;
    const theme = ui.theme.global;
    put(panel, style.rect(box(x, top, left, h), theme.app_sidebar, theme.app_divider, 9));
    const right = box(x + left + 15, top, w - left - 15, h);
    put(panel, style.rect(right, theme.app_sidebar, theme.app_divider, 9));
    var matches: [history.limit]usize = undefined;
    var count: usize = 0;
    for (entries, 0..) |entry, i| {
        if (entry.time < since or (state.status > 0 and state.status - 1 != @backingInt(entry.status))) continue;
        if (selected != 0 and !eq(entry.name, state.flow.get())) continue;
        if (!state.matches(entry.name) and !state.matches(entry.reason) and !state.matches(entry.event.path) and !state.matches(entry.trigger.label())) continue;
        matches[count] = i;
        count += 1;
    }
    const row: f32 = if (h < 410) 51 else 60;
    const visible: usize = @intFromFloat(std.math.clamp(@floor((h - 49) / row), 1, 28));
    state.first = @min(state.first, count -| visible);
    const end = @min(count, state.first + visible);
    if (count == 0) {
        state.selected = null;
        put(panel, style.text(box(x + 15, top + 10, left - 30, 36), if (entries.len == 0) tr("No runs yet") else tr("No matching runs"), ui.theme.global.window_fg, false));
        put(panel, style.detail(box(right.x + 15, top + 10, right.w - 30, 36), tr("Run details will appear here.")));
        return;
    }
    for (matches[state.first..end]) |index| {
        if (entries[index].id == state.selected) break;
    } else {
        state.selected = entries[matches[state.first]].id;
        state.detail = 0;
    }
    put(panel, style.text(box(x + 15, top + 5, left - 100, 33), if (entries[matches[end - 1]].time >= today) tr("TODAY") else tr("RUNS"), style.muted(), true));
    if (count > visible) arrows(panel, x + left - 79, top + 7, "list-up", "list-down", state.first > 0, end < count);
    for (matches[state.first..end], 0..) |index, i| {
        const entry = entries[index];
        const y = top + 42 + number(i) * row;
        const color = flow.statusColor(entry.status);
        const stamp = timeLabel(panel, zone, entry.time);
        style.line(panel, box(x + 15, y, left - 30, 1));
        panel.row(box(x + 1, y + 1, left - 2, row - 1), panel.fmt("record-{d}", .{entry.id}), entry.id == state.selected, &.{
            style.rect(box(x + 15, y + row / 2 - 11, 22, 22), color, color, 11),
            style.icon(x + 18, y + row / 2, 16, flow.statusIcon(entry.status), theme.app_sidebar),
            style.text(box(x + 51, y + row / 2 - 23, left - 62, 23), entry.name, theme.window_fg, true),
            style.detail(box(x + 51, y + row / 2, left - 162, 21), entry.status.label()),
            style.detail(box(x + left - 110, y + row / 2, 102, 21), stamp),
        });
    }
    timeline(self, panel, right, zone);
}

fn settings(self: *App, panel: *Panel, area: Rect) void {
    const book = self.store.data.value;
    const status = @import("watch.zig").status(self.env, self.store.original);
    const active = eq(status, "listening");
    const x = area.x + 18;
    const y = area.y;
    const w = area.w - 36;
    style.card(panel, box(area.x, y, area.w, 160));
    put(panel, style.text(box(x, y + 10, w - 170, 28), tr("Desktop listener"), ui.theme.global.window_fg, true));
    put(panel, style.text(box(x, y + 38, w - 170, 28), if (!book.automatic()) tr("No automatic flows enabled") else if (active) tr("Listening for desktop events") else tr("Listener inactive or starting"), ui.theme.global.window_fg, false));
    panel.button(box(x + w - 155, y + 22, 155, 34), "start-listener", tr("Start listener"), .{ .enabled = book.automatic() and !active });
    style.line(panel, box(x, y + 79, w, 1));
    put(panel, style.text(box(x, y + 90, w - 170, 28), tr("Run history"), ui.theme.global.window_fg, true));
    put(panel, style.text(box(x, y + 118, w - 170, 28), tr("Stores the last 100 runs and event paths locally."), ui.theme.global.window_fg, false));
    panel.button(box(x + w - 155, y + 102, 155, 34), "clear-history", tr("Clear history"), .{ .icon = .trash, .enabled = self.log.entries().len > 0 or self.log.data == null });
}

pub fn layout(self: *App, panel: *Panel) void {
    panel.status_inset = 163;
    self.sidebar = @round(std.math.clamp(panel.w * 0.215, 180, 260));
    self.library.left = self.sidebar;
    self.library.split = panel.w;
    navigation(self, panel);
    const x = self.sidebar + 20;
    const w = panel.w - x - 20;
    const area = box(x, 74, w, panel.h - 132);
    const title = switch (self.page) {
        .flows => if (self.library.collection.len != 0) self.library.collection.get() else tr("My flows"),
        .history => tr("Run history"),
        .examples => tr("Examples"),
        .settings => tr("Settings"),
        .editor => unreachable,
    };
    flow.heading(panel, box(x + 4, 14, w - 192, 43), title, ui.theme.global.window_fg, 1.8);
    if (self.page == .history) {
        panel.select(box(x + w - 166, 18, 166, 35), "period", &.{ tr("All time"), tr("Today"), tr("Last 7 days") }, self.library.date);
        runs(self, panel, area);
    } else if (self.page == .settings) settings(self, panel, area) else list(self, panel, area);
    panel.button(box(panel.w - 163, panel.h - 33, 155, 30), "back", tr("Back to editor"), .{ .ghost = true, .icon = .chevron_left });
    if (panel.status.len == 0) {
        const active = self.store.data.value.automatic() and eq(@import("watch.zig").status(self.env, self.store.original), "listening");
        put(panel, style.rect(box(18, panel.h - 24, 12, 12), if (active) flow.statusColor(.succeeded) else style.muted(), ui.theme.global.app_divider, 6));
        put(panel, style.text(box(41, panel.h - 36, panel.w - 230, 36), if (active) tr("RediFlow is running") else tr("RediFlow editor"), ui.theme.global.window_fg, false));
    }
}
