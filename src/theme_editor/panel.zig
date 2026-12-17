//! A scrolling list of token controls, one row per token, built from the
//! catalogue (`Entry.kind` picks the control) and editing a `Draft`:
//!   colour           swatch + hex field
//!   optional colour  "own colour" switch + swatch + hex field ("inherit" when off)
//!   number           slider (min..slider_max, step) + exact field + unit
//!   boolean          switch
//!   relief           segmented raised / inset / flat
//!   text             field
//!   font rendering   dropdown
//! Headings, notes and the host's own widgets (with the host as their owner)
//! can sit between rows. A change goes straight to the draft and sets
//! `edited`; `refresh` then shows the draft's values without rebuilding, so a
//! drag or a focused field survives. Rebuild (`begin` … `finish`) when the
//! rows themselves change. Only depends on `ui`.
const std = @import("std");
const ui = @import("ui");
const i18n = @import("i18n");
const draft_mod = @import("draft.zig");
const catalogue = ui.theme_catalogue;
const theme = ui.theme;
const W = ui.layout.Widget;
const Draft = draft_mod.Draft;
const tr = i18n.tr;
const A = std.mem.Allocator;

pub const row_height: f32 = 36;
const label_width: f32 = 220;
const field_width: f32 = 104;
const number_field_width: f32 = 72;
const swatch_size: f32 = 26;

/// Which control of a token row a callback came from.
const Part = enum(u2) { main, field, inherit };

fn tokenId(index: usize, part: Part) usize {
    return index * 4 + @backingInt(part);
}

/// A row's widgets, kept to show new values.
const TokenRow = struct {
    index: usize,
    /// Its place in `Panel.lines`.
    line: usize,
    label: *W = undefined,
    main: ?*W = null,
    swatch: ?*W = null,
    field: ?*W = null,
    inherit: ?*W = null,
};

