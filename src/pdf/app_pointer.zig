//! PDF viewer pointer input: motion, clicks, selection and toolbar.

const std = @import("std");
const i18n = @import("i18n");
const tr = i18n.tr;
const App = @import("app.zig").App;
const Rect = @import("app.zig").Rect;
const layout = @import("layout.zig");
const selection = @import("selection.zig");
const scrollbar = @import("ui").widgets.scrollbar;
const button_widget = @import("ui").widgets.button;
const ui_theme = @import("ui").theme;
const Action = @import("app.zig").Action;
const a = @import("app.zig").a;
const toolbar_buttons = @import("app.zig").toolbar_buttons;
const toolbar_button_y = @import("app.zig").toolbar_button_y;
const toolbar_button_h = @import("app.zig").toolbar_button_h;

pub fn buttonProximity(
    self: *const App,
    action: Action,
    x: f64,
    y: f64,
) button_widget.ProximitySample {
    const absent = button_widget.ProximitySample{
        .distance = std.math.inf(f32),
        .x = 0,
        .y = 0,
    };
    if (self.dialog != .none) return absent;

    for (toolbar_buttons) |item| {
        if (item.act != action) continue;

        return button_widget.sampleProximity(
            .{
                .x = @floatCast(item.x),
                .y = @floatCast(toolbar_button_y),
                .w = @floatCast(item.w),
                .h = @floatCast(toolbar_button_h),
            },
            @floatCast(x),
            @floatCast(y),
            .{
                .x = 0,
                .y = 0,
                .w = @floatFromInt(self.w),
                .h = @floatCast(self.toolbarRect().h),
            },
        );
    }

    return absent;
}

fn toolbarProximityChanged(
    self: *const App,
    old_x: f64,
    old_y: f64,
    new_x: f64,
    new_y: f64,
) bool {
    const reach = ui_theme.global.border_glow_reach;
    if (!button_widget.proximityGlowVisible(ui_theme.global) or
        self.dialog != .none)
        return false;

    for (toolbar_buttons) |item| {
        const before = self.buttonProximity(item.act, old_x, old_y);
        const after = self.buttonProximity(item.act, new_x, new_y);
        if (@min(before.distance, after.distance) <= reach) return true;
    }

    return false;
}

