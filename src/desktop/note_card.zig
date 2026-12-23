//! Geometry, editing and appearance of a desktop sticky note. The board
//! supplies note-local pointer coordinates and owns focus and the grab.
const std = @import("std");
const ui = @import("ui");
const c = @import("c_gfx");
const i18n = @import("i18n");
const cairo = ui.cairo;
const area = ui.text_area_paint;
const Editor = @import("../files/editor.zig").Editor;
const Preedit = ui.input.Preedit;
const store = @import("note_store.zig");
const Rect = ui.window_chrome.Rect;
const a = std.heap.c_allocator;
const nowMs = @import("app.zig").nowMs;

pub const shadow: i32 = 12;
pub const min_width: i32 = 176;
pub const min_height: i32 = 100;
pub const Field = enum { title, body };
pub const Hit = enum { none, header, dot, title, body, pin, close };

const Geometry = struct {
    panel: Rect,
    header: Rect,
    dot: Rect,
    radius: f32,
    title: Rect,
    pin: Rect,
    close: Rect,
    body: area.Rect,

    fn init(w: i32, h: i32) Geometry {
        const bar = @min(30, h);
        const side = @min(26, bar);
        const close_x = w - 8 - side;
        const pin_x = close_x - side - 4;
        const button_y = @divTrunc(bar - side, 2);
        const text_top = bar + 8;
        const padding = 10;
        return .{
            .panel = .{ .x = 0, .y = 0, .w = w, .h = h },
            .radius = @min(ui.theme.global.radius_lg, @as(f32, @floatFromInt(@min(w, h))) / 2),
            .dot = .{ .x = 8, .y = button_y, .w = side, .h = side },
            .header = .{ .x = 0, .y = 0, .w = w, .h = bar },
            .title = .{ .x = 36, .y = 0, .w = @max(1, pin_x - 42), .h = bar },
            .pin = .{ .x = pin_x, .y = button_y, .w = side, .h = side },
            .close = .{ .x = close_x, .y = button_y, .w = side, .h = side },
            .body = .{ .x = padding, .y = @floatFromInt(text_top), .w = @floatFromInt(@max(1, w - 2 * padding)), .h = @floatFromInt(@max(1, h - text_top - 6)) },
        };
    }
};

pub fn hit(w: i32, h: i32, x: f64, y: f64) Hit {
    const geo = Geometry.init(w, h);
    if (!geo.panel.contains(x, y)) return .none;
    if (!geo.header.contains(x, y)) return .body;
    if (geo.dot.contains(x, y)) return .dot;
    if (geo.pin.contains(x, y)) return .pin;
    if (geo.close.contains(x, y)) return .close;
    if (geo.title.contains(x, y)) return .title;
    return .header;
}

fn measureFor(field: Field, scale: f32) area.ScaledFont {
    return .{
        .font = if (field == .title) .manrope_bold else .mono,
        .size = if (field == .title) ui.theme.global.title_size else cairo.textSize(),
        .scale = scale,
    };
}

const composed_limit = store.body_limit + @sizeOf(@FieldType(Preedit, "buffer"));

/// What a field shows: its text, or that with a composition in place of the
/// selection. The editor itself never holds composed text.
const Shown = struct {
    text: []const u8,
    cursor: usize,
    selection: [2]usize = .{ 0, 0 },
    composed: ?ui.composition.Composed = null,

    fn init(edit: *const Editor, preedit: ?*const Preedit, buffer: *[composed_limit]u8) Shown {
        const text = edit.text.items;
        const selected = edit.selection();
        if (preedit) |composing| if (ui.composition.Composed.init(text, .{ .start = selected[0], .end = selected[1] }, composing.text(), composing.cursor, buffer)) |view|
            return .{ .text = view.text, .cursor = view.cursor, .composed = view };
        return .{ .text = text, .cursor = edit.cursor, .selection = selected };
    }
};

const WrapKey = struct { size: f64, scale: f32, generation: u32 };

