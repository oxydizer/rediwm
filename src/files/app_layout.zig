//! Files geometry: toolbar, sidebar width, grid and list columns.

const std = @import("std");
const i18n = @import("i18n");
const tr = i18n.tr;
const App = @import("app.zig").App;
const scrollbar = @import("ui").widgets.scrollbar;
const splitter = @import("ui").widgets.splitter;
const anim = @import("ui").anim;
const c = @import("c_gfx");
const git = @import("git.zig");
const header = @import("header.zig");
const shell_ui = @import("ui").cairo;
const ui_field = @import("ui").widgets.field;
const ui_theme = @import("ui").theme;
const BreadcrumbHit = App.BreadcrumbHit;
const GridCard = App.GridCard;
const column_labels = App.column_labels;
const setSource = @import("app_draw.zig").setSource;
const withAlpha = @import("app_draw.zig").withAlpha;
const roundedRect = @import("app_draw.zig").roundedRect;
const drawText = @import("app_draw.zig").drawText;
const measureText = @import("app_draw.zig").measureText;

/// Same measurement for drawing and hit testing. Long paths show their
/// rightmost components; Ctrl+L always exposes the complete path.
pub fn breadcrumbs(self: *App, target: ?*c.cairo_t, hit_x: ?f64) ?BreadcrumbHit {
    const surface = if (target == null) c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, 1, 1) else null;
    defer if (surface) |found| c.cairo_surface_destroy(found);
    const cr = target orelse (c.cairo_create(surface) orelse return null);
    defer if (target == null) c.cairo_destroy(cr);
    if (target == null) c.cairo_scale(cr, @floatFromInt(self.scale), @floatFromInt(self.scale));
    const layout = crumbLayout(self, cr) orelse return null;
    const field = layout.field;
    const area = layout.area;
    const baseline = layout.baseline;
    const pad_y = header.field_pad_y;
    if (target != null) {
        var layer = shell_ui.Layer.begin(cr, .{ .x = @floatCast(field.x), .y = @floatCast(field.y), .w = @floatCast(field.w), .h = @floatCast(field.h) }) orelse return null;
        _ = ui_field.paintFrame(&layer.renderer, layer.local(), .{}, .{});
        layer.finish();
        c.cairo_save(cr);
        c.cairo_rectangle(cr, area.x - crumb_padding, field.y + pad_y, area.w + crumb_padding, field.h - 2 * pad_y);
        c.cairo_clip(cr);
    }
    defer if (target != null) c.cairo_restore(cr);
    var x = area.x - crumb_padding;
    for (layout.first..layout.count) |i| {
        const right = @min(x + layout.widths[i] - @as(f64, if (i + 1 < layout.count) crumb_separator_width else 0), area.x + area.w);
        if (hit_x) |hit| {
            if (hit >= x and hit < right) return .{ .path = layout.path[0..layout.ends[i]], .index = i };
        }
        if (target != null) {
            const alpha = self.breadcrumb_hover[i].frame.alpha;
            if (alpha > 0) {
                roundedRect(cr, x, field.y + pad_y, right - x, field.h - 2 * pad_y, 5);
                setSource(cr, withAlpha(ui_theme.global.app_item_hover, alpha));
                c.cairo_fill(cr);
            }
            setSource(cr, ui_theme.global.window_fg);
            const archive_crumb = layout.ends[i] == self.history.archive_len;
            if (archive_crumb) {
                if (shell_ui.Layer.begin(cr, .{ .x = @floatCast(x + crumb_padding), .y = @floatCast(field.y + (field.h - archive_icon) / 2), .w = archive_icon, .h = archive_icon })) |icon_layer| {
                    var layer = icon_layer;
                    layer.renderer.drawIcon(0, 0, archive_icon, archive_icon, .{ .id = .folder, .color = ui_theme.global.window_fg });
                    layer.finish();
                }
            }
            drawText(cr, layout.labels[i], x + crumb_padding + @as(f64, if (archive_crumb) archive_advance else 0), baseline, font_size, false);
            if (i + 1 < layout.count) drawText(cr, "›", right + 2, baseline, font_size, false);
        }
        x += layout.widths[i];
    }
    return null;
}

