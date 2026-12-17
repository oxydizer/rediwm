//! What the theme editor shows: the panel's rows per tab, the scheme row and
//! tabs, the layout of the panes, the preview page drawn with the draft, and
//! painting. Methods of `App` (`app.zig`).
const std = @import("std");
const ui = @import("ui");
const i18n = @import("i18n");
const c = @import("c_gfx");
const theme_pack = @import("config").theme_pack;
const cairo = ui.cairo;
const theme = ui.theme;
const catalogue = ui.theme_catalogue;
const W = ui.layout.Widget;
const tr = i18n.tr;
const packs = @import("packs.zig");
const material = @import("material.zig");
const items = @import("items.zig");
const toml_view = @import("toml_view.zig");
const preview_session = @import("preview_session.zig");
const pages = @import("../widget_factory/pages.zig");
const gallery = @import("../widget_factory/gallery.zig");
const app = @import("app.zig");
const App = app.App;
const Tab = app.Tab;
const Prompt = app.Prompt;
const Action = app.Action;
const a = app.a;
const bar_height = app.bar_height;
const tabs_height = app.tabs_height;
const prompt_height = app.prompt_height;
const margin = app.margin;
const panel_share = app.panel_share;
const preview_delay_ms = app.preview_delay_ms;

pub fn buildPanel(self: *App, keep_scroll: bool) void {
    const panel = &self.panel;
    panel.begin(keep_scroll);
    self.fillPanel() catch |err| std.log.err("theme editor: cannot build the panel: {s}", .{@errorName(err)});
    panel.finish();
    self.panel_tab = self.tab;
    self.panel_item = self.item;
    self.rebuild_panel = false;
}

pub fn fillPanel(self: *App) !void {
    const panel = &self.panel;
    switch (self.tab) {
        .material => {
            const neumorphic = material.neumorphic(self.draft.tokens);
            try panel.heading(tr("Material"));
            try panel.note(tr("Flat keeps each item's shape, so switching back restores the relief."));
            try panel.custom(tr("Style"), &.{.{ .kind = .{ .segmented = .{ .owner = self, .id = @backingInt(Action.style), .labels = try panel.allocator().dupe([]const u8, &.{ tr("Flat"), tr("Neumorphic") }), .selected = @intFromBool(neumorphic), .on_change = App.onIndex } }, .width = .{ .fixed = 240 }, .height = .{ .fixed = 30 } }});
            try panel.heading(tr("Light"));
            for (material.keys[0..3]) |key| try panel.token(key);
            try panel.custom(tr("Shadow colours"), &.{.{ .kind = .{ .button = .{ .label = tr("Derive from surface"), .owner = self, .id = @backingInt(Action.derive), .on_click = App.onClick } }, .width = .{ .fixed = 200 }, .height = .{ .fixed = 32 } }});
            for (material.keys[3..5]) |key| try panel.token(key);
            try panel.heading(tr("Finishing"));
            for (material.keys[5..9]) |key| try panel.token(key);
            try panel.heading(tr("Window shadow"));
            for (material.keys[9..]) |key| try panel.token(key);
        },
        .item => {
            const groups = std.enums.values(catalogue.Group);
            const titles = try panel.allocator().alloc([]const u8, groups.len);
            for (titles, groups) |*title, group| title.* = group.title();
            try panel.custom(tr("Item"), &.{.{ .kind = .{ .select = .{ .owner = self, .id = @backingInt(Action.item), .labels = titles, .selected = @backingInt(self.item), .on_change = App.onIndex } }, .width = .{ .fixed = 280 }, .height = .{ .fixed = 32 } }});
            const item = items.of(self.item);
            for (item.keys) |key| try panel.token(key);
            try panel.custom("", &.{.{ .kind = .{ .button = .{ .label = if (self.more) tr("Fewer") else tr("More…"), .variant = .ghost, .owner = self, .id = @backingInt(Action.more), .on_click = App.onClick } }, .width = .{ .fixed = 120 }, .height = .{ .fixed = 32 } }});
            if (self.more) {
                var buf: [catalogue.entries.len][]const u8 = undefined;
                for (catalogue.keysOf(self.item, &buf)) |key| {
                    const listed = for (item.keys) |shown| {
                        if (std.mem.eql(u8, shown, key)) break true;
                    } else false;
                    if (!listed) try panel.token(key);
                }
            }
        },
        .all => {
            const query = std.mem.trim(u8, self.search.items, " ");
            for (std.enums.values(catalogue.Group)) |group| {
                var first = true;
                for (catalogue.entries) |entry| {
                    if (entry.group != group) continue;
                    if (query.len > 0 and std.ascii.findIgnoreCase(entry.key, query) == null and std.ascii.findIgnoreCase(entry.label, query) == null) continue;
                    if (first) try panel.heading(group.title());
                    first = false;
                    try panel.token(entry.key);
                }
            }
            if (panel.lines.items.len == 0) try panel.note(tr("No token matches the search."));
        },
        .toml => {},
    }
}

