//! PDF viewer painting: canvas, sidebar, toolbar, search bar and dialogs.

const std = @import("std");
const i18n = @import("i18n");
const tr = i18n.tr;
const app_mod = @import("app.zig");
const App = app_mod.App;
const Action = @import("app.zig").Action;
const c = @import("c.zig");
const document = @import("document.zig");
const layout = @import("layout.zig");
const cache = @import("cache.zig");
const shell_ui = @import("ui").cairo;
const ui_button = @import("ui").widgets.button;
const ui_field = @import("ui").widgets.field;
const ui_dialog = @import("ui").widgets.dialog;
const ui_theme = @import("ui").theme;
const scrollbar = @import("ui").widgets.scrollbar;
const IconId = @import("ui").layout.IconId;
const a = @import("app.zig").a;
const toolbar_buttons = @import("app.zig").toolbar_buttons;
const toolbar_button_y = @import("app.zig").toolbar_button_y;
const toolbar_button_h = @import("app.zig").toolbar_button_h;

fn drawContentGlow(
    cr: *c.api.cairo_t,
    rect: app_mod.Rect,
    px: f64,
    py: f64,
    clip: ?app_mod.Rect,
) void {
    const shell_clip: ?shell_ui.Rect = if (clip) |area| app_mod.shellRect(area) else null;
    shell_ui.drawProximityGlow(
        cr,
        app_mod.shellRect(rect),
        7,
        .{ .x = px, .y = py },
        shell_clip,
    );
}

pub fn render(self: *App, cr: *c.api.cairo_t) void {
    // Render reading canvas
    self.renderCanvas(cr);

    // Render sidebar
    if (self.sidebar_open) {
        self.renderSidebar(cr);
    }

    // Render top toolbar
    self.renderToolbar(cr);

    // Render in-page search bar
    if (self.search_open) {
        self.renderSearchBar(cr);
    }

    // Render modal dialog
    if (self.dialog != .none) {
        self.renderDialog(cr);
    }
}

pub fn renderCanvas(self: *App, cr: *c.api.cairo_t) void {
    const area = self.canvasArea();
    if (area.w <= 0 or area.h <= 0) return;

    c.api.cairo_save(cr);
    defer c.api.cairo_restore(cr);

    c.api.cairo_rectangle(cr, area.x, area.y, area.w, area.h);
    c.api.cairo_clip(cr);

    // Clear the pages and the reserved scrollbar gutters together.
    c.api.cairo_set_operator(cr, c.api.CAIRO_OPERATOR_SOURCE);
    shell_ui.setSource(cr, ui_theme.global.app_bg);
    c.api.cairo_paint(cr);
    c.api.cairo_set_operator(cr, c.api.CAIRO_OPERATOR_OVER);

    paintPages(self, cr, self.canvasRect());
    const palette = ui_theme.shellPalette();
    for (std.meta.tags(scrollbar.Axis)) |axis| {
        const bar = self.scrollbarGeometry(axis) orelse continue;
        const appearance = self.scrollbars.get(axis).appearance;
        shell_ui.drawScrollbarAt(cr, scrollbar.look(bar, appearance, ui_theme.global.scrollbar_width, palette), .{ .x = self.px, .y = self.py });
    }
}

