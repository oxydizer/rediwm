//! Files painting: header, toolbar, location bar, rename card and the frame.

const std = @import("std");
const ui_profile = @import("ui_profile.zig");
const i18n = @import("i18n");
const tr = i18n.tr;
const App = @import("app.zig").App;
const c = @import("c_gfx");
const recent = @import("recent.zig");
const app_hover = @import("app_hover.zig");
const deletion = @import("../delete_dialog.zig");
const header = @import("header.zig");
const shell_ui = @import("ui").cairo;
const editor_field = @import("editor_field.zig");
const ui_button = @import("ui").widgets.button;
const tooltip = @import("ui").widgets.tooltip;
const ui_checkbox = @import("ui").widgets.checkbox;
const ui_dialog = @import("ui").widgets.dialog;
const ui_theme = @import("ui").theme;
const open_with = @import("open_with.zig");
const properties = @import("properties.zig");
const Editor = @import("editor.zig").Editor;
const RenameCard = @import("app_model.zig").RenameCard;
const formatSize = @import("app_draw.zig").formatSize;
const nowMs = @import("app_draw.zig").nowMs;
const setSource = @import("app_draw.zig").setSource;
const drawEllipsis = @import("app_draw.zig").drawEllipsis;
const drawText = @import("app_draw.zig").drawText;
const fontMetrics = @import("app_draw.zig").fontMetrics;
const measureText = @import("app_draw.zig").measureText;
const roundedRect = @import("app_draw.zig").roundedRect;

pub fn renderHeader(self: *App, cr: *c.cairo_t) void {
    const width: f64 = @floatFromInt(self.w);
    setSource(cr, ui_theme.global.app_toolbar);
    c.cairo_rectangle(cr, 0, 0, width, @floatFromInt(self.contentTop()));
    c.cairo_fill(cr);
    setSource(cr, ui_theme.global.app_divider);
    c.cairo_set_line_width(cr, 1);
    c.cairo_move_to(cr, 0, @as(f64, @floatFromInt(self.contentTop())) - 0.5);
    c.cairo_line_to(cr, width, @as(f64, @floatFromInt(self.contentTop())) - 0.5);
    c.cairo_stroke(cr);
    const field = header.field(self.w, self.trashContext());
    self.renderLocationBar(cr, field.x, field.y, field.w, field.h);
    // The sliding hover chip sits below the button ink.
    renderToolbarChip(self, cr);
    self.renderToolbarHover(cr);
    @import("app_search_filter_ui.zig").paintControls(self, cr);
    for (std.meta.tags(header.Action)) |action| {
        if (!self.toolbarButtonVisible(action)) continue;
        if (action == .search and @import("app_search_filter_ui.zig").visible(self)) continue;
        const bounds = header.rect(self.w, self.trashContext(), action);
        if (bounds.w == 0) continue;
        var button_layer = shell_ui.Layer.beginVisible(cr, bounds.ui()) orelse continue;
        defer button_layer.finish();
        const layer = &button_layer;

        const enabled = self.toolbarButtonEnabled(action);
        const active = (action == .grid and !self.list_view) or (action == .list and self.list_view) or
            (action == .search and self.search_visible);
        // Compact controls: one glyph each; the split buttons add their
        // chevron; the names stay the buttons' accessible labels. Grid and
        // Details keep the quiet secondary pill of the old toolbar, the
        // pair restored as one connected toggle group; the embedded Search
        // draws inside the location field's border.
        var opts: ui_button.Options = switch (action) {
            .grid => .{ .icon = .view_grid, .icon_scale = 16.0 / 28.0, .label = @tagName(action) },
            .list => if (header.split_details)
                .{ .leading_icon = .view_list, .trailing_icon = .chevron_down, .label = "" }
            else
                .{ .icon = .view_list, .icon_scale = 16.0 / 28.0, .label = @tagName(action) },
            .search => .{ .leading_icon = .search, .trailing_icon = .chevron_down, .label = "" },
            else => .{ .variant = .ghost, .icon = header.glyph(action), .icon_scale = 16.0 / 28.0, .label = switch (action) {
                .trash => tr("Empty Trash"),
                .overflow => tr("More actions"),
                else => @tagName(action),
            } },
        };
        if (opts.leading_icon != null) {
            opts.size = .sm;
            opts.font_size = 12;
            opts.icon_gap = 6;
            opts.alignment = .left;
            opts.horizontal_padding = if (action == .list) 8 else 4;
        }
        const proximity = self.toolbarButtonProximity(action, self.mouse_x, self.mouse_y);
        const reach = ui_theme.global.border_glow_reach;
        const elevation = if (enabled and reach > 0 and proximity.distance < std.math.inf(f32))
            std.math.clamp(1 - proximity.distance / reach, 0, 1)
        else
            0;
        const hovered = if (self.toolbar_surface.hovered) |target| target.id == @backingInt(action) else false;
        const state: ui_button.State = .{
            .pointer = if (!enabled) .disabled else if (hovered) .hover else .idle,
            .selected = active,
            // Glow is painted separately above the sliding chip.
            .proximity_distance = std.math.inf(f32),
            .proximity_x = proximity.x,
            .proximity_y = proximity.y,
            .hover_elevation = elevation,
        };
        const box: ui_button.Rect = .{ .x = @floatCast(bounds.x - layer.box.x), .y = @floatCast(bounds.y - layer.box.y), .w = @floatCast(bounds.w), .h = @floatCast(bounds.h) };
        // The view group keeps its connected pill backgrounds (the active
        // half tinted); the rest of the row paints ink only, with the
        // sliding chip and the proximity glow behind them.
        if (action == .grid or action == .list) {
            ui_button.paint(&layer.renderer, box, opts, state);
        } else {
            ui_button.paintContent(&layer.renderer, box, opts, state);
        }
    }
}