/// Records the content items (dialog controls, sidebar tabs, cards and rows,
/// the page field, the search bar, the scrollbar) whose glow the motion
/// changes, so the client repaints only those.
fn damageContentProximity(
    self: *App,
    old_x: f64,
    old_y: f64,
    new_x: f64,
    new_y: f64,
) void {
    if (old_x == new_x and old_y == new_y) return;
    if (!button_widget.proximityGlowVisible(ui_theme.global)) return;

    const ox = old_x;
    const oy = old_y;
    const nx = new_x;
    const ny = new_y;
    if (self.dialog != .none) {
        const dw: f64 = 440;
        const dh: f64 = 190;
        const dx = (@as(f64, @floatFromInt(self.w)) - dw) / 2.0;
        const dy = (@as(f64, @floatFromInt(self.h)) - dh) / 2.0;
        if (self.dialog == .password) self.pointer_damage.addProximity(Rect{ .x = dx + 24, .y = dy + 80, .w = dw - 48, .h = 44 }, ox, oy, nx, ny);
        const placed = dialogFooter(self);
        for (placed.displayed()) |slot| self.pointer_damage.addProximity(dialogButtonRect(slot.rect), ox, oy, nx, ny);
        return;
    }

    if (self.sidebar_open) {
        const sidebar = self.sidebarRect();
        const tab_w = sidebar.w / 2.0;
        self.pointer_damage.addProximity(Rect{ .x = sidebar.x + 4, .y = sidebar.y + 4, .w = tab_w - 6, .h = 24 }, ox, oy, nx, ny);
        self.pointer_damage.addProximity(Rect{ .x = sidebar.x + tab_w + 2, .y = sidebar.y + 4, .w = tab_w - 6, .h = 24 }, ox, oy, nx, ny);

        if (self.sidebar_tab == .pages and self.sidebar_layout != null) {
            const sbl = self.sidebar_layout.?;
            if (layout.findVisibleSidebarCards(sbl.cards, self.sidebar_scroll_y, sidebar.h - 36.0)) |range| {
                for (sbl.cards[range.start_index .. range.end_index + 1]) |card| self.pointer_damage.addProximity(Rect{
                    .x = sidebar.x + 16,
                    .y = sidebar.y + 36 + card.y_offset - self.sidebar_scroll_y,
                    .w = self.sidebar_w - 32,
                    .h = card.card_h,
                }, ox, oy, nx, ny);
            }
        } else if (self.sidebar_tab == .outline and self.outline != null) {
            // Only the rows `renderOutlineList` paints: from the first one
            // reaching below the tabs to the last one starting above the end.
            const row_h = 28.0;
            const items = self.outline.?;
            var idx: usize = @intFromFloat(@max(0, @floor((self.sidebar_scroll_y - 32.0) / row_h)));
            while (idx < items.len) : (idx += 1) {
                const row_y = sidebar.y + 40.0 + @as(f64, @floatFromInt(idx)) * row_h - self.sidebar_scroll_y;
                if (row_y > sidebar.y + sidebar.h) break;
                if (row_y + row_h < sidebar.y + 36) continue;
                self.pointer_damage.addProximity(Rect{ .x = sidebar.x + 4, .y = row_y, .w = sidebar.w - 8, .h = row_h }, ox, oy, nx, ny);
            }
        }
    }

    // Page-number entry is a content redraw, not a toolbar-button redraw.
    self.pointer_damage.addProximity(Rect{ .x = 126, .y = 8, .w = 48, .h = 28 }, ox, oy, nx, ny);

    if (self.search_open) {
        const search_bar = self.searchBarRect();
        self.pointer_damage.addProximity(Rect{ .x = search_bar.x + 10, .y = search_bar.y, .w = search_bar.w - 110, .h = search_bar.h }, ox, oy, nx, ny);
        const close_x = search_bar.x + search_bar.w - 28;
        const next_x = close_x - 28;
        const prev_x = next_x - 28;
        for ([_]f64{ prev_x, next_x, close_x }) |x| {
            self.pointer_damage.addProximity(Rect{ .x = x, .y = search_bar.y, .w = 28, .h = search_bar.h }, ox, oy, nx, ny);
        }
    }

    for (std.meta.tags(scrollbar.Axis)) |axis| {
        if (self.scrollbarGeometry(axis)) |bar| self.pointer_damage.addProximity(bar.track, ox, oy, nx, ny);
    }
}

/// Damages page card `index` in the sidebar (its highlight border, which
/// strokes the card's edge), or the whole window when it has no card.
fn damageCard(self: *App, index: usize) void {
    const sbl = self.sidebar_layout orelse {
        self.dirty = true;
        return;
    };
    if (!self.sidebar_open or index >= sbl.cards.len) {
        self.dirty = true;
        return;
    }
    const sidebar = self.sidebarRect();
    const card = sbl.cards[index];
    const y = sidebar.y + 36 + card.y_offset - self.sidebar_scroll_y;
    self.pointer_damage.add(.around(sidebar.x + 16, y, self.sidebar_w - 32, card.card_h));
}

/// Damages outline row `index` in the sidebar.
fn damageOutlineRow(self: *App, index: usize) void {
    if (!self.sidebar_open) {
        self.dirty = true;
        return;
    }
    const sidebar = self.sidebarRect();
    const y = sidebar.y + 40.0 + @as(f64, @floatFromInt(index)) * 28.0 - self.sidebar_scroll_y;
    self.pointer_damage.add(.around(sidebar.x + 4, y, sidebar.w - 8, 28));
}