/// The crumbs' shared measurement: one place computes the visible crumb
/// run, so painting, hit testing and the client inspection snapshot all
/// read the same layout. `cr` is used for text measurement only.
pub const CrumbLayout = struct {
    field: header.Rect,
    area: header.Rect,
    baseline: f64,
    /// The first crumb the field still shows; earlier ones are ellipsized
    /// away to keep the rightmost components visible.
    first: usize,
    count: usize,
    ends: [128]usize,
    labels: [128][]const u8,
    widths: [128]f64,
    path: []const u8,
};

const archive_icon = 16;
const archive_advance = archive_icon + 4;
/// The gap a "›" separator sits in and the padding around a crumb's text;
/// shared by painting, hit testing and the inspection snapshot.
pub const crumb_separator_width: f64 = 10;
pub const crumb_padding: f64 = 4;
const font_size = header.field_font;

pub fn crumbLayout(self: *App, cr: *c.cairo_t) ?CrumbLayout {
    const field = header.field(self.w, self.trashContext());
    const area = App.textArea(field, false, true);
    const metrics = @import("app_draw.zig").fontMetrics(cr, font_size);
    const baseline = area.y + (area.h - metrics.ascent - metrics.descent) / 2 + metrics.ascent;
    var layout: CrumbLayout = .{
        .field = field,
        .area = area,
        .baseline = baseline,
        .first = 0,
        .count = 1,
        .ends = undefined,
        .labels = undefined,
        .widths = undefined,
        .path = self.history.current,
    };
    const path = self.history.current;
    const at_home = std.mem.eql(u8, path, self.home_dir) or (std.mem.startsWith(u8, path, self.home_dir) and path.len > self.home_dir.len and path[self.home_dir.len] == '/');
    const at_trash = if (self.trash_dir) |trash| std.mem.eql(u8, path, trash) or
        (std.mem.startsWith(u8, path, trash) and path.len > trash.len and path[trash.len] == '/') else false;
    layout.ends[0] = if (self.isRecent()) path.len else if (at_trash) self.trash_dir.?.len else if (at_home) self.home_dir.len else 1;
    layout.labels[0] = if (self.isRecent()) tr("Recent") else if (at_trash) tr("Trash") else if (at_home) tr("Home") else "/";
    var start = layout.ends[0];
    while (start < path.len and layout.count < layout.ends.len) {
        if (path[start] == '/') {
            start += 1;
            continue;
        }
        const end = if (std.mem.indexOfScalarPos(u8, path, start, '/')) |slash| slash else path.len;
        layout.ends[layout.count] = end;
        layout.labels[layout.count] = path[start..end];
        layout.count += 1;
        start = end;
    }
    if (self.history.torrent) for (0..layout.count) |i| if (layout.ends[i] == self.history.archive_len) {
        layout.labels[i] = @import("app_torrent_browse.zig").crumbLabel(self, layout.labels[i]);
    };
    var total: f64 = 0;
    for (layout.labels[0..layout.count], 0..) |label, i| {
        layout.widths[i] = measureText(cr, label, font_size, false) + 2 * crumb_padding +
            @as(f64, if (i + 1 < layout.count) crumb_separator_width + 6 else 0) +
            @as(f64, if (layout.ends[i] == self.history.archive_len) archive_advance else 0);
        total += layout.widths[i];
    }
    while (layout.first + 1 < layout.count and total - crumb_padding > area.w) : (layout.first += 1) total -= layout.widths[layout.first];
    return layout;
}

// Shared geometry for painting, pointer input and keyboard navigation.
pub fn footerHeight(self: *const App) i32 {
    return if (self.chooser) |opts| (if (self.w >= 800) @as(i32, 88) else 114) + @as(i32, @intCast(opts.choices.len)) * 36 else 26;
}

/// What the sidebar gives up at the bottom: nothing, so it reaches the
/// window edge beside the status bar; the chooser's panel spans the width.
pub fn sidebarFooter(self: *const App) i32 {
    return if (self.chooser != null) self.footerHeight() else 0;
}