fn renderToolbarChip(self: *App, cr: *c.cairo_t) void {
    const hover = self.toolbar_hover;
    if (hover.opacity > 0) {
        c.cairo_save(cr);
        defer c.cairo_restore(cr);
        // The old toolbar chip may still be fading out as Search opens.
        // Do not carry its animation across the search field's focus rim.
        if (@import("app_search_filter_ui.zig").visible(self)) {
            const bar = header.field(self.w, self.trashContext());
            const right = bar.x + bar.w;
            const height: f64 = @floatFromInt(self.contentTop());
            c.cairo_new_path(cr);
            c.cairo_rectangle(cr, 0, 0, bar.x, height);
            c.cairo_rectangle(cr, right, 0, @as(f64, @floatFromInt(self.w)) - right, height);
            c.cairo_clip(cr);
        }
        const frame = hover.frame;
        if (shell_ui.Layer.beginVisible(cr, .{ .x = frame[0], .y = frame[1], .w = frame[2], .h = frame[3] })) |value| {
            var layer = value;
            var palette = layer.renderer.palette.?;
            palette.surface_hover[3] *= hover.opacity;
            layer.renderer.palette = palette;
            ui_button.paintBackground(&layer.renderer, layer.local(), .{ .variant = .ghost }, .{ .pointer = .hover });
            layer.finish();
        }
    }
}

pub fn renderToolbarHover(self: *App, cr: *c.cairo_t) void {
    // The glow sits above the backgrounds and below the button ink.
    if (!ui_theme.global.button_hover_glow_enabled) return;
    for (std.meta.tags(header.Action)) |action| {
        if (!self.toolbarButtonVisible(action) or !self.toolbarButtonEnabled(action)) continue;
        if (action == .search and @import("app_search_filter_ui.zig").visible(self)) continue;
        const action_rect = header.rect(self.w, self.trashContext(), action);
        if (action_rect.w == 0) continue;
        const sample = self.toolbarButtonProximity(action, self.mouse_x, self.mouse_y);
        if (sample.distance >= std.math.inf(f32)) continue;

        var layer = shell_ui.Layer.beginVisible(cr, action_rect.ui()) orelse continue;
        ui_button.paintBackground(&layer.renderer, layer.local(), .{ .variant = .ghost }, .{
            .proximity_distance = sample.distance,
            .proximity_x = sample.x,
            .proximity_y = sample.y,
        });
        layer.finish();
    }
}

// Cairo Rendering
pub fn render(self: *App, cr: *c.cairo_t) void {
    const profile_started = ui_profile.start();
    defer ui_profile.finish(profile_started, "app_render", self.items.items.len);

    self.syncVisibleFolderSizes();
    const w_f = @as(f64, @floatFromInt(self.w));
    const h_f = @as(f64, @floatFromInt(self.h));

    // 1. Background
    setSource(cr, ui_theme.global.app_bg);
    c.cairo_paint(cr);
    // A window for a conflict shows its dialog and nothing else.
    if (self.conflict_host) return self.renderDialog(cr);

    self.renderHeader(cr);

    self.renderSidebar(cr);
    @import("app_audio_bar.zig").paint(self, cr);
    self.renderSidebarScrollbar(cr);

    // 3. Content Area (Files View)
    const viewport_h = self.contentBottom() - self.viewTop();
    c.cairo_save(cr);
    c.cairo_rectangle(cr, @floatFromInt(self.sidebarWidth()), @floatFromInt(self.viewTop()), w_f - @as(f64, @floatFromInt(self.sidebarWidth() + self.scrollbarGutter())), @as(f64, @floatFromInt(viewport_h)));
    c.cairo_clip(cr);

    {
        // The sorted column is tinted in File View. Git View only ever sorts
        // by name, across most of the width: tinting that would turn the whole
        // pane into another surface, so it keeps the plain Details canvas.
        const awaiting = self.awaitingGitView();
        if (self.list_view and self.repository() == null and !awaiting) {
            const column = self.listColumn(self.sortColumn());
            setSource(cr, ui_theme.global.surface);
            c.cairo_rectangle(cr, column.x, @floatFromInt(self.viewTop()), column.w, @floatFromInt(viewport_h));
            c.cairo_fill(cr);
            self.paintSortFeedback(cr, .{ .x = column.x, .y = @floatFromInt(self.viewTop()), .w = column.w, .h = @floatFromInt(viewport_h) });
        }

        if (self.error_message) |err| {
            setSource(cr, ui_theme.global.file_broken);
            drawText(cr, err, @floatFromInt(self.sidebarWidth() + 24), @floatFromInt(self.viewTop() + 36), shell_ui.textSize(), true);
        } else if (self.loading and self.items.items.len == 0) {
            // A quick listing never shows this; see `scan_notice_delay_ms`.
            if (self.scan_notice_shown) {
                setSource(cr, ui_theme.global.window_fg);
                drawText(cr, if (self.recursive_filter_criteria != null) tr("Searching…") else if (self.recursive_search_active) tr("Searching subfolders…") else tr("Scanning folder..."), @floatFromInt(self.sidebarWidth() + 24), @floatFromInt(self.viewTop() + 36), shell_ui.textSize(), false);
            }
        } else if (awaiting) {
            // Nothing until the listing decides between Git View and File View.
        } else if (self.items.items.len == 0) {
            setSource(cr, ui_theme.global.window_fg);
            drawText(cr, if (@import("app_torrent_browse.zig").emptyText(self)) |text| text else if (self.search.text.items.len > 0 or self.folders_only or
                (@import("app_search_filter_ui.zig").visible(self) and self.search_filters.hasAny())) tr("No matching items") else if (self.changedOnly()) tr("No changed files") else if (self.isRecent()) tr("No recent files") else tr("This folder is empty"), @floatFromInt(self.sidebarWidth() + 24), @floatFromInt(self.viewTop() + 36), shell_ui.textSize(), false);
        } else {
            self.renderFileItems(cr, viewport_h);
        }
    }
    self.renderSelectionBand(cr);
    self.renderScrollEdges(cr, viewport_h);
    c.cairo_restore(cr);

    self.renderColumns(cr);

    if (self.sidebarDivider()) |divider| {
        shell_ui.drawSplitter(cr, divider, self.sidebar_resize != null or self.overSidebarDivider(self.mouse_x, self.mouse_y));
    }

    // 4. Scrollbar
    self.renderScrollbar(cr);

    // 5. Status Bar
    self.search_status_icons = null;
    if (self.chooser != null) self.renderChooser(cr) else self.renderStatusBar(cr, h_f);
    self.renderTerminal(cr);

    self.filename_tip_rect = null;
    if (!self.audio_bar.playlist_open and self.menu == null and self.dialog == null and self.selection_band == null and
        @import("app_chooser_completion.zig").layout(self) == null) self.renderFilenameTip(cr);
    self.renderPermissionTip(cr);
    self.renderPlaylistTip(cr);
    @import("app_search_footer.zig").renderTip(self, cr);
    @import("app_chooser_completion.zig").render(self, cr);
    if (self.menu != null) self.renderMenu(cr);
    if (!self.audio_bar.playlist_open and self.menu == null and self.dialog == null) self.renderTorrentTip(cr);

    // 6. Modal Dialog
    @import("app_search_filter_ui.zig").paintPopup(self, cr);
    if (self.dialog != null) {
        self.renderDialog(cr);
    }
}