pub fn signature(self: *const App) u64 {
    var hash = std.hash.Wyhash.init(0);
    const flags = [_]bool{ self.draft.canUndo(), self.draft.canRedo(), self.unsaved(), self.session.running(), self.session.ready, self.toml.edited, self.more };
    hash.update(std.mem.asBytes(&flags));
    hash.update(std.mem.asBytes(&self.tab));
    hash.update(std.mem.asBytes(&self.prompt));
    hash.update(std.mem.asBytes(&self.selected));
    hash.update(std.mem.asBytes(&self.list.len));
    hash.update(std.mem.asBytes(&self.w));
    hash.update(self.status.items);
    if (self.source) |source| hash.update(std.mem.asBytes(&source.user_installed));
    return hash.final();
}

pub fn addChrome(self: *App, widget: W, box: gallery.Box) !void {
    try self.chrome_widgets.append(a, widget);
    try self.chrome_boxes.append(a, box);
}

pub fn buildChrome(self: *App) void {
    self.chrome.reset();
    self.chrome_widgets.clearRetainingCapacity();
    self.chrome_boxes.clearRetainingCapacity();
    _ = self.chrome_arena.reset(.retain_capacity);
    self.fillChrome() catch |err| std.log.err("theme editor: cannot build the toolbar: {s}", .{@errorName(err)});
    self.chrome_root = .{ .kind = .container, .children = self.chrome_widgets.items };
    self.chrome_root.linkParents();
    self.chrome_signature = self.signature();
    self.rebuild_chrome = false;
}

pub fn button(self: *App, label: []const u8, action: Action, variant: ui.widgets.button.Variant, enabled: bool) W {
    return .{ .kind = .{ .button = .{ .label = label, .variant = variant, .owner = self, .id = @backingInt(action), .on_click = App.onClick, .state = if (enabled) .idle else .disabled } } };
}