fn paintPages(self: *App, cr: *c.api.cairo_t, canvas: app_mod.Rect) void {
    if (canvas.w <= 0 or canvas.h <= 0) return;
    c.api.cairo_save(cr);
    defer c.api.cairo_restore(cr);
    c.api.cairo_rectangle(cr, canvas.x, canvas.y, canvas.w, canvas.h);
    c.api.cairo_clip(cr);

    if (self.loading) {
        shell_ui.setSource(cr, ui_theme.global.window_fg);
        const msg = tr("Opening document...");
        shell_ui.drawText(cr, msg, canvas.x + @max(20.0, (canvas.w - shell_ui.measureText(cr, msg, shell_ui.textSize(), false)) / 2.0), canvas.y + canvas.h / 2.0, shell_ui.textSize(), false);
        return;
    }

    if (self.doc_layout == null or self.n_pages == 0) {
        shell_ui.setSource(cr, ui_theme.global.window_fg);
        const msg = if (self.error_message) |message| message else tr("No document open. Click 'Open' or press Ctrl+O.");
        shell_ui.drawText(cr, msg, canvas.x + @max(20.0, (canvas.w - shell_ui.measureText(cr, msg, shell_ui.textSize(), false)) / 2.0), canvas.y + canvas.h / 2.0, shell_ui.textSize(), false);
        return;
    }

    const doc_layout = self.doc_layout.?;
    const vis = layout.findVisiblePages(doc_layout.pages, self.scroll_y, canvas.h);
    if (vis == null) return;

    const effective_scale = self.zoom * @as(f64, @floatFromInt(self.scale));

    for (vis.?.start_index..vis.?.end_index + 1) |i| {
        const pages = doc_layout.pages[i];
        const page_x = self.pageX(canvas, pages);
        const page_y = canvas.y + pages.y_offset - self.scroll_y;

        // Page drop shadow
        shell_ui.setSource(cr, ui_theme.global.pdf_page_shadow);
        c.api.cairo_rectangle(cr, page_x + 2.0, page_y + 3.0, pages.logical_width, pages.logical_height);
        c.api.cairo_fill(cr);

        // White paper background
        c.api.cairo_set_source_rgb(cr, 1.0, 1.0, 1.0);
        c.api.cairo_rectangle(cr, page_x, page_y, pages.logical_width, pages.logical_height);
        c.api.cairo_fill(cr);

        // Check page cache
        var painted_pixels = false;
        if (self.tileSpan(canvas, pages)) |span| {
            var tiles: [64]?*cache.CachedPage = undefined;
            var count: usize = 0;
            var complete = true;
            for (span.y0..span.y1) |ty| for (span.x0..span.x1) |tx| {
                const page_key = cache.PageKey.init(self.generation, i, effective_scale, self.rotation, span.key(tx, ty));
                const cached = self.page_cache.get(page_key);
                complete = complete and cached != null;
                if (count < tiles.len) {
                    tiles[count] = cached;
                    count += 1;
                }
            };
            // An older whole-page raster stands in under missing tiles.
            if (!complete) {
                if (self.page_cache.findBest(self.generation, i, self.rotation)) |best| {
                    self.drawCachedSurface(cr, best, page_x, page_y, pages.logical_width, pages.logical_height);
                    painted_pixels = true;
                }
            }
            count = 0;
            for (span.y0..span.y1) |ty| for (span.x0..span.x1) |tx| {
                if (count >= tiles.len) break;
                defer count += 1;
                const cached = tiles[count] orelse continue;
                const tile_key = span.key(tx, ty);
                self.drawRaster(cr, cached, page_x, page_y, @floatFromInt(tile_key.x), @floatFromInt(tile_key.y));
                painted_pixels = true;
            };
        } else {
            const page_key = cache.PageKey.init(self.generation, i, effective_scale, self.rotation, null);
            if (self.page_cache.get(page_key)) |cached| {
                self.drawRaster(cr, cached, page_x, page_y, 0, 0);
                painted_pixels = true;
            }
        }

        // Fallback: draw best cached scale while sharp zoom renders!
        if (!painted_pixels) {
            if (self.page_cache.findBest(self.generation, i, self.rotation)) |best| {
                self.drawCachedSurface(cr, best, page_x, page_y, pages.logical_width, pages.logical_height);
            } else {
                // Placeholder while page is rendering
                shell_ui.setSource(cr, ui_theme.global.pdf_loading);
                var buf: [96]u8 = undefined;
                const loading_msg = i18n.fmt(&buf, tr("Rendering page {value}..."), .{ .value = i + 1 }) catch "";
                shell_ui.drawText(cr, loading_msg, page_x + @max(20.0, (pages.logical_width - shell_ui.measureText(cr, loading_msg, shell_ui.textSize(), false)) / 2.0), page_y + pages.logical_height / 2.0, shell_ui.textSize(), false);
            }
        }

        // Page border
        shell_ui.setSource(cr, ui_theme.global.pdf_page_border);
        c.api.cairo_set_line_width(cr, 1.0);
        c.api.cairo_rectangle(cr, page_x, page_y, pages.logical_width, pages.logical_height);
        c.api.cairo_stroke(cr);

        // Paint search matches on this page
        if (self.search_open) {
            for (self.search_matches.items, 0..) |search_match, m_idx| {
                if (search_match.page_index == i) {
                    const view_rect = layout.pageRectToView(search_match.rect, pages.pts_size, self.rotation, self.zoom);
                    const is_active = m_idx == self.search_match_idx;
                    if (is_active) {
                        shell_ui.setSource(cr, ui_theme.global.pdf_search_match_active);
                    } else {
                        shell_ui.setSource(cr, ui_theme.global.pdf_search_match);
                    }
                    c.api.cairo_rectangle(cr, page_x + view_rect.x, page_y + view_rect.y, view_rect.w, view_rect.h);
                    c.api.cairo_fill(cr);
                }
            }
        }

        // Paint text selection highlight on this page
        if (self.selection_page == i) {
            if (self.selection_range) |range| {
                if (self.page_contents.get(i)) |content| {
                    shell_ui.setSource(cr, ui_theme.shellPalette().selectionColor());
                    for (content.text_rects[range.start..range.end]) |text_rect| {
                        const view_rect = layout.pageRectToView(text_rect, pages.pts_size, self.rotation, self.zoom);
                        c.api.cairo_rectangle(cr, page_x + view_rect.x, page_y + view_rect.y, view_rect.w, view_rect.h);
                    }
                    c.api.cairo_fill(cr);
                }
            }
        }
    }
}