pub fn renderPermissionTip(self: *App, cr: *c.cairo_t) void {
    const hit = self.permissionHit(self.mouse_x, self.mouse_y) orelse return;
    const item = self.items.items[hit.index];
    const groups = [_][]const u8{ tr("Owner"), tr("Group"), tr("Others") };
    const actions = [_][]const u8{ tr("Read"), tr("Write"), tr("Execute") };
    const state = if (item.mode & properties.permissionBit(hit.bit) != 0)
        tr("Enabled")
    else
        tr("Disabled");

    var buf: [128]u8 = undefined;
    const label = std.fmt.bufPrint(&buf, "{s} · {s}: {s}", .{
        groups[hit.bit / 3],
        actions[hit.bit % 3],
        state,
    }) catch return;
    const width: f64 = tooltip.width(@floatCast(measureText(cr, label, shell_ui.textSize(), false)));
    const height: f64 = tooltip.height(1);
    const x = std.math.clamp(self.mouse_x + 12, 8, @max(8, @as(f64, @floatFromInt(self.w)) - width - 8));
    const y = std.math.clamp(self.mouse_y - 34, 8, @max(8, @as(f64, @floatFromInt(self.h - self.footerHeight())) - height));
    // Drawn into the window with nothing blurred behind it, so it is opaque.
    const style = tooltip.look(ui_theme.global.app_toolbar, ui_theme.global.window_fg, ui_theme.shellPalette().accent, false);
    shell_ui.drawTooltip(cr, .{ .x = @floatCast(x), .y = @floatCast(y), .w = @floatCast(width), .h = @floatCast(height) }, &.{label}, style);
}

pub fn renderPlaylistTip(self: *App, cr: *c.cairo_t) void {
    // The status bar's playlist segment: hovering it shows the queue's
    // source folder in full, in the same window-drawn card as the
    // permission tip.
    const area = self.playlist_status_rect orelse return;
    if (self.dialog != null or self.menu != null) return;
    if (!area.contains(self.mouse_x, self.mouse_y)) return;
    const list = self.audio_bar.playlist orelse return;
    if (list.count() == 0) return;
    const source = std.fs.path.dirname(list.path(0)) orelse return;
    if (source.len == 0) return;
    const width: f64 = tooltip.width(@floatCast(measureText(cr, source, shell_ui.textSize(), false)));
    const height: f64 = tooltip.height(1);
    const x = std.math.clamp(self.mouse_x + 12, 8, @max(8, @as(f64, @floatFromInt(self.w)) - width - 8));
    const y = std.math.clamp(self.mouse_y - 34, 8, @max(8, @as(f64, @floatFromInt(self.h - self.footerHeight())) - height));
    // Drawn into the window with nothing blurred behind it, so it is opaque.
    const style = tooltip.look(ui_theme.global.app_toolbar, ui_theme.global.window_fg, ui_theme.shellPalette().accent, false);
    shell_ui.drawTooltip(cr, .{ .x = @floatCast(x), .y = @floatCast(y), .w = @floatCast(width), .h = @floatCast(height) }, &.{source}, style);
}

pub fn renderButton(self: *App, cr: *c.cairo_t, rect: header.Rect, label_text: []const u8, target_id: usize) void {
    var layer = shell_ui.Layer.begin(cr, rect.ui()) orelse return;
    layer.renderer.alt_pressed = self.alt;
    ui_button.paint(&layer.renderer, layer.local(), .{ .label = label_text }, self.dialog.?.buttons.footer[target_id - 1].state);
    layer.finish();
}

