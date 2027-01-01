const std = @import("std");
const kit = @import("app_kit");
const tr = kit.i18n.tr;
const ui = kit.ui;
const form = @import("../utility.zig");
const style = @import("../utility_style.zig");
const journal = @import("journal.zig");
const App = @import("app.zig").App;
const Panel = form.Panel;
const Rect = form.Rect;
const Part = Panel.Part;
const box = form.box;
const put = style.put;
const number = style.number;
const Color = [4]f32;
const Icon = ui.layout.IconId;
const sources = std.enums.values(journal.Source);
const levels = std.enums.values(journal.Level);

fn iconFor(source: journal.Source) Icon {
    return switch (source) {
        .all => .view_list,
        .personal => .users,
        .applications => .view_grid,
        .system => .display,
        .kernel => .cpu,
        .updates => .drive,
        .rediwm => .layers,
    };
}

fn levelColor(level: journal.Level) Color {
    const theme = ui.theme.global;
    return switch (level) {
        .err => theme.danger,
        .warning => theme.battery_low,
        .info => theme.info orelse theme.battery_full,
        .debug, .all => style.muted(),
    };
}

fn mono(area: Rect, content: []const u8, color: Color) Part {
    var part = style.text(area, content, color, false);
    part.kind.text.family = .mono;
    return part;
}

fn caption(panel: *Panel, area: Rect, text: []const u8, color: Color) void {
    var part = style.text(area, text, color, true);
    part.kind.text.font_size = ui.cairo.headingSize();
    put(panel, part);
}

fn navigation(self: *App, panel: *Panel, width: f32, bottom: f32) void {
    const theme = ui.theme.global;
    const fg = theme.sidebarForeground();
    panel.visual(box(0, 0, width, bottom), .{ .rect = .{ .color = theme.app_sidebar } });
    style.line(panel, box(width, 0, 1, bottom));
    caption(panel, box(18, 8, width - 24, 34), tr("SOURCES"), fg);
    const step = @min(40, (bottom - 184) / number(sources.len));
    var y: f32 = 46;
    for (sources) |source| {
        panel.row(box(7, y, width - 14, step - 2), panel.fmt("source-{s}", .{@tagName(source)}), self.filter.source == source, &.{
            style.icon(21, y + step / 2, 18, iconFor(source), fg),
            style.text(box(51, y, width - 62, step), source.label(), fg, false),
        });
        y += step;
    }
    style.line(panel, box(16, y + 10, width - 32, 1));
    caption(panel, box(18, y + 17, width - 58, 32), tr("SAVED FILTERS"), fg);
    panel.button(box(width - 41, y + 17, 32, 32), "save-filter", "", .{ .icon = .plus, .ghost = true });
    y += 54;
    const items = self.store.items();
    self.saved.place(box(0, y, width, bottom - y - 54), 34, items.len, 18);
    const saved_width = width - self.saved.gutter();
    defer self.saved.bar(panel);
    if (items.len == 0) put(panel, style.text(box(18, y, width - 30, 28), tr("No saved filters"), style.fade(fg, 0.68), false));
    for (self.saved.offset..@min(items.len, self.saved.offset + self.saved.page)) |i| {
        const item = items[i];
        panel.row(box(7, y, saved_width - 46, 33), panel.fmt("saved-{x}", .{std.hash.Wyhash.hash(0, item.name)}), false, &.{
            style.icon(20, y + 16, 16, .pin, fg), style.text(box(45, y, saved_width - 88, 33), item.name, fg, false),
        });
        panel.button(box(saved_width - 39, y + 2, 30, 29), panel.fmt("delete-{x}", .{std.hash.Wyhash.hash(0, item.name)}), "", .{ .icon = .close, .ghost = true });
        y += 34;
    }
    style.line(panel, box(14, bottom - 51, width - 28, 1));
    panel.row(box(7, bottom - 44, width - 14, 37), "settings", self.mode == .settings, &.{
        style.icon(20, bottom - 26, 19, .settings, fg), style.text(box(51, bottom - 44, width - 60, 37), tr("Settings"), fg, false),
    });
}

