//! Scrollback search for one RediTerm window. The bar sits over the grid, so
//! opening it does not resize the terminal. Keys edit the query; Enter and
//! Shift+Enter move through matches. The query is kept while the bar is closed.
const std = @import("std");
const ui = @import("ui");
const shell = ui.cairo;
const theme = ui.theme;
const field = ui.widgets.field;
const button = ui.widgets.button;
const c = @import("c_gfx");
const Editor = @import("../files/editor.zig").Editor;
const adapter = @import("../files/editor_field.zig");
const search = @import("../files/terminal/search.zig");
const tc = @import("../files/terminal/model.zig").c;
const App = @import("app.zig").App;
const gpa = @import("memory").gpa;
const tr = @import("i18n").tr;
const Rect = ui.repaint.Rect;

const Box = shell.Rect;
const gap: f32 = 6;

const Panel = struct {
    bounds: Box,
    query: Box,
    count: ?Box,
    prev: Box,
    next: Box,
    close: Box,
};

fn contains(box: Box, x: f32, y: f32) bool {
    return x >= box.x and y >= box.y and x < box.x + box.w and y < box.y + box.h;
}

fn local(outer: Panel, box: Box) Box {
    return .{ .x = box.x - outer.bounds.x, .y = box.y - outer.bounds.y, .w = box.w, .h = box.h };
}

/// The bar in window coordinates, or null when it is closed or has no room.
fn panel(self: *const App) ?Panel {
    if (!self.find_open) return null;
    const field_h = field.metrics(.md, theme.global).height;
    const side = button.metrics(.sm, theme.global).height;
    const height = field_h + 8;
    const edge: f32 = @floatFromInt(@import("app.zig").pad);
    const gutter: f32 = @floatFromInt(self.scrollbarGutter());
    const x = edge + gap;
    const y = @as(f32, @floatCast(self.gridTop())) + gap;
    const width = @as(f32, @floatFromInt(self.w)) - x - edge - gutter - gap;
    if (width < side * 3 + gap * 2 or height < 8) return null;

    const buttons = side * 3 + gap * 2;
    const count_w: f32 = 72;
    var show_count = true;
    var query_w = width - gap * 2 - gap - count_w - gap - buttons;
    if (query_w < 48) {
        show_count = false;
        query_w = width - gap * 2 - gap - buttons;
    }
    query_w = @max(query_w, 0);
    const query_y = y + (height - field_h) / 2;
    var buttons_x = x + gap + query_w + gap;
    const count: ?Box = if (!show_count) null else blk: {
        const box: Box = .{ .x = buttons_x, .y = y, .w = count_w, .h = height };
        buttons_x += count_w + gap;
        break :blk box;
    };
    const button_y = y + (height - side) / 2;
    return .{
        .bounds = .{ .x = x, .y = y, .w = width, .h = height },
        .query = .{ .x = x + gap, .y = query_y, .w = query_w, .h = field_h },
        .count = count,
        .prev = .{ .x = buttons_x, .y = button_y, .w = side, .h = side },
        .next = .{ .x = buttons_x + side + gap, .y = button_y, .w = side, .h = side },
        .close = .{ .x = buttons_x + (side + gap) * 2, .y = button_y, .w = side, .h = side },
    };
}

fn traceEnabled() bool {
    return @import("app_kit").settings.textFieldFocusTrace() and ui.anim.enabled() and !ui.anim.reducedMotion();
}

fn traceTarget(self: *const App, enabled: bool) ?Box {
    if (!enabled or !self.focused or self.suspended or self.closed or self.closing or
        self.menu.isOpen() or self.close_dialog.target != null or self.hints.active) return null;
    const bar = panel(self) orelse return null;
    return if (bar.query.w > 0 and bar.query.h > 0) bar.query else null;
}

/// Use the shell trace clock, but wake only while Find owns the keys.
pub fn traceDeadline(self: *const App, now: i64) ?i64 {
    _ = traceTarget(self, traceEnabled()) orelse return null;
    return now + ui.anim.outline_tick_ms - @mod(now, ui.anim.outline_tick_ms);
}

pub fn stepTrace(self: *App, now: i64) void {
    const target = traceTarget(self, traceEnabled());
    const phase = if (target != null) ui.anim.outlinePhase(now) else null;
    if (phase == self.find_trace_phase) return;
    self.find_trace_phase = phase;
    const query = target orelse if (panel(self)) |bar| bar.query else return;
    self.damage.add(.around(query.x, query.y, query.w, query.h));
    self.dirty = true;
}

