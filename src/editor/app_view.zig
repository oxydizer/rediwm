//! View geometry: resizing, the viewport and scrollbar, scrolling, caret rectangles and revealing the caret.

const std = @import("std");
const ui = @import("ui").cairo;
const theme = @import("ui").theme;
const scrollbar = @import("ui").widgets.scrollbar;
const pango = @import("pango.zig");
const view = @import("view.zig");
const app_mod = @import("app.zig");
const App = app_mod.App;
const status_h = app_mod.status_h;
const far = app_mod.far;

pub fn resize(self: *App, w: i32, h: i32) void {
    self.w = w;
    self.h = h;
    self.menu_open = false;
    self.changed();
}

/// What the window's own tab strip takes from the top: nothing when the
/// compositor draws the tabs in its titlebar.
pub fn topInset(self: *const App) f64 {
    return if (self.strip_in_titlebar) 0 else @import("ui").tab_strip.height();
}

pub fn viewTop(self: *App) f64 {
    return self.editorLayout().viewport.y;
}

pub fn viewHeight(self: *App) f64 {
    return self.editorLayout().viewport.h;
}

pub fn cancelDrag(self: *App) void {
    if (!self.focused) @import("app_search.zig").interruptSearchClicks(self);
    self.search_dragging = false;
    self.dragging = false;
    self.drag_word = null;
    self.old_dragging = false;
    self.scroll_drag.end();
}

pub fn cursorName(self: *App) [*:0]const u8 {
    if (self.close_tab != null or self.menu_open) return "default";
    if (self.find_open) if (self.searchHit(self.px, self.py)) |control| {
        return if (control == .query or control == .replacement) "text" else "default";
    };
    if (@import("compare_view.zig").overOld(self, self.px, self.py)) return "text";
    return if (self.px >= self.textOriginX() and self.py >= self.viewTop() and self.py < @as(f64, @floatFromInt(self.h)) - status_h and self.px < @as(f64, @floatFromInt(self.w)) - 16) "text" else "default";
}

/// Shared origin of the text area, after the optional line-number gutter.
pub fn textOriginX(self: *App) f64 {
    return self.editorLayout().viewport.x + 4;
}

/// The current tab's bar, along the right edge of the text view; null
/// while the document fits.
pub fn scrollbarGeometry(self: *App) ?scrollbar.Geometry {
    if (self.tabs.items.len == 0) return null;
    const strip = scrollbar.gutter(theme.global.scrollbar_width);
    const track: scrollbar.Rect = .{ .x = @as(f32, @floatFromInt(self.w)) - strip, .y = @floatCast(self.viewTop()), .w = strip, .h = @floatCast(self.viewHeight()) };
    const scroll_extent = self.port().extent(&self.current().measure);
    return scrollbar.Geometry.compute(.vertical, track, @floatCast(scroll_extent.viewport), @floatCast(scroll_extent.content), @floatCast(scroll_extent.offset));
}

/// The current tab's scroll offset in the scrollbar's units.
pub fn scrollOffset(self: *App) f32 {
    return @floatCast(self.port().extent(&self.current().measure).offset);
}

pub fn seekScroll(self: *App, offset: f32) void {
    self.port().seek(&self.current().measure, offset);
}

/// The current tab as something to scroll, lay out and hit-test.
pub fn port(self: *App) view.Port {
    const tab = self.current();
    const text_width = @max(1, @as(i32, @intFromFloat(self.editorLayout().viewport.w)) - 10);
    self.layouts.configure(theme.global.mono_font, ui.textSize(), if (self.wrap) text_width else null, self.scale);
    var viewport: view.Port = .{ .doc = &tab.doc, .layouts = &self.layouts, .height = self.viewHeight(), .dy = &tab.dy };
    // A compare pads rows so the old pane lines up; the diff follows edits.
    if (tab.compare) |cmp| {
        cmp.refresh(tab.doc.text.items, tab.doc.revision);
        self.pad_context = .{ .cmp = cmp, .layouts = &self.layouts, .text = tab.doc.text.items };
        viewport.pad = .{ .context = &self.pad_context, .padding = @import("compare_view.zig").padding };
    }
    return viewport;
}