/// Draws a raster at the current zoom one pixel per device pixel, with
/// the page origin on the device grid: resampling would soften text and
/// leave seams between tiles. `x`, `y` place it within the page raster.
pub fn drawRaster(self: *App, cr: *c.api.cairo_t, cached_page: *cache.CachedPage, page_x: f64, page_y: f64, x: f64, y: f64) void {
    const scale: f64 = @floatFromInt(self.scale);
    const origin_x = @round(page_x * scale);
    const origin_y = @round(page_y * scale);
    self.drawCachedSurface(cr, cached_page, (origin_x + x) / scale, (origin_y + y) / scale, @as(f64, @floatFromInt(cached_page.width)) / scale, @as(f64, @floatFromInt(cached_page.height)) / scale);
}

pub fn drawCachedSurface(self: *App, cr: *c.api.cairo_t, cached_page: *cache.CachedPage, x: f64, y: f64, target_w: f64, target_h: f64) void {
    _ = self;
    const surf = c.api.cairo_image_surface_create_for_data(
        @ptrCast(cached_page.pixels.ptr),
        c.api.CAIRO_FORMAT_ARGB32,
        cached_page.width,
        cached_page.height,
        cached_page.stride,
    );
    if (surf == null or c.api.cairo_surface_status(surf) != c.api.CAIRO_STATUS_SUCCESS) return;
    defer c.api.cairo_surface_destroy(surf);

    c.api.cairo_save(cr);
    defer c.api.cairo_restore(cr);

    c.api.cairo_translate(cr, x, y);
    const sx = target_w / @as(f64, @floatFromInt(cached_page.width));
    const sy = target_h / @as(f64, @floatFromInt(cached_page.height));
    c.api.cairo_scale(cr, sx, sy);
    c.api.cairo_set_source_surface(cr, surf, 0, 0);
    c.api.cairo_paint(cr);
}

pub fn renderSidebar(self: *App, cr: *c.api.cairo_t) void {
    const sidebar = self.sidebarRect();
    c.api.cairo_save(cr);
    defer c.api.cairo_restore(cr);

    c.api.cairo_rectangle(cr, sidebar.x, sidebar.y, sidebar.w, sidebar.h);
    c.api.cairo_clip(cr);

    // Sidebar background
    shell_ui.setSource(cr, ui_theme.global.app_sidebar);
    c.api.cairo_paint(cr);

    // Top tabs: [ Pages ] [ Outline ]
    const tab_w = sidebar.w / 2.0;
    const tab_h = 32.0;
    const idle_tab = if (ui_theme.global.app_sidebar_fg != null) ui_theme.global.app_sidebar else ui_theme.global.app_item;
    shell_ui.setSource(cr, if (self.sidebar_tab == .pages) ui_theme.global.sidebarSelected() else idle_tab);
    c.api.cairo_rectangle(cr, sidebar.x + 4.0, sidebar.y + 4.0, tab_w - 6.0, tab_h - 8.0);
    c.api.cairo_fill(cr);

    shell_ui.setSource(cr, if (self.sidebar_tab == .outline) ui_theme.global.sidebarSelected() else idle_tab);
    c.api.cairo_rectangle(cr, sidebar.x + tab_w + 2.0, sidebar.y + 4.0, tab_w - 6.0, tab_h - 8.0);
    c.api.cairo_fill(cr);

    drawContentGlow(cr, .{ .x = sidebar.x + 4.0, .y = sidebar.y + 4.0, .w = tab_w - 6.0, .h = tab_h - 8.0 }, self.px, self.py, sidebar);
    drawContentGlow(cr, .{ .x = sidebar.x + tab_w + 2.0, .y = sidebar.y + 4.0, .w = tab_w - 6.0, .h = tab_h - 8.0 }, self.px, self.py, sidebar);

    // The selected tab is told apart by its fill, not by a dimmer label.
    shell_ui.setSource(cr, ui_theme.global.sidebarForeground());
    shell_ui.drawText(cr, tr("Pages"), sidebar.x + (tab_w - shell_ui.measureText(cr, tr("Pages"), shell_ui.textSize(), true)) / 2.0, sidebar.y + 20.0, shell_ui.textSize(), true);
    shell_ui.drawText(cr, tr("Outline"), sidebar.x + tab_w + (tab_w - shell_ui.measureText(cr, tr("Outline"), shell_ui.textSize(), true)) / 2.0, sidebar.y + 20.0, shell_ui.textSize(), true);

    // Divider under tabs
    shell_ui.setSource(cr, ui_theme.global.app_divider);
    c.api.cairo_set_line_width(cr, 1.0);
    c.api.cairo_move_to(cr, sidebar.x, sidebar.y + tab_h);
    c.api.cairo_line_to(cr, sidebar.x + sidebar.w, sidebar.y + tab_h);
    c.api.cairo_stroke(cr);

    // Right vertical divider
    c.api.cairo_move_to(cr, sidebar.x + sidebar.w - 0.5, sidebar.y);
    c.api.cairo_line_to(cr, sidebar.x + sidebar.w - 0.5, sidebar.y + sidebar.h);
    c.api.cairo_stroke(cr);

    if (self.sidebar_tab == .pages) {
        self.renderThumbnailCards(cr);
    } else {
        self.renderOutlineList(cr);
    }
}