/// The sidebar's visible column below the toolbar, beside the footer and
/// above the player section. One rect for painting, clipping, hover,
/// damage and scroll sizing.
pub fn sidebarViewport(self: *App) header.Rect {
    const player = @import("app_audio_bar.zig").sectionHeight(self);
    return .{ .x = 0, .y = @floatFromInt(self.contentTop()), .w = @floatFromInt(self.sidebarWidth()), .h = @floatFromInt(self.h - self.contentTop() - self.sidebarFooter() - player) };
}

/// How far the sidebar's content may scroll: the shared clamp maximum.
pub fn sidebarScrollMax(self: *App) i32 {
    const player = @import("app_audio_bar.zig").sectionHeight(self);
    return @max(0, self.sidebarExtent() - (self.h - self.sidebarFooter() - player));
}

/// The status bar's playlist icon, shown only while the sidebar is hidden
/// and a playback session exists (playing or paused). It opens the sidebar
/// in playlist mode with the player expanded. Choosers never play, so they
/// never show it.
pub fn statusMediaRect(self: *App) ?header.Rect {
    if (self.sidebarWidth() != 0 or !@import("app_audio_bar.zig").visible(self)) return null;
    const bar_h: f64 = @floatFromInt(self.footerHeight());
    const top: f64 = @floatFromInt(self.h);
    return .{ .x = 2, .y = top - bar_h + 3, .w = 22, .h = bar_h - 6 };
}

/// The status bar's playlist-source segment, shown while the queue is the
/// sidebar's content: a note icon and the source folder's basename after
/// the filesystem status, which keeps priority — the basename ellipsizes
/// first and the segment hides when less than a stub fits. The tooltip
/// carries the full path. `source` is the queue's folder ("" hides).
pub fn playlistStatusGeometry(self: *App, source: []const u8, status_x: f64, status_w: f64, sep_w: f64) ?struct {
    x: f64,
    icon_x: f64,
    text_x: f64,
    text_w: f64,
} {
    if (!@import("app_audio_playlist.zig").mode(self) or source.len == 0) return null;
    const end: f64 = @floatFromInt(self.w - 52);
    const x = status_x + status_w + sep_w;
    const icon: f64 = 16;
    const gap: f64 = 6;
    const text_x = x + sep_w + icon + gap;
    if (text_x + 24 > end) return null;
    return .{ .x = x, .icon_x = x + sep_w, .text_x = text_x, .text_w = end - text_x };
}

/// The header's height and nothing else: playback never moves the file
/// viewport (the player lives in the sidebar, the plan's Batch B).
pub fn contentTop(self: *App) i32 {
    return header.height(self.w);
}

pub fn viewTop(self: *App) i32 {
    return self.contentTop() + if (self.list_view) @as(i32, 30) else 0;
}

pub fn compactList(self: *App) bool {
    return self.list_view and self.contentBottom() - self.viewTop() < 80;
}

pub fn itemInset(self: *App) i32 {
    return if (self.compactList()) 0 else 20;
}

/// Outer left margin of the file rows; grid cards keep their wider gutter.
pub fn itemLeftInset(self: *App) i32 {
    return if (self.list_view) 10 else 20;
}

pub fn rowHeight(self: *App) i32 {
    return if (self.compactList() or self.list_view) 32 else GridCard.height + 8;
}

pub fn cardHeight(self: *App) i32 {
    return if (self.compactList() or self.list_view) 30 else GridCard.height;
}

/// Text baseline of a list row, from the row's top.
pub fn listBaseline(self: *App) f64 {
    return if (self.compactList() or self.list_view) 21 else 24;
}

pub fn sidebarTargetWidth(self: *App) i32 {
    if (self.sidebar_media_reveal) return 160;
    if (self.w < 500) return 0;
    if (self.sidebar_requested) |width| return std.math.clamp(width, 160, @divTrunc(self.w, 2));
    return if (self.w >= 700) 208 else 160;
}