pub fn damageRect(self: *const App) ?Rect {
    const bar = panel(self) orelse return null;
    return .around(bar.bounds.x, bar.bounds.y, bar.bounds.w, bar.bounds.h);
}

fn damageBar(self: *App) void {
    if (damageRect(self)) |bar| self.damage.add(bar);
    self.dirty = true;
}

pub fn open(self: *App) void {
    self.cancelDrag();
    self.invalidateComposition();
    self.find_open = true;
    self.find_query.select_all = true;
    self.find_query.cursor = self.find_query.text.items.len;
    self.find_span = null;
    self.find_index = 0;
    self.find_total = 0;
    self.find_choice = .keep;
    self.find_stale = true;
    self.find_hover = null;
    self.damage = .whole;
    self.dirty = true;
}

pub fn close(self: *App) void {
    interrupt(self);
    if (!self.find_open) return;
    self.find_open = false;
    self.find_trace_phase = null;
    self.find_span = null;
    self.find_index = 0;
    self.find_total = 0;
    self.find_choice = .keep;
    self.find_hover = null;
    self.damage = .whole;
    self.dirty = true;
}

fn step(self: *App, backward: bool) void {
    if (self.find_query.text.items.len == 0) return;
    self.find_choice = if (backward) .previous else .next;
    self.find_stale = true;
    self.damage = .whole;
    self.dirty = true;
}

fn sameSpan(first: search.Span, second: search.Span) bool {
    return first.start.line == second.start.line and first.start.col == second.start.col and first.end.line == second.end.line and first.end.col == second.end.col;
}

/// Rows of the grid hidden behind the bar. The match is brought at least
/// this far down when a search moves to it.
fn coverRows(self: *const App) i32 {
    const bar = panel(self) orelse return 0;
    const cover = (bar.bounds.y + bar.bounds.h) - @as(f32, @floatCast(self.gridTop()));
    const cell_h = self.metrics.cell_h;
    if (!(cell_h > 0)) return 0;
    return @intFromFloat(@ceil(@as(f64, cover) / cell_h));
}

fn reveal(self: *App, session: *tc.FT, span: search.Span) void {
    const next = search.revealOffset(span.start.line, tc.ft_line(session), tc.ft_rows(session), tc.ft_history(session), tc.ft_offset(session), coverRows(self));
    const delta = next - tc.ft_offset(session);
    if (delta != 0) tc.ft_scroll(session, delta);
}

/// One pass over the scrollback. A kept match does not scroll: a history
/// wheel or Page key must not be pulled back onto the match. Moving to a
/// match, or landing on a different one, does.
pub fn refresh(self: *App) void {
    if (!self.find_open or !self.find_stale) return;
    self.find_stale = false;
    const query = self.find_query.text.items;
    const session = if (self.current()) |tab| tab.session else null;
    if (session == null or query.len == 0) {
        self.find_span = null;
        self.find_index = 0;
        self.find_total = 0;
        self.find_choice = .keep;
        return;
    }
    const terminal = session.?;
    const navigate = self.find_choice != .keep;
    const previous = self.find_span;
    const viewport = tc.ft_line(terminal) - @as(i64, tc.ft_offset(terminal));
    const placed = search.place(gpa, terminal, query, previous, viewport, self.find_choice, &self.find_scratch) catch {
        self.find_span = null;
        self.find_index = 0;
        self.find_total = 0;
        self.find_choice = .keep;
        return;
    };
    self.find_choice = .keep;
    const hit = placed orelse {
        self.find_span = null;
        self.find_index = 0;
        self.find_total = 0;
        return;
    };
    self.find_span = hit.span;
    self.find_index = hit.index;
    self.find_total = hit.total;
    const moved = if (previous) |old| !sameSpan(old, hit.span) else true;
    if (navigate or moved) reveal(self, terminal, hit.span);
}

fn noteEdit(self: *App, before: usize) void {
    if (self.find_query.text_revision != before) {
        self.find_choice = .keep;
        self.find_stale = true;
        self.damage = .whole;
    } else damageBar(self);
    self.dirty = true;
}