const field_adapter = @import("../files/editor_field.zig");
const shell_ui = @import("ui").cairo;

pub fn interruptFieldClicks(self: *App) void {
    self.editor.interruptClicks();
    self.search_editor.interruptClicks();
    self.field_dragging = false;
}

fn pressField(self: *App) void {
    pressFieldAt(self, @import("ui").key_repeat.nowMs());
}

fn pressFieldAt(self: *App, now: i64) void {
    const edit = if (self.focus == .search) &self.search_editor else &self.editor;
    const area = @import("app_paint.zig").fieldTextArea(self);
    const count = edit.clickCount(now, self.px, self.py, self.shift);
    self.field_dragging = field_adapter.press(edit, area, shell_ui.textSize(), @floatFromInt(@max(1, self.scale)), self.px, .standard, count, self.shift);
    if (self.focus == .page_number) self.toolbar_dirty = true;
    self.dirty = true;
}

fn dragField(self: *App, px: f64, py: f64) bool {
    if (self.field_dragging and self.dialog == .none and (self.focus == .page_number or (self.focus == .search and self.search_open))) {
        const edit = if (self.focus == .search) &self.search_editor else &self.editor;
        edit.dragMotion(px, py);
        field_adapter.placeCaret(edit, @import("app_paint.zig").fieldTextArea(self), shell_ui.textSize(), @floatFromInt(@max(1, self.scale)), px, true, true);
        if (self.focus == .page_number) self.toolbar_dirty = true;
        self.dirty = true;
        return true;
    }
    return false;
}