pub fn fillChrome(self: *App) !void {
    const ca = self.chrome_arena.allocator();
    const width: f32 = @floatFromInt(self.w);
    const y = (bar_height - 34) / 2;
    var x: f32 = margin;
    try self.addChrome(.{ .kind = .{ .select = .{ .owner = self, .id = @backingInt(Action.scheme), .labels = self.labels, .selected = self.selected, .on_change = App.onIndex } } }, .{ .x = x, .y = y, .w = 280, .h = 34 });
    x += 292;
    const user = if (self.source) |source| source.user_installed else false;
    const buttons = [_]struct { []const u8, Action, ui.widgets.button.Variant, bool, f32 }{
        // A built-in or system pack is saved under a new name.
        .{ if (user) tr("Save") else tr("Save…"), .save, .primary, self.unsaved() or !user, 90 },
        .{ tr("Save As…"), .save_as, .secondary, true, 110 },
        .{ tr("Delete"), .delete, .secondary, user, 90 },
        .{ tr("Undo"), .undo, .ghost, self.draft.canUndo(), 80 },
        .{ tr("Redo"), .redo, .ghost, self.draft.canRedo(), 80 },
    };
    for (buttons) |spec| {
        var widget = self.button(spec[0], spec[1], spec[2], spec[3]);
        if (spec[1] == .delete) widget.kind.button.destructive = true;
        try self.addChrome(widget, .{ .x = x, .y = y, .w = spec[4], .h = 34 });
        x += spec[4] + 8;
    }
    const preview_label = if (self.session.running()) tr("Stop preview") else tr("Preview session");
    try self.addChrome(self.button(preview_label, .preview, .secondary, true), .{ .x = @max(x, width - margin - 170), .y = y, .w = 170, .h = 34 });

    const tabs_y = bar_height + (tabs_height - 32) / 2;
    try self.addChrome(.{ .kind = .{ .segmented = .{ .owner = self, .id = @backingInt(Action.tab), .labels = try ca.dupe([]const u8, &.{ tr("Material"), tr("Item"), tr("All tokens"), tr("TOML") }), .selected = @backingInt(self.tab), .on_change = App.onIndex } } }, .{ .x = margin, .y = tabs_y, .w = 440, .h = 32 });
    if (self.tab == .all) {
        const value = try ca.dupe(u8, self.search.items);
        try self.addChrome(.{ .kind = .{ .text_input = .{ .owner = self, .id = @backingInt(Action.search), .placeholder = tr("Search tokens"), .value = value, .cursor_pos = value.len, .on_change = App.onText, .field = .{ .leading_icon = .search } } } }, .{ .x = margin + 456, .y = tabs_y, .w = 240, .h = 32 });
    }
    if (self.tab == .toml) {
        try self.addChrome(self.button(tr("Apply"), .toml_apply, .primary, self.toml.edited), .{ .x = margin + 456, .y = tabs_y, .w = 90, .h = 32 });
        try self.addChrome(self.button(tr("Revert"), .toml_revert, .secondary, self.toml.edited), .{ .x = margin + 554, .y = tabs_y, .w = 90, .h = 32 });
    }

    if (self.prompt != .none) {
        const py = bar_height + tabs_height + (prompt_height - 32) / 2;
        var px: f32 = margin + 300;
        if (self.prompt == .save_as) {
            const value = try ca.dupe(u8, self.prompt_name.items);
            try self.addChrome(.{ .kind = .{ .text_input = .{ .owner = self, .id = @backingInt(Action.prompt_name), .placeholder = tr("Name"), .value = value, .cursor_pos = value.len, .on_change = App.onText } } }, .{ .x = margin + 120, .y = py, .w = 260, .h = 32 });
            px = margin + 392 + 230;
        }
        const confirm = switch (self.prompt) {
            .save_as => tr("Save"),
            .delete => tr("Delete"),
            .discard, .close => tr("Discard"),
            .none => unreachable,
        };
        var confirm_button = self.button(confirm, .prompt_confirm, .primary, true);
        if (self.prompt != .save_as) confirm_button.kind.button.destructive = true;
        try self.addChrome(confirm_button, .{ .x = px, .y = py, .w = 100, .h = 32 });
        try self.addChrome(self.button(tr("Cancel"), .prompt_cancel, .secondary, true), .{ .x = px + 108, .y = py, .w = 100, .h = 32 });
    }
}

pub fn promptText(self: *const App, buf: []u8) []const u8 {
    return switch (self.prompt) {
        .none => "",
        .save_as => tr("Save as"),
        .delete => std.fmt.bufPrint(buf, "{s} “{s}”? {s}", .{ tr("Delete"), if (self.source) |source| source.meta.name else "", tr("This cannot be undone.") }) catch "",
        .discard => tr("Discard the changes to this theme?"),
        .close => tr("Close without saving the changes to this theme?"),
    };
}

pub fn top(self: *const App) f32 {
    return bar_height + tabs_height + if (self.prompt != .none) prompt_height else 0;
}

pub fn panelBox(self: *const App) gallery.Box {
    const width: f32 = @floatFromInt(self.w);
    const height: f32 = @floatFromInt(self.h);
    const y = self.top();
    return .{ .x = margin, .y = y, .w = @max(420, width * panel_share) - margin, .h = height - y };
}

pub fn previewBox(self: *const App) gallery.Box {
    const left = self.panelBox();
    const x = left.x + left.w + margin;
    const width: f32 = @floatFromInt(self.w);
    const height: f32 = @floatFromInt(self.h);
    return .{ .x = x, .y = left.y, .w = @max(0, width - x), .h = height - left.y };
}