pub fn renderThumbnailCards(self: *App, cr: *c.api.cairo_t) void {
    const sidebar = self.sidebarRect();
    const sbl = self.sidebar_layout orelse return;
    const vis = layout.findVisibleSidebarCards(sbl.cards, self.sidebar_scroll_y, sidebar.h - 36.0);
    const vis_cards = vis orelse return;

    const card_w = self.sidebar_w - 32.0;

    for (vis_cards.start_index..vis_cards.end_index + 1) |i| {
        const card = sbl.cards[i];
        const card_x = sidebar.x + 16.0;
        const card_y = sidebar.y + 36.0 + card.y_offset - self.sidebar_scroll_y;

        // Card shadow
        shell_ui.setSource(cr, ui_theme.global.pdf_thumbnail_shadow);
        c.api.cairo_rectangle(cr, card_x + 1.0, card_y + 2.0, card_w, card.card_h);
        c.api.cairo_fill(cr);

        // White thumbnail paper
        shell_ui.setSource(cr, ui_theme.global.pdf_thumbnail_bg);
        c.api.cairo_rectangle(cr, card_x, card_y, card_w, card.card_h);
        c.api.cairo_fill(cr);

        // Render thumbnail from cache
        const thumb_key = cache.ThumbKey{
            .generation = self.generation,
            .page_index = i,
            .rotation = self.rotation,
            .card_w = @intFromFloat(card_w),
            .card_h = @intFromFloat(card.card_h),
        };
        if (self.thumb_cache.get(thumb_key)) |thumbnail| {
            const surf = c.api.cairo_image_surface_create_for_data(
                @ptrCast(thumbnail.pixels.ptr),
                c.api.CAIRO_FORMAT_ARGB32,
                thumbnail.width,
                thumbnail.height,
                thumbnail.stride,
            );
            if (surf != null and c.api.cairo_surface_status(surf) == c.api.CAIRO_STATUS_SUCCESS) {
                defer c.api.cairo_surface_destroy(surf);
                c.api.cairo_save(cr);
                c.api.cairo_translate(cr, card_x, card_y);
                const sx = card_w / @as(f64, @floatFromInt(thumbnail.width));
                const sy = card.card_h / @as(f64, @floatFromInt(thumbnail.height));
                c.api.cairo_scale(cr, sx, sy);
                c.api.cairo_set_source_surface(cr, surf, 0, 0);
                c.api.cairo_paint(cr);
                c.api.cairo_restore(cr);
            }
        }

        drawContentGlow(
            cr,
            .{ .x = card_x, .y = card_y, .w = card_w, .h = card.card_h },
            self.px,
            self.py,
            sidebar,
        );

        // Highlight border if active or hover
        const is_current = i == self.current_page;
        const is_hover = self.hover_thumb == i;
        if (is_current) {
            shell_ui.setSource(cr, ui_theme.shellPalette().accent);
            c.api.cairo_set_line_width(cr, 2.5);
        } else if (is_hover) {
            shell_ui.setSource(cr, ui_theme.global.window_dim);
            c.api.cairo_set_line_width(cr, 1.5);
        } else {
            shell_ui.setSource(cr, ui_theme.global.pdf_page_border);
            c.api.cairo_set_line_width(cr, 1.0);
        }
        c.api.cairo_rectangle(cr, card_x, card_y, card_w, card.card_h);
        c.api.cairo_stroke(cr);

        // Page number badge
        var badge: [16]u8 = undefined;
        const badge_str = std.fmt.bufPrint(&badge, "{d}", .{i + 1}) catch "";
        const badge_width = shell_ui.measureText(cr, badge_str, shell_ui.textSize(), is_current);
        shell_ui.setSource(cr, ui_theme.global.sidebarForeground());
        shell_ui.drawText(cr, badge_str, card_x + (card_w - badge_width) / 2.0, card_y + card.card_h + 15.0, shell_ui.textSize(), is_current);
    }
}