pub fn handleMotion(self: *App, px: f64, py: f64) void {
    const old_x = self.px;
    const old_y = self.py;
    self.px = px;
    self.py = py;

    if (toolbarProximityChanged(self, old_x, old_y, px, py)) self.toolbar_dirty = true;
    damageContentProximity(self, old_x, old_y, px, py);
    if (dragField(self, px, py)) return;

    for (std.meta.tags(scrollbar.Axis)) |axis| {
        const drag = &self.scrollbars.getPtr(axis).drag;
        if (!drag.active) continue;
        if (self.scrollbarGeometry(axis)) |bar| {
            self.seekScrollbar(axis, drag.offsetAt(bar, @floatCast(px), @floatCast(py)));
            return;
        }
        drag.end();
    }

    if (self.dragging_canvas) {
        self.scroll_x = std.math.clamp(self.drag_start_scroll_x - (px - self.drag_start_x), 0.0, self.maxScrollX());
        self.setVerticalScroll(self.drag_start_scroll_y - (py - self.drag_start_y));
        return;
    }

    if (self.selection_dragging and self.selection_page != null and self.doc_layout != null) {
        const doc_layout = self.doc_layout.?;
        const canvas = self.canvasRect();
        const p_idx = self.selection_page.?;
        if (p_idx < doc_layout.pages.len) {
            const pages = doc_layout.pages[p_idx];
            const page_x = self.pageX(canvas, pages);
            const page_y = canvas.y + pages.y_offset - self.scroll_y;
            const view_pt = layout.Point{ .x = px - page_x, .y = py - page_y };
            self.selection_end = layout.viewPointToPage(view_pt, pages.pts_size, self.rotation, self.zoom);
            self.updateSelection();
            self.dirty = true;
            return;
        }
    }

    // Text and link hover detection
    self.hover_link = null;
    self.hover_text = false;
    if (self.doc_layout) |doc_layout| {
        const canvas = self.canvasRect();
        if (canvas.contains(px, py)) {
            const vis = layout.findVisiblePages(doc_layout.pages, self.scroll_y, canvas.h);
            if (vis) |visible| {
                for (visible.start_index..visible.end_index + 1) |i| {
                    const pages = doc_layout.pages[i];
                    const page_x = self.pageX(canvas, pages);
                    const page_y = canvas.y + pages.y_offset - self.scroll_y;
                    if (px >= page_x and px <= page_x + pages.logical_width and py >= page_y and py <= page_y + pages.logical_height) {
                        if (self.page_contents.get(i)) |content| {
                            const point = layout.viewPointToPage(.{ .x = px - page_x, .y = py - page_y }, pages.pts_size, self.rotation, self.zoom);
                            for (content.text_rects) |text_rect| {
                                if (text_rect.w > 0 and text_rect.h > 0 and text_rect.contains(point)) {
                                    self.hover_text = true;
                                    break;
                                }
                            }
                            for (content.links) |lnk| {
                                if (lnk.area.contains(point)) {
                                    self.hover_link = lnk;
                                    break;
                                }
                            }
                        }
                        break;
                    }
                }
            }
        }
    }

    // Sidebar hover detection. Only real cards and rows can remain hovered;
    // moving over tabs or empty space clears the previous item.
    const sidebar = self.sidebarRect();
    var found_thumb: ?usize = null;
    var found_outline: ?usize = null;
    if (self.sidebar_open and sidebar.contains(px, py)) {
        if (self.sidebar_tab == .pages and self.sidebar_layout != null and
            px >= sidebar.x + 16 and px <= sidebar.x + self.sidebar_w - 16 and
            py >= sidebar.y + 36)
        {
            const sbl = self.sidebar_layout.?;
            const visible = layout.findVisibleSidebarCards(
                sbl.cards,
                self.sidebar_scroll_y,
                sidebar.h - 36.0,
            );
            if (visible) |range| {
                for (range.start_index..range.end_index + 1) |i| {
                    const card = sbl.cards[i];
                    const card_y = sidebar.y + 36.0 + card.y_offset - self.sidebar_scroll_y;
                    if (py >= card_y and py <= card_y + card.card_h) {
                        found_thumb = i;
                        break;
                    }
                }
            }
        } else if (self.sidebar_tab == .outline and self.outline != null and
            py >= sidebar.y + 40.0)
        {
            const rel_y = py - (sidebar.y + 40.0) + self.sidebar_scroll_y;
            const idx: usize = @intFromFloat(rel_y / 28.0);
            if (idx < self.outline.?.len) {
                const row_y = sidebar.y + 40.0 +
                    @as(f64, @floatFromInt(idx)) * 28.0 -
                    self.sidebar_scroll_y;
                if (py >= row_y and py <= row_y + 28.0 and
                    px >= sidebar.x + 4 and px <= sidebar.x + sidebar.w - 4)
                {
                    found_outline = idx;
                }
            }
        }
    }
    if (self.hover_thumb != found_thumb or self.hover_outline != found_outline) {
        // Only the cards or rows whose highlight changes repaint.
        for ([_]?usize{ self.hover_thumb, found_thumb }) |maybe| if (maybe) |i| damageCard(self, i);
        for ([_]?usize{ self.hover_outline, found_outline }) |maybe| if (maybe) |i| damageOutlineRow(self, i);
        self.hover_thumb = found_thumb;
        self.hover_outline = found_outline;
    }
}

fn pressScrollbar(self: *App) bool {
    const x: f32 = @floatCast(self.px);
    const y: f32 = @floatCast(self.py);
    for (std.meta.tags(scrollbar.Axis)) |axis| {
        const bar = self.scrollbarGeometry(axis) orelse continue;
        const offset: f32 = @floatCast(self.scrollbarOffset(axis));
        switch (scrollbar.press(bar, x, y, offset) orelse continue) {
            .grab => self.scrollbars.getPtr(axis).drag.begin(bar, x, y, offset),
            .page => |target| self.seekScrollbar(axis, target),
        }
        return true;
    }
    return false;
}