fn copyQuery(self: *App) bool {
    const sel = self.find_query.selection();
    if (sel[0] == sel[1]) return false;
    const bytes = self.find_query.text.items[sel[0]..sel[1]];
    self.clipboard.ensureTotalCapacity(gpa, bytes.len) catch return false;
    self.clipboard.clearRetainingCapacity();
    self.clipboard.appendSliceAssumeCapacity(bytes);
    self.clipboard_revision += 1;
    return true;
}

fn cutQuery(self: *App) void {
    if (!copyQuery(self)) return;
    const before = self.find_query.text_revision;
    self.find_query.insert(gpa, "") catch return;
    noteEdit(self, before);
}

pub fn pasteQuery(self: *App, bytes: []const u8) void {
    interrupt(self);
    var buf: [16382]u8 = undefined;
    var count: usize = 0;
    for (bytes) |byte| {
        if (byte == 0) continue;
        if (count == buf.len) break;
        buf[count] = if (byte == '\n' or byte == '\r' or byte == '\t') ' ' else byte;
        count += 1;
    }
    if (!std.unicode.utf8ValidateSlice(buf[0..count])) return;
    const before = self.find_query.text_revision;
    self.find_query.insert(gpa, buf[0..count]) catch return;
    noteEdit(self, before);
}

fn scrollPage(self: *App, up: bool) void {
    const tab = self.inputTab() orelse return;
    const session = tab.session orelse return;
    const page: c_int = @max(1, tc.ft_rows(session) - 1);
    tc.ft_scroll(session, if (up) page else -page);
    self.dirty = true;
}

/// Keys while the bar is open. Nothing here reaches the PTY. Window
/// shortcuts that must keep working are handled before the query.
pub fn onKey(self: *App, sym: u32, text: []const u8) void {
    if (sym == c.XKB_KEY_Escape) return close(self);
    const action = @import("input.zig").shortcutOf(self, sym);
    if (action) |wanted| switch (wanted) {
        .find => return step(self, false),
        .hints => return @import("hints.zig").open(self),
        .new_tab => return self.newTab(),
        .close_tab => {
            const tab = self.inputTab() orelse return;
            return self.closeTab(tab.id);
        },
        .copy => {
            if (!copyQuery(self)) self.copySelection();
            return;
        },
        .paste => {
            requestPaste(self);
            return;
        },
        .page_up => return scrollPage(self, true),
        .page_down => return scrollPage(self, false),
        // Without prompt marks these stay the plain Up/Down match steps.
        .previous_prompt, .next_prompt => if (@import("input.zig").jumpToPrompt(self, wanted == .previous_prompt)) return,
        .new_window, .zoom_in, .zoom_out, .zoom_reset => unreachable,
    };
    if (self.ctrl and self.shift and !self.alt and (sym == c.XKB_KEY_x or sym == c.XKB_KEY_X)) return cutQuery(self);
    switch (sym) {
        c.XKB_KEY_Return, c.XKB_KEY_KP_Enter, c.XKB_KEY_F3 => return step(self, self.shift),
        c.XKB_KEY_Up => return step(self, true),
        c.XKB_KEY_Down => return step(self, false),
        else => {},
    }
    const before_rev = self.find_query.text_revision;
    const before_cursor = self.find_query.cursor;
    const before_anchor = self.find_query.anchor;
    const before_all = self.find_query.select_all;
    self.find_query.key(gpa, sym, text, self.ctrl, self.shift, self.alt);
    if (self.find_query.text_revision != before_rev) {
        self.find_choice = .keep;
        self.find_stale = true;
        self.damage = .whole;
        self.dirty = true;
    } else if (self.find_query.cursor != before_cursor or self.find_query.anchor != before_anchor or self.find_query.select_all != before_all) {
        damageBar(self);
    }
}

fn pointer(self: *const App) struct { x: f32, y: f32 } {
    return .{ .x = @floatCast(self.mouse_x), .y = @floatCast(self.mouse_y) };
}

fn buttonAt(self: *const App) ?App.FindTarget {
    const bar = panel(self) orelse return null;
    const at = pointer(self);
    if (contains(bar.prev, at.x, at.y)) return .prev;
    if (contains(bar.next, at.x, at.y)) return .next;
    if (contains(bar.close, at.x, at.y)) return .close;
    return null;
}