pub fn renderOutlineList(self: *App, cr: *c.api.cairo_t) void {
    const sidebar = self.sidebarRect();
    const items = self.outline orelse {
        shell_ui.setSource(cr, ui_theme.global.sidebarForeground());
        shell_ui.drawText(cr, tr("No outline in document"), sidebar.x + 16.0, sidebar.y + 60.0, shell_ui.textSize(), false);
        return;
    };

    const row_h = 28.0;
    for (items, 0..) |item, idx| {
        const row_y = sidebar.y + 40.0 + @as(f64, @floatFromInt(idx)) * row_h - self.sidebar_scroll_y;
        if (row_y + row_h < sidebar.y + 36.0 or row_y > sidebar.y + sidebar.h) continue;

        const is_hover = self.hover_outline == idx;
        if (is_hover) {
            shell_ui.setSource(cr, if (ui_theme.global.app_sidebar_fg != null) ui_theme.global.sidebarSelected() else ui_theme.global.app_item_hover);
            c.api.cairo_rectangle(cr, sidebar.x + 4.0, row_y, sidebar.w - 8.0, row_h);
            c.api.cairo_fill(cr);
        }

        drawContentGlow(
            cr,
            .{ .x = sidebar.x + 4.0, .y = row_y, .w = sidebar.w - 8.0, .h = row_h },
            self.px,
            self.py,
            sidebar,
        );

        const indent = @as(f64, @floatFromInt(item.level)) * 12.0;
        shell_ui.setSource(cr, ui_theme.global.sidebarForeground());
        c.api.cairo_save(cr);
        c.api.cairo_rectangle(cr, sidebar.x + 12.0 + indent, row_y, @max(0.0, sidebar.w - 24.0 - indent), row_h);
        c.api.cairo_clip(cr);
        shell_ui.drawText(cr, item.title, sidebar.x + 12.0 + indent, row_y + 18.0, shell_ui.textSize(), is_hover);
        c.api.cairo_restore(cr);
    }
}

pub fn renderToolbar(self: *App, cr: *c.api.cairo_t) void {
    const toolbar = self.toolbarRect();

    // Background & bottom border
    shell_ui.setSource(cr, ui_theme.global.app_toolbar);
    c.api.cairo_rectangle(cr, toolbar.x, toolbar.y, toolbar.w, toolbar.h);
    c.api.cairo_fill(cr);

    shell_ui.setSource(cr, ui_theme.global.app_divider);
    c.api.cairo_set_line_width(cr, 1.0);
    c.api.cairo_move_to(cr, toolbar.x, toolbar.h - 0.5);
    c.api.cairo_line_to(cr, toolbar.x + toolbar.w, toolbar.h - 0.5);
    c.api.cairo_stroke(cr);

    for (toolbar_buttons) |item| {
        const x = item.x;
        const y = toolbar_button_y;
        const w = item.w;
        const h = toolbar_button_h;
        switch (item.act) {
            .toggle_sidebar => self.renderButtonIcon(cr, x, y, w, h, .view_grid, tr("Toggle sidebar"), item.act),
            .prev_page => self.renderButtonText(cr, x, y, w, h, "◀", item.act),
            .next_page => self.renderButtonText(cr, x, y, w, h, "▶", item.act),
            .zoom_out => self.renderButtonText(cr, x, y, w, h, "−", item.act),
            .zoom_in => self.renderButtonText(cr, x, y, w, h, "+", item.act),
            .fit_width => self.renderToggle(cr, x, y, w, h, tr("Fit width"), self.zoom_mode == .fit_width, item.act),
            .fit_page => self.renderToggle(cr, x, y, w, h, tr("Fit page"), self.zoom_mode == .fit_page, item.act),
            .rotate => self.renderButtonIcon(cr, x, y, w, h, .rotate, tr("Rotate"), item.act),
            .find_toggle => self.renderButtonText(cr, x, y, w, h, if (self.search_open) tr("Find ▲") else tr("Find"), item.act),
            .print => self.renderButtonIcon(cr, x, y, w, h, .print, tr("Print"), item.act),
            else => {},
        }
    }

    // Page number field: [ 3 ] / 42
    var pbuf: [32]u8 = undefined;
    const cur_str = if (self.focus == .page_number)
        self.editor.text.items
    else
        std.fmt.bufPrint(&pbuf, "{d}", .{self.current_page + 1}) catch "1";

    shell_ui.setSource(cr, ui_theme.global.field_bg);
    c.api.cairo_rectangle(cr, 126.0, 8.0, 48.0, 28.0);
    c.api.cairo_fill(cr);
    drawContentGlow(
        cr,
        .{ .x = 126, .y = 8, .w = 48, .h = 28 },
        self.px,
        self.py,
        null,
    );

    shell_ui.setSource(cr, if (self.focus == .page_number) ui_theme.shellPalette().fieldFocusColor() else ui_theme.global.field_border);
    c.api.cairo_set_line_width(cr, 1.0);
    c.api.cairo_rectangle(cr, 126.0, 8.0, 48.0, 28.0);
    c.api.cairo_stroke(cr);

    shell_ui.setSource(cr, ui_theme.global.window_fg);
    if (self.tracePhaseFor(.page_number)) |phase| {
        if (shell_ui.Layer.beginVisible(cr, app_mod.shellRect(self.traceRect(.page_number).?))) |value| {
            var layer = value;
            layer.renderer.palette = ui_theme.shellPalette();
            ui_field.paintTrace(&layer.renderer, layer.local(), 0, phase);
            layer.finish();
        }
    }
    if (self.focus == .page_number) paintActiveField(self, cr, &self.editor, 26.0) else {
        c.api.cairo_save(cr);
        defer c.api.cairo_restore(cr);
        c.api.cairo_rectangle(cr, 130, 8, 40, 28);
        c.api.cairo_clip(cr);
        shell_ui.drawText(cr, cur_str, 130, 26.0, shell_ui.textSize(), false);
    }

    var total_buf: [32]u8 = undefined;
    const total_str = std.fmt.bufPrint(&total_buf, "/ {d}", .{self.n_pages}) catch "";
    shell_ui.setSource(cr, ui_theme.global.window_fg);
    shell_ui.drawText(cr, total_str, 180.0, 26.0, shell_ui.textSize(), false);

    // Zoom level between − and +
    var zbuf: [16]u8 = undefined;
    const zstr = std.fmt.bufPrint(&zbuf, "{d}%", .{@as(i32, @intFromFloat(@round(self.zoom * 100.0)))}) catch "100%";
    const zoom_width = shell_ui.measureText(cr, zstr, shell_ui.textSize(), true);
    shell_ui.drawText(cr, zstr, 246.0 + (36.0 - zoom_width) / 2.0, 26.0, shell_ui.textSize(), true);
}

