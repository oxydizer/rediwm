//! PDF viewer scrolling: bars, wheel, navigation and search jumps.

const std = @import("std");
const App = @import("app.zig").App;
const layout = @import("layout.zig");
const worker = @import("worker.zig");
const ui_theme = @import("ui").theme;
const scrollbar = @import("ui").widgets.scrollbar;
const a = @import("app.zig").a;
const Rect = @import("app.zig").Rect;

/// Horizontal scrollbar along the canvas's bottom edge, or null when the
/// pages fit.
pub fn hbar(self: *const App) ?scrollbar.Geometry {
    if (self.doc_layout == null) return null;
    const canvas = self.canvasRect();
    const strip = scrollbar.gutter(ui_theme.global.scrollbar_width);
    const track: scrollbar.Rect = .{ .x = @floatCast(canvas.x), .y = @as(f32, @floatCast(canvas.y + canvas.h)) - strip, .w = @floatCast(canvas.w), .h = strip };
    return scrollbar.Geometry.compute(.horizontal, track, @floatCast(canvas.w), @floatCast(self.contentWidth()), @floatCast(self.scroll_x));
}

/// Advances the scrollbar's hover and scroll feedback.
pub fn stepBar(self: *App, now: i64) void {
    const bar = self.hbar();
    const hovered = if (bar) |thumb_bar| thumb_bar.overThumb(@floatCast(self.px), @floatCast(self.py)) else false;
    if (self.hbar_appearance.step(now, self.scroll_x != self.hbar_observed, hovered, self.hbar_drag.active, bar != null)) self.dirty = true;
    self.hbar_observed = self.scroll_x;
}

/// How long the event loop may sleep before the scrollbar needs a frame.
pub fn barTimeout(self: *const App, now: i64) ?u32 {
    if (self.hbar_appearance.active) return 16;
    if (self.hbar_appearance.deadline) |deadline| return @intCast(std.math.clamp(deadline - now, 0, 60_000));
    return null;
}

pub fn handleHorizontalScroll(self: *App, delta: f64) void {
    self.scroll_x = std.math.clamp(self.scroll_x + delta * 30.0, 0.0, self.maxScrollX());
    self.dirty = true;
}

pub fn goToPage(self: *App, page: usize) void {
    if (self.doc_layout == null or self.n_pages == 0) return;
    const p_idx = std.math.clamp(page, 0, self.n_pages - 1);
    self.current_page = p_idx;
    const doc_layout = self.doc_layout.?;
    self.scroll_y = @max(0.0, doc_layout.pages[p_idx].y_offset - 16.0);
    self.anchor = .{ .page_index = p_idx, .rel_y = 0.0 };
    self.updateTitle();
    self.dirty = true;
}

pub fn scrollToMatch(self: *App, match_idx: usize) void {
    if (self.search_matches.items.len == 0 or self.doc_layout == null) return;
    self.search_match_idx = match_idx % self.search_matches.items.len;
    const match = self.search_matches.items[self.search_match_idx];
    const doc_layout = self.doc_layout.?;
    if (match.page_index < doc_layout.pages.len) {
        const pages = doc_layout.pages[match.page_index];
        const match_y = pages.y_offset + match.rect.y * layout.PTS_TO_LOGICAL * self.zoom;
        self.scroll_y = @max(0.0, match_y - 100.0);
        self.current_page = match.page_index;
        self.anchor = layout.anchorFromScroll(doc_layout.pages, self.scroll_y, self.canvasRect().h);
        self.updateTitle();
        self.dirty = true;
    }
}

pub fn executeSearch(self: *App) void {
    const query = self.search_editor.text.items;
    self.search_matches.clearRetainingCapacity();
    self.search_match_idx = 0;
    if (query.len == 0 or self.n_pages == 0) {
        self.dirty = true;
        return;
    }

    const query_z = a.dupeSentinel(u8, query, 0) catch return;
    defer a.free(query_z);

    for (0..self.n_pages) |page| {
        self.worker.requestSearch(query_z, page, self.generation) catch {};
    }
}

pub fn handleScroll(self: *App, delta: f64) void {
    const sidebar = self.sidebarRect();
    if (self.sidebar_open and sidebar.contains(self.px, self.py)) {
        const max_sb = if (self.sidebar_layout) |sidebar_layout| @max(0.0, sidebar_layout.total_height - sidebar.h) else 0.0;
        self.sidebar_scroll_y = std.math.clamp(self.sidebar_scroll_y + delta * 25.0, 0.0, max_sb);
        self.dirty = true;
        return;
    }

    const doc_layout = self.doc_layout orelse return;
    const canvas = self.canvasRect();
    const max_scroll = @max(0.0, doc_layout.total_height - canvas.h);
    self.scroll_y = std.math.clamp(self.scroll_y + delta * 30.0, 0.0, max_scroll);
    self.anchor = layout.anchorFromScroll(doc_layout.pages, self.scroll_y, canvas.h);
    if (self.anchor.page_index != self.current_page) {
        self.current_page = self.anchor.page_index;
        self.updateTitle();
    }
    self.dirty = true;
}

pub fn scrollViewport(self: *App, direction: f64) void {
    const doc_layout = self.doc_layout orelse return;
    const canvas = self.canvasRect();
    const distance = @max(100.0, canvas.h * 0.85) * direction;
    const max_scroll = @max(0.0, doc_layout.total_height - canvas.h);
    self.scroll_y = std.math.clamp(self.scroll_y + distance, 0.0, max_scroll);
    self.anchor = layout.anchorFromScroll(doc_layout.pages, self.scroll_y, canvas.h);
    if (self.anchor.page_index != self.current_page) {
        self.current_page = self.anchor.page_index;
        self.updateTitle();
    }
    self.dirty = true;
}