pub fn motion(self: *App) void {
    const hit: ?App.FindTarget = if (self.find_open and self.pointer_hover) buttonAt(self) else null;
    if (hit != self.find_hover) {
        self.find_hover = hit;
        if (self.find_open) damageBar(self);
    }
}

pub fn cursor(self: *const App) ?[*:0]const u8 {
    const bar = panel(self) orelse return null;
    const at = pointer(self);
    if (!contains(bar.bounds, at.x, at.y)) return null;
    return if (contains(bar.query, at.x, at.y)) "text" else "default";
}

pub fn over(self: *const App) bool {
    const bar = panel(self) orelse return false;
    const at = pointer(self);
    return contains(bar.bounds, at.x, at.y);
}

pub const PasteOwner = struct {
    revision: usize,
    selection: [2]usize,
};

fn pasteOwner(self: *App) PasteOwner {
    return .{ .revision = self.find_query.text_revision, .selection = self.find_query.selection() };
}

pub fn requestPaste(self: *App) void {
    self.find_paste = true;
    self.find_paste_owner = pasteOwner(self);
    self.paste_tab = null;
    self.paste_requested = true;
}

pub fn consumePaste(self: *App) bool {
    const owner = self.find_paste_owner orelse return false;
    self.find_paste_owner = null;
    return self.find_open and std.meta.eql(owner, pasteOwner(self));
}

pub fn interrupt(self: *App) void {
    self.find_paste_owner = null;
    self.find_query.interruptClicks();
    self.find_dragging = false;
}

fn queryArea(bar: Panel) @import("../files/header.zig").Rect {
    const area = field.arrange(bar.query, .{ .size = .md, .leading_icon = .search }, theme.global).text;
    return .{ .x = area.x, .y = area.y, .w = area.w, .h = area.h };
}

pub fn overQuery(self: *const App) bool {
    const bar = panel(self) orelse return false;
    const at = pointer(self);
    return contains(bar.query, at.x, at.y);
}

pub fn drag(self: *App) bool {
    if (!self.find_dragging) return false;
    const bar = panel(self) orelse {
        interrupt(self);
        return true;
    };
    self.find_query.dragMotion(self.mouse_x, self.mouse_y);
    adapter.placeCaret(&self.find_query, queryArea(bar), shell.textSize(), @floatFromInt(@max(1, self.scale)), self.mouse_x, true, true);
    damageBar(self);
    return true;
}

/// Consume presses on the bar without forwarding them to the terminal.
pub fn press(self: *App, button_code: u32) bool {
    return pressAt(self, button_code, ui.key_repeat.nowMs());
}

fn pressAt(self: *App, button_code: u32, now: i64) bool {
    const bar = panel(self) orelse return false;
    if (!over(self)) return false;
    if (button_code != 0x110) {
        interrupt(self);
        return true;
    }
    self.find_primary_down = true;
    if (overQuery(self)) {
        const count = self.find_query.clickCount(now, self.mouse_x, self.mouse_y, self.shift);
        self.find_dragging = adapter.press(&self.find_query, queryArea(bar), shell.textSize(), @floatFromInt(@max(1, self.scale)), self.mouse_x, .standard, count, self.shift);
        damageBar(self);
        return true;
    }
    interrupt(self);
    const hit = buttonAt(self) orelse return true;
    switch (hit) {
        .prev => if (self.find_total != 0) step(self, true),
        .next => if (self.find_total != 0) step(self, false),
        .close => close(self),
        .field => {},
    }
    return true;
}

fn buttonState(self: *const App, target: App.FindTarget, enabled: bool) button.State {
    const hovered = enabled and self.pointer_hover and self.find_hover == target;
    return .{ .pointer = if (!enabled) .disabled else if (hovered) .hover else .idle };
}

fn countLabel(self: *const App, buf: []u8) []const u8 {
    if (self.find_total == 0) return "0";
    return std.fmt.bufPrint(buf, "{d}/{d}", .{ self.find_index, self.find_total }) catch "0";
}