fn appIcon(self: *App, x: f32, cy: f32, name: []const u8) Part {
    var cfg = self.icon_config;
    cfg.override_root = kit.settings.iconRoot();
    if (kit.settings.iconTheme().len != 0) cfg.theme_name = kit.settings.iconTheme();
    cfg.generation = std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, cfg.override_root), cfg.theme_name);
    // Journal identifiers are untrusted. Only look up simple theme names.
    if (name.len <= 128 and std.mem.indexOfAny(u8, name, "/\\") == null) {
        const icon_name = if (std.ascii.eqlIgnoreCase(name, "RediFlow")) "rediwm-flow" else if (std.ascii.eqlIgnoreCase(name, "RediDrop")) "rediwm-drop" else name;
        if (@import("../icon_cache.zig").get(cfg, self.io, icon_name, 24)) |image| {
            return .{ .area = box(x, cy - 12, 24, 24), .kind = .{ .image = .{ .pixels = image.pixels, .width = image.size, .height = image.size } } };
        }
    }
    return style.icon(x, cy, 21, fallbackIcon(name), style.accent());
}

fn fallbackIcon(name: []const u8) Icon {
    if (ui.fold.contains(name, "term", .{})) return .terminal;
    if (ui.fold.contains(name, "files", .{})) return .folder;
    if (ui.fold.contains(name, "settings", .{})) return .settings;
    if (ui.fold.contains(name, "firefox", .{}) or ui.fold.contains(name, "chrome", .{})) return .browser;
    return .view_grid;
}

fn applications(self: *App, panel: *Panel, area: Rect) void {
    const fg = ui.theme.global.window_fg;
    style.card(panel, area);
    panel.search(box(area.x + 8, area.y + 8, area.w - 16, 34), "app-search", self.find_app.get(), tr("Find app…"));
    var y = area.y + 50;
    panel.row(box(area.x + 4, y, area.w - 8, 36), "all-apps", self.process.len == 0, &.{
        style.icon(area.x + 16, y + 18, 18, .grid, fg), style.text(box(area.x + 44, y, area.w - 54, 36), tr("All apps"), fg, false),
    });
    y += 38;
    const names = self.names.items;
    self.apps.place(box(area.x, y, area.w, area.h - 94), 40, names.len, 32);
    const inner = area.w - self.apps.gutter();
    defer self.apps.bar(panel);
    for (names[self.apps.offset..@min(names.len, self.apps.offset + self.apps.page)]) |name| {
        panel.row(box(area.x + 4, y, inner - 8, 38), panel.fmt("app-{x}", .{std.hash.Wyhash.hash(0, name)}), form.eq(self.process.get(), name), &.{
            appIcon(self, area.x + 16, y + 19, name),
            style.text(box(area.x + 44, y, inner - 54, 38), name, fg, false),
        });
        y += 40;
    }
}

fn header(self: *App, panel: *Panel, x: f32, right: f32) void {
    const theme = ui.theme.global;
    put(panel, style.text(box(x, 8, right - x - 340, 40), self.filter.source.label(), theme.window_fg, true));
    if (!self.filter.previous and self.path == null) {
        const color = if (self.following) theme.success orelse theme.battery_full else style.muted();
        put(panel, style.icon(right - 312, 28, 14, if (self.following) .play else .pause, color));
        put(panel, style.text(box(right - 289, 10, 86, 36), tr("Follow live"), theme.window_fg, false));
        panel.toggle(box(right - 201, 18, ui.widgets.toggle.width, ui.widgets.toggle.height), "follow", self.following, true);
    } else panel.button(box(right - 265, 10, 109, 36), "reload", tr("Reload"), .{ .icon = .refresh, .ghost = true });
    style.line(panel, box(right - 141, 12, 1, 32));
    panel.button(box(right - 126, 10, 126, 36), "export", tr("Export .txt"), .{ .icon = .save, .enabled = self.ids.items.len != 0 });
}

