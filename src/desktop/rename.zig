const i18n = @import("i18n");
const std = @import("std");
const c = @import("c_gfx");
const grid = @import("grid.zig");
const text = @import("ui").text;
const input = @import("ui").widgets.text_input;
const Widget = @import("ui").layout.Widget;
const shell_ui = @import("ui").cairo;
const ui_field = @import("ui").widgets.field;
const ui_button = @import("ui").widgets.button;
const ui_theme = @import("ui").theme;
const a = std.heap.c_allocator;
const Preedit = @import("ui").input.Preedit;
const Composed = @import("ui").composition.Composed;

pub const Geometry = struct {
    panel: grid.Rect,
    field: grid.Rect,
    confirm: grid.Rect,
    cancel: grid.Rect,

    pub fn init(icon: grid.Rect, desktop: grid.Grid) Geometry {
        const w = @min(236, @max(80, desktop.w - 8));
        const x = std.math.clamp(icon.x + @divTrunc(icon.w - w, 2), 4, @max(4, desktop.w - w - 4));
        const y = std.math.clamp(icon.y + 70, 4, @max(4, desktop.h - desktop.bottom - 48));
        return .{
            .panel = .{ .x = x, .y = y, .w = w, .h = 44 },
            .field = .{ .x = x + 6, .y = y + 6, .w = w - 70, .h = 32 },
            .confirm = .{ .x = x + w - 62, .y = y + 6, .w = 28, .h = 32 },
            .cancel = .{ .x = x + w - 34, .y = y + 6, .w = 28, .h = 32 },
        };
    }
};

const selection = @import("ui").text_selection;
const interaction = @import("ui").button_interaction;