pub fn handleButton(self: *App, button: u32, pressed: bool) void {
    if (button != 0x110 and pressed) self.interruptFieldClicks();
    if (button == 0x110) { // Left click
        if (pressed) {
            self.cancelDrag();
            const same_field = self.dialog == .none and switch (self.focus) {
                .page_number => (Rect{ .x = 126, .y = 8, .w = 48, .h = 28 }).contains(self.px, self.py),
                .search => self.search_open and self.searchBarRect().contains(self.px, self.py) and self.px < self.searchBarRect().x + self.searchBarRect().w - 100,
                else => false,
            };
            if (!same_field) self.interruptFieldClicks();
            if (self.dialog != .none) {
                self.handleDialogClick();
                return;
            }

            if (self.search_open and self.searchBarRect().contains(self.px, self.py)) {
                self.handleSearchBarClick();
                return;
            }

            if (self.toolbarRect().contains(self.px, self.py)) {
                self.handleToolbarClick();
                return;
            }

            if (self.sidebar_open and self.sidebarRect().contains(self.px, self.py)) {
                self.handleSidebarClick();
                return;
            }

            if (pressScrollbar(self)) return;

            // Canvas click
            const canvas = self.canvasRect();
            if (canvas.contains(self.px, self.py) and self.doc_layout != null) {
                // Check if clicked a hyperlink!
                if (self.hover_link) |lnk| {
                    switch (lnk.target) {
                        .goto_page => |target| self.goToPage(target),
                        .uri => |uri| {
                            if (!std.mem.startsWith(u8, uri, "http://") and !std.mem.startsWith(u8, uri, "https://")) return;
                            const copy = a.dupeSentinel(u8, uri, 0) catch return;
                            if (self.clipboard_text) |old| a.free(old);
                            self.clipboard_text = copy;
                            self.clipboard_request = true;
                            self.dialog = .information;
                            self.error_message = tr("Link copied. Paste it into your browser.");
                            self.dirty = true;
                        },
                    }
                    return;
                }

                // Start text selection or drag pan
                const doc_layout = self.doc_layout.?;
                const vis = layout.findVisiblePages(doc_layout.pages, self.scroll_y, canvas.h);
                if (vis) |visible| {
                    for (visible.start_index..visible.end_index + 1) |i| {
                        const pages = doc_layout.pages[i];
                        const page_x = self.pageX(canvas, pages);
                        const page_y = canvas.y + pages.y_offset - self.scroll_y;
                        if (self.px >= page_x and self.px <= page_x + pages.logical_width and self.py >= page_y and self.py <= page_y + pages.logical_height) {
                            const point = layout.viewPointToPage(.{ .x = self.px - page_x, .y = self.py - page_y }, pages.pts_size, self.rotation, self.zoom);
                            self.selection_dragging = true;
                            self.selection_page = i;
                            self.selection_start = point;
                            self.selection_end = point;
                            self.clearSelectionText();
                            self.selection_range = null;
                            self.selection_active = false;
                            self.dirty = true;
                            return;
                        }
                    }
                }

                // Otherwise middle/left pan
                self.dragging_canvas = true;
                self.drag_start_y = self.py;
                self.drag_start_scroll_y = self.scroll_y;
                self.drag_start_x = self.px;
                self.drag_start_scroll_x = self.scroll_x;
            }
        } else {
            // Button release
            self.field_dragging = false;
            self.dragging_canvas = false;
            for (&self.scrollbars.values) |*bar| bar.drag.end();
            if (self.selection_dragging) {
                self.selection_dragging = false;
                self.updateSelection();
            }
        }
    }
}

pub fn clearSelectionText(self: *App) void {
    if (self.selected_text) |text| a.free(text);
    self.selected_text = null;
}

pub fn updateSelection(self: *App) void {
    self.dirty = true;
    self.clearSelectionText();
    self.selection_range = null;
    self.selection_active = false;
    const page = self.selection_page orelse return;
    const content = self.page_contents.get(page) orelse return;
    const range = selection.between(content.text_rects, self.selection_start, self.selection_end) orelse return;
    const text = content.text orelse return;
    const selected = range.text(text);
    if (selected.len == 0) return;
    self.selected_text = a.dupeSentinel(u8, selected, 0) catch return;
    self.selection_range = range;
    self.selection_active = true;
    self.dirty = true;
}