fn options(self: *App, panel: *Panel, x: f32, y: f32, w: f32) f32 {
    const fg = ui.theme.global.window_fg;
    switch (self.mode) {
        .normal => return y,
        .save => {
            panel.field(box(x, y, w - 164, 34), "filter-name", self.name.get(), tr("Name this filter"));
            panel.button(box(x + w - 154, y, 110, 34), "confirm-save", tr("Save filter"), .{ .primary = true });
        },
        .settings, .exporting => {
            put(panel, style.text(box(x, y, 178, 34), tr("Redact sensitive data"), fg, true));
            panel.toggle(box(x + 180, y + 7, ui.widgets.toggle.width, ui.widgets.toggle.height), "redact", self.redact, true);
            put(panel, style.detail(box(x + 238, y, w - 284, 34), tr("Best effort. Review before sharing.")));
            if (self.mode == .exporting) {
                panel.field(box(x, y + 42, w - 121, 34), "destination", self.destination.get(), tr("Absolute file path"));
                panel.button(box(x + w - 111, y + 42, 111, 34), "confirm-export", tr("Export"), .{ .primary = true, .enabled = self.ids.items.len != 0 });
            }
        },
    }
    panel.button(box(x + w - 34, y, 34, 34), "cancel", "", .{ .icon = .close, .ghost = true });
    return y + if (self.mode == .exporting) @as(f32, 87) else 45;
}

fn controls(self: *App, panel: *Panel, area: Rect) f32 {
    const apps = self.filter.source == .applications;
    const x = area.x;
    const w = area.w;
    var y = area.y;
    if (apps) {
        const name = if (self.process.len == 0) tr("All apps") else self.process.get();
        put(panel, appIcon(self, x + 4, y + 15, name));
        const running = self.running();
        put(panel, style.text(box(x + 38, y, w - @as(f32, if (running) 150 else 40), 30), name, ui.theme.global.window_fg, true));
        if (running) {
            const ink = ui.theme.global.success orelse ui.theme.global.battery_full;
            put(panel, style.icon(x + w - 102, y + 15, 14, .play, ink));
            put(panel, style.text(box(x + w - 80, y, 80, 30), tr("Running"), ink, false));
        }
        y += 38;
    }
    panel.search(box(x, y, w - 92, 35), "search", self.query.get(), tr("Search messages…   Ctrl+F"));
    panel.button(box(x + w - 84, y, 84, 35), "regex", tr("Regex"), .{ .selected = self.filter.regex });
    y += 45;
    const reset_width: f32 = if (w >= 635) 90 else 36;
    const count: f32 = 2 + @as(f32, if (apps) 0 else 1) + @as(f32, if (self.path == null) 1 else 0);
    const cell = (w - reset_width) / count;
    var left = x;
    var labels: [levels.len][]const u8 = undefined;
    for (levels, 0..) |level, i| labels[i] = level.label();
    panel.select(box(left, y, cell - 8, 34), "level", &labels, @backingInt(self.filter.level));
    left += cell;
    panel.select(box(left, y, cell - 8, 34), "range", &.{ tr("All times"), tr("Last hour"), tr("Last day") }, @backingInt(self.filter.range));
    left += cell;
    if (self.path == null) {
        panel.select(box(left, y, cell - 8, 34), "boot", &.{ tr("Current boot"), tr("Previous boot") }, @intFromBool(self.filter.previous));
        left += cell;
    }
    if (!apps) {
        const choices = panel.arena.allocator().alloc([]const u8, self.names.items.len + 1) catch return y + 46;
        choices[0] = tr("All processes");
        var selected: usize = 0;
        for (self.names.items, 1..) |name, i| {
            choices[i] = name;
            if (form.eq(name, self.process.get())) selected = i;
        }
        panel.select(box(left, y, cell - 8, 34), "process", choices, selected);
    }
    panel.button(box(x + w - reset_width, y, reset_width, 34), "reset", if (reset_width > 40) tr("Reset") else "", .{ .icon = .refresh });
    return y + 46;
}