/// The width being drawn: it eases toward `sidebarTargetWidth` when a
/// resize crosses a threshold.
pub fn sidebarWidth(self: *App) i32 {
    return @min(@divTrunc(self.w, 2), if (self.sidebar_px >= 0) self.sidebar_px else self.sidebarTargetWidth());
}

pub fn syncSidebarWidth(self: *App) void {
    self.sidebar_px = self.sidebarTargetWidth();
    self.sidebar_glide.cancel(@floatFromInt(self.sidebar_px));
}

pub fn sidebarDivider(self: *App) ?splitter.Geometry {
    if (self.w < 500 or self.sidebarWidth() < 160) return null;
    return .{ .x = @floatFromInt(self.sidebarWidth()), .y = @floatFromInt(self.contentTop()), .h = @floatFromInt(@max(0, self.h - self.contentTop() - self.sidebarFooter())) };
}

pub fn overSidebarDivider(self: *App, x: f64, y: f64) bool {
    if (self.dialog != null or self.menu != null) return false;
    const divider = self.sidebarDivider() orelse return false;
    return divider.contains(x, y);
}

pub fn damageSidebarDivider(self: *App) void {
    const divider = self.sidebarDivider() orelse return;
    const rect = divider.line(true);
    self.addDamage(.{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h });
}

/// The header's Trash context: the inline Empty Trash control and the
/// overflow's row exist only in the Trash root, never in choosers.
pub fn trashContext(self: *App) bool {
    return self.chooser == null and self.trashRelation() == .root;
}

pub fn placeTargetStep(self: *App) i32 {
    // One navigation row at every width: the sidebar's window-height
    // breakpoint no longer needs the narrow-header adjustment.
    return if (self.h < 592) 32 else 40;
}

/// Moves `px` toward `target` along the panel slide curve; true when the
/// whole-pixel value changed.
pub fn glideInt(glide: *anim.Anim, px: *i32, target: i32, now: i64) bool {
    if (px.* < 0) {
        glide.cancel(@floatFromInt(target));
        px.* = target;
        return false;
    }
    const target_f: f32 = @floatFromInt(target);
    if (glide.to != target_f) glide.retargetTo(now, target_f, anim.curveFor(.panel_slide));
    const next: i32 = if (glide.settled(now)) target else @intFromFloat(@round(glide.value(now)));
    const changed = next != px.*;
    px.* = next;
    return changed;
}

/// Eases the sidebar's compact steps (width and row pitch) instead of
/// snapping them. Once per loop, before painting.
pub fn stepLayout(self: *App, now: i64) void {
    const width_changed = glideInt(&self.sidebar_glide, &self.sidebar_px, self.sidebarTargetWidth(), now);
    const pitch_changed = glideInt(&self.place_glide, &self.place_px, self.placeTargetStep(), now);
    if (width_changed or pitch_changed) {
        self.clampScroll();
        self.clampSidebarScroll();
        @import("app_audio_playlist.zig").clampScroll(self);
        self.invalidate();
    }
    self.layout_active = !self.sidebar_glide.settled(now) or !self.place_glide.settled(now);
}

pub fn clampSidebarScroll(self: *App) void {
    self.sidebar_scroll = std.math.clamp(self.sidebar_scroll, 0, self.sidebarScrollMax());
}

pub fn scrollbarGutter(self: *const App) i32 {
    return @intFromFloat(scrollbar.gutter(self.scrollbar_width));
}

pub fn columns(self: *App) i32 {
    return if (self.list_view) 1 else @max(1, @divTrunc(self.w - self.sidebarWidth() - self.itemLeftInset() - self.scrollbarGutter(), GridCard.min_cell));
}

pub fn cellWidth(self: *App) i32 {
    return @divTrunc(self.w - self.sidebarWidth() - self.itemLeftInset() - self.scrollbarGutter(), self.columns());
}

pub fn contentHeight(self: *App) i32 {
    const count: i32 = @intCast(self.items.items.len);
    return 2 * self.itemInset() + @divTrunc(count + self.columns() - 1, self.columns()) * self.rowHeight();
}

