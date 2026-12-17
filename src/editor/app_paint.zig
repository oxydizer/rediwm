//! Rendering: the caret, tabs and their menu, buttons, text lines and the close prompt.

const std = @import("std");
const i18n = @import("i18n");
const tr = i18n.tr;
const c = @import("c_gfx");
const ui = @import("ui").cairo;
const ui_text = @import("ui").text;
const theme = @import("ui").theme;
const scrollbar = @import("ui").widgets.scrollbar;
const button = @import("ui").widgets.button;
const field = @import("ui").widgets.field;
const dialog = @import("ui").widgets.dialog;
const menu = @import("ui").context_menu;
const menu_glide = @import("ui").menu_glide;
const pango = @import("pango.zig");
const caret_mod = @import("caret.zig");
const caret_geometry = @import("caret_geometry.zig");
const reflow_mod = @import("reflow.zig");
const input = @import("ui").input;
const view = @import("view.zig");
const lines = @import("lines.zig");
const app_mod = @import("app.zig");
const App = app_mod.App;
const status_h = app_mod.status_h;
const menu_rows = app_mod.menu_rows;
const recent_row = app_mod.recent_row;
const Tab = app_mod.Tab;
const fill = app_mod.fill;
const drawEllipsis = @import("../files/app_draw.zig").drawEllipsis;

pub const CaretState = struct {
    active: bool,
    tab: usize,
    revision: usize,
    cursor: usize,
    anchor: usize,
    find: bool,
    search_focus: @import("app_search.zig").Control,
    query_hash: u64,
    activity: usize,
    top: usize,
    dy: f64,
    scroll_x: f64,
    width: i32,
    height: i32,
    scale: i32,
};

pub fn caretState(self: *App) CaretState {
    const doc = self.document();
    const area = self.inputRectangle();
    const editor = self.searchEditor();
    const in_view = @as(f64, @floatFromInt(area.y + area.height)) > self.viewTop() and @as(f64, @floatFromInt(area.y)) < self.viewTop() + self.viewHeight();
    return .{
        .active = self.focused and !self.menu_open and self.close_tab == null and self.preedit.items.len == 0 and (editor != null or (!self.find_open and doc.cursor == doc.anchor and in_view)),
        .tab = self.tabId(),
        .revision = doc.revision,
        .cursor = if (editor) |found| found.cursor else doc.cursor,
        .anchor = if (editor) |found| found.anchor else doc.anchor,
        .find = self.find_open,
        .search_focus = self.search_focus,
        .activity = self.caret_activity,
        .top = doc.top,
        .dy = self.current().dy,
        .scroll_x = self.current().scroll_x,
        .width = self.w,
        .height = self.h,
        .scale = self.scale,
        .query_hash = if (editor) |found| std.hash.Wyhash.hash(0, found.text.items) else 0,
    };
}

pub fn stepCaret(self: *App, now: i64, active: bool, restart: bool, snap: bool) void {
    const caret_area = self.caretRect();
    var target: caret_mod.Rect = .{
        .x = caret_geometry.screenX(caret_area.x, self.textOriginX(), self.current().scroll_x),
        .y = @floatCast(@as(f64, @floatFromInt(caret_area.y)) / 1024 + self.viewTop()),
        .h = @as(f32, @floatFromInt(caret_area.height)) / 1024,
    };
    if (self.find_open) {
        if (self.layouts.cr) |cr| target = self.searchCaret(cr);
    }
    if (self.caret.update(now, active, restart, target, snap or self.caret_snap, caretShift(self, now))) self.caret_dirty = true;
    self.caret_snap = false;
}

/// How far the line holding the cursor is from rest, for a caret that rides it.
fn caretShift(self: *App, now: i64) caret_mod.Shift {
    // The find bar's caret sits in its own box, not in a line.
    if (self.find_open or !self.reflow.moving(now)) return .{};
    const row = self.port().locate(self.document().cursor) orelse return .{ .active = true };
    const offset = self.reflow.offset(row.line.seg.start, now).snapped(@floatFromInt(self.scale));
    return .{ .dx = offset.dx, .dy = offset.dy, .active = true };
}