fn messageWidth(_: *const anyopaque, bytes: []const u8) f64 {
    return ui.text.measureWidthF(bytes, .mono, ui.cairo.textSize(), 1) catch 0;
}

fn details(self: *App, panel: *Panel, area: Rect, entry: *const journal.Entry) void {
    const theme = ui.theme.global;
    style.card(panel, area);
    const x = area.x + 13;
    const y = area.y;
    const w = area.w - 26;
    put(panel, style.text(box(x, y + 3, w - 172, 36), tr("Entry details"), theme.window_fg, true));
    panel.button(box(x + w - 163, y + 5, 128, 31), "copy", tr("Copy entry"), .{ .icon = .copy, .ghost = true });
    panel.button(box(x + w - 26, y + 5, 30, 31), "close-details", "", .{ .icon = .close, .ghost = true });
    style.line(panel, box(area.x, y + 41, area.w, 1));
    const meta = panel.translated(tr("{process}     PID {pid}     {source}     {timestamp}"), .{ .process = entry.process, .pid = entry.pid, .source = entry.source.label(), .timestamp = entry.stamp[0..] });
    put(panel, style.text(box(x, y + 43, w, 28), meta, theme.window_fg, false));
    put(panel, style.rect(box(x - 3, y + 74, w + 6, area.h - 84), theme.app_bg, theme.app_divider, 6));
    const ink = if (entry.level == .err or entry.level == .warning) levelColor(entry.level) else theme.window_fg;
    const text_width = w - 14 - ui.widgets.scrollbar.gutter(theme.scrollbar_width);
    var part = mono(box(x + 7, y + 80, text_width, 20), entry.message, ink);
    const height = @max(ui.measure.textNatural("Mg", .mono, 400, ui.cairo.textSize()).h + 3, 18);
    const revision = std.hash.Wyhash.hash(entry.id, std.mem.asBytes(&part.kind.text.font_size));
    self.message_layout.update(std.heap.c_allocator, entry.message, revision, text_width, .{ .context = self, .width = messageWidth }) catch return;
    const lines = self.message_layout.lines.items;
    self.details.place(box(x, y + 78, w, area.h - 90), height, lines.len, 16);
    self.details.bar(panel);
    for (lines[self.details.offset..@min(lines.len, self.details.offset + self.details.page)], 0..) |span, i| {
        const line = entry.message[span.start..span.end];
        part.area.y = y + 78 + number(i) * height;
        part.area.h = height;
        part.kind.text.content = line;
        put(panel, part);
    }
}

fn preview(message: []const u8) []const u8 {
    var end = @min(message.len, 1024);
    while (end < message.len and message[end] & 0xc0 == 0x80) end -= 1;
    return std.mem.sliceTo(message[0..end], '\n');
}