pub fn itemAt(self: *App, x: f64, y: f64) ?usize {
    const gx = @as(i32, @intFromFloat(x)) - self.sidebarWidth() - self.itemLeftInset();
    if (y < @as(f64, @floatFromInt(self.viewTop())) or y >= @as(f64, @floatFromInt(self.contentBottom()))) return null;
    const gy = @as(i32, @intFromFloat(y)) - self.viewTop() - self.itemInset() + self.scroll_y;
    if (gx < 0 or gy < 0) return null;
    const col = @divTrunc(gx, self.cellWidth());
    if (col >= self.columns() or @mod(gx, self.cellWidth()) >= self.cellWidth() - 20 or @mod(gy, self.rowHeight()) >= self.cardHeight()) return null;
    const idx: usize = @intCast(@divTrunc(gy, self.rowHeight()) * self.columns() + col);
    return if (idx < self.items.items.len) idx else null;
}

/// The repository the folder belongs to, whether or not Git View is on.
pub fn foundRepository(self: *App) ?git.Repository {
    if (self.chooser != null) return null;
    return if (self.git_result) |git_result| git_result.repository else null;
}

/// The repository whose Git View is showing: Details mode with Git View
/// chosen. File View and the grid show a repository like any other folder.
pub fn repository(self: *App) ?git.Repository {
    return if (self.git_view and self.list_view) self.foundRepository() else null;
}

/// The current folder's relation to Git. `none` outside repositories (and
/// always without Git integration, in choosers and virtual places); an
/// `ordinary` folder may be offered "Initialize Git repository" when its
/// listing found it writable and local.
pub fn gitState(self: *App) enum { none, ordinary, repository, unavailable } {
    if (self.chooser != null or self.isRecent() or self.history.archive_len > 0 or
        self.history.torrent or self.transfer_browse_root != null or self.trashRelation() != .none) return .none;
    const git_result = self.git_result orelse return .none;
    if (!std.mem.eql(u8, git_result.dir, self.history.current)) return .none;
    return switch (git_result.state) {
        .none => if (git_result.writable_local) .ordinary else .none,
        // While the scan runs, the provisional repository holds the layout.
        .loading, .repository => if (git_result.repository != null) .repository else .unavailable,
        .unavailable => .unavailable,
    };
}

/// Details is set to Git View and the window is waiting for the folder it
/// entered: the content stays empty (no File View columns or sorted-column
/// tint) until the listing says whether the folder is a repository, so
/// entering one never flashes File View first.
pub fn awaitingGitView(self: *App) bool {
    if (!@import("install_paths").git_integration) return false;
    if (!self.list_view or !self.git_view or self.chooser != null) return false;
    if (self.transfer_browse_root != null or @import("app_torrent_browse.zig").active(self)) return false;
    return self.snapshot == null;
}

pub fn inRepository(self: *App) bool {
    return self.foundRepository() != null;
}

pub fn changedOnly(self: *App) bool {
    return self.changed_only and self.repository() != null;
}

pub fn columnLabels(self: *App) []const []const u8 {
    const messages: []const i18n.Message = if (self.repository() != null)
        &.{ i18n.msg("Name"), i18n.msg("Git") }
    else if (self.isRecent())
        &.{ i18n.msg("Name"), i18n.msg("Size"), i18n.msg("Type"), i18n.msg("Opened"), i18n.msg("Permissions") }
    else
        &.{ i18n.msg("Name"), i18n.msg("Size"), i18n.msg("Type"), i18n.msg("Modified"), i18n.msg("Permissions") };
    for (messages, 0..) |message, i| self.column_label_text[i] = message.get();
    return self.column_label_text[0..messages.len];
}

pub fn columnMinimums(width: f64) [5]f64 {
    if (width < 224) {
        const scale = width / 224;
        return .{ 64 * scale, 40 * scale, 40 * scale, 40 * scale, 40 * scale };
    }
    // Keep enough room for the full date and time when the view is wide
    // enough; below that, let the Modified column yield space to Name.
    return .{ 64, 40, 40, @min(136, width - 184), 40 };
}