pub fn handleToolbarClick(self: *App) void {
    if ((Rect{ .x = 126, .y = 8, .w = 48, .h = 28 }).contains(self.px, self.py)) {
        if (self.focus != .page_number) {
            var buf: [16]u8 = undefined;
            const str = std.fmt.bufPrint(&buf, "{d}", .{self.current_page + 1}) catch "";
            self.editor.set(a, str) catch return;
            self.editor.scroll = 0;
        }
        self.focus = .page_number;
        pressField(self);
        return;
    }

    for (toolbar_buttons) |item| {
        if (self.px >= item.x and self.px <= item.x + item.w and self.py >= toolbar_button_y and self.py <= toolbar_button_y + toolbar_button_h) {
            self.triggerAction(item.act);
            return;
        }
    }
}

pub fn handleSidebarClick(self: *App) void {
    const sidebar = self.sidebarRect();
    // Check top tabs
    if (self.py >= sidebar.y and self.py <= sidebar.y + 36.0) {
        const half = sidebar.w / 2.0;
        if (self.px < half) {
            self.sidebar_tab = .pages;
        } else {
            self.sidebar_tab = .outline;
        }
        self.dirty = true;
        return;
    }

    if (self.sidebar_tab == .pages) {
        if (self.hover_thumb) |idx| {
            self.goToPage(idx);
        }
    } else if (self.sidebar_tab == .outline and self.outline != null) {
        if (self.hover_outline) |idx| {
            if (idx < self.outline.?.len) {
                if (self.outline.?[idx].target_page) |target| {
                    self.goToPage(target);
                }
            }
        }
    }
}

pub fn handleSearchBarClick(self: *App) void {
    const search_bar = self.searchBarRect();
    const close_x = search_bar.x + search_bar.w - 28.0;
    const next_x = close_x - 28.0;
    const prev_x = next_x - 28.0;

    if (self.px >= close_x and self.px <= search_bar.x + search_bar.w) {
        self.search_open = false;
        self.focus = .none;
        self.dirty = true;
    } else if (self.px >= next_x and self.px < close_x) {
        if (self.search_matches.items.len > 0) {
            self.scrollToMatch(self.search_match_idx + 1);
        }
    } else if (self.px >= prev_x and self.px < next_x) {
        if (self.search_matches.items.len > 0) {
            self.scrollToMatch(if (self.search_match_idx == 0) self.search_matches.items.len - 1 else self.search_match_idx - 1);
        }
    } else if (self.px < search_bar.x + search_bar.w - 100) {
        if (self.focus != .search) self.search_editor.scroll = 0;
        self.focus = .search;
        pressField(self);
    }
}

const dialog_footer = @import("ui").widgets.dialog_footer;
/// What a PDF dialog button does.
pub const DialogAction = enum { cancel, unlock, close };
pub const DialogFooter = dialog_footer.Footer(DialogAction);

/// The 440 × 190 dialog card, centered.
pub fn dialogCard(self: *const App) Rect {
    const dw: f64 = 440;
    const dh: f64 = 190;
    return .{ .x = (@as(f64, @floatFromInt(self.w)) - dw) / 2.0, .y = (@as(f64, @floatFromInt(self.h)) - dh) / 2.0, .w = dw, .h = dh };
}