pub const Card = struct {
    title: Editor,
    body: Editor,
    pinned: bool = false,
    accent: store.Accent = .theme,
    opacity: u8 = 80,
    lines: ui.text_area.Layout = .{},
    /// The body with a composition in it, wrapped afresh each time.
    composed_lines: ui.text_area.Layout = .{},
    wrap_key: ?WrapKey = null,
    goal_x: ?f64 = null,
    reveal_cursor: bool = false,
    selecting: bool = false,
    glide: area.CaretGlide = .{},
    buttons: [2]ui.button_interaction.Control = @splat(.{}),

    pub fn init() Card {
        return .{ .title = .{ .limit = store.title_limit }, .body = .{ .multiline = true, .limit = store.body_limit } };
    }

    pub fn deinit(self: *Card) void {
        self.title.deinit(a);
        self.body.deinit(a);
        self.lines.deinit(a);
        self.composed_lines.deinit(a);
    }

    pub fn editor(self: *Card, field: Field) *Editor {
        return if (field == .title) &self.title else &self.body;
    }

    fn wrap(self: *Card, box: area.Rect, face: *const area.ScaledFont) !void {
        const next_key = WrapKey{ .size = face.size, .scale = face.scale, .generation = ui.text.font_generation };
        if (self.wrap_key == null or !std.meta.eql(self.wrap_key.?, next_key)) {
            self.lines.width = -1;
            self.wrap_key = next_key;
        }
        // Leave room for the caret at the end of an exactly fitting line.
        const width = @max(1, box.w - ui.theme.global.caret_width);
        if (self.lines.revision != self.body.text_revision or self.lines.width != width) {
            self.goal_x = null;
            self.reveal_cursor = true;
        }
        try self.lines.update(a, self.body.text.items, self.body.text_revision, width, face.measure());
    }

    /// Wraps what the body shows, and returns the lines.
    fn wrapShown(self: *Card, shown: Shown, box: area.Rect, face: *const area.ScaledFont) !*const ui.text_area.Layout {
        try self.wrap(box, face);
        if (shown.composed == null) return &self.lines;
        self.composed_lines.width = -1;
        try self.composed_lines.update(a, shown.text, 0, self.lines.width, face.measure());
        return &self.composed_lines;
    }

    /// The caret inside the card, for an input method's candidate window;
    /// where the composition starts while there is one.
    pub fn caretRect(self: *Card, field: Field, w: i32, h: i32, scale: f32, preedit: ?*const Preedit) area.Rect {
        const geo = Geometry.init(w, h);
        const face = measureFor(field, scale);
        const edit = self.editor(field);
        var buffer: [composed_limit]u8 = undefined;
        const shown = Shown.init(edit, preedit, &buffer);
        const at = if (shown.composed) |view| view.range.start else shown.cursor;
        const before = shown.text[0..at];
        if (field == .title) return .{
            .x = @as(f64, @floatFromInt(geo.title.x)) + face.measure().of(before) - edit.scroll,
            .y = geo.title.centerY() - face.pitch() / 2,
            .w = 1,
            .h = face.pitch(),
        };
        const lines = self.wrapShown(shown, geo.body, &face) catch return geo.body;
        const caret = lines.caret(shown.text, at, face.measure());
        return .{ .x = geo.body.x + caret.x, .y = geo.body.y + @as(f64, @floatFromInt(caret.line)) * face.pitch() - edit.scroll, .w = 1, .h = face.pitch() };
    }

    fn clampScroll(self: *Card, lines: *const ui.text_area.Layout, box: area.Rect, pitch: f64) void {
        const content = @as(f64, @floatFromInt(lines.lines.items.len)) * pitch;
        self.body.scroll = std.math.clamp(self.body.scroll, 0, @max(0, content - box.h));
    }

    pub fn wheel(self: *Card, w: i32, h: i32, scale: f32, delta: f64) void {
        const box = Geometry.init(w, h).body;
        const face = measureFor(.body, scale);
        self.wrap(box, &face) catch return;
        self.reveal_cursor = false;
        self.body.scroll += delta;
        self.clampScroll(&self.lines, box, face.pitch());
    }

    /// `preedit` is the composition the field shows, if any: the press lands on
    /// the composed text, and starts no drag, because that text goes with it.
    pub fn point(self: *Card, field: Field, w: i32, h: i32, scale: f32, x: f64, y: f64, drag: bool, shift: bool, preedit: ?*const Preedit) void {
        if (drag and !self.selecting) return;
        self.glide.caret.noteJump(nowMs());
        const geo = Geometry.init(w, h);
        const edit = self.editor(field);
        var buffer: [composed_limit]u8 = undefined;
        const shown = Shown.init(edit, preedit, &buffer);
        const text = shown.text;
        const face = measureFor(field, scale);
        const count = if (drag) 1 else edit.clickCount(@import("app.zig").nowMs(), x, y, shift);
        self.goal_x = null;
        var caret: usize = undefined;
        var character: usize = undefined;
        if (field == .title) {
            const target: f32 = @floatCast(x - @as(f64, @floatFromInt(geo.title.x)) + edit.scroll);
            caret = ui.text.offsetAtX(text, face.font, @floatCast(face.size), scale, target) catch return;
            character = ui.text.characterAtX(text, face.font, @floatCast(face.size), scale, target) catch caret;
        } else {
            const lines = self.wrapShown(shown, geo.body, &face) catch return;
            const local_x = x - geo.body.x;
            const local_y = y - geo.body.y + edit.scroll;
            caret = lines.positionAt(text, local_x, local_y, face.pitch(), face.measure());
            character = caret;
            if (count == 2) {
                const line = lines.lines.items[lines.lineOf(caret)];
                character = line.start + (ui.text.characterAtX(text[line.start..line.end], face.font, @floatCast(face.size), scale, @floatCast(local_x)) catch (caret - line.start));
            }
            self.reveal_cursor = true;
        }
        if (shown.composed) |view| {
            caret = view.valueOffset(caret);
            character = view.valueOffset(character);
        }
        if (drag) edit.dragMotion(x, y);
        const decision = ui.text_selection.decide(edit.text.items, .standard, count, caret, character, drag or shift);
        self.selecting = decision.startsDrag() and shown.composed == null;
        edit.applySelection(decision);
    }

    pub fn key(self: *Card, field: Field, w: i32, h: i32, scale: f32, sym: u32, utf8: []const u8, ctrl: bool, shift: bool) void {
        const edit = self.editor(field);
        self.selecting = false;
        if (field == .title) return edit.key(a, sym, utf8, ctrl, shift, false);
        const text = edit.text.items;
        const box = Geometry.init(w, h).body;
        const face = measureFor(.body, scale);
        self.reveal_cursor = true;
        edit.normalize();
        edit.interruptClicks();
        switch (sym) {
            c.XKB_KEY_Up, c.XKB_KEY_Down, c.XKB_KEY_Page_Up, c.XKB_KEY_Page_Down => {
                self.wrap(box, &face) catch return;
                const page: isize = @intFromFloat(@max(1, @floor(box.h / face.pitch())));
                const delta: isize = switch (sym) {
                    c.XKB_KEY_Up => -1,
                    c.XKB_KEY_Down => 1,
                    c.XKB_KEY_Page_Up => -page,
                    else => page,
                };
                const moved = self.lines.vertical(text, edit.cursor, delta, self.goal_x, face.measure());
                edit.move(moved.pos, shift);
                self.goal_x = moved.goal_x;
                return;
            },
            c.XKB_KEY_Home, c.XKB_KEY_End => {
                if (ctrl) {
                    edit.move(if (sym == c.XKB_KEY_Home) 0 else text.len, shift);
                } else {
                    self.wrap(box, &face) catch return;
                    const bounds = self.lines.lineBounds(text, edit.cursor);
                    edit.move(if (sym == c.XKB_KEY_Home) bounds.start else bounds.end, shift);
                }
            },
            c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => edit.insert(a, "\n") catch {},
            else => edit.key(a, sym, utf8, ctrl, shift, false),
        }
        self.goal_x = null;
    }

    pub fn paint(self: *Card, cr_any: *anyopaque, w: i32, h: i32, scale: f32, focus: ?Field, hover: Hit, pressed: Hit, save_failed: bool, trace_phase: ?f32, preedit: ?*const Preedit) void {
        const cr: *c.cairo_t = @ptrCast(cr_any);
        c.cairo_save(cr);
        defer c.cairo_restore(cr);
        const geo = Geometry.init(w, h);
        var palette = ui.theme.shellPalette();
        palette.accent = accentColor(self.accent, palette.accent);
        palette.fg[3] = 1;
        paintPanel(cr, geo, self.opacity, palette);
        self.paintButtons(cr, geo, hover, pressed, palette);
        self.paintTitle(cr, geo, scale, focus == .title, palette, save_failed, preedit);

        const face = measureFor(.body, scale);
        var buffer: [composed_limit]u8 = undefined;
        const shown = Shown.init(&self.body, if (focus == .body) preedit else null, &buffer);
        const lines = self.wrapShown(shown, geo.body, &face) catch return;
        if (focus == .body and self.reveal_cursor) {
            self.body.scroll = ui.text_area.scrollToLine(self.body.scroll, lines.lineOf(shown.cursor), face.pitch(), geo.body.h, lines.lines.items.len);
        } else self.clampScroll(lines, geo.body, face.pitch());
        self.reveal_cursor = false;
        area.paint(cr, geo.body, shown.text, lines, paintOptions(&self.glide, shown, face, palette, focus == .body, self.body.scroll));
        if (focus != null) {
            if (trace_phase) |phase| paintFocusRail(cr, geo, phase, palette.accent);
        }
    }

    fn paintTitle(self: *Card, cr: *c.cairo_t, geo: Geometry, scale: f32, focused: bool, palette: ui.theme.Theme, save_failed: bool, preedit: ?*const Preedit) void {
        const face = measureFor(.title, scale);
        const x: f64 = @floatFromInt(geo.title.x);
        const width: f64 = @floatFromInt(geo.title.w);
        var buffer: [composed_limit]u8 = undefined;
        const shown = Shown.init(&self.title, if (focused) preedit else null, &buffer);
        const y = geo.title.centerY() - face.pitch() / 2;
        const text = if (save_failed and !focused) i18n.tr("Unsaved — retrying…") else shown.text;
        const extent = face.measure().of(text);
        cairo.setSource(cr, palette.accent);
        c.cairo_rectangle(cr, 12, @floatFromInt(geo.header.h - 2), 20 + @min(width, extent + 8), 2);
        c.cairo_fill(cr);
        if (!focused) {
            self.title.scroll = 0;
            const metrics = face.metrics();
            const baseline = geo.title.centerY() + (metrics.ascent - metrics.descent) / 2;
            cairo.setSource(cr, palette.fg);
            cairo.drawEllipsis(cr, text, x, baseline, width, face.size, true);
            return;
        }

        // A title always has one visual line. Shift that line under the
        // header clip so a long title stays editable right to the end.
        const caret = face.measure().of(text[0..shown.cursor]);
        const visible = @max(1, width - palette.caret_width);
        self.title.scroll = std.math.clamp(self.title.scroll, @max(0, caret - visible), caret);
        self.title.scroll = @min(self.title.scroll, @max(0, extent - visible));
        c.cairo_save(cr);
        defer c.cairo_restore(cr);
        cairo.pixelRect(cr, x, y, x + width, y + face.pitch());
        c.cairo_clip(cr);
        var line = [_]ui.text_area.Line{.{ .start = 0, .end = text.len }};
        const layout = ui.text_area.Layout{ .lines = .fromOwnedSlice(&line) };
        area.paint(cr, .{ .x = x - self.title.scroll, .y = y, .w = width + self.title.scroll, .h = face.pitch() }, text, &layout, paintOptions(&self.glide, shown, face, palette, true, 0));
    }

    fn paintButtons(self: *Card, cr: *c.cairo_t, geo: Geometry, hover: Hit, pressed: Hit, palette: ui.theme.Theme) void {
        const box = toBox(geo.header);
        var layer = cairo.Layer.begin(cr, box) orelse return;
        defer layer.finish();
        layer.renderer.palette = palette;
        var frame = ui.button_interaction.Frame.init(@import("app.zig").nowMs(), box, -1, -1);
        for ([_]Hit{ .pin, .close }, [_]Rect{ geo.pin, geo.close }, &self.buttons) |part, rect, *control| {
            const target = toBox(rect);
            frame.update(control, target, .ghost, .{
                .pointer = if (hover != part) .idle else if (pressed == part) .press else .hover,
                .selected = part == .pin and self.pinned,
            });
            ui.widgets.button.paint(&layer.renderer, target, .{
                .variant = .ghost,
                .icon = if (part == .close) .close else .pin,
                .icon_scale = 0.62,
                .label = if (part == .close) i18n.tr("Delete Note") else if (self.pinned) i18n.tr("Unpin") else i18n.tr("Pin"),
            }, control.state);
        }
    }
};