pub fn listWidths(self: *App) [5]f64 {
    const width: f64 = @floatFromInt(self.cellWidth() - 20);
    if (self.repository() != null) {
        if (self.git_column_widths) |widths| return widths;
        const minimum = gitColumnMinimums(width);
        const name = @max(minimum[0], width - 164);
        return .{ name, width - name, 0, 0, 0 };
    }
    if (self.column_widths) |widths| return widths;
    if (self.hasFolderTransfers()) return .{ width * 0.50, width * 0.10, width * 0.12, width * 0.18, width * 0.10 };
    const minimum = columnMinimums(width);
    const detail = @max(minimum[1], @min(110, width * 0.14));
    const modified = @max(minimum[3], @min(160, width * 0.20));
    const permissions = @min(200, width * 0.26);
    var widths: [5]f64 = .{ 0, detail, detail, modified, @max(minimum[4], permissions) };
    var overflow = widths[1] + widths[2] + widths[3] + widths[4] - (width - minimum[0]);
    for ([_]usize{ 4, 2, 1 }) |i| {
        const shrink = @min(@max(0, overflow), widths[i] - minimum[i]);
        widths[i] -= shrink;
        overflow -= shrink;
    }
    widths[0] = width - widths[1] - widths[2] - widths[3] - widths[4];
    return widths;
}

pub fn listColumn(self: *App, column: usize) header.Rect {
    const widths = self.listWidths();
    var x: f64 = @as(f64, @floatFromInt(self.sidebarWidth() + self.itemLeftInset())) - self.horizontalOffset();
    for (widths[0..column]) |width| x += width;
    return .{ .x = x, .y = @floatFromInt(self.contentTop()), .w = widths[column], .h = 30 };
}

pub fn columnBoundary(self: *App, x: f64, y: f64) ?usize {
    if (!self.list_view or self.dialog != null or self.menu != null) return null;
    if (x < @as(f64, @floatFromInt(self.sidebarWidth())) or x >= @as(f64, @floatFromInt(self.w - self.scrollbarGutter()))) return null;
    for (0..self.columnLabels().len - 1) |i| {
        const rect = self.listColumn(i);
        if (y >= rect.y and y < rect.y + rect.h and @abs(x - (rect.x + rect.w)) <= 4) return i;
    }
    return null;
}

pub fn resizeColumn(self: *App, x: f64) void {
    const drag = self.column_resize orelse return;
    var widths = drag.widths;
    const minimum: f64 = if (self.repository() != null)
        (if (drag.column == 0) 96 else 64)
    else if (drag.column == 0) 64 else 40;
    widths[drag.column] = @max(minimum, widths[drag.column] + x - drag.x);
    if (self.repository() != null) self.git_column_widths = widths else self.column_widths = widths;
    self.clampScroll();
    self.invalidate();
}