fn addMnemonicMarker(label: []const u8, accelerator: u8, buffer: []u8) []const u8 {
    var output_index: usize = 0;
    var marked = false;
    for (label) |byte| {
        if (!marked and byte < 0x80 and std.ascii.toUpper(byte) == accelerator) {
            buffer[output_index] = '_';
            output_index += 1;
            marked = true;
        }
        if (byte == '_') {
            buffer[output_index] = '_';
            buffer[output_index + 1] = '_';
            output_index += 2;
        } else {
            buffer[output_index] = byte;
            output_index += 1;
        }
    }
    return buffer[0..output_index];
}

pub fn renderConflictButton(self: *App, cr: *c.cairo_t, rect: header.Rect, label_text: []const u8, accelerator: u8, target_id: usize) void {
    const doubled = @mulWithOverflow(label_text.len, 2);
    if (doubled[1] != 0) {
        self.renderButton(cr, rect, label_text, target_id);
        return;
    }
    const capacity = @addWithOverflow(doubled[0], 1);
    if (capacity[1] != 0) {
        self.renderButton(cr, rect, label_text, target_id);
        return;
    }
    var stack_buffer: [512]u8 = undefined;
    const heap_allocated = capacity[0] > stack_buffer.len;
    const marked_label: []u8 = if (!heap_allocated)
        stack_buffer[0..capacity[0]]
    else
        std.heap.page_allocator.alloc(u8, capacity[0]) catch {
            self.renderButton(cr, rect, label_text, target_id);
            return;
        };
    defer {
        if (heap_allocated) std.heap.page_allocator.free(marked_label);
    }
    const label = addMnemonicMarker(label_text, accelerator, marked_label);
    self.renderButton(cr, rect, label, target_id);
}

// The field's text size. Everything positioned against the text — the
// caret, the select-all highlight — must be measured at this same size:
// measuring at one size and drawing at another puts the caret a
// proportion of the prefix width away from the glyph it belongs to, so
// the error grows with every character typed.
pub fn fieldFontSize(self: *App, edit: *const Editor) f64 {
    return if (isHeaderEditor(self, edit)) header.field_font else shell_ui.textSize();
}

fn isHeaderEditor(self: *App, edit: *const Editor) bool {
    return edit == &self.location or edit == &self.search;
}

pub fn renderLocationBar(self: *App, cr: *c.cairo_t, x: f64, y: f64, w: f64, h: f64) void {
    if (!self.search_visible and self.focus != .location_bar) {
        _ = self.breadcrumbs(cr, null);
        return;
    }
    const is_focused = if (self.search_visible) self.focus == .search and
        !@import("app_search_filter_ui.zig").hasControlFocus(self) and !@import("app_search_filter_ui.zig").popupOpen(self) else self.focus == .location_bar;
    self.renderEditor(cr, if (self.search_visible) &self.search else &self.location, .{ .x = x, .y = y, .w = w, .h = h }, is_focused, self.search_visible);
}

pub const fieldOptions = editor_field.fieldOptions;
pub const textArea = editor_field.textArea;

/// The active editor's text area, for pointer hit testing.
pub fn editorTextArea(self: *App) header.Rect {
    const filter_ui = @import("app_search_filter_ui.zig");
    if (filter_ui.popupOpen(self)) return textArea(self.editorRect(), false, false);
    if (self.dialog == null and self.focus == .search) if (filter_ui.geometry(self)) |geo| return geo.name;
    const search = if (self.dialog) |dlg| dlg.kind == .open_with else self.focus == .search;
    return textArea(self.editorRect(), search, if (self.activeEditor()) |edit| isHeaderEditor(self, edit) else false);
}

pub fn pointerCursor(self: *App, x: f64, y: f64) [*:0]const u8 {
    if (@import("app_search_filter_ui.zig").cursor(self, x, y)) |cursor| return cursor;
    if (@import("app_chooser_completion.zig").covers(self, x, y)) return "default";
    if (@import("app_audio_playlist.zig").cursor(self)) |cursor| return cursor;
    if (self.terminal.resize != null or self.overTerminalDivider(x, y)) return "row-resize";
    if (self.dialog == null and self.menu == null) {
        if (@import("app_layout.zig").statusMediaRect(self)) |area| {
            if (area.contains(x, y)) return "pointer";
        }
        if (self.terminalHit(x, y) != null) return "pointer";
        if (self.terminalHeight() > 0 and self.terminalBody().contains(x, y)) {
            const links = @import("terminal/links.zig");
            var buffer: [links.buffer_size]u8 = undefined;
            return if (@import("app_terminal.zig").terminalLink(self, x, y, &buffer) != null) "pointer" else "text";
        }
    }
    if (self.sidebar_resize != null) return "col-resize";
    if (self.text_dragging) return "text";
    if (self.menu != null or self.selection_band != null or self.drag_origin != null or self.scroll_drag.active or self.sidebar_scroll_drag.active or self.horizontal_drag.active) return "default";
    if (self.dialog != null) {
        return if ((self.dialog.?.kind == .open_with or self.activeEditor() != null) and self.editorRect().contains(x, y)) "text" else "default";
    }
    if (self.column_resize != null or self.columnBoundary(x, y) != null) return "col-resize";
    if (self.overSidebarDivider(x, y)) return "col-resize";
    if (self.chooser != null and self.chooserRect(0).contains(x, y)) return "text";
    if (header.hit(self.w, self.trashContext(), x, y)) |action| {
        if (action == .search) return "pointer";
    }
    if (self.focus != .location_bar and !self.search_visible and header.field(self.w, self.trashContext()).contains(x, y)) return "pointer";
    if (self.permissionHit(x, y) != null) return "pointer";
    if (@import("app_audio_bar.zig").hit(self, x, y) != null or self.inlineTorrentHit(x, y) != null or self.audioButtonHit(x, y) != null or @import("app_torrent_browse.zig").checkHit(self, x, y) != null) return "pointer";
    if (self.singleClickItemAt(x, y) != null) return "pointer";
    return if (header.field(self.w, self.trashContext()).contains(x, y)) "text" else "default";
}