pub fn ensure(self: *App) void {
    if (self.rebuild_panel or !self.panel.built) self.buildPanel(self.panel_tab == self.tab and self.panel_item == self.item);
    if (self.rebuild_chrome or self.signature() != self.chrome_signature) {
        // Keep a field being typed into: only its own text changed.
        if (self.chrome.focused == null or self.rebuild_chrome) self.buildChrome();
    }
    if (self.tab == .toml and self.toml_revision != self.draft.revision) {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(a);
        if (self.source) |source| self.packText(&text, source.meta, source.root) catch {};
        self.toml.set(text.items, false);
        self.toml_revision = self.draft.revision;
    }
}

pub fn layout(self: *App) void {
    for (self.chrome_widgets.items, self.chrome_boxes.items) |*widget, box| {
        ui.measure.measure(widget, box.w, box.h);
        ui.arrange.arrange(widget, box.x, box.y, box.w, box.h);
    }
    const width: f32 = @floatFromInt(self.w);
    const height: f32 = @floatFromInt(self.h);
    self.chrome_root.computed_x = 0;
    self.chrome_root.computed_y = 0;
    self.chrome_root.computed_width = width;
    self.chrome_root.computed_height = height;
    if (self.tab != .toml) {
        const box = self.panelBox();
        _ = self.panel.arrange(box.x, box.y, box.w, box.h);
    }
    self.layoutPreview();
}

pub fn previewPage(self: *const App) pages.Id {
    return switch (self.tab) {
        .material => .relief,
        .item => items.of(self.item).preview orelse .buttons,
        .all => if (catalogue.find(self.panel.last_key)) |entry| items.of(entry.group).preview orelse .relief else .relief,
        .toml => .buttons,
    };
}

pub fn previewTheme(self: *const App) theme.Theme {
    return self.draft.tokens.forApp();
}

pub fn layoutPreview(self: *App) void {
    const id = self.previewPage();
    const busy = self.preview_input.pressed != null or self.preview_input.slider_drag != null or self.preview_input.focused != null;
    if (self.preview_page == null or self.preview_id != id or (self.preview_revision != self.draft.revision and !busy)) {
        self.preview_input.reset();
        self.preview_page = null;
        _ = self.preview_arena.reset(.retain_capacity);
        if (self.preview_id != id) self.preview_scroll = 0;
        // Pages read the theme while they are built (label colours).
        const saved = self.lendDraft();
        defer self.unlendDraft(saved);
        self.preview_page = pages.build(self.preview_arena.allocator(), id, theme.global) catch null;
        self.preview_id = id;
        self.preview_revision = self.draft.revision;
    }
    const page = self.preview_page orelse return;
    const box = self.previewContent();
    // Text is measured in the draft's fonts.
    const saved = self.lendDraft();
    defer self.unlendDraft(saved);
    const height = page.arrange(box.x, box.y, box.w, box.h, self.preview_scroll);
    const limit = @max(0, height - box.h);
    if (self.preview_scroll > limit) {
        self.preview_scroll = limit;
        _ = page.arrange(box.x, box.y, box.w, box.h, self.preview_scroll);
    }
}

pub fn previewContent(self: *const App) gallery.Box {
    const box = self.previewBox();
    // The Material tab has the light dial above the page.
    const dial: f32 = if (self.tab == .material) dial_band else 0;
    return .{ .x = box.x + 16, .y = box.y + 48 + dial, .w = @max(0, box.w - margin - 32), .h = @max(0, box.h - margin - 56 - dial) };
}

/// Height of the band holding the light dial.
const dial_band: f32 = 84;

/// The light dial's centre and radius, in the Material tab's preview card.
pub fn dialGeometry(self: *const App) struct { x: f32, y: f32, radius: f32 } {
    const box = self.previewBox();
    return .{ .x = box.x + 16 + 34, .y = box.y + 48 + 36, .radius = 30 };
}

/// Makes the draft the global theme and its families the preferred fonts,
/// for the preview page (widgets read both as they build, measure and
/// paint). Returns what to give back to `unlendDraft`.
pub fn lendDraft(self: *const App) theme.Theme {
    const saved = theme.global;
    theme.global = self.previewTheme();
    if (!std.mem.eql(u8, saved.font, theme.global.font) or !std.mem.eql(u8, saved.mono_font, theme.global.mono_font))
        ui.text.setPreferredFamilies(theme.global.font, theme.global.mono_font);
    return saved;
}