/// Fit one Details column to its heading and every displayed row.
/// Items outside the viewport are deliberately included.
pub fn autoFitColumn(self: *App, column: usize) void {
    if (!self.list_view or self.dialog != null or self.menu != null) return;

    const labels = self.columnLabels();
    if (column >= labels.len) return;

    const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, 1, 1);
    if (surface == null) return;
    defer c.cairo_surface_destroy(surface);

    const cr = c.cairo_create(surface) orelse return;
    defer c.cairo_destroy(cr);

    const heading_size = shell_ui.headingSize();
    const text_size = shell_ui.textSize();
    const sorted = self.sortColumn() == column and
        (self.repository() == null or column == 0);

    var widest = measureText(cr, labels[column], heading_size, true) +
        (if (sorted) @as(f64, 24) else 12);

    for (self.items.items, 0..) |item, index| {
        var needed: f64 = 0;

        if (self.repository() != null) {
            if (column == 0) {
                needed = 50 + measureText(cr, item.text(), text_size, false);
            } else {
                const status = item.git_status.label();
                needed = 40 + measureText(cr, status, text_size, true);

                if (item.git_lines) |lines| {
                    var buf: [32]u8 = undefined;
                    if (lines.added > 0) {
                        const value = std.fmt.bufPrint(&buf, "+{d}", .{lines.added}) catch "";
                        needed += 8 + measureText(cr, value, text_size, false);
                    }
                    if (lines.removed > 0) {
                        const value = std.fmt.bufPrint(&buf, "−{d}", .{lines.removed}) catch "";
                        needed += 8 + measureText(cr, value, text_size, false);
                    }
                }
            }
        } else {
            switch (column) {
                0 => {
                    const check_inset = @import("app_torrent_browse.zig").listInset(self);
                    needed = 50 + check_inset +
                        self.inlineTorrentWidth(index) +
                        self.audioButtonWidth(index) +
                        measureText(cr, item.text(), text_size, false);
                },
                1 => {
                    var buf: [64]u8 = undefined;
                    const display = if (item.transfer_stub)
                        if (self.torrentForItem(index)) |torrent|
                            @import("app_draw.zig").formatSize(torrent.total, &buf)
                        else
                            "—"
                    else
                        self.itemSizeDisplay(item, &buf).text;
                    needed = 12 + measureText(cr, display, text_size, false);
                },
                2 => {
                    const display = if (item.transfer_stub)
                        tr("Download")
                    else
                        App.itemType(item);
                    needed = 12 + measureText(cr, display, text_size, false);
                },
                3 => {
                    var buf: [64]u8 = undefined;
                    const virtual = item.transfer_stub or
                        @import("app_torrent_browse.zig").active(self);
                    const display = if (virtual)
                        "—"
                    else
                        @import("app_kit").settings.dateTime(
                            if (self.isRecent()) item.opened else item.mtime,
                            &buf,
                        );
                    needed = 12 + measureText(cr, display, text_size, false);
                },
                4 => {
                    if (item.transfer_stub or item.transfer_ghost or
                        @import("app_torrent_browse.zig").active(self))
                    {
                        needed = 20;
                    } else {
                        needed = 136;
                        if (item.permissions_text.len > 10) {
                            needed += measureText(
                                cr,
                                item.permissions_text[10..],
                                text_size,
                                false,
                            ) + 4;
                        }
                    }
                },
                else => return,
            }
        }

        widest = @max(widest, needed);
    }

    const available: f64 = @floatFromInt(self.cellWidth() - 20);
    const minimum = if (self.repository() != null)
        gitColumnMinimums(available)[column]
    else
        columnMinimums(available)[column];

    var widths = self.listWidths();
    widths[column] = @max(minimum, widest);

    if (self.repository() != null) {
        self.git_column_widths = widths;
    } else {
        self.column_widths = widths;
    }

    self.clampScroll();
    self.invalidate();
}

pub fn gitColumnMinimums(width: f64) [2]f64 {
    const scale = @min(1, width / 160);
    return .{ 96 * scale, 64 * scale };
}

pub fn sizeButtonRect(self: *App, idx: usize) ?header.Rect {
    if (self.history.archive_len > 0) return null;
    if (self.repository() != null) return null;
    if (idx >= self.items.items.len) return null;
    const item = self.items.items[idx];
    if (!item.is_dir or item.is_symlink or item.transfer_stub or item.transfer_ghost) return null;
    const cols = self.columns();
    const cell = self.cellWidth();
    const i: i32 = @intCast(idx);
    const x: f64 = @floatFromInt(self.sidebarWidth() + self.itemLeftInset() + @mod(i, cols) * cell);
    const y: f64 = @floatFromInt(self.viewTop() + self.itemInset() + @divTrunc(i, cols) * self.rowHeight() - self.scroll_y);
    if (self.list_view) {
        const size_column = self.listColumn(1);
        const baseline = self.listBaseline();
        return .{
            .x = size_column.x,
            .y = y + baseline - 15,
            .w = size_column.w,
            .h = 22,
        };
    } else {
        const width: f64 = @floatFromInt(cell - 20);
        return .{
            .x = x + GridCard.label_x - 4,
            .y = y + GridCard.detail_baseline - 15,
            .w = @max(32, width - GridCard.label_x - GridCard.padding_x + 8),
            .h = 22,
        };
    }
}