/// The dialog's buttons, right-aligned in the user's order: Cancel and
/// Unlock for a password, a single Close for information. Painting, glow
/// damage and clicks read this layout.
pub fn dialogFooter(self: *const App) DialogFooter.Layout {
    const card = dialogCard(self);
    const actions: []const DialogFooter.Action = if (self.dialog == .password) &.{
        .{ .id = .unlock, .role = .primary, .width = 70 },
        .{ .id = .cancel, .role = .cancel, .width = 80 },
    } else &.{
        .{ .id = .close, .role = .dismiss, .width = 80 },
    };
    const area: @import("ui").cairo.Rect = .{ .x = @floatCast(card.x + 20), .y = @floatCast(card.y + card.h - 46), .w = @floatCast(card.w - 40), .h = 32 };
    return DialogFooter.layout(actions, dialog_footer.preferred, area, .{ .gap = 10, .height = 32, .min_width = 0 });
}

pub fn dialogButtonRect(rect: @import("ui").cairo.Rect) Rect {
    return .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h };
}

pub fn handleDialogClick(self: *App) void {
    const action = dialogFooter(self).hit(self.px, self.py) orelse return;
    switch (action) {
        .cancel, .close => {
            self.dialog = .none;
            self.focus = .none;
            self.password_input.clear();
        },
        .unlock => self.submitPassword(),
    }
    self.dirty = true;
}

pub fn cancelDrag(self: *App) void {
    self.field_dragging = false;
    self.dragging_canvas = false;
    for (&self.scrollbars.values) |*bar| bar.drag.end();
    self.selection_dragging = false;
}

test "PDF toolbar proximity samples buttons and detects redraws" {
    const saved_theme = ui_theme.global;
    defer ui_theme.global = saved_theme;

    ui_theme.global.button_hover_glow_enabled = true;
    ui_theme.global.border_glow_reach = 56;

    var app: App = undefined;
    app.w = 700;
    app.dialog = .none;

    const button = toolbar_buttons[1];
    const x = button.x + button.w / 2;
    const y = toolbar_button_y - 4;

    const sample = buttonProximity(&app, button.act, x, y);
    try std.testing.expectApproxEqAbs(@as(f32, 4), sample.distance, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 16), sample.x, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, -4), sample.y, 0.001);

    try std.testing.expect(toolbarProximityChanged(&app, x, y, 650, 500));
    try std.testing.expect(!toolbarProximityChanged(&app, 650, 500, 650, 500));

    app.dialog = .information;
    const hidden = buttonProximity(&app, button.act, x, y);
    try std.testing.expect(std.math.isInf(hidden.distance));
    try std.testing.expect(!toolbarProximityChanged(&app, x, y, 650, 500));
}

pub fn cursorName(self: *const App) [*:0]const u8 {
    if (self.hover_link != null) return "pointer";
    if (self.hover_text or self.selection_dragging) return "text";
    if (self.focus != .none) return "text";
    return "default";
}

test "PDF page field preserves edits and click run across release" {
    var app: App = undefined;
    app.editor = .{};
    app.search_editor = .{};
    defer app.editor.deinit(a);
    defer app.search_editor.deinit(a);
    app.focus = .page_number;
    app.dialog = .none;
    app.scale = 1;
    app.shift = false;
    app.px = 130;
    app.py = 20;
    app.field_dragging = false;
    app.dragging_canvas = false;
    app.selection_dragging = false;
    app.scrollbars = .initFill(.{});
    app.current_page = 0;
    try app.editor.set(a, "123");
    pressFieldAt(&app, 100);
    try std.testing.expectEqual(@as(usize, 0), app.editor.cursor);
    try std.testing.expect(app.field_dragging);
    handleButton(&app, 0x110, false);
    try std.testing.expect(!app.field_dragging);
    pressFieldAt(&app, 120);
    try std.testing.expectEqual([2]usize{ 0, 3 }, app.editor.selection());
    try std.testing.expect(!app.field_dragging);
    handleToolbarClick(&app);
    try std.testing.expectEqualStrings("123", app.editor.text.items);
}