pub const Panel = struct {
    gpa: A,
    draft: *Draft,
    /// Owns the rows; reset by `begin`. Fields grow their text in it.
    arena: std.heap.ArenaAllocator,
    lines: std.ArrayList(W) = .empty,
    tokens: std.ArrayList(TokenRow) = .empty,
    root: W = .{ .kind = .container },
    dispatcher: ui.input.Dispatcher = .{},
    scroll: f32 = 0,
    content_height: f32 = 0,
    /// Set when a control changed the draft; the host clears it.
    edited: bool = false,
    /// A colour row's swatch was clicked: the host opens a picker for this
    /// catalogue entry next to `pick_anchor` (the swatch), then clears it.
    pick_request: ?usize = null,
    pick_anchor: ?*const W = null,
    /// The key last edited, for the host (the preview follows it).
    last_key: []const u8 = "",
    built: bool = false,

    pub fn init(gpa: A, draft: *Draft) Panel {
        return .{ .gpa = gpa, .draft = draft, .arena = .init(gpa) };
    }

    pub fn deinit(self: *Panel) void {
        self.dispatcher.reset();
        self.lines.deinit(self.gpa);
        self.tokens.deinit(self.gpa);
        self.arena.deinit();
    }

    /// Starts a new set of rows. `keep_scroll` keeps the scroll position.
    pub fn begin(self: *Panel, keep_scroll: bool) void {
        self.dispatcher.reset();
        self.pick_request = null;
        self.pick_anchor = null;
        self.root.children = &.{};
        self.lines.clearRetainingCapacity();
        self.tokens.clearRetainingCapacity();
        _ = self.arena.reset(.retain_capacity);
        if (!keep_scroll) self.scroll = 0;
        self.built = false;
    }

    pub fn allocator(self: *Panel) A {
        return self.arena.allocator();
    }

    pub fn heading(self: *Panel, content: []const u8) !void {
        const pal = theme.global;
        try self.lines.append(self.gpa, .{ .kind = .{ .text = .{ .content = content, .font_size = pal.settings_title_size, .weight = 600, .color = pal.window_fg } }, .height = .{ .fixed = 40 }, .padding = .{ .top = 12 } });
    }

    pub fn note(self: *Panel, content: []const u8) !void {
        const pal = theme.global;
        try self.lines.append(self.gpa, .{ .kind = .{ .text = .{ .content = content, .font_size = pal.settings_description_size, .color = pal.window_dim, .wrap = true } }, .height = .{ .fixed = 24 } });
    }

    /// A row of the host's own widgets (copied into the panel's arena),
    /// with `label` on the left like a token row.
    pub fn custom(self: *Panel, label: []const u8, widgets: []const W) !void {
        const children = try self.allocator().alloc(W, widgets.len + 1);
        children[0] = labelWidget(label);
        @memcpy(children[1..], widgets);
        try self.lines.append(self.gpa, rowOf(children));
    }

    /// A row for the token `key`; unknown keys are skipped.
    pub fn token(self: *Panel, key: []const u8) !void {
        const index = for (catalogue.entries, 0..) |entry, i| {
            if (std.mem.eql(u8, entry.key, key)) break i;
        } else return;
        const a = self.allocator();
        const entry = catalogue.entries[index];
        const tokens = self.draft.tokens;
        var children: std.ArrayList(W) = .empty;
        try children.append(a, labelWidget(entry.label));
        switch (entry.kind) {
            .color, .optional_color => {
                const value = draft_mod.colorOf(tokens, key);
                if (entry.kind == .optional_color) try children.append(a, .{ .kind = .{ .toggle = .{ .owner = self, .id = tokenId(index, .inherit), .on = value != null, .on_change = onInherit } }, .width = .{ .fixed = 46 }, .height = .{ .fixed = 26 } });
                try children.append(a, .{ .kind = .{ .swatch = .{ .owner = self, .id = tokenId(index, .main), .color = value orelse .{ 0, 0, 0, 0 }, .selected = false, .on_select = onSwatch } }, .width = .{ .fixed = swatch_size }, .height = .{ .fixed = swatch_size } });
                var hex_buf: [9]u8 = undefined;
                try children.append(a, try self.field(index, if (value) |v| draft_mod.hex(v, &hex_buf) else "", if (entry.kind == .optional_color) tr("inherit") else "#rrggbb", field_width));
            },
            .number => {
                const top = if (entry.slider_max > entry.min) entry.slider_max else entry.max;
                try children.append(a, .{ .kind = .{ .slider = .{ .owner = self, .id = tokenId(index, .main), .value = std.math.clamp(draft_mod.numberOf(tokens, key), entry.min, top), .min = entry.min, .max = top, .step = entry.step, .on_change = onSlider } }, .width = .{ .flex = 1 }, .height = .{ .fixed = 24 } });
                var buf: [32]u8 = undefined;
                try children.append(a, try self.field(index, numberText(&buf, draft_mod.numberOf(tokens, key)), "0", number_field_width));
                const unit = unitText(entry.unit);
                if (unit.len > 0) try children.append(a, .{ .kind = .{ .text = .{ .content = unit, .font_size = theme.global.app_status_size, .color = theme.global.window_dim } }, .width = .{ .fixed = 30 } });
            },
            .boolean => try children.append(a, .{ .kind = .{ .toggle = .{ .owner = self, .id = tokenId(index, .main), .on = draft_mod.booleanOf(tokens, key), .on_change = onToggle } }, .width = .{ .fixed = 46 }, .height = .{ .fixed = 26 } }),
            .relief => try children.append(a, .{ .kind = .{ .segmented = .{ .owner = self, .id = tokenId(index, .main), .labels = try a.dupe([]const u8, &.{ tr("Raised"), tr("Inset"), tr("Flat") }), .selected = reliefIndex(draft_mod.reliefOf(tokens, key)), .on_change = onRelief } }, .width = .{ .fixed = 230 }, .height = .{ .fixed = 30 } }),
            .text => try children.append(a, try self.field(index, draft_mod.textOf(tokens, key), "", 0)),
            .font_rendering => {
                const names = std.meta.fieldNames(theme.FontRendering);
                try children.append(a, .{ .kind = .{ .select = .{ .owner = self, .id = tokenId(index, .main), .labels = try a.dupe([]const u8, names), .selected = @backingInt(tokens.font_rendering), .on_change = onSelect } }, .width = .{ .fixed = 200 }, .height = .{ .fixed = 32 } });
            },
        }
        try self.tokens.append(self.gpa, .{ .index = index, .line = self.lines.items.len });
        try self.lines.append(self.gpa, rowOf(try children.toOwnedSlice(a)));
    }

    fn field(self: *Panel, index: usize, value: []const u8, placeholder: []const u8, width: f32) !W {
        const a = self.allocator();
        const owned = try a.dupe(u8, value);
        return .{ .kind = .{ .text_input = .{ .owner = self, .id = tokenId(index, .field), .placeholder = placeholder, .value = owned, .cursor_pos = owned.len, .on_change = onField } }, .width = if (width > 0) .{ .fixed = width } else .{ .flex = 1 }, .height = .{ .fixed = 30 } };
    }

    /// Ends a set of rows: links the tree and finds each row's controls.
    pub fn finish(self: *Panel) void {
        self.root = .{ .kind = .container, .direction = .column, .children = self.lines.items };
        self.root.linkParents();
        for (self.tokens.items) |*ref| {
            const children = self.lines.items[ref.line].children;
            ref.label = &children[0];
            for (children[1..]) |*child| switch (child.kind) {
                .swatch => ref.swatch = child,
                .text_input => ref.field = child,
                .toggle => |data| if (data.id % 4 == @backingInt(Part.inherit)) {
                    ref.inherit = child;
                } else {
                    ref.main = child;
                },
                .slider, .segmented, .select => ref.main = child,
                else => {},
            };
        }
        self.built = true;
        self.refresh();
    }

    /// Shows the draft's current values (and which tokens changed) in the
    /// rows, leaving the focused field's text alone.
    pub fn refresh(self: *Panel) void {
        const a = self.allocator();
        const tokens = self.draft.tokens;
        for (self.tokens.items) |ref| {
            const entry = catalogue.entries[ref.index];
            ref.label.kind.text.content = if (self.draft.modified(entry.key)) (std.fmt.allocPrint(a, "{s}  •", .{entry.label}) catch entry.label) else entry.label;
            ref.label.kind.text.color = theme.global.window_fg;
            var text_buf: [32]u8 = undefined;
            var hex_buf: [9]u8 = undefined;
            var shown: ?[]const u8 = null;
            switch (entry.kind) {
                .color, .optional_color => {
                    const value = draft_mod.colorOf(tokens, entry.key);
                    if (ref.swatch) |swatch| swatch.kind.swatch.color = value orelse .{ 0, 0, 0, 0 };
                    if (ref.inherit) |toggle| toggle.kind.toggle.on = value != null;
                    shown = if (value) |v| draft_mod.hex(v, &hex_buf) else "";
                },
                .number => {
                    const value = draft_mod.numberOf(tokens, entry.key);
                    if (ref.main) |slider| if (self.dispatcher.slider_drag != slider) {
                        slider.kind.slider.value = std.math.clamp(value, slider.kind.slider.min, slider.kind.slider.max);
                    };
                    shown = numberText(&text_buf, value);
                },
                .boolean => if (ref.main) |toggle| {
                    toggle.kind.toggle.on = draft_mod.booleanOf(tokens, entry.key);
                },
                .relief => if (ref.main) |segmented| {
                    segmented.kind.segmented.selected = reliefIndex(draft_mod.reliefOf(tokens, entry.key));
                },
                .text => shown = draft_mod.textOf(tokens, entry.key),
                .font_rendering => if (ref.main) |select| {
                    select.kind.select.selected = @backingInt(tokens.font_rendering);
                },
            }
            if (shown) |value| if (ref.field) |widget| if (self.dispatcher.focused != widget and !std.mem.eql(u8, widget.kind.text_input.value, value)) {
                const owned = a.dupe(u8, value) catch continue;
                widget.kind.text_input.value = owned;
                widget.kind.text_input.cursor_pos = owned.len;
                widget.kind.text_input.selection_anchor = null;
            };
        }
        for (self.lines.items) |*line| line.markPaintDirty();
    }

    /// Lays the rows out in (`x`, `y`, `w`, `h`), scrolled. Returns the
    /// content height.
    pub fn arrange(self: *Panel, x: f32, y: f32, w: f32, h: f32) f32 {
        self.root.computed_x = x;
        self.root.computed_y = y;
        self.root.computed_width = w;
        self.root.computed_height = h;
        var top: f32 = 0;
        for (self.lines.items) |*line| {
            const line_h: f32 = switch (line.height) {
                .fixed => |value| value,
                else => row_height,
            };
            ui.measure.measure(line, w, line_h);
            ui.arrange.arrange(line, x, y + top - self.scroll, w, line_h);
            top += line_h + 4;
        }
        self.content_height = top;
        const limit = @max(0, top - h);
        if (self.scroll > limit) {
            self.scroll = limit;
            return self.arrange(x, y, w, h);
        }
        return top;
    }

    pub fn paint(self: *Panel, renderer: *ui.paint.Renderer) void {
        const previous = ui.input.active_dispatcher;
        defer ui.input.active_dispatcher = previous;
        ui.input.active_dispatcher = &self.dispatcher;
        // Open dropdowns last, so later rows do not cover their lists.
        for ([_]bool{ false, true }) |open_pass| for (self.lines.items) |*line| {
            if (hasOpenSelect(line) == open_pass) ui.paint.paint(line, renderer);
        };
    }

    // ---- Callbacks: the widget already holds the new value.

    fn ofOwner(owner: ?*anyopaque) *Panel {
        return @ptrCast(@alignCast(owner.?));
    }

    fn apply(self: *Panel, index: usize) void {
        self.edited = true;
        self.last_key = catalogue.entries[index].key;
    }

    fn onSwatch(owner: ?*anyopaque, id: usize, _: [4]f32) void {
        const self = ofOwner(owner);
        const index = id / 4;
        self.pick_request = index;
        for (self.tokens.items) |ref| if (ref.index == index) {
            self.pick_anchor = ref.swatch;
        };
    }

    fn onInherit(owner: ?*anyopaque, id: usize, on: bool) void {
        const self = ofOwner(owner);
        const index = id / 4;
        const key = catalogue.entries[index].key;
        const now = ui.anim.nowMs();
        if (!on) {
            self.draft.inherit(key, now);
        } else {
            // Start from what the token followed: the accent.
            self.draft.setColor(key, self.draft.tokens.accent, now);
        }
        self.apply(index);
    }

    fn onSlider(owner: ?*anyopaque, id: usize, value: f32) void {
        const self = ofOwner(owner);
        self.draft.setNumber(catalogue.entries[id / 4].key, value, ui.anim.nowMs());
        self.apply(id / 4);
    }

    fn onToggle(owner: ?*anyopaque, id: usize, on: bool) void {
        const self = ofOwner(owner);
        self.draft.setBool(catalogue.entries[id / 4].key, on, ui.anim.nowMs());
        self.apply(id / 4);
    }

    fn onRelief(owner: ?*anyopaque, id: usize, index: usize) void {
        const self = ofOwner(owner);
        const shapes = [_]theme.Relief{ .raised, .inset, .flat };
        self.draft.setRelief(catalogue.entries[id / 4].key, shapes[@min(index, 2)], ui.anim.nowMs());
        self.apply(id / 4);
    }

    fn onSelect(owner: ?*anyopaque, id: usize, index: usize) void {
        const self = ofOwner(owner);
        const values = std.enums.values(theme.FontRendering);
        if (index < values.len) self.draft.setFontRendering(values[index], ui.anim.nowMs());
        self.apply(id / 4);
    }

    /// Typed text applies as soon as it is a valid value.
    fn onField(owner: ?*anyopaque, id: usize, value: []const u8) void {
        const self = ofOwner(owner);
        const index = id / 4;
        const entry = catalogue.entries[index];
        const now = ui.anim.nowMs();
        switch (entry.kind) {
            .color, .optional_color => {
                const trimmed = std.mem.trim(u8, value, " \t");
                if (entry.kind == .optional_color and (trimmed.len == 0 or std.mem.eql(u8, trimmed, "inherit"))) {
                    self.draft.inherit(entry.key, now);
                } else self.draft.setColor(entry.key, draft_mod.parseColor(trimmed) orelse return, now);
            },
            .number => {
                const number = std.fmt.parseFloat(f32, std.mem.trim(u8, value, " \t")) catch return;
                if (number < entry.min or number > entry.max) return;
                self.draft.setNumber(entry.key, number, now);
            },
            .text => {
                if (std.mem.indexOfAny(u8, value, "\"\n\\") != null) return;
                var buf: [512]u8 = undefined;
                const quoted = std.fmt.bufPrint(&buf, "\"{s}\"", .{value}) catch return;
                self.draft.setText(entry.key, quoted, now) catch return;
            },
            else => return,
        }
        self.apply(index);
    }
};