fn toBox(rect: Rect) cairo.Rect {
    return .{ .x = @floatFromInt(rect.x), .y = @floatFromInt(rect.y), .w = @floatFromInt(rect.w), .h = @floatFromInt(rect.h) };
}

fn paintOptions(glide: *area.CaretGlide, shown: Shown, face: area.ScaledFont, palette: ui.theme.Theme, focused: bool, scroll: f64) area.Options {
    return .{
        .size = face.size,
        .font = face.font,
        .focused = focused,
        .composition = if (shown.composed) |view| .{ view.range.start, view.range.end } else .{ 0, 0 },
        .selection = shown.selection,
        .cursor = shown.cursor,
        .glide = glide,
        .scroll = scroll,
        .fg = palette.fg,
        .selection_color = palette.selectionColor(),
        .caret_color = palette.caretColor(),
        .caret_width = palette.caret_width,
        .accent = palette.accent,
    };
}

fn accentColor(accent: store.Accent, fallback: [4]f32) [4]f32 {
    return switch (accent) {
        .theme => fallback,
        .red => .{ 0.98, 0.26, 0.31, 1 },
        .orange => .{ 1, 0.66, 0.32, 1 },
        .purple => .{ 0.68, 0.45, 0.92, 1 },
        .yellow => .{ 1, 0.84, 0.23, 1 },
        .blue => .{ 0.29, 0.62, 1, 1 },
        .pink => .{ 1, 0.47, 0.75, 1 },
        .green => .{ 0.33, 0.78, 0.57, 1 },
    };
}