pub fn fieldTextArea(self: *const App) @import("../files/header.zig").Rect {
    if (self.focus == .page_number) return .{ .x = 130, .y = 8, .w = 40, .h = 28 };
    const bar = self.searchBarRect();
    return .{ .x = bar.x + 10, .y = bar.y, .w = @max(0, bar.w - 110), .h = bar.h };
}

fn paintActiveField(self: *App, cr: *c.api.cairo_t, edit: *@import("../files/editor.zig").Editor, baseline: f64) void {
    const area = fieldTextArea(self);
    const size = shell_ui.textSize();
    edit.normalize();
    const txt = edit.text.items;
    const pen = shell_ui.measureText(cr, txt[0..edit.cursor], size, false);
    edit.scroll = @max(0, @max(pen - @max(0, area.w - 2), @min(edit.scroll, pen)));
    const x = area.x - edit.scroll;
    const metrics = shell_ui.fontMetrics(cr, size);
    const top = baseline - metrics.ascent;
    const h = metrics.ascent + metrics.descent;
    c.api.cairo_save(cr);
    defer c.api.cairo_restore(cr);
    c.api.cairo_rectangle(cr, area.x, area.y, area.w, area.h);
    c.api.cairo_clip(cr);
    const sel = edit.selection();
    const palette = ui_theme.shellPalette();
    if (sel[0] != sel[1]) {
        const left = shell_ui.measureText(cr, txt[0..sel[0]], size, false);
        const right = shell_ui.measureText(cr, txt[0..sel[1]], size, false);
        shell_ui.setSource(cr, palette.selectionColor());
        c.api.cairo_rectangle(cr, x + left, top, right - left, h);
        c.api.cairo_fill(cr);
    }
    shell_ui.setSource(cr, ui_theme.global.window_fg);
    if (txt.len == 0 and self.focus == .search) {
        const fg = ui_theme.global.window_fg;
        shell_ui.setSource(cr, .{ fg[0], fg[1], fg[2], fg[3] * 0.5 });
        shell_ui.drawText(cr, tr("Find in document..."), x, baseline, size, false);
    } else shell_ui.drawText(cr, txt, x, baseline, size, false);
    shell_ui.setSource(cr, palette.caretColor());
    c.api.cairo_rectangle(cr, x + pen, top, palette.caret_width, h);
    c.api.cairo_fill(cr);
}