pub fn unlendDraft(self: *const App, saved: theme.Theme) void {
    _ = self;
    const lent = theme.global;
    theme.global = saved;
    if (!std.mem.eql(u8, saved.font, lent.font) or !std.mem.eql(u8, saved.mono_font, lent.mono_font))
        ui.text.setPreferredFamilies(saved.font, saved.mono_font);
}

/// The light dial: a ring, the light as a dot on it and a hand from the
/// centre, the angle beside it. Drawn in the draft's colours on its card.
pub fn paintDial(self: *const App, cr: *c.cairo_t, draft_theme: theme.Theme) void {
    const dial = self.dialGeometry();
    const angle = std.math.degreesToRadians(self.draft.tokens.relief_light_angle);
    const tip_x = dial.x + dial.radius * @cos(angle);
    const tip_y = dial.y - dial.radius * @sin(angle);
    c.cairo_new_path(cr);
    c.cairo_arc(cr, dial.x, dial.y, dial.radius, 0, 2 * std.math.pi);
    cairo.setSource(cr, draft_theme.field_bg);
    c.cairo_fill_preserve(cr);
    cairo.setSource(cr, if (self.dial_drag) draft_theme.accent else draft_theme.window_dim);
    c.cairo_set_line_width(cr, 1.5);
    c.cairo_stroke(cr);
    c.cairo_move_to(cr, dial.x, dial.y);
    c.cairo_line_to(cr, tip_x, tip_y);
    cairo.setSource(cr, draft_theme.window_fg);
    c.cairo_set_line_width(cr, 2);
    c.cairo_stroke(cr);
    c.cairo_arc(cr, tip_x, tip_y, 6, 0, 2 * std.math.pi);
    cairo.setSource(cr, draft_theme.accent);
    c.cairo_fill(cr);
    var buf: [64]u8 = undefined;
    cairo.setSource(cr, draft_theme.window_fg);
    cairo.drawText(cr, std.fmt.bufPrint(&buf, "{s} {d}°", .{ tr("Light from"), @round(self.draft.tokens.relief_light_angle) }) catch "", dial.x + dial.radius + 18, dial.y - 2, draft_theme.app_text_size, true);
    cairo.setSource(cr, draft_theme.window_dim);
    cairo.drawText(cr, tr("Drag the dot; the samples below follow."), dial.x + dial.radius + 18, dial.y + 18, draft_theme.app_status_size, false);
}

pub fn inPreview(self: *const App, x: f32, y: f32) bool {
    const box = self.previewContent();
    return x >= box.x and x < box.x + box.w and y >= box.y and y < box.y + box.h;
}

pub fn inPanel(self: *const App, x: f32, y: f32) bool {
    const box = self.panelBox();
    return x >= box.x - margin and x < box.x + box.w and y >= box.y;
}