pub fn singleClickItemAt(self: *App, x: f64, y: f64) ?usize {
    if (!self.single_click_open or self.chooser != null or self.dialog != null or self.menu != null) return null;
    if (x < @as(f64, @floatFromInt(self.sidebarWidth())) or x >= @as(f64, @floatFromInt(self.w - self.scrollbarGutter()))) return null;
    return self.itemAt(x, y);
}

/// The rename card, anchored to the item being renamed: the same inline
/// popover the desktop uses (field plus confirm / cancel buttons), clamped
/// to the file view.
pub fn renameCard(self: *App) ?RenameCard {
    const dlg = self.dialog orelse return null;
    if (dlg.kind != .rename) return null;
    const left: f64 = @floatFromInt(self.sidebarWidth());
    const right: f64 = @floatFromInt(self.w);
    const top: f64 = @floatFromInt(self.viewTop());
    const bottom: f64 = @floatFromInt(self.h - self.footerHeight());
    const w = @min(340, right - left - 16);
    const h: f64 = 44;
    var x = left + 8;
    var y = top + 8;
    if (dlg.target_path) |target| for (self.items.items, 0..) |item, i| {
        if (!std.mem.eql(u8, item.path, target)) continue;
        const icon = self.itemIconRect(@intCast(i));
        if (self.list_view) {
            x = left + 8;
            y = icon.y + icon.h / 2 - h / 2;
        } else {
            // Over the name, which sits right of the icon.
            x = icon.x + icon.w + 2;
            y = icon.y + icon.h / 2 - h / 2;
        }
        break;
    };
    x = std.math.clamp(x, left + 4, @max(left + 4, right - w - 4));
    y = std.math.clamp(y, top + 4, @max(top + 4, bottom - h - 4));
    return .{
        .panel = .{ .x = x, .y = y, .w = w, .h = h },
        .field = .{ .x = x + 6, .y = y + 6, .w = w - 70, .h = 32 },
        .confirm = .{ .x = x + w - 62, .y = y + 6, .w = 28, .h = 32 },
        .cancel = .{ .x = x + w - 34, .y = y + 6, .w = 28, .h = 32 },
    };
}

pub fn renderRenameCard(self: *App, cr: *c.cairo_t, card: RenameCard) void {
    const panel = card.panel;
    if (shell_ui.Layer.begin(cr, .{ .x = @floatCast(panel.x), .y = @floatCast(panel.y), .w = @floatCast(panel.w), .h = @floatCast(panel.h) })) |begun| {
        var layer = begun;
        ui_dialog.paintFrameWithBackground(&layer.renderer, layer.local(), ui_theme.global.app_toolbar);
        layer.finish();
    }
    self.renderEditor(cr, &self.dialog.?.edit, card.field, true, false);
    for ([_]header.Rect{ card.confirm, card.cancel }, 0..) |rect, i| {
        var layer = shell_ui.Layer.begin(cr, .{ .x = @floatCast(rect.x), .y = @floatCast(rect.y), .w = @floatCast(rect.w), .h = @floatCast(rect.h) }) orelse continue;
        ui_button.paint(&layer.renderer, layer.local(), .{
            .variant = .secondary,
            .icon = if (i == 0) .checkmark else .close,
            .icon_scale = 0.55,
            .label = if (i == 0) tr("Rename") else tr("Cancel"),
        }, self.dialog.?.buttons.footer[i].state);
        layer.finish();
    }
}

/// Use the same target and rectangles as keyboard editing and the painters.
pub fn dialogFieldTraceRect(self: *App) ?header.Rect {
    const dlg = self.dialog orelse return null;
    switch (dlg.kind) {
        .archive_password => return @import("archive_password_dialog.zig").traceRect(self),
        .create_archive => return @import("app_archive_create.zig").traceRect(self),
        .git_commit => return @import("app_git.zig").traceRect(self),
        else => {},
    }
    if (self.activeEditor() == null) return null;
    const rect = self.editorRect();
    return if (rect.w > 0 and rect.h > 0) rect else null;
}

pub fn editorRect(self: *App) header.Rect {
    if (@import("app_search_filter_ui.zig").editorRect(self)) |rect| return rect;
    if (self.renameCard()) |card| return card.field;
    if (self.dialog) |dlg| if (dlg.kind == .create_archive)
        return @import("app_archive_create.zig").fieldRect(self);
    if (self.dialog) |*dlg| if (dlg.applications) |*picker| return picker.searchRect(self.w, self.h);
    if (self.dialog != null) {
        const dialog_width: f64 = @min(440, @as(f64, @floatFromInt(self.w)) - 24);
        return .{ .x = (@as(f64, @floatFromInt(self.w)) - dialog_width) / 2 + 16, .y = (@as(f64, @floatFromInt(self.h)) - 130) / 2 + 42, .w = dialog_width - 32, .h = 30 };
    }
    if (self.focus == .filename and self.chooser != null) return self.chooserRect(0);
    return header.field(self.w, self.trashContext());
}

pub fn dialogSelectionMode(self: *App) ?@import("ui").text_selection.Mode {
    const dlg = self.dialog orelse return null;
    return switch (dlg.kind) {
        .rename => if (dlg.rename_is_folder) .whole_name else .filename,
        .new_folder, .new_folder_from_selection => .whole_name,
        .new_file, .create_archive => .filename,
        else => null,
    };
}