pub const Editor = struct {
    buttons: [2]interaction.Control = @splat(.{}),
    field: Widget = .{ .kind = .{ .text_input = .{ .placeholder = "", .value = &.{}, .on_change = changed } } },
    scroll: f64 = 0,
    raster_scale: f32 = 1,
    selecting: bool = false,
    trace_phase: ?f32 = null,
    clicks: selection.ClickRun = .{},

    fn changed(_: ?*anyopaque, _: usize, _: []const u8) void {}
    pub fn deinit(self: *Editor) void {
        a.free(self.field.kind.text_input.value);
        self.* = .{};
    }
    pub fn begin(self: *Editor, name: []const u8, whole_name: bool) !void {
        const owned = try a.dupe(u8, name);
        self.deinit();
        const end = if (whole_name) name.len else @import("ui").text_selection.stemLength(name);
        self.field.kind.text_input.selection_mode = if (whole_name) .whole_name else .filename;
        self.field.kind.text_input.value = owned;
        self.field.kind.text_input.cursor_pos = end;
        self.field.kind.text_input.selection_anchor = 0;
    }
    pub fn value(self: *const Editor) []const u8 {
        return self.field.kind.text_input.value;
    }
    pub fn key(self: *Editor, sym: u32, utf8: []const u8, ctrl: bool, shift: bool) void {
        self.interrupt();
        switch (sym) {
            c.XKB_KEY_Left => input.moveCursorLeft(&self.field, shift),
            c.XKB_KEY_Right => input.moveCursorRight(&self.field, shift),
            c.XKB_KEY_Home => input.moveCursorHome(&self.field, shift),
            c.XKB_KEY_End => input.moveCursorEnd(&self.field, shift),
            c.XKB_KEY_BackSpace => input.backspace(a, &self.field) catch {},
            c.XKB_KEY_Delete => input.deleteForward(a, &self.field) catch {},
            else => {
                if (ctrl) {
                    if (sym == c.XKB_KEY_a or sym == c.XKB_KEY_A) input.selectAll(&self.field);
                } else if (utf8.len > 0 and utf8[0] >= 32) {
                    const data = self.field.kind.text_input;
                    const selected = data.selectedText().len;
                    if (data.value.len - selected + utf8.len <= 255) input.insertText(a, &self.field, utf8) catch {};
                }
            },
        }
    }
    pub fn interrupt(self: *Editor) void {
        self.clicks.reset();
        self.selecting = false;
    }
    /// The name as `preedit` is composed in it, null without a composition.
    fn composedView(self: *const Editor, preedit: *const Preedit, buffer: *[512]u8) ?Composed {
        return self.field.kind.text_input.composed(preedit, buffer);
    }
    /// `preedit` is what the field shows: the press lands on the composed
    /// text, and starts no drag, because that text goes away with it.
    pub fn press(self: *Editor, geometry: Geometry, x: f64, y: f64, now: i64, shift: bool, preedit: *const Preedit) void {
        var buffer: [512]u8 = undefined;
        const composed = self.composedView(preedit, &buffer);
        const shown = if (composed) |view| view.text else self.value();
        const target: f32 = @floatCast(x - (textArea(geometry).x - self.scroll));
        var pos = text.offsetAtX(shown, .manrope, font_size, self.raster_scale, target) catch return;
        const count = self.clicks.press(now, x, y, shift, selection.multi_click_ms, selection.multi_click_slop);
        const mode = self.field.kind.text_input.selection_mode;
        var hit = if (mode == .filename and count == 2)
            text.characterAtX(shown, .manrope, font_size, self.raster_scale, target) catch pos
        else pos;
        if (composed) |view| {
            pos = view.valueOffset(pos);
            hit = view.valueOffset(hit);
        }
        const decision = selection.decide(self.value(), mode, count, pos, hit, shift);
        input.applySelection(&self.field, decision);
        self.selecting = decision.startsDrag() and composed == null;
    }
    pub fn point(self: *Editor, geometry: Geometry, x: f64, extend: bool) void {
        const target = x - (textArea(geometry).x - self.scroll);
        const pos = text.offsetAtX(self.value(), .manrope, font_size, self.raster_scale, @floatCast(target)) catch return;
        input.setCursor(&self.field, pos, extend);
    }
    fn measure(self: *const Editor, value_: []const u8) f64 {
        return text.measureWidthF(value_, .manrope, font_size, self.raster_scale) catch 0;
    }

    pub fn stepButtons(self: *Editor, now: i64, g: Geometry, mx: f64, my: f64) interaction.Frame {
        var frame = interaction.Frame.init(now, rectOf(g.panel), mx, my);
        for ([_]grid.Rect{ g.confirm, g.cancel }, &self.buttons) |rect, *control| {
            frame.update(control, local(rect, g.panel), .ghost, .{});
        }
        return frame;
    }

    /// A popover card holding the shared field and ✓ / ✕ buttons.
    /// The caret as last scrolled, in desktop coordinates; where a composition
    /// starts while there is one.
    pub fn caretRect(self: *const Editor, geometry: Geometry, preedit: *const Preedit) shell_ui.Rect {
        const area = textArea(geometry);
        const data = self.field.kind.text_input;
        const composing = preedit.len > 0;
        const start = if (composing) (if (data.selection()) |range| range.start else data.cursor_pos) else data.cursor_pos;
        const at = self.measure(data.value[0..start]);
        return .{ .x = @floatCast(area.x + at - self.scroll), .y = area.y, .w = 1, .h = area.h };
    }

    /// `preedit` is an input method's composition, shown in place of
    /// the selection.
    pub fn draw(self: *Editor, cr: *c.cairo_t, g: Geometry, creating: bool, preedit: *const Preedit) void {
        const palette = ui_theme.shellPalette();
        const panel = g.panel;
        if (shell_ui.Layer.begin(cr, rectOf(panel))) |begun| {
            var layer = begun;
            const r = &layer.renderer;
            r.fillRect(0, 0, @floatFromInt(panel.w), @floatFromInt(panel.h), .{ .color = .{ palette.window_bg[0], palette.window_bg[1], palette.window_bg[2], 1 }, .radius = 12, .border_width = 1, .border_color = palette.border_hover });
            _ = ui_field.paintFrame(r, local(g.field, panel), .{}, .{ .focused = true, .trace_phase = self.trace_phase });
            for ([_]grid.Rect{ g.confirm, g.cancel }, 0..) |b, i| ui_button.paint(r, local(b, panel), .{
                .variant = .ghost,
                .icon = if (i == 0) .checkmark else .close,
                .icon_scale = 0.55,
                .label = if (i == 0) (if (creating) i18n.tr("Create") else i18n.tr("Rename")) else i18n.tr("Cancel"),
            }, self.buttons[i].state);
            layer.finish();
        }
        self.raster_scale = shell_ui.scaleOf(cr);
        const area = textArea(g);
        const data = self.field.kind.text_input;
        var buffer: [512]u8 = undefined;
        const composed = self.composedView(preedit, &buffer);
        const shown = if (composed) |view| view.text else data.value;
        const selected = if (composed == null) data.selection() else null;
        const caret = self.measure(shown[0..if (composed) |view| view.cursor else data.cursor_pos]);
        const visible = area.w - 2;
        self.scroll = std.math.clamp(self.scroll, @max(0, caret - visible + 1), caret);
        self.scroll = @min(self.scroll, @max(0, self.measure(shown) - visible + 1));
        self.scroll = @round(self.scroll * self.raster_scale) / self.raster_scale;
        const origin = area.x - self.scroll;
        const metrics = shell_ui.fontMetrics(cr, font_size);
        const ink = metrics.ascent + metrics.descent;
        const top = area.y + (area.h - ink) / 2;
        c.cairo_save(cr);
        defer c.cairo_restore(cr);
        c.cairo_rectangle(cr, area.x, area.y, area.w, area.h);
        c.cairo_clip(cr);
        if (selected) |range| {
            setSource(cr, palette.selectionColor());
            c.cairo_rectangle(cr, origin + self.measure(data.value[0..range.start]), top, self.measure(data.value[0..range.end]) - self.measure(data.value[0..range.start]), ink);
            c.cairo_fill(cr);
        }
        setSource(cr, palette.fg);
        shell_ui.drawText(cr, shown, origin, top + metrics.ascent, font_size, false);
        if (composed) |view| {
            const start = self.measure(shown[0..view.range.start]);
            setSource(cr, palette.accent);
            c.cairo_rectangle(cr, origin + start, top + ink - 1, self.measure(shown[0..view.range.end]) - start, 1);
            c.cairo_fill(cr);
        }
        if (selected == null) {
            setSource(cr, palette.caretColor());
            c.cairo_rectangle(cr, origin + caret, top, palette.caret_width, ink);
            c.cairo_fill(cr);
        }
    }
};