fn reflowKey(self: *App) reflow_mod.Key {
    return .{ .tab = self.tabId(), .epoch = self.layouts.epoch, .width = @floatFromInt(self.w) };
}

/// Starts the glide of lines an edit moved and advances one in flight. Runs
/// before `stepCaret` in each pass of the loop: the caret rides its line.
pub fn stepReflow(self: *App, now: i64) void {
    self.frame_ms = now;
    if (self.document().takeChange()) |change| {
        // A compare's rows grow and shrink with the diff: they snap.
        if (self.current().compare != null) {
            self.reflow.forget();
            return;
        }
        const viewport = self.port();
        viewport.clamp();
        viewport.visible(&self.rows);
        const motion = input.caret_config.motion_ms;
        _ = self.reflow.apply(now, motion + motion / 2, reflowKey(self), change, self.rows.items);
    }
    // One more frame once it ends, so the lines are drawn at rest.
    if (self.reflow.settle(now) or self.reflow.moving(now)) self.reflow_dirty = true;
}

pub fn caretDamage(self: *App) pango.Rectangle {
    const before = self.caret_painted;
    const after = self.caret.box;
    const x: i32 = @intFromFloat(@floor(@min(before.x, after.x)) - 1);
    const y: i32 = @intFromFloat(@floor(@min(before.y, after.y)) - 1);
    return .{
        .x = x,
        .y = y,
        .width = @as(i32, @intFromFloat(@ceil(@max(before.x + before.w, after.x + after.w)) + 1)) - x,
        .height = @as(i32, @intFromFloat(@ceil(@max(before.y + before.h, after.y + after.h)) + 1)) - y,
    };
}

pub fn paintCaret(self: *App, cr: *c.cairo_t) void {
    if (!self.caret.visible) return;
    const box = self.caret.box;
    fill(cr, box.x, box.y, box.w, box.h, theme.global.window_fg);
}

pub fn dismissMenu(self: *App) void {
    if (!self.menu_open) return;
    self.menu_open = false;
    self.sub_open = false;
    self.sub_selected = null;
    self.menu_glide.reset();
    self.sub_glide.reset();
    self.dirty = true;
}

pub fn toggleMenu(self: *App, anchor: f64, from_left: bool) void {
    if (self.close_tab != null) return;
    self.cancelDrag();
    self.menu_anchor = anchor;
    self.menu_anchor_left = from_left;
    self.menu_open = !self.menu_open;
    self.menu_selected = null;
    self.sub_open = false;
    self.sub_selected = null;
    self.menu_glide.reset();
    self.sub_glide.reset();
    if (self.menu_open) {
        self.menu_preferred_width = preferredMenuWidth(self);
        self.refreshRecent();
    }
    self.dirty = true;
}

pub fn stepMenus(self: *App, now: i64) void {
    if (!self.menu_open) {
        self.menu_glide.reset();
        self.sub_glide.reset();
        return;
    }
    const scale: f32 = @floatFromInt(@max(self.scale, 1));
    const pitch: f32 = menu.row_height;
    const main_target: ?usize = if (self.menu_selected) |index| blk: {
        if (index >= self.menuCount() or (index == recent_row and !self.recentEnabled())) break :blk null;
        break :blk index;
    } else null;
    var changed = self.menu_glide.follow(now, main_target, pitch, scale);
    if (self.sub_open) {
        const recent = @import("app_recent.zig");
        const sub_target: ?usize = if (self.sub_selected) |index| (if (index < recent.rowCount(self)) index else null) else null;
        changed = self.sub_glide.follow(now, sub_target, pitch, scale) or changed;
    } else self.sub_glide.reset();
    if (changed) self.dirty = true;
}

pub fn menusAnimating(self: *const App, now: i64) bool {
    return self.menu_glide.animating(now) or self.sub_glide.animating(now);
}

/// Opens the menu with its left edge at `left`, under the leading button of the
/// compositor's titlebar.
pub fn openMenuAt(self: *App, left: f64) void {
    self.toggleMenu(left, true);
}