fn labelWidget(content: []const u8) W {
    return .{ .kind = .{ .text = .{ .content = content, .font_size = theme.global.app_text_size, .color = theme.global.window_fg } }, .width = .{ .fixed = label_width } };
}

fn rowOf(children: []W) W {
    return .{ .kind = .container, .direction = .row, .@"align" = .center, .gap = 10, .children = children, .height = .{ .fixed = row_height }, .padding = .{ .right = 6 } };
}

fn hasOpenSelect(widget: *const W) bool {
    if (widget.kind == .select and widget.kind.select.open) return true;
    for (widget.children) |*child| if (hasOpenSelect(child)) return true;
    return false;
}

fn reliefIndex(value: theme.Relief) usize {
    return switch (value) {
        .raised => 0,
        .inset => 1,
        .flat => 2,
    };
}

fn numberText(buf: *[32]u8, value: f32) []const u8 {
    return std.fmt.bufPrint(buf, "{d}", .{@round(value * 1000) / 1000}) catch "";
}

fn unitText(unit: catalogue.Unit) []const u8 {
    return switch (unit) {
        .none, .fraction, .factor => "",
        .px => "px",
        .ms => "ms",
        .degrees => "°",
        .percent => "%",
    };
}

test "rows edit the draft and show its new values without a rebuild" {
    var draft = Draft.init(std.testing.allocator);
    defer draft.deinit();
    draft.reset(.{});
    var panel = Panel.init(std.testing.allocator, &draft);
    defer panel.deinit();
    panel.begin(false);
    try panel.heading("Material");
    for ([_][]const u8{ "relief_depth", "accent", "shell_accent", "toggle_shaded", "button_relief", "font", "font_rendering" }) |key| try panel.token(key);
    panel.finish();
    try std.testing.expectEqual(@as(usize, 7), panel.tokens.items.len);
    _ = panel.arrange(0, 0, 700, 400);
    // A slider change reaches the draft and the exact field.
    const depth = panel.tokens.items[0];
    Panel.onSlider(&panel, depth.main.?.kind.slider.id, 2.5);
    try std.testing.expect(panel.edited);
    try std.testing.expectEqual(@as(f32, 2.5), draft.tokens.relief_depth);
    panel.refresh();
    try std.testing.expectEqualStrings("2.5", depth.field.?.kind.text_input.value);
    try std.testing.expect(std.mem.endsWith(u8, depth.label.kind.text.content, "•"));
    // Typing a colour applies once it parses.
    const accent = panel.tokens.items[1];
    Panel.onField(&panel, accent.field.?.kind.text_input.id, "#ff00");
    try std.testing.expect(!draft.modified("accent"));
    Panel.onField(&panel, accent.field.?.kind.text_input.id, "#ff0000");
    try std.testing.expect(std.meta.eql(draft.tokens.accent, [4]f32{ 1, 0, 0, 1 }));
    panel.refresh();
    try std.testing.expect(std.meta.eql(accent.swatch.?.kind.swatch.color, [4]f32{ 1, 0, 0, 1 }));
    // An optional colour switches between inherit and its own colour.
    const shell = panel.tokens.items[2];
    try std.testing.expect(shell.inherit != null);
    Panel.onInherit(&panel, shell.inherit.?.kind.toggle.id, true);
    try std.testing.expect(draft.tokens.shell_accent != null);
    Panel.onField(&panel, shell.field.?.kind.text_input.id, "inherit");
    try std.testing.expect(draft.tokens.shell_accent == null);
    Panel.onRelief(&panel, panel.tokens.items[4].main.?.kind.segmented.id, 1);
    try std.testing.expectEqual(theme.Relief.inset, draft.tokens.button_relief);
    Panel.onField(&panel, panel.tokens.items[5].field.?.kind.text_input.id, "Noto Sans");
    try std.testing.expectEqualStrings("Noto Sans", draft.tokens.font);
    // Undo shows in the rows after a refresh.
    while (draft.undo()) {}
    panel.refresh();
    try std.testing.expectEqual(@as(usize, 2), panel.tokens.items[4].main.?.kind.segmented.selected);
    try std.testing.expectEqualStrings("0", depth.field.?.kind.text_input.value);
}