pub fn render(self: *App, cr: *c.cairo_t) void {
    self.ensure();
    self.layout();
    const pal = theme.global;
    const width: f32 = @floatFromInt(self.w);
    const height: f32 = @floatFromInt(self.h);
    cairo.setSource(cr, pal.app_bg);
    c.cairo_set_operator(cr, c.CAIRO_OPERATOR_SOURCE);
    c.cairo_paint(cr);
    c.cairo_set_operator(cr, c.CAIRO_OPERATOR_OVER);
    // The bar and the prompt band.
    cairo.setSource(cr, pal.app_toolbar);
    c.cairo_rectangle(cr, 0, 0, width, bar_height);
    c.cairo_fill(cr);
    const status_x = margin + 456 + if (self.tab == .all) @as(f32, 256) else if (self.tab == .toml) @as(f32, 210) else 0;
    if (self.status.items.len > 0) {
        cairo.setSource(cr, if (self.status_error) pal.danger else pal.window_dim);
        cairo.drawText(cr, self.status.items, status_x, bar_height + tabs_height / 2 + 5, pal.app_status_size, false);
    }
    if (self.prompt != .none) {
        cairo.setSource(cr, pal.app_toolbar);
        c.cairo_rectangle(cr, 0, bar_height + tabs_height, width, prompt_height);
        c.cairo_fill(cr);
        var buf: [256]u8 = undefined;
        cairo.setSource(cr, pal.window_fg);
        cairo.drawText(cr, self.promptText(&buf), margin, bar_height + tabs_height + prompt_height / 2 + 5, pal.app_text_size, true);
        if (self.prompt == .save_as) {
            var id_buf: [64]u8 = undefined;
            const verdict = self.promptId(&id_buf);
            var line_buf: [160]u8 = undefined;
            const line = switch (verdict) {
                .ok => |id| std.fmt.bufPrint(&line_buf, "ID: {s}", .{id}) catch "",
                .bad => |why| why,
            };
            cairo.setSource(cr, if (verdict == .bad) pal.danger else pal.window_dim);
            cairo.drawText(cr, line, margin + 392, bar_height + tabs_height + prompt_height / 2 + 5, pal.app_status_size, false);
        }
    }
    // The preview pane: a surface in the draft's colours.
    const preview = self.previewBox();
    const draft_theme = self.previewTheme();
    if (preview.w > 0) {
        // A window-like card, so the draft reads apart from the editor.
        const card = .{ preview.x, preview.y + 4, preview.w - margin, preview.h - margin - 4 };
        cairo.roundedPath(cr, card[0], card[1], card[2], card[3], pal.radius_lg);
        cairo.setSource(cr, draft_theme.app_bg);
        c.cairo_fill_preserve(cr);
        cairo.setSource(cr, pal.app_divider);
        c.cairo_set_line_width(cr, 1);
        c.cairo_stroke(cr);
        cairo.setSource(cr, draft_theme.window_fg);
        const title = if (self.preview_page) |page| page.title else "";
        var title_buf: [128]u8 = undefined;
        cairo.drawText(cr, std.fmt.bufPrint(&title_buf, "{s} · {s}", .{ tr("Preview"), title }) catch title, preview.x + 16, preview.y + 32, draft_theme.settings_title_size, true);
        if (self.tab == .material) self.paintDial(cr, draft_theme);
    }
    if (self.tab == .toml) {
        const box = self.panelBox();
        cairo.setSource(cr, pal.field_bg);
        cairo.roundedPath(cr, box.x, box.y, box.w, box.h - margin, pal.field_radius);
        c.cairo_fill(cr);
        self.toml.paint(cr, .{ .x = box.x + 10, .y = box.y + 8, .w = box.w - 20, .h = box.h - margin - 16 }, pal);
    }

    const layer_value = cairo.Layer.begin(cr, .{ .x = 0, .y = 0, .w = width, .h = height }) orelse return;
    var layer = layer_value;
    const previous = ui.input.active_dispatcher;
    defer ui.input.active_dispatcher = previous;
    ui.input.active_dispatcher = &self.chrome;
    ui.paint.paint(&self.chrome_root, &layer.renderer);
    if (self.tab != .toml) {
        const box = self.panelBox();
        layer.renderer.clip = .{ .x = 0, .y = box.y, .w = box.x + box.w, .h = box.h };
        self.panel.paint(&layer.renderer);
        layer.renderer.clip = null;
    }
    if (self.preview_page) |page| {
        const box = self.previewContent();
        // Widgets read the global theme and fonts as they paint: lend them the draft.
        const saved = self.lendDraft();
        const saved_palette = layer.renderer.palette;
        defer {
            self.unlendDraft(saved);
            layer.renderer.palette = saved_palette;
        }
        layer.renderer.palette = draft_theme;
        layer.renderer.clip = .{ .x = box.x, .y = box.y, .w = box.w, .h = box.h };
        page.paint(&layer.renderer, &self.preview_input);
        layer.renderer.clip = null;
    }
    // Open dropdowns of the bar over everything else.
    ui.input.active_dispatcher = &self.chrome;
    for (self.chrome_widgets.items) |*widget| if (widget.kind == .select and widget.kind.select.open) ui.paint.paint(widget, &layer.renderer);
    layer.finish();
}