pub fn pressDialogEditor(self: *App, x: f64, y: f64) void {
    const edit = self.activeEditor() orelse return;
    // Ordinary single-line fields share word, all and drag selection with
    // filename and folder fields. Commit-message geometry remains separate.
    const mode = dialogSelectionMode(self) orelse .standard;
    pressNameEditor(self, edit, x, y, mode);
}

pub fn pressNameEditor(self: *App, edit: *Editor, x: f64, y: f64, mode: @import("ui").text_selection.Mode) void {
    const composing = self.preedit_editor == edit;
    const preedit = if (composing) self.preedit.items else "";
    const hit = editor_field.hitAtWithPreedit(edit, self.editorTextArea(), self.fieldFontSize(edit), @floatFromInt(self.scale), x, false, preedit) orelse return;
    if (composing) {
        edit.interruptClicks();
        self.preedit.clearRetainingCapacity();
        self.preedit_editor = null;
        self.ime_reset_requested = true;
        self.edit_revision +%= 1;
    }
    const count = edit.clickCount(@import("app_draw.zig").nowMs(), x, y, self.shift);
    // The text moves under the pointer as the composition goes: no drag.
    self.text_dragging = editor_field.applyHit(edit, hit, mode, count, self.shift) and !composing;
    if (edit == &self.filename) @import("app_chooser_completion.zig").noteCaret(self);
}

pub fn placeCaret(self: *App, x: f64, extend: bool) void {
    const edit = self.activeEditor() orelse return;
    editor_field.placeCaret(edit, self.editorTextArea(), self.fieldFontSize(edit), @floatFromInt(self.scale), x, extend, self.text_dragging);
    if (edit == &self.filename) @import("app_chooser_completion.zig").noteCaret(self);
}

/// The focused field's caret in app coordinates. text-input-v3 anchors the
/// input method's candidate window on this rectangle. With a selection it is
/// the start: a composition takes the selection's place from there.
pub fn editorCaretRect(self: *App) ?header.Rect {
    if (self.dialog) |dlg| if (dlg.kind == .git_commit) return @import("app_git.zig").caretRect(self);
    const edit = self.activeEditor() orelse return null;
    const area = self.editorTextArea();
    const surf = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, 1, 1) orelse return null;
    defer c.cairo_surface_destroy(surf);
    const cr = c.cairo_create(surf) orelse return null;
    defer c.cairo_destroy(cr);
    // Measure at the buffer scale, as renderEditor and placeCaret do.
    c.cairo_scale(cr, @floatFromInt(self.scale), @floatFromInt(self.scale));
    const font_size = self.fieldFontSize(edit);
    const metrics = fontMetrics(cr, font_size);
    const ink_h = metrics.ascent + metrics.descent;
    const pen = measureText(cr, edit.text.items[0..edit.selection()[0]], font_size, false);
    return .{ .x = area.x - edit.scroll + pen, .y = area.y + (area.h - ink_h) / 2, .w = 2, .h = ink_h };
}

pub fn renderEditor(self: *App, cr: *c.cairo_t, edit: *Editor, rect: header.Rect, focused: bool, search: bool) void {
    const completion = @import("app_chooser_completion.zig");
    const ghost: completion.Ghost = if (edit == &self.filename and focused) completion.ghost(self) else .{};
    const hint: ?[]const u8 = if (search)
        tr("Search this folder")
    else if (self.dialog != null and self.dialog.?.kind == .torrent_source and edit == &self.dialog.?.edit)
        tr("Paste a magnet link")
    else
        null;
    editor_field.draw(cr, edit, rect, .{
        .font_size = self.fieldFontSize(edit),
        .focused = focused,
        .trace_phase = if (focused and self.activeEditor() == edit) self.field_trace_phase else null,
        .search = search,
        .compact = isHeaderEditor(self, edit),
        .hint = hint,
        .preedit = if (self.preedit_editor == edit) self.preedit.items else "",
        .ghost_suffix = ghost.suffix,
        .ghost_slash = ghost.slash,
        .text_area = if (edit == &self.search) if (@import("app_search_filter_ui.zig").geometry(self)) |geo| geo.name else null else null,
    });
}