/// How many rows of `menu_rows` the menu shows: those needing the window's
/// state only while the compositor reports it (they come last).
pub fn menuCount(self: *const App) usize {
    var count: usize = 0;
    for (menu_rows) |row| {
        if (row.needs_window_state and self.window_on_top == null) break;
        count += 1;
    }
    return count;
}

/// The action of shown row `i`.
pub fn menuAction(i: usize) app_mod.Action {
    return menu_rows[i].action;
}

/// Separators above row `row`, its own included.
fn separatorsBefore(row: usize) usize {
    var count: usize = 0;
    for (menu_rows[0 .. row + 1]) |entry| count += @intFromBool(entry.separator);
    return count;
}

/// Whether a `check` row's setting is on.
fn menuChecked(self: *const App, action: app_mod.Action) bool {
    return switch (action) {
        .wrap => self.wrap,
        .line_numbers => self.line_numbers,
        .always_on_top => self.window_on_top orelse false,
        else => false,
    };
}

pub fn preferredMenuWidth(self: *const App) f64 {
    var width: f64 = menu.width;
    const scale: f32 = @floatFromInt(@max(1, self.scale));
    for (menu_rows[0..self.menuCount()], 0..) |entry, index|
        width = @max(width, menu.preferredRowWidth(entry.label.get(), entry.hint, index == recent_row, true, scale));
    return width;
}

pub fn menuBox(self: *const App) menu.Rect {
    const count = self.menuCount();
    const height: f64 = @floatFromInt(count * menu.row_height + 2 * menu.padding + separatorsBefore(count - 1) * menu.separator_space);
    const width = @min(self.menu_preferred_width, @as(f64, @floatFromInt(@max(1, self.w - 12))));
    const anchor = if (self.menu_anchor_left) self.menu_anchor else self.menu_anchor - width;
    return .{
        .x = std.math.clamp(anchor, 6, @max(6, @as(f64, @floatFromInt(self.w)) - width - 6)),
        .y = @min(if (self.strip_in_titlebar) @as(f64, 6) else self.topInset() + 4, @max(6, @as(f64, @floatFromInt(self.h)) - height - 6)),
        .w = width,
        .h = height,
    };
}

pub fn menuRow(self: *const App, i: usize) menu.Rect {
    const box = self.menuBox();
    const separators = separatorsBefore(i);
    return .{ .x = box.x + menu.padding, .y = box.y + @as(f64, @floatFromInt(menu.padding + i * menu.row_height + separators * menu.separator_space)), .w = box.w - 2 * menu.padding, .h = menu.row_height };
}

fn paintIndexed(self: *const App, cr: *c.cairo_t, count: usize, frame: menu_glide.Frame, comptime rowAt: fn (*const App, usize) menu.Rect) void {
    if (frame.alpha <= 0 or count == 0) return;
    const span = menu_glide.ends(count, frame.pos);
    menu.highlight(cr, menu.glideBox(rowAt(self, span.index), rowAt(self, span.next), span.fraction), frame.alpha, true);
}

pub fn menuHit(self: *const App, x: f64, y: f64) ?usize {
    for (0..self.menuCount()) |i| if (self.menuRow(i).contains(x, y)) return i;
    return null;
}

pub fn paintMenu(self: *App, cr: *c.cairo_t) void {
    menu.frame(cr, self.menuBox(), true);
    paintIndexed(self, cr, self.menuCount(), self.menu_glide.frame, menuRow);
    for (menu_rows[0..self.menuCount()], 0..) |entry, i| menu.row(cr, self.menuRow(i), .{
        .label = entry.label.get(),
        .shortcut = entry.hint,
        .icon = switch (entry.icon) {
            .none => null,
            .fixed => |id| id,
            .check => if (menuChecked(self, entry.action)) .checkmark else null,
        },
        .selected = false,
        .submenu = i == recent_row,
        .separator = entry.separator,
        .disabled = i == recent_row and !self.recentEnabled(),
    }, true);
    if (self.sub_open) @import("app_recent.zig").paint(self, cr);
}