pub fn render(self: *App, cr: *c.cairo_t) void {
    const bar = panel(self) orelse return;
    var layer = shell.Layer.beginVisible(cr, bar.bounds) orelse return;
    defer layer.finish();
    const palette = theme.shellPalette();
    layer.renderer.fillRect(0, 0, bar.bounds.w, bar.bounds.h, .{ .color = theme.global.app_bar, .radius = 8 });
    const trace_phase = if (traceTarget(self, traceEnabled()) != null) self.find_trace_phase else null;
    const arranged = field.paintFrame(&layer.renderer, local(bar, bar.query), .{ .size = .md, .leading_icon = .search }, .{
        .focused = true,
        .trace_phase = trace_phase,
    });
    paintQuery(&layer.renderer, arranged, &self.find_query);
    if (bar.count) |count| {
        var buf: [48]u8 = undefined;
        layer.renderer.drawTextCentered(count.x - bar.bounds.x, count.y - bar.bounds.y, count.w, count.h, .{
            .content = countLabel(self, &buf),
            .font_size = shell.textSize(),
            .color = if (self.find_total == 0) palette.dim else palette.fg,
        });
    }
    const enabled = self.find_total != 0;
    const buttons = [_]struct { box: Box, icon: ui.layout.IconId, name: []const u8, target: App.FindTarget, enabled: bool }{
        .{ .box = bar.prev, .icon = .chevron_up, .name = tr("Previous match"), .target = .prev, .enabled = enabled },
        .{ .box = bar.next, .icon = .chevron_down, .name = tr("Next match"), .target = .next, .enabled = enabled },
        .{ .box = bar.close, .icon = .close, .name = tr("Close"), .target = .close, .enabled = true },
    };
    for (buttons) |item| {
        button.paint(&layer.renderer, local(bar, item.box), .{
            .variant = .ghost,
            .size = .sm,
            .icon = item.icon,
            .label = item.name,
        }, buttonState(self, item.target, item.enabled));
    }
}

fn queryWidth(renderer: *ui.paint.Renderer, bytes: []const u8, font_size: f32) f64 {
    return renderer.textWidth(.{ .content = bytes, .font_size = font_size, .color = .{ 1, 1, 1, 1 } });
}

fn paintQuery(renderer: *ui.paint.Renderer, arranged: field.Layout, edit: *Editor) void {
    const area = arranged.text;
    if (area.w <= 0 or area.h <= 0) return;
    const size = shell.textSize();
    const palette = theme.shellPalette();
    const text = edit.text.items;
    const view_w: f64 = area.w;
    const caret = @min(edit.cursor, text.len);
    const pen = queryWidth(renderer, text[0..caret], size);
    const text_w = queryWidth(renderer, text, size);
    const margin = @min(view_w / 4, 12);
    if (pen - edit.scroll > view_w - margin) edit.scroll = pen - view_w + margin;
    if (pen - edit.scroll < margin) edit.scroll = pen - margin;
    edit.scroll = @round(std.math.clamp(edit.scroll, 0, @max(0, text_w - view_w + margin)));

    const metrics = ui.text.verticalMetrics(.manrope, size, renderer.scale) catch
        ui.text.VMetrics{ .ascent = size * 0.8, .descent = size * 0.2 };
    const ink_h = @min(area.h, metrics.ascent + metrics.descent);
    const top = area.y + (area.h - ink_h) / 2;
    const origin: f64 = area.x;
    const sel = edit.selection();
    if (sel[0] != sel[1]) {
        const left = queryWidth(renderer, text[0..sel[0]], size) - edit.scroll;
        const right = queryWidth(renderer, text[0..sel[1]], size) - edit.scroll;
        const x0: f32 = @floatCast(origin + @max(left, 0));
        const x1: f32 = @floatCast(origin + @min(right, view_w));
        if (x1 > x0) renderer.fillRect(x0, top, x1 - x0, ink_h, .{ .color = palette.selectionColor(), .radius = 2 });
    }
    const color = palette.fg;
    if (text.len == 0) {
        renderer.drawText(area.x, area.y, area.w, area.h, .{
            .content = tr("Find"),
            .font_size = size,
            .color = .{ color[0], color[1], color[2], color[3] * 0.5 },
        });
    } else {
        renderer.drawTextScrolled(.{
            .x = area.x,
            .y = area.y,
            .w = area.w,
            .h = area.h,
            .scroll_x = @floatCast(edit.scroll),
            .style = .{ .content = text, .font_size = size, .color = color },
        });
    }
    const caret_x: f32 = @floatCast(origin + pen - edit.scroll);
    if (caret_x >= area.x and caret_x < area.x + area.w) {
        renderer.fillRect(caret_x, top, palette.caret_width, ink_h, .{ .color = palette.caretColor() });
    }
}