fn table(self: *App, panel: *Panel, area: Rect) void {
    const theme = ui.theme.global;
    const fg = theme.window_fg;
    const x = area.x + 14;
    const step = @max(29, ui.cairo.textSize() + 15);
    const ids = self.ids.items;
    var y = area.y + 34;
    self.rows.place(box(area.x + 1, y, area.w - 2, area.h - 36), step, ids.len, 62);
    defer self.rows.bar(panel);
    // Opening details shortens the viewport. Keep the clicked row in it.
    if (self.reveal_selection) {
        self.reveal_selection = false;
        if (self.selected) |id| if (std.mem.indexOfScalar(usize, ids, id)) |index| {
            if (index >= self.rows.offset + self.rows.page and self.rows.page > 0) {
                self.rows.offset = index + 1 - self.rows.page;
                self.following = false;
            }
        };
    }
    const w = area.w - 28 - self.rows.gutter();
    const show_process = self.filter.source != .applications or self.process.len == 0;
    const time_width: f32 = if (w >= 570) 108 else 79;
    const level_width: f32 = if (w >= 570) 124 else 86;
    const process_width = if (show_process) @min(209, w * 0.23) else 0;
    const level_x = x + time_width;
    const process_x = level_x + level_width;
    const message_x = process_x + process_width;
    const message_width = x + w - message_x;
    put(panel, style.rect(area, theme.app_bg, theme.app_divider, 8));
    panel.visual(box(area.x + 1, area.y + 1, area.w - 2, 32), .{ .rect = .{ .radius = 7, .color = theme.app_toolbar } });
    caption(panel, box(x, area.y, time_width, 33), tr("TIME"), fg);
    put(panel, style.icon(x + 44, area.y + 16, 12, .chevron_down, fg));
    caption(panel, box(level_x, area.y, level_width, 33), tr("LEVEL"), fg);
    if (show_process) caption(panel, box(process_x, area.y, process_width, 33), tr("PROCESS"), fg);
    caption(panel, box(message_x, area.y, message_width, 33), tr("MESSAGE"), fg);
    if (ids.len == 0) {
        const reason = if (self.invalid_regex) tr("Invalid regular expression") else self.problem orelse if (self.stream.count == 0) tr("No readable entries for this boot") else tr("No matching entries");
        put(panel, style.text(box(x, y + 6, w, 28), reason, if (self.invalid_regex) theme.danger else style.muted(), false));
    }
    for (ids[self.rows.offset..@min(ids.len, self.rows.offset + self.rows.page)]) |id| {
        const entry = self.stream.get(id).?;
        var cells: [4]Part = undefined;
        cells[0] = mono(box(x, y, time_width - 4, step), entry.stamp[11..], fg);
        cells[1] = style.text(box(level_x, y, level_width - 4, step), entry.level.label(), levelColor(entry.level), true);
        cells[2] = mono(box(message_x, y, message_width, step), preview(entry.message), fg);
        if (show_process) cells[3] = mono(box(process_x, y, process_width - 10, step), entry.process, fg);
        style.line(panel, box(area.x + 1, y, area.w - 2 - self.rows.gutter(), 1));
        panel.row(box(area.x + 1, y, area.w - 2 - self.rows.gutter(), step), panel.fmt("entry-{d}", .{id}), self.selected == id, cells[0..if (show_process) @as(usize, 4) else 3]);
        y += step;
    }
}

pub fn layout(self: *App, panel: *Panel) void {
    const side = std.math.clamp(panel.w * 0.18, 159, 213);
    const bottom = panel.h - 36;
    const right = panel.w - 16;
    var x = side + 16;
    navigation(self, panel, side, bottom);
    header(self, panel, x, right);
    const top = options(self, panel, x, 57, right - x);
    if (self.filter.source == .applications) {
        const width = std.math.clamp(panel.w * 0.182, 154, 231);
        applications(self, panel, box(x, top, width, bottom - top - 12));
        x += width + 13;
    } else self.apps = .{ .name = "apps-scroll" };
    const width = right - x;
    const y = controls(self, panel, box(x, top, width, bottom - top));
    var end = bottom - 12;
    if (self.stream.get(self.selected orelse std.math.maxInt(usize))) |entry| {
        const h = std.math.clamp(panel.h * 0.25, 132, 218);
        if (end - y > h + 82) {
            end -= h;
            details(self, panel, box(x, end, width, h), entry);
            end -= 12;
        } else self.details = .{ .name = "details-scroll" };
    } else self.details = .{ .name = "details-scroll" };
    table(self, panel, box(x, y, width, end - y));
    style.line(panel, box(0, bottom, panel.w, 1));
    if (panel.status.len == 0) {
        const count = panel.translated(kit.i18n.trn("{count} entry", "{count} entries", self.ids.items.len), .{ .count = self.ids.items.len });
        put(panel, style.text(box(16, bottom, 134, 35), count, ui.theme.global.window_fg, false));
        const status = if (self.problem) |reason| reason else if (self.stream.skipped != 0) panel.translated(tr("{count} skipped"), .{ .count = self.stream.skipped }) else if (self.path != null) self.path.? else if (self.filter.previous) tr("Previous boot") else if (!self.following) tr("Paused") else tr("Local time");
        var note = style.detail(box(153, bottom, right - 153, 35), status);
        note.kind.text.right_aligned = true;
        put(panel, note);
    }
}