pub fn paintButton(self: *App, cr: *c.cairo_t, rect: field.Rect, label: []const u8, selected: bool) void {
    var layer = ui.Layer.begin(cr, rect) orelse return;
    defer layer.finish();
    layer.renderer.palette = theme.shellPalette();
    const proximity = self.buttonProximity(.{
        .x = @floatCast(rect.x), .y = @floatCast(rect.y),
        .w = @floatCast(rect.w), .h = @floatCast(rect.h),
    });
    button.paint(&layer.renderer, layer.local(), .{ .label = label, .variant = .secondary, .size = .sm }, .{
        .selected = selected,
        .pointer = if (self.px >= @as(f64, rect.x) and self.px < @as(f64, rect.x + rect.w) and self.py >= @as(f64, rect.y) and self.py < @as(f64, rect.y + rect.h)) .hover else .idle,
        .proximity_distance = proximity.distance,
        .proximity_x = proximity.x,
        .proximity_y = proximity.y,
    });
}

/// The window's own tab strip, for when the compositor does not draw the tabs.
fn paintStrip(self: *App, cr: *c.cairo_t) void {
    var storage: [@import("ui").tab_strip.max_tabs]@import("ui").client_tabs.Tab = undefined;
    self.strip.paint(cr, @floatFromInt(self.w), self.stripTabs(&storage), @truncate(self.current().id), .{ .icon = .more });
}

pub fn render(self: *App, cr: *c.cairo_t) void {
    const tokens = theme.global;
    const geometry = self.editorLayout();
    fill(cr, 0, 0, @floatFromInt(self.w), @floatFromInt(self.h), tokens.app_bg);
    if (!self.strip_in_titlebar) paintStrip(self, cr);
    self.paintSearch(cr, geometry);
    @import("search_drawer.zig").paint(self, cr, geometry);
    self.layouts.beginFrame();
    const viewport = self.port();
    viewport.clamp();
    viewport.visible(&self.rows);
    const tab = self.current();
    if (tab.compare != null) {
        const compare_view = @import("compare_view.zig");
        compare_view.paintHeader(self, cr);
        compare_view.paintBehind(self, cr);
    }
    const sel = tab.doc.selection();
    if (self.line_numbers and geometry.gutter.w > 0) {
        fill(cr, geometry.gutter.x, geometry.gutter.y, geometry.gutter.w, geometry.gutter.h, tokens.app_bar);
        if (self.rows.items.len > 0) {
            var number = tab.doc.linesBefore(self.rows.items[0].line.seg.line) + 1;
            var previous_line = self.rows.items[0].line.seg.line;
            for (self.rows.items) |row| {
                if (row.line.seg.line != previous_line) {
                    number += 1;
                    previous_line = row.line.seg.line;
                }
                const shift = self.reflow.offset(row.line.seg.start, self.frame_ms).snapped(@floatFromInt(self.scale));
                self.paintLineNumber(cr, row, number, shift);
            }
        }
    }
    c.cairo_save(cr);
    c.cairo_rectangle(
        cr,
        geometry.viewport.x,
        geometry.viewport.y,
        geometry.viewport.w,
        geometry.viewport.h,
    );
    c.cairo_clip(cr);
    for (self.rows.items) |row| {
        const offset = self.reflow.offset(row.line.seg.start, self.frame_ms).snapped(@floatFromInt(self.scale));
        // A line carried in from elsewhere fades in over the line it passes.
        if (offset.alpha < 1) c.cairo_push_group(cr);
        self.paintLine(cr, tab, row, sel, offset);
        if (offset.alpha < 1) {
            c.cairo_pop_group_to_source(cr);
            c.cairo_paint_with_alpha(cr, offset.alpha);
        }
    }
    self.reflow.remember(reflowKey(self), tab.doc.text.items.len, self.rows.items);
    if (!self.find_open) self.paintCaret(cr);
    c.cairo_restore(cr);
    if (self.scrollbarGeometry()) |bar| ui.drawScrollbar(cr, scrollbar.look(bar, self.bar_appearance, theme.global.scrollbar_width, theme.shellPalette()));
    fill(
        cr,
        geometry.status.x,
        geometry.status.y,
        geometry.status.w,
        geometry.status.h,
        tokens.app_bar,
    );
    var info: [256]u8 = undefined;
    if (tab.status.revision != tab.doc.revision or tab.status.cursor != tab.doc.cursor) {
        const doc = &tab.doc;
        tab.status = .{
            .revision = doc.revision,
            .cursor = doc.cursor,
            .line = doc.linesBefore(doc.cursor) + 1,
            .column = (std.unicode.utf8CountCodepoints(doc.text.items[doc.lineStart(doc.cursor)..doc.cursor]) catch 0) + 1,
        };
    }
    const text = if (self.notice_len > 0) self.notice[0..self.notice_len] else i18n.fmt(&info, tr("Line {line}, Column {column}    ·    UTF-8{bom}    ·    {ending}"), .{ .line = tab.status.line, .column = tab.status.column, .bom = if (tab.doc.bom) " BOM" else "", .ending = if (tab.doc.crlf) "CRLF" else "LF" }) catch "";
    ui.setSource(cr, tokens.window_fg);
    ui.drawText(
        cr,
        text,
        12,
        geometry.status.y + geometry.status.h - 8,
        ui.statusSize(),
        false,
    );
    @import("app_search.zig").paintTooltip(self, cr, geometry);
    if (self.menu_open) self.paintMenu(cr);
    if (self.close_tab != null) self.paintClose(cr);
}