fn testApp(scale: i32) App {
    return .{
        .directory = "/",
        .io = undefined,
        .environ = undefined,
        .paste_preference = undefined,
        .auto_copy_preference = undefined,
        .busy_preference = undefined,
        .colors_preference = undefined,
        .find_open = true,
        .scale = scale,
    };
}

test "RediTerm Find traces only a visible field that owns the keys" {
    var app = testApp(1);
    try std.testing.expect(traceTarget(&app, true) == null);
    app.focused = true;
    try std.testing.expect(traceTarget(&app, true) != null);
    try std.testing.expect(traceTarget(&app, false) == null);
    app.suspended = true;
    try std.testing.expect(traceTarget(&app, true) == null);
    app.suspended = false;
    app.hints.active = true;
    try std.testing.expect(traceTarget(&app, true) == null);
    app.hints.active = false;
    app.w = 10;
    try std.testing.expect(traceTarget(&app, true) == null);
    app.w = 760;
    app.find_open = false;
    try std.testing.expect(traceTarget(&app, true) == null);
}

test "RediTerm Find click cycle and replacement at both buffer scales" {
    for ([_]i32{ 1, 2 }) |scale| {
        var app = testApp(scale);
        defer app.find_query.deinit(gpa);
        try app.find_query.set(gpa, "alpha beta");
        const bar = panel(&app).?;
        const area = queryArea(bar);
        app.mouse_x = area.x;
        app.mouse_y = area.y + area.h / 2;
        const expected = [_][2]usize{ .{ 0, 0 }, .{ 0, 5 }, .{ 0, 10 }, .{ 0, 0 } };
        for (expected, 0..) |range, index| {
            try std.testing.expect(pressAt(&app, 0x110, 100 + @as(i64, @intCast(index)) * 20));
            try std.testing.expectEqual(range, app.find_query.selection());
            @import("input.zig").handleButton(&app, 0x110, false);
            try std.testing.expect(!app.find_dragging);
            try std.testing.expect(!app.find_primary_down);
        }
        app.shift = true;
        app.mouse_x = area.x + area.w - 1;
        try std.testing.expect(pressAt(&app, 0x110, 200));
        try std.testing.expectEqual([2]usize{ 0, 10 }, app.find_query.selection());
        pasteQuery(&app, "replacement");
        try std.testing.expectEqualStrings("replacement", app.find_query.text.items);
        try std.testing.expect(app.find_stale);
        try std.testing.expect(!app.find_dragging);
    }
}

test "RediTerm Find drag remains owned outside the bar" {
    var app = testApp(2);
    defer app.find_query.deinit(gpa);
    try app.find_query.set(gpa, "alpha beta");
    const bar = panel(&app).?;
    const area = queryArea(bar);
    app.mouse_x = area.x;
    app.mouse_y = area.y + area.h / 2;
    try std.testing.expect(pressAt(&app, 0x110, 100));
    try std.testing.expect(app.find_dragging);
    app.mouse_x = bar.bounds.x + bar.bounds.w + 20;
    app.mouse_y = bar.bounds.y + bar.bounds.h + 20;
    try std.testing.expect(drag(&app));
    try std.testing.expectEqual([2]usize{ 0, 10 }, app.find_query.selection());
    try std.testing.expect(!app.selection_drag.active);
    try std.testing.expect(!app.scrollbar_drag.active);
    try std.testing.expectEqual(@as(u8, 0), app.mouse_buttons);
    @import("input.zig").handleButton(&app, 0x110, false);
    try std.testing.expect(!drag(&app));
    app.mouse_x = area.x;
    app.mouse_y = area.y + area.h / 2;
    try std.testing.expect(pressAt(&app, 0x110, 120));
    try std.testing.expectEqual([2]usize{ 0, 0 }, app.find_query.selection());
}

test "RediTerm Find dismissal and interruption retire click history" {
    var app = testApp(1);
    defer app.find_query.deinit(gpa);
    try app.find_query.set(gpa, "alpha beta");
    const area = queryArea(panel(&app).?);
    app.mouse_x = area.x;
    app.mouse_y = area.y + area.h / 2;
    try std.testing.expect(pressAt(&app, 0x110, 100));
    interrupt(&app);
    try std.testing.expect(!app.find_dragging);
    try std.testing.expect(pressAt(&app, 0x110, 120));
    try std.testing.expectEqual([2]usize{ 0, 0 }, app.find_query.selection());
    close(&app);
    try std.testing.expect(!app.find_dragging);
    try std.testing.expect(!pressAt(&app, 0x110, 140));
    app.find_open = true;
    try std.testing.expect(pressAt(&app, 0x110, 160));
    try std.testing.expectEqual([2]usize{ 0, 0 }, app.find_query.selection());
}