pub fn renderStatusBar(self: *App, cr: *c.cairo_t, h_f: f64) void {
    const w_f = @as(f64, @floatFromInt(self.w));
    const bar_h: f64 = @floatFromInt(self.footerHeight());
    const y = h_f - bar_h;
    // The sidebar runs to the bottom edge; the bar sits beside it.
    const x0: f64 = @floatFromInt(self.sidebarWidth());

    const accent = ui_theme.shellPalette().accent;
    setSource(cr, ui_theme.global.app_bar);
    c.cairo_rectangle(cr, x0, y, w_f - x0, bar_h);
    c.cairo_fill(cr);

    setSource(cr, ui_theme.global.app_divider);
    c.cairo_set_line_width(cr, 1);
    c.cairo_move_to(cr, x0, y + 0.5);
    c.cairo_line_to(cr, w_f, y + 0.5);
    c.cairo_stroke(cr);

    const search_footer = @import("app_search_footer.zig");
    const app_layout = @import("app_layout.zig");
    const bar: header.Rect = .{ .x = x0, .y = y, .w = w_f - x0, .h = bar_h };
    const baseline = y + 17;
    const size = shell_ui.statusSize();
    const terminal_x = self.terminalControl(0).x;

    var status_buf: [256]u8 = undefined;
    var torrent_buf: [4400]u8 = undefined;
    var notice_buf: [256]u8 = undefined;
    var status_text: []const u8 = "";
    var notice: []const u8 = "";
    var notice_ink = accent;
    if (self.status_notice != null and nowMs() < self.status_notice_until) {
        notice = self.status_notice.?;
        if (self.status_is_error) notice_ink = ui_theme.global.danger;
    } else if (self.error_message) |err| {
        notice = i18n.fmt(&notice_buf, tr("Error: {value}"), .{ .value = err }) catch err;
        notice_ink = ui_theme.global.danger;
    }

    const searching = search_footer.active(self);
    if (searching) {
        var matches: usize = 0;
        for (self.items.items) |item| {
            if (!item.missing and !item.transfer_ghost) matches += 1;
        }
        const progress: search_footer.Progress =
            if (self.recursive_search_truncated or self.recursive_search_failed) .partial else if (self.recursive_search_paused) .more else if (self.recursive_search_running or self.loading) .pending else .complete;
        status_text = search_footer.matchCount(&status_buf, matches, progress);
    } else if (@import("app_torrent_browse.zig").statusText(self, &torrent_buf)) |text| {
        status_text = text;
    } else {
        var sel_count: usize = 0;
        var sel_bytes: i64 = 0;
        for (self.items.items) |item| {
            if (item.selected and !item.missing) {
                sel_count += 1;
                if (!item.is_dir) sel_bytes += item.bytes;
            }
        }
        if (sel_count > 0) {
            var size_buf: [64]u8 = undefined;
            const size_text = formatSize(sel_bytes, &size_buf);
            status_text = i18n.fmt(&status_buf, i18n.trn("{count} item selected  ·  {size}", "{count} items selected  ·  {size}", sel_count), .{ .count = sel_count, .size = size_text }) catch tr("Selected items");
        } else {
            const more = if (self.changedOnly() and self.git_result != null and self.git_result.?.changed_truncated) "+" else "";
            const count = self.items.items.len;
            status_text = i18n.fmt(&status_buf, i18n.trn("{count}{more} item", "{count}{more} items", if (more.len > 0) @max(2, count) else count), .{ .count = count, .more = more }) catch tr("Items");
        }
    }

    const count_rect = search_footer.countRect(bar, terminal_x, measureText(cr, status_text, size, false));
    const media_limit = count_rect.x - search_footer.gap;
    setSource(cr, ui_theme.global.window_fg);

    // Reserve the existing playback access and names before considering any
    // duplicate search criteria. Those duplicates yield space first.
    var left = x0 + 14;
    const separator = " · ";
    const sep_w = measureText(cr, separator, size, false);
    if (app_layout.statusMediaRect(self) != null) {
        if (shell_ui.Layer.begin(cr, .{ .x = @floatCast(x0 + 4), .y = @floatCast(y + 5), .w = 16, .h = 16 })) |icon_layer| {
            var layer = icon_layer;
            layer.renderer.drawIcon(0, 0, 16, 16, .{ .id = .view_list, .color = ui_theme.global.window_fg });
            layer.finish();
        }
        left = x0 + 26;
        const song_max = media_limit - left - sep_w;
        if (song_max >= 24) {
            const song = std.fs.path.basename(self.audio_state.file());
            drawText(cr, separator, left, baseline, size, false);
            left += sep_w;
            drawEllipsis(cr, song, left, baseline, song_max, size, false);
            left += @min(measureText(cr, song, size, false), song_max) + search_footer.gap;
        }
    }

    self.playlist_status_rect = null;
    var playlist_source: []const u8 = "";
    if (@import("app_audio_playlist.zig").mode(self)) {
        if (self.audio_bar.playlist) |list| {
            if (list.count() > 0) playlist_source = std.fs.path.dirname(list.path(0)) orelse "";
        }
    }
    if (app_layout.playlistStatusGeometry(self, playlist_source, left, media_limit)) |segment| {
        if (shell_ui.Layer.begin(cr, .{ .x = @floatCast(segment.icon_x), .y = @floatCast(y + 5), .w = 16, .h = 16 })) |icon_layer| {
            var layer = icon_layer;
            layer.renderer.drawIcon(0, 0, 16, 16, .{ .id = .music, .color = ui_theme.global.window_fg });
            layer.finish();
        }
        const basename = std.fs.path.basename(playlist_source);
        drawEllipsis(cr, basename, segment.text_x, baseline, segment.text_w, size, false);
        const end = segment.text_x + @min(measureText(cr, basename, size, false), segment.text_w);
        self.playlist_status_rect = .{ .x = left, .y = y, .w = end - left, .h = bar_h };
        left = end + search_footer.gap;
    }
    if (notice.len != 0 and media_limit > left) {
        const room = media_limit - left;
        setSource(cr, notice_ink);
        drawEllipsis(cr, notice, left, baseline, room, size, false);
        left += @min(measureText(cr, notice, size, false), room) + search_footer.gap;
        setSource(cr, ui_theme.global.window_fg);
    }

    if (searching and self.search_filters.hasAny()) {
        var summary_buf: [4608]u8 = undefined;
        const summary = self.search_filters.summary(&summary_buf) orelse "";
        if (search_footer.criteriaGeometry(count_rect, left, measureText(cr, summary, size, false), self.search_filters.kinds())) |geometry| {
            switch (geometry) {
                .summary => |x| drawText(cr, summary, x, baseline, size, false),
                .icons => |icons| search_footer.paintIcons(self, cr, icons),
            }
        }
    }

    drawEllipsis(cr, status_text, count_rect.x, baseline, count_rect.w, size, false);
}