/// Advances the scrollbar's hover and scroll feedback.
pub fn stepBar(self: *App, now: i64) void {
    if (self.tabs.items.len == 0) return;
    const tab = self.current();
    const bar = self.scrollbarGeometry();
    const position = @as(f64, @floatFromInt(tab.doc.top)) * 1024 + tab.dy;
    if (self.bar_tab != tab) {
        self.bar_tab = tab;
        self.bar_observed = position;
    }
    const hovered = !self.menu_open and self.close_tab == null and if (bar) |thumb_bar| thumb_bar.overThumb(@floatCast(self.px), @floatCast(self.py)) else false;
    if (self.bar_appearance.step(now, position != self.bar_observed, hovered, self.scroll_drag.active, bar != null)) self.dirty = true;
    self.bar_observed = position;
}

/// How long the event loop may sleep before the scrollbar needs a frame.
pub fn barTimeout(self: *const App, now: i64) ?u32 {
    if (self.bar_appearance.active) return 16;
    if (self.bar_appearance.deadline) |deadline| return @intCast(std.math.clamp(deadline - now, 0, 60_000));
    return null;
}

pub fn handleScroll(self: *App, amount: f64) void {
    if (self.close_tab != null or self.menu_open) return;
    if (self.py >= 0 and self.py < self.topInset()) {
        var storage: [@import("ui").tab_strip.max_tabs]@import("ui").client_tabs.Tab = undefined;
        self.stripAction(self.strip.scroll(@floatFromInt(self.w), self.stripTabs(&storage), @truncate(self.current().id), amount));
    } else if (self.shift and !self.wrap) {
        self.current().scroll_x = @max(0, self.current().scroll_x + amount * 3);
    } else {
        self.port().scrollBy(amount * 3);
    }
    self.dirty = true;
}

/// The cursor's rectangle in Pango units, with `y` measured from the top
/// of the text view. A cursor too far away to measure without scrolling
/// is reported well outside the view, above or below it.
pub fn caretRect(self: *App) pango.Rectangle {
    const doc = self.document();
    const row = self.port().locate(doc.cursor) orelse return .{ .x = 0, .y = if (doc.cursor < doc.top) -far else far, .width = 0, .height = 18 * 1024 };
    var rectangle: pango.Rectangle = undefined;
    pango.pango_layout_get_cursor_pos(row.line.layout, row.line.index(doc.cursor), &rectangle, null);
    rectangle.y += @intFromFloat((row.y + row.line.above) * 1024);
    return rectangle;
}

/// Like `caretRect`, but first scrolls to a cursor that is far away.
pub fn caretRectNear(self: *App) pango.Rectangle {
    var caret = self.caretRect();
    if (caret.y <= -far / 2 or caret.y >= far / 2) {
        self.port().jumpTo(self.document().cursor);
        caret = self.caretRect();
    }
    return caret;
}

pub fn inputRectangle(self: *App) pango.Rectangle {
    const caret = self.caretRect();
    return .{ .x = @intFromFloat(@as(f64, @floatFromInt(caret.x)) / 1024 + self.textOriginX() - self.current().scroll_x), .y = @intFromFloat(@as(f64, @floatFromInt(caret.y)) / 1024 + self.viewTop()), .width = 2, .height = @max(1, @divTrunc(caret.height, 1024)) };
}

pub fn reveal(self: *App) void {
    const caret = self.caretRectNear();
    const tab = self.current();
    const y = @as(f64, @floatFromInt(caret.y)) / 1024;
    const h = @as(f64, @floatFromInt(caret.height)) / 1024;
    const viewport = self.port();
    if (y < 0) viewport.scrollBy(y) else if (y + h > viewport.height) viewport.scrollBy(y + h - viewport.height);
    if (!self.wrap) {
        const x = @as(f64, @floatFromInt(caret.x)) / 1024;
        tab.scroll_x = @max(0, @max(x - (self.editorLayout().viewport.w - 10) + 8, @min(tab.scroll_x, x)));
    }
    self.changed();
}