test "RediTerm Find retains release ownership after selection interruption" {
    var app = testApp(1);
    defer app.find_query.deinit(gpa);
    try app.find_query.set(gpa, "alpha beta");
    const area = queryArea(panel(&app).?);
    app.mouse_x = area.x;
    app.mouse_y = area.y + area.h / 2;
    try std.testing.expect(pressAt(&app, 0x110, 100));
    @import("input.zig").handleButton(&app, 0x110, false);
    try std.testing.expect(pressAt(&app, 0x110, 120));
    try std.testing.expect(!app.find_dragging);
    try std.testing.expect(app.find_primary_down);
    close(&app);
    try std.testing.expect(app.find_primary_down);
    @import("input.zig").handleButton(&app, 0x110, false);
    try std.testing.expect(!app.find_primary_down);
    try std.testing.expect(!app.primary_copy_requested);
}

test "RediTerm delayed Find paste replaces selection exactly once" {
    var app = testApp(1);
    defer app.find_query.deinit(gpa);
    try app.find_query.set(gpa, "alpha beta");
    app.find_query.anchor = 0;
    app.find_query.cursor = 5;
    app.find_query.select_all = false;
    requestPaste(&app);
    app.paste_requested = false;
    app.pasteText("gamma");
    try std.testing.expectEqualStrings("gamma beta", app.find_query.text.items);
    app.pasteText("duplicate");
    try std.testing.expectEqualStrings("gamma beta", app.find_query.text.items);
    try std.testing.expect(app.paste_tab == null);
}

test "RediTerm delayed Find paste cannot survive dismissal and reopen" {
    var app = testApp(1);
    defer app.find_query.deinit(gpa);
    try app.find_query.set(gpa, "alpha");
    requestPaste(&app);
    app.paste_requested = false;
    close(&app);
    app.find_open = true;
    app.pasteText("stale");
    try std.testing.expectEqualStrings("alpha", app.find_query.text.items);
    try std.testing.expect(!app.find_paste);
    try std.testing.expect(app.paste_tab == null);
}

test "RediTerm delayed Find paste rejects changed revision or selection" {
    var app = testApp(1);
    defer app.find_query.deinit(gpa);
    try app.find_query.set(gpa, "alpha");
    requestPaste(&app);
    app.paste_requested = false;
    app.find_query.anchor = 0;
    app.find_query.cursor = 2;
    app.find_query.select_all = false;
    app.pasteText("stale");
    try std.testing.expectEqualStrings("alpha", app.find_query.text.items);
    requestPaste(&app);
    app.paste_requested = false;
    try app.find_query.insert(gpa, "b");
    app.pasteText("stale");
    try std.testing.expectEqualStrings("bpha", app.find_query.text.items);
}

test "RediTerm canceled Find paste retains rejection routing" {
    var app = testApp(1);
    defer app.find_query.deinit(gpa);
    try app.find_query.set(gpa, "alpha");
    requestPaste(&app);
    app.paste_requested = false;
    interrupt(&app);
    try std.testing.expect(app.find_paste);
    try std.testing.expect(app.find_paste_owner == null);
    app.pasteText("stale");
    try std.testing.expectEqualStrings("alpha", app.find_query.text.items);
    try std.testing.expect(app.paste_tab == null);
}

test "RediTerm keyboard leave rejects delayed Find and terminal paste targets" {
    var app = testApp(1);
    defer app.find_query.deinit(gpa);
    try app.find_query.set(gpa, "alpha");
    requestPaste(&app);
    app.paste_requested = false;
    app.keyboardLeave();
    try std.testing.expect(app.find_paste);
    app.focused = true;
    app.pasteText("stale");
    try std.testing.expectEqualStrings("alpha", app.find_query.text.items);
    app.paste_tab = 7;
    app.primary_paste_tab = 7;
    app.keyboardLeave();
    try std.testing.expect(app.paste_tab == null);
    try std.testing.expect(app.primary_paste_tab == null);
}
