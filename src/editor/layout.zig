//! Resolved client-area geometry for the editor.
//!
//! This module owns arrangement, not widget measurement or painting.
//! Callers supply dimensions obtained from the shared widgets and consume
//! the same resolved rectangles for rendering and input.

const std = @import("std");

pub const SearchMode = enum {
    closed,
    find,
    replace,
};

pub const Rect = struct {
    x: f64 = 0,
    y: f64 = 0,
    w: f64 = 0,
    h: f64 = 0,

    pub fn contains(self: Rect, x: f64, y: f64) bool {
        return x >= self.x and y >= self.y and
            x < self.x + self.w and y < self.y + self.h;
    }
};

pub const Size = struct {
    w: f64,
    h: f64,
};

/// Spacing tokens and dimensions measured from the shared widgets.
pub const Metrics = struct {
    tab_strip_height: f64 = 40,
    status_height: f64 = 26,
    viewport_bottom_gap: f64 = 8,
    viewport_leading_inset: f64 = 12,
    viewport_trailing_inset: f64 = 18,
    gutter_width: f64 = 0,
    /// A compare's header (its label and buttons), and the space between
    /// its two panes.
    compare_header_height: f64 = 40,
    compare_divider: f64 = 14,

    search_leading_inset: f64 = 12,
    search_trailing_inset: f64 = 12,
    search_top_inset: f64 = 3,
    search_bottom_inset: f64 = 5,
    search_row_gap: f64 = 8,
    search_control_gap: f64 = 8,

    field: Size,
    previous: Size = .{ .w = 0, .h = 0 },
    next: Size,
    toggle: Size,
    close: Size,
    replace: Size,
    replace_all: Size,
};

pub const Input = struct {
    width: f64,
    height: f64,
    editor_owned_tabs: bool,
    search: SearchMode = .closed,
    /// Side by side with another version (`compare.zig`): a header, then
    /// the old text on the left and the document on the right.
    compare: bool = false,
};

test "a compare splits the text area into two panes of one width" {
    const metrics: Metrics = .{ .field = .{ .w = 0, .h = 32 }, .next = .{ .w = 0, .h = 0 }, .toggle = .{ .w = 0, .h = 0 }, .close = .{ .w = 0, .h = 0 }, .replace = .{ .w = 0, .h = 0 }, .replace_all = .{ .w = 0, .h = 0 }, .gutter_width = 40 };
    const l = Layout.resolve(.{ .width = 1000, .height = 600, .editor_owned_tabs = false, .compare = true }, metrics);
    try std.testing.expectEqual(l.old_view.w, l.viewport.w);
    try std.testing.expectEqual(l.compare_header.y + l.compare_header.h, l.viewport.y);
    try std.testing.expect(l.old_view.x + l.old_view.w < l.gutter.x);
    try std.testing.expect(l.viewport.x + l.viewport.w <= 1000);
    const plain = Layout.resolve(.{ .width = 1000, .height = 600, .editor_owned_tabs = false }, metrics);
    try std.testing.expectEqual(@as(f64, 0), plain.old_view.w);
}