pub fn renderSearchBar(self: *App, cr: *c.api.cairo_t) void {
    const search_bar = self.searchBarRect();

    // Search bar card background & shadow
    shell_ui.setSource(cr, ui_theme.global.pdf_search_shadow);
    c.api.cairo_rectangle(cr, search_bar.x + 2.0, search_bar.y + 2.0, search_bar.w, search_bar.h);
    c.api.cairo_fill(cr);

    shell_ui.setSource(cr, ui_theme.global.window_bg);
    c.api.cairo_rectangle(cr, search_bar.x, search_bar.y, search_bar.w, search_bar.h);
    c.api.cairo_fill(cr);

    drawContentGlow(cr, .{ .x = search_bar.x + 10.0, .y = search_bar.y, .w = search_bar.w - 110.0, .h = search_bar.h }, self.px, self.py, search_bar);
    const close_x = search_bar.x + search_bar.w - 28.0;
    const next_x = close_x - 28.0;
    const prev_x = next_x - 28.0;
    for ([_]f64{ prev_x, next_x, close_x }) |x| {
        drawContentGlow(cr, .{ .x = x, .y = search_bar.y, .w = 28, .h = search_bar.h }, self.px, self.py, search_bar);
    }

    shell_ui.setSource(cr, ui_theme.global.field_border);
    c.api.cairo_set_line_width(cr, 1.0);
    c.api.cairo_rectangle(cr, search_bar.x, search_bar.y, search_bar.w, search_bar.h);
    c.api.cairo_stroke(cr);

    if (self.tracePhaseFor(.search)) |phase| {
        const query = self.traceRect(.search).?;
        if (shell_ui.Layer.beginVisible(cr, app_mod.shellRect(query))) |value| {
            var layer = value;
            layer.renderer.palette = ui_theme.shellPalette();
            ui_field.paintTrace(&layer.renderer, layer.local(), 0, phase);
            layer.finish();
        }
    }

    // Search input text
    const qtxt = self.search_editor.text.items;
    // Half-strength white, not the shell's blue-gray `faint`.
    const foreground = ui_theme.global.window_fg;
    shell_ui.setSource(cr, if (qtxt.len > 0) foreground else .{ foreground[0], foreground[1], foreground[2], foreground[3] * 0.5 });
    const display_txt = if (qtxt.len > 0) qtxt else tr("Find in document...");
    c.api.cairo_save(cr);
    c.api.cairo_rectangle(cr, search_bar.x + 10.0, search_bar.y, search_bar.w - 110.0, search_bar.h);
    c.api.cairo_clip(cr);
    if (self.focus == .search) paintActiveField(self, cr, &self.search_editor, search_bar.y + 22.0) else
        shell_ui.drawText(cr, display_txt, search_bar.x + 10.0, search_bar.y + 22.0, shell_ui.textSize(), false);
    c.api.cairo_restore(cr);

    // Result count
    var cbuf: [32]u8 = undefined;
    const count_str = if (self.search_matches.items.len > 0)
        std.fmt.bufPrint(&cbuf, "{d}/{d}", .{ self.search_match_idx + 1, self.search_matches.items.len }) catch ""
    else if (qtxt.len > 0)
        "0"
    else
        "";
    shell_ui.setSource(cr, ui_theme.global.window_fg);
    shell_ui.drawText(cr, count_str, search_bar.x + search_bar.w - 95.0, search_bar.y + 22.0, shell_ui.statusSize(), false);

    // Prev, Next, Close glyphs
    shell_ui.setSource(cr, ui_theme.global.window_fg);
    shell_ui.drawText(cr, "▲", search_bar.x + search_bar.w - 55.0, search_bar.y + 22.0, 11, true);
    shell_ui.drawText(cr, "▼", search_bar.x + search_bar.w - 38.0, search_bar.y + 22.0, 11, true);
    shell_ui.drawText(cr, "✕", search_bar.x + search_bar.w - 18.0, search_bar.y + 22.0, 11, true);
}