/// Draws one segment's selection, text and any preedit at the cursor.
pub fn paintLine(self: *App, cr: *c.cairo_t, tab: *Tab, row: view.Row, sel: [2]usize, shift: reflow_mod.Offset) void {
    const tokens = theme.global;
    const row_line = row.line;
    const seg = row_line.seg;
    const iter = pango.pango_layout_get_iter(row_line.layout) orelse return;
    defer pango.pango_layout_iter_free(iter);
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    // Padding (a compare lining panes up) sits above the text.
    const row_y = row.y + shift.dy + row_line.above;
    c.cairo_translate(cr, self.textOriginX() - tab.scroll_x + shift.dx, self.viewTop() + row_y);
    const text_len = row_line.textLen();
    // The selection as indices into this layout, which holds the text
    // without its line break. With wrapping, a selected break is drawn as
    // highlight out to the right margin, as Pango does when the break is
    // in the layout; without it Pango stops at the end of the text.
    const margin = @max(0, self.editorLayout().viewport.w - 10);
    const selection_start = sel[0] -| seg.start;
    const selection_end = @min(sel[1] -| seg.start, text_len);
    const covers_break = seg.terminated() and sel[0] <= seg.text_end and sel[1] > seg.text_end;
    var accent = theme.shellPalette().accent;
    accent[3] = 0.35;
    var line_index: c_int = 0;
    while (true) : (line_index += 1) {
        var rect: pango.Rectangle = undefined;
        pango.pango_layout_iter_get_line_extents(iter, null, &rect);
        const y = @as(f64, @floatFromInt(rect.y)) / 1024;
        const h = @as(f64, @floatFromInt(rect.height)) / 1024;
        if (row_y + y > self.viewHeight()) break;
        if (row_y + y + h >= 0) {
            const line = pango.pango_layout_iter_get_line_readonly(iter);
            const first: usize = @intCast(pango.pango_layout_line_get_start_index(line));
            const next = pango.pango_layout_get_line_readonly(row_line.layout, line_index + 1);
            const end: usize = if (next) |following| @intCast(pango.pango_layout_line_get_start_index(following)) else text_len;
            // Pango extends ranges to the right margin even for lines
            // entirely before the selection, so only ask for lines it intersects.
            if (sel[0] != sel[1] and selection_start < selection_end and selection_start < end and selection_end > first) {
                var ranges: ?[*]c_int = null;
                var count: c_int = 0;
                pango.pango_layout_line_get_x_ranges(line, @intCast(selection_start), @intCast(selection_end), &ranges, &count);
                if (ranges) |found_ranges| {
                    defer pango.g_free(found_ranges);
                    var index: usize = 0;
                    while (index < @as(usize, @intCast(count))) : (index += 1) {
                        fill(cr, @as(f64, @floatFromInt(found_ranges[index * 2])) / 1024, y, @as(f64, @floatFromInt(found_ranges[index * 2 + 1] - found_ranges[index * 2])) / 1024, h, accent);
                    }
                }
            }
            if (covers_break and next == null and self.wrap) {
                const x = @as(f64, @floatFromInt(rect.x + rect.width)) / 1024;
                if (margin > x) fill(cr, x, y, margin - x, h, accent);
            }
            ui.setSource(cr, tokens.window_fg);
            c.cairo_move_to(cr, @as(f64, @floatFromInt(rect.x)) / 1024, @as(f64, @floatFromInt(pango.pango_layout_iter_get_baseline(iter))) / 1024);
            pango.pango_cairo_show_layout_line(cr, line);
        }
        if (pango.pango_layout_iter_next_line(iter) == 0) break;
    }
    if (self.focused and !self.find_open and self.close_tab == null and lines.holds(seg, tab.doc.cursor, tab.doc.text.items.len)) {
        var rectangle: pango.Rectangle = undefined;
        pango.pango_layout_get_cursor_pos(row_line.layout, row_line.index(tab.doc.cursor), &rectangle, null);
        if (self.preedit.items.len > 0) {
            const x = @as(f64, @floatFromInt(rectangle.x)) / 1024;
            const py = @as(f64, @floatFromInt(rectangle.y + rectangle.height)) / 1024;
            ui.setSource(cr, tokens.window_fg);
            ui.drawText(cr, self.preedit.items, x, py, ui.textSize(), false);
            fill(cr, x, py + 2, ui.measureText(cr, self.preedit.items, ui.textSize(), false), 1, theme.shellPalette().accent);
        }
    }
}