test "PDF field interruption resets both click runs and retires drag" {
    var app: App = undefined;
    app.editor = .{};
    app.search_editor = .{};
    defer app.editor.deinit(a);
    defer app.search_editor.deinit(a);
    app.field_dragging = true;
    try std.testing.expectEqual(@as(u8, 1), app.editor.clickCount(100, 10, 10, false));
    try std.testing.expectEqual(@as(u8, 1), app.search_editor.clickCount(100, 10, 10, false));
    interruptFieldClicks(&app);
    try std.testing.expect(!app.field_dragging);
    try std.testing.expectEqual(@as(u8, 1), app.editor.clickCount(120, 10, 10, false));
    try std.testing.expectEqual(@as(u8, 1), app.search_editor.clickCount(120, 10, 10, false));
}

test "PDF Find click cycle and shift selection at both buffer scales" {
    for ([_]i32{ 1, 2 }) |scale| {
        var app: App = undefined;
        app.editor = .{};
        app.search_editor = .{};
        defer app.editor.deinit(a);
        defer app.search_editor.deinit(a);
        app.focus = .search;
        app.dialog = .none;
        app.search_open = true;
        app.sidebar_open = false;
    app.doc_layout = null;
        app.w = 1000;
        app.h = 700;
        app.scale = scale;
        app.shift = false;
        app.field_dragging = false;
        app.dragging_canvas = false;
        app.selection_dragging = false;
        app.scrollbars = .initFill(.{});
        try app.search_editor.set(a, "alpha beta");
        const area = @import("app_paint.zig").fieldTextArea(&app);
        app.px = area.x;
        app.py = area.y + area.h / 2;
        pressFieldAt(&app, 100);
        try std.testing.expectEqual([2]usize{ 0, 0 }, app.search_editor.selection());
        handleButton(&app, 0x110, false);
        pressFieldAt(&app, 120);
        try std.testing.expectEqual([2]usize{ 0, 5 }, app.search_editor.selection());
        handleButton(&app, 0x110, false);
        pressFieldAt(&app, 140);
        try std.testing.expectEqual([2]usize{ 0, 10 }, app.search_editor.selection());
        handleButton(&app, 0x110, false);
        pressFieldAt(&app, 160);
        try std.testing.expectEqual([2]usize{ 0, 0 }, app.search_editor.selection());
        handleButton(&app, 0x110, false);
        app.shift = true;
        app.px = area.x + area.w;
        pressFieldAt(&app, 180);
        try std.testing.expectEqual([2]usize{ 0, 10 }, app.search_editor.selection());
        try app.search_editor.insert(a, "replacement");
        try std.testing.expectEqualStrings("replacement", app.search_editor.text.items);
    }
}

test "PDF Find drag retains field ownership and does not change page editor" {
    var app: App = undefined;
    app.editor = .{};
    app.search_editor = .{};
    defer app.editor.deinit(a);
    defer app.search_editor.deinit(a);
    app.focus = .search;
    app.dialog = .none;
    app.search_open = true;
    app.sidebar_open = false;
    app.doc_layout = null;
    app.w = 1000;
    app.h = 700;
    app.scale = 2;
    app.shift = false;
    app.field_dragging = false;
    app.dragging_canvas = false;
    app.selection_dragging = false;
    app.scrollbars = .initFill(.{});
    try app.editor.set(a, "42");
    try app.search_editor.set(a, "alpha beta");
    const area = @import("app_paint.zig").fieldTextArea(&app);
    app.px = area.x;
    app.py = area.y + area.h / 2;
    pressFieldAt(&app, 100);
    try std.testing.expect(dragField(&app, area.x + area.w + 20, area.y + area.h + 20));
    try std.testing.expectEqual([2]usize{ 0, 10 }, app.search_editor.selection());
    try std.testing.expectEqualStrings("42", app.editor.text.items);
    try std.testing.expect(!app.dragging_canvas);
    try std.testing.expect(!app.selection_dragging);
    handleButton(&app, 0x110, false);
    try std.testing.expect(!dragField(&app, area.x, area.y));
    try std.testing.expectEqual(@as(u8, 1), app.search_editor.clickCount(120, app.px, app.py, false));
}