fn paintPanel(cr: *c.cairo_t, geo: Geometry, opacity: u8, palette: ui.theme.Theme) void {
    const w: f64 = @floatFromInt(geo.panel.w);
    const h: f64 = @floatFromInt(geo.panel.h);
    const bar: f64 = @floatFromInt(geo.header.h);
    const radius = geo.radius;
    cairo.drawShadow(cr, .{ .x = 0, .y = 0, .w = w, .h = h }, radius, 3, 10, 0.1);
    var fill = palette.app_bg;
    fill[3] = @as(f32, @floatFromInt(opacity)) / 100;
    c.cairo_set_operator(cr, c.CAIRO_OPERATOR_SOURCE);
    cairo.roundedPath(cr, 0, 0, w, h, radius);
    cairo.setSource(cr, fill);
    c.cairo_fill_preserve(cr);
    c.cairo_clip(cr);
    for (fill[0..3]) |*channel| channel.* *= 0.7;
    cairo.setSource(cr, fill);
    c.cairo_rectangle(cr, 0, 0, w, bar);
    c.cairo_fill(cr);
    c.cairo_set_operator(cr, c.CAIRO_OPERATOR_OVER);
    cairo.setSource(cr, palette.window_border_hover);
    c.cairo_rectangle(cr, 0, bar - 1, w, 1);
    c.cairo_fill(cr);
    cairo.roundedPath(cr, 0.5, 0.5, w - 1, h - 1, @max(0, radius - 0.5));
    c.cairo_set_line_width(cr, 1);
    c.cairo_stroke(cr);
    cairo.setSource(cr, palette.accent);
    c.cairo_arc(cr, geo.dot.centerX(), geo.dot.centerY(), 6, 0, 2 * std.math.pi);
    c.cairo_fill(cr);
}

fn paintFocusRail(cr: *c.cairo_t, geo: Geometry, phase: f32, accent: [4]f32) void {
    const field = ui.widgets.field;
    const box = toBox(geo.panel);
    const radius = geo.radius;
    const center = field.traceCenter(box, radius, phase) orelse return;

    // Rail and dot share the card's rounded edge. Draw straight into the
    // existing note raster instead of allocating another card-sized layer.
    const inset = field.trace_inset;
    cairo.roundedPath(cr, box.x + inset, box.y + inset, box.w - 2 * inset, box.h - 2 * inset, @max(0, radius - inset));
    cairo.setSource(cr, field.traceColor(accent, 0, 0.56));
    c.cairo_set_line_width(cr, 1.2);
    c.cairo_stroke(cr);

    cairo.setSource(cr, field.traceColor(accent, 0, 0.42));
    c.cairo_arc(cr, center.x, center.y, 1.85, 0, 2 * std.math.pi);
    c.cairo_fill(cr);
    cairo.setSource(cr, field.traceColor(accent, 0.55, 0.95));
    c.cairo_arc(cr, center.x, center.y, 0.95, 0, 2 * std.math.pi);
    c.cairo_fill(cr);
}