pub fn paintLineNumber(self: *App, cr: *c.cairo_t, row: view.Row, number: usize, shift: reflow_mod.Offset) void {
    const iter = pango.pango_layout_get_iter(row.line.layout) orelse return;
    defer pango.pango_layout_iter_free(iter);
    const baseline = @as(f64, @floatFromInt(pango.pango_layout_iter_get_baseline(iter))) / 1024;
    const y = self.viewTop() + row.y + row.line.above + shift.dy + baseline;
    var buf: [32]u8 = undefined;
    const label = std.fmt.bufPrint(&buf, "{d}", .{number}) catch return;
    const width = ui_text.measureWidthF(label, .mono, ui.textSize(), @floatFromInt(@max(self.scale, 1))) catch 0;
    var color = theme.global.window_fg;
    color[3] *= 0.65;
    ui.setSource(cr, color);
    ui.drawTextFont(cr, label, self.editorLayout().gutter.x + self.editorLayout().gutter.w - 8 - width, y, ui.textSize(), .mono);
}

pub fn paintClose(self: *App, cr: *c.cairo_t) void {
    fill(cr, 0, 0, @floatFromInt(self.w), @floatFromInt(self.h), .{ 0, 0, 0, 0.45 });
    const x: f32 = @as(f32, @floatFromInt(self.w - 420)) / 2;
    const y: f32 = @as(f32, @floatFromInt(self.h - 170)) / 2;
    if (ui.Layer.begin(cr, .{ .x = x, .y = y, .w = 420, .h = 170 })) |layer_value| {
        var layer = layer_value;
        dialog.paintFrame(&layer.renderer, layer.local());
        layer.finish();
    }
    ui.setSource(cr, theme.global.window_fg);
    ui.drawText(cr, tr("Save changes before closing?"), x + 20, y + 36, ui.textSize(), true);
    ui.drawText(cr, tr("Your unsaved changes will be lost if you discard them."), x + 20, y + 72, ui.textSize(), false);
    const placed = self.closeFooter();
    for (placed.displayed()) |slot| self.paintButton(cr, slot.rect, switch (slot.action.id) {
        .cancel => tr("Cancel"),
        .discard => tr("Discard"),
        .save => tr("Save"),
    }, self.close_choice == @intFromEnum(slot.action.id));
}