pub fn renderDialog(self: *App, cr: *c.api.cairo_t) void {
    const dw: f64 = 440;
    const dh: f64 = 190;
    const dx = (@as(f64, @floatFromInt(self.w)) - dw) / 2.0;
    const dy = (@as(f64, @floatFromInt(self.h)) - dh) / 2.0;

    // Dim overlay
    shell_ui.setSource(cr, ui_theme.global.pdf_dialog_backdrop);
    c.api.cairo_rectangle(cr, 0, 0, @floatFromInt(self.w), @floatFromInt(self.h));
    c.api.cairo_fill(cr);

    // The shared card stays opaque when the window background is glass.
    if (shell_ui.Layer.begin(cr, .{ .x = @floatCast(dx), .y = @floatCast(dy), .w = @floatCast(dw), .h = @floatCast(dh) })) |value| {
        var frame = value;
        ui_dialog.paintFrame(&frame.renderer, frame.local());
        frame.finish();
    }

    // Title
    const title = switch (self.dialog) {
        .information => tr("PDF Viewer"),
        .password => tr("Password Required"),
        .none => "",
    };
    shell_ui.setSource(cr, ui_theme.global.window_fg);
    shell_ui.drawText(cr, title, dx + 24.0, dy + 32.0, shell_ui.textSize(), true);

    // Prompt / error message
    if (self.error_message) |msg| {
        shell_ui.setSource(cr, ui_theme.global.danger);
        shell_ui.drawText(cr, msg, dx + 24.0, dy + 58.0, shell_ui.textSize(), false);
    } else {
        shell_ui.setSource(cr, ui_theme.global.window_fg);
        const prompt = switch (self.dialog) {
            .information => tr("Open another PDF from Files in a new window."),
            .password => tr("Document is encrypted. Enter password:"),
            .none => "",
        };
        shell_ui.drawText(cr, prompt, dx + 24.0, dy + 58.0, shell_ui.textSize(), false);
    }

    if (self.dialog == .password) {
        if (shell_ui.Layer.beginVisible(cr, app_mod.shellRect(self.traceRect(.password).?))) |value| {
            var field = value;
            _ = ui_field.paintSecret(&field.renderer, field.local(), .{}, .{ .focused = true, .trace_phase = self.tracePhaseFor(.password), .external_caret = true }, &self.password_input, tr("Password"));
            field.finish();
        }
        // Paint over the completed field layer so its opaque frame cannot
        // cover the shared glow. The glow is edge-weighted and leaves text legible.
        drawContentGlow(
            cr,
            .{ .x = dx + 24, .y = dy + 80, .w = dw - 48, .h = 44 },
            self.px,
            self.py,
            .{ .x = dx, .y = dy, .w = dw, .h = dh },
        );
    }

    const footer = @import("app_pointer.zig");
    const placed = footer.dialogFooter(self);
    for (placed.displayed()) |slot| {
        const r = footer.dialogButtonRect(slot.rect);
        self.renderButtonText(cr, r.x, r.y, r.w, r.h, switch (slot.action.id) {
            .cancel => tr("Cancel"),
            .unlock => tr("Unlock"),
            .close => tr("Close"),
        }, null);
    }
}

pub fn renderButtonText(self: *App, cr: *c.api.cairo_t, x: f64, y: f64, w: f64, h: f64, label: []const u8, action: ?Action) void {
    const proximity: ui_button.ProximitySample = if (action) |act|
        self.buttonProximity(act, self.px, self.py)
    else
        ui_button.sampleProximity(
            .{ .x = @floatCast(x), .y = @floatCast(y), .w = @floatCast(w), .h = @floatCast(h) },
            @floatCast(self.px),
            @floatCast(self.py),
            .{ .x = 0, .y = 0, .w = @floatFromInt(self.w), .h = @floatFromInt(self.h) },
        );
    const is_hover = self.px >= x and self.px <= x + w and self.py >= y and self.py <= y + h;
    var layer = shell_ui.Layer.beginVisible(cr, .{ .x = @floatCast(x), .y = @floatCast(y), .w = @floatCast(w), .h = @floatCast(h) }) orelse return;
    defer layer.finish();
    ui_button.paint(&layer.renderer, layer.local(), .{
        .variant = .secondary,
        .label = label,
    }, .{
        .pointer = if (is_hover) .hover else .idle,
        .proximity_distance = proximity.distance,
        .proximity_x = proximity.x,
        .proximity_y = proximity.y,
    });
}

/// A text button shown selected while its mode is active.
pub fn renderToggle(self: *App, cr: *c.api.cairo_t, x: f64, y: f64, w: f64, h: f64, label: []const u8, selected: bool, action: Action) void {
    const proximity = self.buttonProximity(action, self.px, self.py);
    const is_hover = self.px >= x and self.px <= x + w and self.py >= y and self.py <= y + h;
    var layer = shell_ui.Layer.beginVisible(cr, .{ .x = @floatCast(x), .y = @floatCast(y), .w = @floatCast(w), .h = @floatCast(h) }) orelse return;
    defer layer.finish();
    ui_button.paint(&layer.renderer, layer.local(), .{
        .variant = .ghost,
        .label = label,
    }, .{
        .pointer = if (is_hover) .hover else .idle,
        .selected = selected,
        .proximity_distance = proximity.distance,
        .proximity_x = proximity.x,
        .proximity_y = proximity.y,
    });
}

pub fn renderButtonIcon(self: *App, cr: *c.api.cairo_t, x: f64, y: f64, w: f64, h: f64, icon: IconId, tooltip: []const u8, action: Action) void {
    const proximity = self.buttonProximity(action, self.px, self.py);
    const is_hover = self.px >= x and self.px <= x + w and self.py >= y and self.py <= y + h;
    var layer = shell_ui.Layer.beginVisible(cr, .{ .x = @floatCast(x), .y = @floatCast(y), .w = @floatCast(w), .h = @floatCast(h) }) orelse return;
    defer layer.finish();
    ui_button.paint(&layer.renderer, layer.local(), .{
        .variant = .ghost,
        .icon = icon,
        .label = tooltip,
    }, .{
        .pointer = if (is_hover) .hover else .idle,
        .proximity_distance = proximity.distance,
        .proximity_x = proximity.x,
        .proximity_y = proximity.y,
    });
}