/// All rectangles are in client-local logical coordinates.
pub const Layout = struct {
    tab_strip: Rect = .{},
    search_panel: Rect = .{},
    query: Rect = .{},
    previous: Rect = .{},
    next: Rect = .{},
    toggle: Rect = .{},
    close: Rect = .{},
    replacement: Rect = .{},
    replace: Rect = .{},
    replace_all: Rect = .{},
    gutter: Rect = .{},
    viewport: Rect = .{},
    status: Rect = .{},
    /// A compare's header, the old text's line numbers and the old text.
    /// `old_view` is exactly as wide as `viewport`, so unchanged lines wrap
    /// alike and stand level.
    compare_header: Rect = .{},
    old_gutter: Rect = .{},
    old_view: Rect = .{},

    fn placeButton(
        x: f64,
        row_y: f64,
        row_height: f64,
        measured: Size,
    ) Rect {
        const h = @min(@max(0, measured.h), row_height);
        return .{
            .x = x,
            .y = row_y + (row_height - h) / 2,
            .w = @max(0, measured.w),
            .h = h,
        };
    }

    pub fn resolve(input: Input, metrics: Metrics) Layout {
        const width = @max(0, input.width);
        const height = @max(0, input.height);
        const strip_height = if (input.editor_owned_tabs)
            @min(metrics.tab_strip_height, height)
        else
            0;
        const has_search = input.search != .closed;
        const has_replace = input.search == .replace;
        const field_height = @max(0, metrics.field.h);
        const search_height = if (!has_search)
            0
        else
            metrics.search_top_inset + field_height +
                (if (has_replace) metrics.search_row_gap + field_height else 0) +
                metrics.search_bottom_inset;

        const search_top = strip_height;
        const header_height = if (input.compare) metrics.compare_header_height else 0;
        const header_top = @min(height, strip_height + search_height);
        const content_top = @min(height, header_top + header_height);
        const status_top = @max(0, height - metrics.status_height);
        const viewport_bottom = @max(
            content_top,
            status_top - metrics.viewport_bottom_gap,
        );
        const gutter_width = @min(
            @max(0, metrics.gutter_width),
            @max(0, width - metrics.viewport_leading_inset - metrics.viewport_trailing_inset),
        );

        const left = @min(width, @max(0, metrics.search_leading_inset));
        const right = @max(left, width - @max(0, metrics.search_trailing_inset));
        const available = right - left;
        const gap = @max(0, metrics.search_control_gap);
        const row_y = search_top + metrics.search_top_inset;

        var out: Layout = .{
            .tab_strip = if (input.editor_owned_tabs)
                .{ .x = 0, .y = 0, .w = width, .h = strip_height }
            else
                .{},
            .search_panel = if (has_search)
                .{ .x = 0, .y = search_top, .w = width, .h = search_height }
            else
                .{},
            .gutter = if (gutter_width > 0)
                .{
                    .x = metrics.viewport_leading_inset,
                    .y = content_top,
                    .w = gutter_width,
                    .h = @max(0, viewport_bottom - content_top),
                }
            else
                .{},
            .viewport = .{
                .x = metrics.viewport_leading_inset + gutter_width,
                .y = content_top,
                .w = @max(
                    0,
                    width - metrics.viewport_leading_inset -
                        metrics.viewport_trailing_inset - gutter_width,
                ),
                .h = @max(0, viewport_bottom - content_top),
            },
            .status = .{
                .x = 0,
                .y = status_top,
                .w = width,
                .h = height - status_top,
            },
        };

        if (input.compare) {
            out.compare_header = .{ .x = 0, .y = header_top, .w = width, .h = content_top - header_top };
            // Two panes, each a gutter (when shown) and text of one width.
            const inner = @max(0, width - metrics.viewport_leading_inset - metrics.viewport_trailing_inset - metrics.compare_divider);
            const pane_text = @max(0, @floor(inner / 2) - gutter_width);
            const view_h = @max(0, viewport_bottom - content_top);
            const left_x = metrics.viewport_leading_inset;
            if (gutter_width > 0) out.old_gutter = .{ .x = left_x, .y = content_top, .w = gutter_width, .h = view_h };
            out.old_view = .{ .x = left_x + gutter_width, .y = content_top, .w = pane_text, .h = view_h };
            const right_x = out.old_view.x + pane_text + metrics.compare_divider;
            if (gutter_width > 0) out.gutter = .{ .x = right_x, .y = content_top, .w = gutter_width, .h = view_h };
            out.viewport = .{ .x = right_x + gutter_width, .y = content_top, .w = pane_text, .h = view_h };
        }

        if (!has_search) return out;

        // Both rows use one grid: field, two action columns, then the icons.
        // Use the wider button in each column even when Replace is collapsed,
        // so opening it does not move the query or its controls.
        const first_width = @max(0, metrics.previous.w, metrics.replace.w);
        const second_width = @max(0, metrics.next.w, metrics.replace_all.w);
        const action_height = @max(metrics.previous.h, metrics.next.h, metrics.replace.h, metrics.replace_all.h);
        const close_width = @min(available, @max(0, metrics.close.w));
        const close_x = right - close_width;

        // On a narrow window, keep space for typing and share the squeeze
        // between the two action columns rather than collapsing just one.
        const min_field_width: f64 = 72;
        const toggle_width = @max(0, metrics.toggle.w);
        const preferred = min_field_width + first_width + second_width + toggle_width + 4 * gap;
        const fit = @min(1, (available - close_width) / preferred);
        const fitted_gap = gap * fit;
        const second = Size{ .w = second_width * fit, .h = action_height };
        const first = Size{ .w = first_width * fit, .h = action_height };
        const toggle = Size{ .w = toggle_width * fit, .h = metrics.toggle.h };
        const toggle_x = close_x - fitted_gap - toggle.w;
        const second_x = toggle_x - fitted_gap - second.w;
        const first_x = second_x - fitted_gap - first.w;
        const field_width = @max(0, first_x - fitted_gap - left);

        out.close = placeButton(close_x, row_y, field_height, .{ .w = close_width, .h = metrics.close.h });
        out.toggle = placeButton(toggle_x, row_y, field_height, toggle);
        out.next = placeButton(second_x, row_y, field_height, second);
        out.previous = placeButton(first_x, row_y, field_height, first);
        out.query = .{ .x = left, .y = row_y, .w = field_width, .h = field_height };

        if (has_replace) {
            const replacement_y = row_y + field_height + metrics.search_row_gap;
            out.replace_all = placeButton(second_x, replacement_y, field_height, second);
            out.replace = placeButton(first_x, replacement_y, field_height, first);
            out.replacement = .{ .x = left, .y = replacement_y, .w = field_width, .h = field_height };
        }

        return out;
    }
};