pub fn renderDialog(self: *App, cr: *c.cairo_t) void {
    const dlg = if (self.dialog) |*active_dialog| active_dialog else return;
    if (dlg.kind == .properties) {
        self.dialog.?.properties.?.draw(cr, self.w, self.h, self.mouse_x, self.mouse_y, self.theme_cfg, self.io);
        return;
    }
    if (dlg.kind == .trash_properties) {
        self.dialog.?.trash_properties.?.draw(cr, self.w, self.h, ui_theme.global.app_toolbar, self.theme_cfg, self.io);
        return;
    }
    if (dlg.kind == .open_with) {
        const picker = &self.dialog.?.applications.?;
        picker.search_trace_phase = self.field_trace_phase;
        const preedit = if (self.preedit_editor == &picker.search_edit) self.preedit.items else "";
        picker.draw(cr, self.w, self.h, self.mouse_x, self.mouse_y, self.theme_cfg, self.io, preedit);
        return;
    }
    if (dlg.kind == .trash_confirm) {
        dlg.deletion.draw(cr, self.w, self.h, ui_theme.global.app_toolbar);
        return;
    }
    if (dlg.kind == .git_commit) {
        @import("app_git.zig").renderCommitDialog(self, cr);
        return;
    }
    if (dlg.kind == .create_archive) {
        @import("app_archive_create.zig").render(self, cr);
        return;
    }
    if (dlg.kind == .archive_password) {
        @import("archive_password_dialog.zig").render(self, cr);
        return;
    }
    if (self.renameCard()) |card| {
        self.renderRenameCard(cr, card);
        return;
    }
    const footer = @import("app_dialog_buttons.zig").Footer.init(self);
    const dx = footer.panel.x;
    const dy = footer.panel.y;
    const dw = footer.panel.w;

    // Dim backdrop
    @import("ui").cairo.setSource(cr, ui_dialog.backdropColor());
    c.cairo_rectangle(cr, 0, 0, @floatFromInt(self.w), @floatFromInt(self.h));
    c.cairo_fill(cr);

    if (shell_ui.Layer.begin(cr, footer.panel.ui())) |begun| {
        var layer = begun;
        ui_dialog.paintFrameWithBackground(&layer.renderer, layer.local(), ui_theme.global.app_toolbar);
        layer.finish();
    }
    const palette = ui_theme.shellPalette();

    // Title
    setSource(cr, palette.fg);
    drawText(cr, dlg.title, dx + 16, dy + 26, shell_ui.textSize(), true);

    var buf: [256]u8 = undefined;

    if (dlg.kind == .terminal_close) {
        drawEllipsis(cr, tr("Closing ends this shell and its running jobs."), dx + 16, dy + 56, dw - 32, shell_ui.textSize(), false);
    } else if (dlg.kind == .git_switch) {
        drawEllipsis(cr, @import("app_git.zig").switchMessage(self, &buf), dx + 16, dy + 56, dw - 32, shell_ui.textSize(), false);
    } else if (dlg.kind == .quit_jobs) {
        drawEllipsis(cr, @import("app_quit.zig").message(self, &buf), dx + 16, dy + 56, dw - 32, shell_ui.textSize(), false);
    } else if (dlg.kind == .conflict) {
        const conflict_str = dlg.conflict_name orelse "";
        const conflict_msg = i18n.fmt(&buf, tr("File '{value}' already exists in destination."), .{ .value = conflict_str }) catch tr("Conflict");
        setSource(cr, palette.fg);
        drawEllipsis(cr, conflict_msg, dx + 16, dy + 56, dw - 32, shell_ui.textSize(), false);
        if (dlg.service_conflict) {
            const apply_rect = self.applyAllRect();
            if (shell_ui.Layer.begin(cr, .{ .x = @floatCast(apply_rect.x), .y = @floatCast(apply_rect.y), .w = @floatCast(apply_rect.w), .h = @floatCast(apply_rect.h) })) |begun| {
                var layer = begun;
                ui_checkbox.paint(&layer.renderer, layer.local(), tr("Apply to all"), .{
                    .checked = dlg.conflict_apply_all,
                    .focused = apply_rect.contains(self.mouse_x, self.mouse_y),
                });
                layer.finish();
            }
        }
    } else {
        self.renderEditor(cr, &self.dialog.?.edit, self.editorRect(), true, false);

        setSource(cr, palette.fg);
        if (dw >= 420) drawText(cr, tr("Enter confirms · Esc cancels"), dx + 16, dy + 102, shell_ui.textSize(), false);
    }
    // One pass over the footer as laid out; `declared` names the control
    // whose feedback each button shows.
    for (footer.layout.displayed()) |slot| {
        const rect: header.Rect = .{ .x = slot.rect.x, .y = slot.rect.y, .w = slot.rect.w, .h = slot.rect.h };
        const control = @as(usize, slot.declared) + 1;
        switch (slot.action.id) {
            .skip => self.renderConflictButton(cr, rect, tr("Skip"), 'S', control),
            .merge => self.renderConflictButton(cr, rect, tr("Merge"), 'M', control),
            .rename => self.renderConflictButton(cr, rect, tr("Rename"), 'R', control),
            .cancel => if (dlg.kind == .conflict) self.renderConflictButton(cr, rect, tr("Cancel"), 'C', control) else self.renderButton(cr, rect, tr("Cancel"), control),
            .keep => self.renderButton(cr, rect, tr("Keep running"), control),
            .stop => self.renderButton(cr, rect, tr("Stop them"), control),
            .confirm => self.renderButton(cr, rect, switch (dlg.kind) {
                .terminal_close => tr("Close"),
                .git_switch => tr("Switch"),
                .new_folder_from_selection => tr("Create"),
                else => tr("OK"),
            }, control),
        }
    }
}
