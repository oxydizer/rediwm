//! PDF viewer scrolling: bars, wheel, navigation and search jumps.

const std = @import("std");
const App = @import("app.zig").App;
const layout = @import("layout.zig");
const scrollbar = @import("ui").widgets.scrollbar;
const a = @import("app.zig").a;

pub const BarState = struct {
    drag: scrollbar.Drag = .{},
    appearance: scrollbar.Appearance = .{},
    observed: f64 = 0,
};

pub fn scrollbarGeometry(self: *const App, axis: scrollbar.Axis) ?scrollbar.Geometry {
    const document = self.doc_layout orelse return null;
    const canvas = self.canvasRect();
    const area = self.canvasArea();
    const track: scrollbar.Rect = switch (axis) {
        .vertical => .{ .x = @floatCast(canvas.x + canvas.w), .y = @floatCast(canvas.y), .w = @floatCast(area.w - canvas.w), .h = @floatCast(canvas.h) },
        .horizontal => .{ .x = @floatCast(canvas.x), .y = @floatCast(canvas.y + canvas.h), .w = @floatCast(canvas.w), .h = @floatCast(area.h - canvas.h) },
    };
    const viewport = if (axis == .vertical) canvas.h else canvas.w;
    const extent = if (axis == .vertical) document.total_height else self.contentWidth();
    return scrollbar.Geometry.compute(axis, track, @floatCast(viewport), @floatCast(extent), @floatCast(self.scrollbarOffset(axis)));
}

pub fn scrollbarOffset(self: *const App, axis: scrollbar.Axis) f64 {
    return if (axis == .vertical) self.scroll_y else self.scroll_x;
}

pub fn seekScrollbar(self: *App, axis: scrollbar.Axis, offset: f64) void {
    if (axis == .vertical) return self.setVerticalScroll(offset);
    self.scroll_x = std.math.clamp(offset, 0, self.maxScrollX());
    self.dirty = true;
}

/// Advances scrollbar feedback and damages the gutters that changed.
pub fn stepBar(self: *App, now: i64) void {
    for (std.meta.tags(scrollbar.Axis)) |axis| {
        const state = self.scrollbars.getPtr(axis);
        const geometry = self.scrollbarGeometry(axis);
        const offset = self.scrollbarOffset(axis);
        if (geometry == null) state.drag.end();
        const hovered = if (geometry) |bar| self.dialog == .none and bar.overThumb(@floatCast(self.px), @floatCast(self.py)) else false;
        if (state.appearance.step(now, offset != state.observed, hovered, state.drag.active, geometry != null)) {
            if (geometry) |bar| self.pointer_damage.add(.around(bar.track.x, bar.track.y, bar.track.w, bar.track.h));
        }
        state.observed = offset;
    }
}

/// How long the event loop may sleep before either scrollbar needs a frame.
pub fn barTimeout(self: *const App, now: i64) ?u32 {
    var timeout: ?u32 = null;
    for (&self.scrollbars.values) |*state| {
        const wait: u32 = if (state.appearance.active) 16 else if (state.appearance.deadline) |deadline|
            @intCast(std.math.clamp(deadline - now, 0, 60_000))
        else
            continue;
        timeout = if (timeout) |earlier| @min(earlier, wait) else wait;
    }
    return timeout;
}

pub fn handleHorizontalScroll(self: *App, delta: f64) void {
    self.seekScrollbar(.horizontal, self.scroll_x + delta * 30.0);
}

pub fn setVerticalScroll(self: *App, offset: f64) void {
    const doc_layout = self.doc_layout orelse return;
    self.scroll_y = std.math.clamp(offset, 0, self.maxScrollY());
    self.anchor = layout.anchorFromScroll(doc_layout.pages, self.scroll_y, self.canvasRect().h);
    if (self.anchor.page_index != self.current_page) {
        self.current_page = self.anchor.page_index;
        self.updateTitle();
    }
    self.dirty = true;
}

pub fn goToPage(self: *App, page: usize) void {
    if (self.doc_layout == null or self.n_pages == 0) return;
    const p_idx = std.math.clamp(page, 0, self.n_pages - 1);
    self.current_page = p_idx;
    const doc_layout = self.doc_layout.?;
    self.scroll_y = std.math.clamp(doc_layout.pages[p_idx].y_offset - 16.0, 0.0, self.maxScrollY());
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
        self.scroll_y = std.math.clamp(match_y - 100.0, 0.0, self.maxScrollY());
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

    self.setVerticalScroll(self.scroll_y + delta * 30.0);
}

pub fn scrollViewport(self: *App, direction: f64) void {
    const distance = @max(100.0, self.canvasRect().h * 0.85) * direction;
    self.setVerticalScroll(self.scroll_y + distance);
}