fn testMetrics() Metrics {
    return .{
        .field = .{ .w = 200, .h = 44 },
        .previous = .{ .w = 64, .h = 28 },
        .next = .{ .w = 54, .h = 28 },
        .toggle = .{ .w = 28, .h = 28 },
        .close = .{ .w = 28, .h = 28 },
        .replace = .{ .w = 72, .h = 28 },
        .replace_all = .{ .w = 96, .h = 28 },
    };
}

test "titlebar tabs do not consume client-area height" {
    const metrics = testMetrics();
    const titlebar = Layout.resolve(.{
        .width = 900,
        .height = 620,
        .editor_owned_tabs = false,
    }, metrics);
    const editor_tabs = Layout.resolve(.{
        .width = 900,
        .height = 620,
        .editor_owned_tabs = true,
    }, metrics);

    try std.testing.expectEqual(@as(f64, 0), titlebar.tab_strip.h);
    try std.testing.expectEqual(@as(f64, 0), titlebar.viewport.y);
    try std.testing.expectEqual(metrics.tab_strip_height, editor_tabs.tab_strip.h);
    try std.testing.expectEqual(metrics.tab_strip_height, editor_tabs.viewport.y);
}

test "find panel and viewport share one resolved boundary" {
    const metrics = testMetrics();
    const layout = Layout.resolve(.{
        .width = 900,
        .height = 620,
        .editor_owned_tabs = false,
        .search = .find,
    }, metrics);

    try std.testing.expectEqual(
        layout.search_panel.y + layout.search_panel.h,
        layout.viewport.y,
    );
    try std.testing.expectEqual(@as(f64, 44), layout.query.h);
    try std.testing.expect(layout.next.x > layout.query.x);
    try std.testing.expect(layout.close.x > layout.toggle.x);
    try std.testing.expectEqual(@as(f64, 28), layout.next.h);
    try std.testing.expectEqual(@as(f64, 8), layout.next.y - layout.query.y);
}