const font_size = 13;

/// Where the name runs inside the field, in desktop coordinates.
fn textArea(geometry: Geometry) ui_field.Rect {
    return ui_field.arrange(rectOf(geometry.field), .{}, ui_theme.shellPalette()).text;
}

fn rectOf(rect: grid.Rect) ui_field.Rect {
    return .{ .x = @floatFromInt(rect.x), .y = @floatFromInt(rect.y), .w = @floatFromInt(rect.w), .h = @floatFromInt(rect.h) };
}

fn local(rect: grid.Rect, origin: grid.Rect) ui_field.Rect {
    return .{ .x = @floatFromInt(rect.x - origin.x), .y = @floatFromInt(rect.y - origin.y), .w = @floatFromInt(rect.w), .h = @floatFromInt(rect.h) };
}

fn setSource(cr: *c.cairo_t, color: [4]f32) void {
    c.cairo_set_source_rgba(cr, color[0], color[1], color[2], color[3]);
}

test "rename selects a file stem, but whole dotfiles and folder names" {
    var editor = Editor{};
    defer editor.deinit();
    for ([_]struct { name: []const u8, folder: bool, selected: []const u8 }{
        .{ .name = "Project Brief.pdf", .folder = false, .selected = "Project Brief" },
        .{ .name = ".config", .folder = false, .selected = ".config" },
        .{ .name = "Folder.name", .folder = true, .selected = "Folder.name" },
        .{ .name = "archive.tar.gz", .folder = false, .selected = "archive" },
    }) |case| {
        try editor.begin(case.name, case.folder);
        try std.testing.expectEqualStrings(case.selected, editor.field.kind.text_input.selectedText());
    }
    try editor.begin("Résumé.txt", false);
    editor.key(0, "Café", false, false);
    try std.testing.expectEqualStrings("Café.txt", editor.value());
    editor.key(c.XKB_KEY_BackSpace, "", false, false);
    try std.testing.expectEqualStrings("Caf.txt", editor.value());
    editor.key(c.XKB_KEY_a, "", true, false);
    try std.testing.expectEqualStrings("Caf.txt", editor.value());
    editor.key(c.XKB_KEY_Right, "", false, false);
    editor.key(c.XKB_KEY_Left, "", false, true);
    editor.key(0, "T", false, false);
    try std.testing.expectEqualStrings("Caf.txT", editor.value());
}

test "rename controls fit within the usable desktop at grid edges" {
    const desktop = grid.Grid{ .w = 1280, .h = 720 };
    for ([_]grid.Cell{ .{}, .{ .col = desktop.cols() - 1, .row = desktop.rows() - 1 } }) |cell| {
        const g = Geometry.init(desktop.rect(cell), desktop);
        try std.testing.expect(g.panel.x >= 0 and g.panel.x + g.panel.w <= desktop.w);
        try std.testing.expect(g.panel.y >= 0 and g.panel.y + g.panel.h <= desktop.h - desktop.bottom);
        try std.testing.expect(g.field.x + g.field.w <= g.confirm.x);
        try std.testing.expect(g.confirm.x + g.confirm.w <= g.cancel.x);
    }
}