test "replace row participates in the panel's measured height" {
    const metrics = testMetrics();
    const find = Layout.resolve(.{
        .width = 900,
        .height = 620,
        .editor_owned_tabs = true,
        .search = .find,
    }, metrics);
    const replace = Layout.resolve(.{
        .width = 900,
        .height = 620,
        .editor_owned_tabs = true,
        .search = .replace,
    }, metrics);

    try std.testing.expectEqual(
        find.search_panel.h + metrics.search_row_gap + metrics.field.h,
        replace.search_panel.h,
    );
    try std.testing.expectEqual(
        replace.query.y + replace.query.h + metrics.search_row_gap,
        replace.replacement.y,
    );
    try std.testing.expectEqual(
        replace.search_panel.y + replace.search_panel.h,
        replace.viewport.y,
    );
    try std.testing.expectEqual(find.query, replace.query);
    try std.testing.expectEqual(find.previous, replace.previous);
    try std.testing.expectEqual(find.next, replace.next);
    try std.testing.expectEqual(find.toggle, replace.toggle);
    try std.testing.expectEqual(find.close, replace.close);
    try expectAlignedSearchColumns(replace);
    try std.testing.expectEqual(metrics.replace.w, replace.previous.w);
    try std.testing.expectEqual(metrics.replace_all.w, replace.next.w);
}

fn expectAlignedSearchColumns(resolved: Layout) !void {
    for ([_][2]Rect{
        .{ resolved.query, resolved.replacement },
        .{ resolved.previous, resolved.replace },
        .{ resolved.next, resolved.replace_all },
    }) |pair| {
        try std.testing.expectEqual(pair[0].x, pair[1].x);
        try std.testing.expectEqual(pair[0].w, pair[1].w);
        try std.testing.expectEqual(pair[0].h, pair[1].h);
    }
    try std.testing.expect(resolved.query.x + resolved.query.w <= resolved.previous.x);
    try std.testing.expect(resolved.previous.x + resolved.previous.w <= resolved.next.x);
    try std.testing.expect(resolved.next.x + resolved.next.w <= resolved.toggle.x);
    try std.testing.expect(resolved.toggle.x + resolved.toggle.w <= resolved.close.x);
}

test "search controls stay within a narrow client area" {
    const layout = Layout.resolve(.{
        .width = 120,
        .height = 300,
        .editor_owned_tabs = false,
        .search = .replace,
    }, testMetrics());

    try expectAlignedSearchColumns(layout);
    try std.testing.expect(layout.query.w > 0);
    try std.testing.expect(layout.next.w > 0 and layout.toggle.w > 0);
    try std.testing.expect(layout.query.x >= 0);
    try std.testing.expect(layout.query.x + layout.query.w <= 120);
    try std.testing.expect(layout.close.x + layout.close.w <= 120);
    try std.testing.expect(layout.replacement.x >= 0);
    try std.testing.expect(layout.replace_all.x + layout.replace_all.w <= 120);
}

test "viewport and status stay inside short client areas" {
    const layout = Layout.resolve(.{
        .width = 320,
        .height = 40,
        .editor_owned_tabs = true,
        .search = .replace,
    }, testMetrics());

    try std.testing.expect(layout.viewport.h >= 0);
    try std.testing.expect(layout.status.y >= 0);
    try std.testing.expect(layout.status.y + layout.status.h <= 40);
    try std.testing.expect(layout.query.w >= 0);
    try std.testing.expect(layout.replacement.w >= 0);
}

test "line-number gutter reserves its width before shifting the text viewport" {
    const metrics = testMetrics();
    const plain = Layout.resolve(.{
        .width = 900,
        .height = 620,
        .editor_owned_tabs = false,
    }, metrics);
    const numbered = Layout.resolve(.{
        .width = 900,
        .height = 620,
        .editor_owned_tabs = false,
    }, .{
        .field = metrics.field,
        .previous = metrics.previous,
        .next = metrics.next,
        .toggle = metrics.toggle,
        .close = metrics.close,
        .replace = metrics.replace,
        .replace_all = metrics.replace_all,
        .gutter_width = 52,
    });

    try std.testing.expectEqual(@as(f64, 12), numbered.gutter.x);
    try std.testing.expectEqual(@as(f64, 52), numbered.gutter.w);
    try std.testing.expectEqual(plain.viewport.x + 52, numbered.viewport.x);
    try std.testing.expectEqual(plain.viewport.w - 52, numbered.viewport.w);
    try std.testing.expectEqual(plain.viewport.y, numbered.gutter.y);
    try std.testing.expectEqual(plain.viewport.h, numbered.gutter.h);
}
