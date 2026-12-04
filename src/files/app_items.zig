//! Files item painting: grid and list rows, icons and thumbnails.

const std = @import("std");
const torrent_browse = @import("app_torrent_browse.zig");
const App = @import("app.zig").App;
const c = @import("c.zig").api;
const thumbs_mod = @import("thumbs.zig");
const thumb_decode = @import("thumb_decode.zig");
const image_formats = @import("../images/formats.zig");
const icons = @import("../icon_cache.zig");
const header = @import("header.zig");
const shell_ui = @import("ui").cairo;
const ui_theme = @import("ui").theme;
const button_widget = @import("ui").widgets.button;
const Editor = @import("editor.zig").Editor;
const GridCard = App.GridCard;
const ViewItem = @import("app_model.zig").ViewItem;
const ThumbRequest = @import("app_model.zig").ThumbRequest;
const formatSize = @import("app_draw.zig").formatSize;
const setSource = @import("app_draw.zig").setSource;
const withAlpha = @import("app_draw.zig").withAlpha;
const roundedRect = @import("app_draw.zig").roundedRect;
const drawSpinner = @import("app_draw.zig").drawSpinner;
const drawHeadEllipsis = @import("app_draw.zig").drawHeadEllipsis;
const drawEllipsis = @import("app_draw.zig").drawEllipsis;
const drawText = @import("app_draw.zig").drawText;
const measureText = @import("app_draw.zig").measureText;
const formatPermissions = @import("app_draw.zig").formatPermissions;
const itemType = App.itemType;

/// Strength of the size, type and date text next to a name.
const metadata_alpha: f32 = 0.6;

/// Transfer ghost filenames stay subdued until the manifest confirms completion.
fn filenameForeground(item: ViewItem) [4]f32 {
    if (item.transfer_ghost and !item.is_dir) {
        if (item.transfer_state) |state| {
            switch (state) {
                .pending, .copying => return withAlpha(ui_theme.global.window_fg, 0.55),
                .completed, .skipped, .failed, .cancelled => {},
            }
        }
    }
    return ui_theme.global.window_fg;
}

/// Live byte count for the file currently being copied.
fn currentTransferBytes(item: ViewItem) ?i64 {
    if (!item.transfer_ghost or item.is_dir) return null;
    if (item.transfer_state == .pending) return 0;
    if (item.transfer_state != .copying) return null;
    if (item.transfer_bytes) |bytes| {
        return @intCast(@min(bytes, @as(u64, std.math.maxInt(i64))));
    }
    return null;
}

/// Corner radius of the item cards (`ui/widgets/highlight.zig` path).
const item_radius: f32 = 6;

/// Strength of the always-lit rim, as a fraction of the theme's glow; the
/// pointer-facing light brightens it from here.
const rim_strength: f32 = 0.7;

/// The whole chip edge lit in the theme's glow colour: a 1 px ring inside
/// the card and a softer inward bleed `border_glow_depth` deep, both kept
/// inside the card so its damage covers them.
fn drawHoverRim(cr: *c.cairo_t, box: header.Rect) void {
    const tokens = &ui_theme.global;
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    roundedRect(cr, box.x, box.y, box.w, box.h, item_radius);
    c.cairo_clip_preserve(cr);
    // Strokes are centred on the path; the clip keeps their inner half.
    setSource(cr, withAlpha(tokens.border_glow, rim_strength * 0.35));
    c.cairo_set_line_width(cr, 2 * @as(f64, tokens.border_glow_depth));
    c.cairo_stroke_preserve(cr);
    setSource(cr, withAlpha(tokens.border_glow, rim_strength));
    c.cairo_set_line_width(cr, 2);
    c.cairo_stroke(cr);
}

/// The hover chip: a lit rim round the gliding card with the theme's pointer
/// light brightening the edges nearest the pointer,
/// faded by the glide's `alpha`, like the sidebar rows. A theme without the
/// light keeps the plain hover fill so hover stays visible.
fn drawHoverLight(self: *App, cr: *c.cairo_t, box: header.Rect, alpha: f32) void {
    if (!button_widget.proximityGlowVisible(ui_theme.global)) {
        shell_ui.drawItemHighlight(cr, .{ .x = box.x, .y = box.y, .w = box.w, .h = box.h }, false, alpha, alpha);
        return;
    }
    const clip = self.clipToViewport(box);
    const fade = alpha < 1;
    if (fade) c.cairo_push_group(cr);
    drawHoverRim(cr, box);
    shell_ui.drawProximityGlow(
        cr,
        .{ .x = @floatCast(box.x), .y = @floatCast(box.y), .w = @floatCast(box.w), .h = @floatCast(box.h) },
        item_radius,
        .{ .x = self.mouse_x, .y = self.mouse_y },
        .{ .x = @floatCast(clip.x), .y = @floatCast(clip.y), .w = @floatCast(clip.w), .h = @floatCast(clip.h) },
    );
    if (fade) {
        c.cairo_pop_group_to_source(cr);
        c.cairo_paint_with_alpha(cr, alpha);
    }
}

pub fn renderFileItems(self: *App, cr: *c.cairo_t, viewport_h: i32) void {
    const accent = ui_theme.shellPalette().accent;
    const cols = self.columns();
    const cell = self.cellWidth();
    const first = @divTrunc(self.scroll_y, self.rowHeight()) * cols;
    const last = @min(@as(i32, @intCast(self.items.items.len)), (@divTrunc(self.scroll_y + viewport_h, self.rowHeight()) + 1) * cols);
    // The hover glide sits under every item, since mid-glide it straddles two.
    const glide = self.item_hover.frame;
    if (glide.alpha > 0) drawHoverLight(self, cr, self.itemHighlight(glide), glide.alpha);
    var index = first;
    while (index < last) : (index += 1) {
        const idx: usize = @intCast(index);
        const item = self.items.items[idx];
        const baseline = self.listBaseline();
        const x: f64 = @floatFromInt(self.sidebarWidth() + self.itemLeftInset() + @mod(index, cols) * cell);
        const y: f64 = @floatFromInt(self.viewTop() + self.itemInset() + @divTrunc(index, cols) * self.rowHeight() - self.scroll_y);
        const width: f64 = @floatFromInt(cell - 20);
        // Items sit on the list itself; only selection and keyboard focus
        // draw a card here (hover is the glide above).
        if (item.selection_fill.alpha > 0 or item.selection_border.alpha > 0) {
            shell_ui.drawItemHighlight(cr, .{ .x = x, .y = y, .w = width, .h = @floatFromInt(self.cardHeight()) }, true, item.selection_fill.alpha, item.selection_border.alpha);
        }
        if (self.folder_drop == idx) {
            roundedRect(cr, x, y, width, @floatFromInt(self.cardHeight()), 6);
            setSource(cr, accent);
            c.cairo_set_line_width(cr, 2);
            c.cairo_stroke(cr);
        }
        var cut = false;
        if (self.clipboard_cut) {
            for (self.clipboard_paths.items) |path| {
                if (std.mem.eql(u8, path, item.path)) {
                    cut = true;
                    break;
                }
            }
        }
        var file_fraction: ?f64 = null;
        if (item.transfer_total_bytes) |total| {
            if (total > 0) {
                file_fraction = @min(
                    1.0,
                    @as(f64, @floatFromInt(item.transfer_bytes orelse 0)) /
                        @as(f64, @floatFromInt(total)),
                );
            }
        }
        var ghost_alpha: f64 = 0.20;
        if (item.transfer_ghost and !item.is_dir) {
            if (file_fraction) |fraction| {
                const step = @min(@as(usize, 10), @as(usize, @intFromFloat(fraction * 10.0)));
                ghost_alpha = 0.20 + @as(f64, @floatFromInt(step)) * 0.08;
            }
        }
        if (cut) c.cairo_push_group(cr);
        const icon = self.itemIconRect(index);
        const fade_icon = item.transfer_ghost and !cut;
        if (fade_icon) c.cairo_push_group(cr);
        self.drawItemIcon(cr, item, icon.x, icon.y, icon.w);
        if (fade_icon) {
            c.cairo_pop_group_to_source(cr);
            c.cairo_paint_with_alpha(cr, ghost_alpha);
        }
        if (file_fraction) |fraction| {
            const ring_size = @min(26.0, icon.w);
            shell_ui.drawProgressRing(cr, .{
                .x = icon.x + (icon.w - ring_size) / 2,
                .y = icon.y + (icon.w - ring_size) / 2,
                .w = ring_size,
                .h = ring_size,
            }, fraction, accent);
        }
        if (item.is_dir and !item.is_symlink) {
            if (item.transfer_progress) |progress| {
                const ring_size = @min(26.0, icon.w);
                shell_ui.drawProgressRing(cr, .{
                    .x = icon.x + (icon.w - ring_size) / 2,
                    .y = icon.y + (icon.w - ring_size) / 2,
                    .w = ring_size,
                    .h = ring_size,
                }, progress, accent);
            }
        }
        const check_inset = torrent_browse.listInset(self);
        const label_x = x - self.horizontalOffset() + (if (self.list_view) @as(f64, 42) + check_inset else GridCard.label_x);
        setSource(cr, filenameForeground(item));
        const name_width = if (self.list_view) @max(0, self.listColumn(0).w - 46 - check_inset - self.inlineTorrentWidth(idx) - self.audioButtonWidth(idx)) else gridLabelWidth(self, width);
        // A path that does not fit loses its head, so the file's own name stays readable.
        const name_y = y + (if (self.list_view) baseline else GridCard.name_baseline);
        if (item.label.len > 0) drawHeadEllipsis(cr, item.label, label_x, name_y, name_width, shell_ui.textSize(), false) else drawEllipsis(cr, item.name, label_x, name_y, name_width, shell_ui.textSize(), false);
        var buf: [64]u8 = undefined;
        var size_buf: [64]u8 = undefined;
        // An unticked file of a torrent shows its size, not the nothing it has.
        const transfer_bytes = if (torrent_browse.active(self) and item.transfer_state == .pending) null else currentTransferBytes(item);
        const disp = if (item.transfer_stub)
            App.ItemSizeDisplay{ .text = formatSize((self.torrentForItem(idx) orelse continue).total, &size_buf), .is_running = false }
        else if (transfer_bytes) |bytes|
            App.ItemSizeDisplay{ .text = formatSize(bytes, &size_buf), .is_running = false }
        else
            self.itemSizeDisplay(item, &size_buf);
        const is_size_hovered = (self.hoverKey() == 2_000_000 + idx);
        // Sizes, types and dates are quieter than the name; the hovered dash
        // and the clickable permission bits keep full strength.
        const metadata = withAlpha(ui_theme.global.window_fg, metadata_alpha);
        if (self.list_view and self.repository() != null) {
            self.renderGitStatus(cr, item, y);
        } else if (self.list_view) {
            const size_column = self.listColumn(1);
            if (disp.is_running) {
                const text_w = @max(0.0, size_column.w - 24);
                setSource(cr, metadata);
                drawEllipsis(cr, disp.text, size_column.x + 4, y + baseline, text_w, shell_ui.textSize(), false);
                drawSpinner(cr, size_column.x + size_column.w - 10, y + baseline - 4, 4.5);
            } else if (item.is_dir and !item.is_symlink and is_size_hovered and std.mem.eql(u8, disp.text, "—")) {
                roundedRect(cr, size_column.x + 2, y + baseline - 14, 24, 18, 4);
                setSource(cr, ui_theme.global.surface_hover);
                c.cairo_fill(cr);
                setSource(cr, ui_theme.global.window_fg);
                drawEllipsis(cr, "—", size_column.x + 8, y + baseline, size_column.w - 12, shell_ui.textSize(), false);
            } else {
                setSource(cr, metadata);
                drawEllipsis(cr, disp.text, size_column.x + 4, y + baseline, size_column.w - 8, shell_ui.textSize(), false);
            }
            setSource(cr, metadata);
            const type_column = self.listColumn(2);
            drawEllipsis(cr, if (item.transfer_stub) @import("i18n").tr("Download") else itemType(item), type_column.x + 4, y + baseline, type_column.w - 8, shell_ui.textSize(), false);
            const time_column = self.listColumn(3);
            const virtual = item.transfer_stub or torrent_browse.active(self);
            const timestamp = if (virtual) "—" else @import("app_kit").settings.dateTime(if (self.isRecent()) item.opened else item.mtime, &buf);
            drawEllipsis(cr, timestamp, time_column.x + 4, y + baseline, time_column.w - 8, shell_ui.textSize(), false);
            const permissions = self.listColumn(4);
            if (virtual or item.transfer_ghost) {
                drawEllipsis(cr, "—", permissions.x + 4, y + baseline, permissions.w - 8, shell_ui.textSize(), false);
            } else {
                const mode = formatPermissions(item.mode);
                const text_size = shell_ui.textSize();
                const can_toggle_permissions = self.canTogglePermission(idx);
                setSource(cr, ui_theme.global.window_fg);
                drawText(cr, mode[0..1], permissions.x + 4, y + baseline, text_size, false);

                // Each permission has its own fixed hit cell. The gaps between
                // triplets visually separate Owner, Group and Others.
                const permission_start = permissions.x + 18;
                for (0..9) |bit| {
                    const offset: f64 = @floatFromInt(bit * 10 + (bit / 3) * 4);
                    const glyph_x = permission_start + offset;
                    const glyph = mode[bit + 1 .. bit + 2];
                    const glyph_width = measureText(cr, glyph, text_size, false);
                    const hovered = self.hoverKey() == App.permissionHoverBase + idx * 9 + bit;
                    const color = if (!can_toggle_permissions)
                        withAlpha(ui_theme.global.window_fg, 0.45)
                    else if (hovered)
                        accent
                    else
                        ui_theme.global.window_fg;
                    setSource(cr, color);
                    drawText(cr, glyph, glyph_x + (10 - glyph_width) / 2, y + baseline, text_size, false);
                }

                if (item.permissions_text.len > 10) {
                    const owner_x = permission_start + 106;
                    const owner_width = permissions.x + permissions.w - owner_x - 4;
                    if (owner_width > 0) {
                        setSource(cr, ui_theme.global.window_fg);
                        drawEllipsis(cr, item.permissions_text[10..], owner_x, y + baseline, owner_width, text_size, false);
                    }
                }
            }
        } else if (self.torrentForItem(idx) != null) {
            // The transfer accessory occupies the grid card's detail line.
        } else {
            if (item.is_symlink) {
                setSource(cr, metadata);
                drawEllipsis(cr, itemType(item), label_x, y + GridCard.detail_baseline, name_width, shell_ui.textSize(), false);
            } else if (item.is_dir) {
                if (disp.is_running) {
                    setSource(cr, metadata);
                    drawText(cr, disp.text, label_x, y + GridCard.detail_baseline, shell_ui.textSize(), false);
                    const text_width = measureText(cr, disp.text, shell_ui.textSize(), false);
                    drawSpinner(cr, label_x + text_width + 10, y + GridCard.detail_baseline - 4, 4.5);
                } else if (is_size_hovered and std.mem.eql(u8, disp.text, "—")) {
                    roundedRect(cr, label_x - 4, y + GridCard.detail_baseline - 14, 24, 18, 4);
                    setSource(cr, ui_theme.global.surface_hover);
                    c.cairo_fill(cr);
                    setSource(cr, ui_theme.global.window_fg);
                    drawText(cr, "—", label_x + 2, y + GridCard.detail_baseline, shell_ui.textSize(), false);
                } else {
                    setSource(cr, metadata);
                    drawText(cr, disp.text, label_x, y + GridCard.detail_baseline, shell_ui.textSize(), false);
                }
            } else {
                setSource(cr, metadata);
                drawEllipsis(cr, formatSize(transfer_bytes orelse item.bytes, &buf), label_x, y + GridCard.detail_baseline, name_width, shell_ui.textSize(), false);
            }
        }
        self.renderInlineTorrent(cr, idx);
        torrent_browse.renderCheck(self, cr, idx);
        self.renderAudioButton(cr, idx);
        if (cut) {
            c.cairo_pop_group_to_source(cr);
            c.cairo_paint_with_alpha(cr, 0.45);
        }
    }
}

test "transfer ghost filenames stay muted until manifest completion" {
    const normal = ui_theme.global.window_fg;
    const muted = withAlpha(normal, 0.55);
    var item: ViewItem = .{
        .name = "file.txt",
        .path = "/destination/file.txt",
        .is_dir = false,
        .is_symlink = false,
        .is_broken = false,
        .bytes = 0,
        .mtime = 0,
        .icon_name = "text-x-generic",
        .transfer_ghost = true,
        .transfer_state = .pending,
    };

    try std.testing.expectEqual(muted, filenameForeground(item));

    item.transfer_state = .copying;
    try std.testing.expectEqual(muted, filenameForeground(item));

    // Even at 100% byte progress, only the completed manifest state restores
    // the normal filename colour.
    item.transfer_state = .completed;
    try std.testing.expectEqual(normal, filenameForeground(item));

    item.transfer_state = .pending;
    item.is_dir = true;
    try std.testing.expectEqual(normal, filenameForeground(item));

    item.is_dir = false;
    item.transfer_ghost = false;
    item.transfer_state = null;
    try std.testing.expectEqual(normal, filenameForeground(item));
}

test "transfer ghost byte display follows pending and live entry progress" {
    var item: ViewItem = .{
        .name = "file.txt",
        .path = "/destination/file.txt",
        .is_dir = false,
        .is_symlink = false,
        .is_broken = false,
        .bytes = 4096,
        .mtime = 0,
        .icon_name = "text-x-generic",
        .transfer_ghost = true,
        .transfer_state = .pending,
        .transfer_bytes = 384,
    };

    // A pending ghost must not advertise bytes that have not arrived.
    try std.testing.expectEqual(@as(?i64, 0), currentTransferBytes(item));
    item.transfer_state = .copying;
    try std.testing.expectEqual(@as(?i64, 384), currentTransferBytes(item));

    // Counters larger than the ViewItem's signed size representation clamp.
    item.transfer_bytes = std.math.maxInt(u64);
    try std.testing.expectEqual(@as(?i64, std.math.maxInt(i64)), currentTransferBytes(item));

    // Completed entries, directories and ordinary files use the normal size.
    item.transfer_state = .completed;
    try std.testing.expect(currentTransferBytes(item) == null);
    item.transfer_state = .copying;
    item.is_dir = true;
    try std.testing.expect(currentTransferBytes(item) == null);
    item.is_dir = false;
    item.transfer_ghost = false;
    try std.testing.expect(currentTransferBytes(item) == null);
}

test "transfer ghost byte display falls back to refreshed Manager progress" {
    const item: ViewItem = .{
        .name = "file.txt",
        .path = "/destination/file.txt",
        .is_dir = false,
        .is_symlink = false,
        .is_broken = false,
        .bytes = 4096,
        .mtime = 0,
        .icon_name = "text-x-generic",
        .transfer_ghost = true,
        .transfer_state = .copying,
        .transfer_bytes = 768,
    };

    try std.testing.expectEqual(@as(?i64, 768), currentTransferBytes(item));
}

/// Room for a grid card's name and detail line, right of its icon; a torrent's
/// checkbox takes the card's top right corner. `card_w` is the card's width.
fn gridLabelWidth(self: *App, card_w: f64) f64 {
    return @max(0, card_w - GridCard.label_x - GridCard.padding_x - torrent_browse.gridCheckRoom(self));
}

pub fn renderFilenameTip(self: *App, cr: *c.cairo_t) void {
    self.filename_tip_rect = null;
    if (!self.filename_tip_visible) return;
    if (self.inlineTorrentHit(self.mouse_x, self.mouse_y) != null or self.audioButtonHit(self.mouse_x, self.mouse_y) != null) return;
    const index = self.itemAt(self.mouse_x, self.mouse_y) orelse return;
    if (self.filename_tip_index != index) return;
    const name = self.items.items[index].text();
    const available: f64 = if (self.list_view) self.listColumn(0).w - 46 - self.inlineTorrentWidth(index) - self.audioButtonWidth(index) else gridLabelWidth(self, @floatFromInt(self.cellWidth() - 20));
    if (measureText(cr, name, shell_ui.textSize(), false) <= available) return;
    const width = @min(@as(f64, @floatFromInt(self.w - 24)), @max(180, measureText(cr, name, shell_ui.textSize(), false) + 20));
    var lines: [32][]const u8 = undefined;
    var count: usize = 0;
    var start: usize = 0;
    while (start < name.len and count < lines.len) {
        var end = Editor.next(name, start);
        while (end < name.len) {
            const next = Editor.next(name, end);
            if (measureText(cr, name[start..next], shell_ui.textSize(), false) > width - 20) break;
            end = next;
        }
        lines[count] = name[start..end];
        count += 1;
        start = end;
    }
    const height: f64 = @floatFromInt(count * 17 + 10);
    const row = @divTrunc(@as(i32, @intCast(index)), self.columns());
    const y = std.math.clamp(@as(f64, @floatFromInt(self.viewTop() + self.itemInset() + row * self.rowHeight() - self.scroll_y + self.cardHeight())), 4, @max(4, @as(f64, @floatFromInt(self.h - self.footerHeight())) - height));
    const x: f64 = @floatFromInt(@min(self.sidebarWidth() + self.itemLeftInset(), self.w - @as(i32, @intFromFloat(width)) - 12));
    self.filename_tip_rect = .{ .x = x, .y = y, .w = width, .h = height };
}

/// Paint the tooltip into its own compact Wayland subsurface buffer. Coordinates
/// are surface-local, so the parent window's listing is never painted over it.
pub fn renderFilenameTipSurface(self: *App, cr: *c.cairo_t) void {
    const rect = self.filename_tip_rect orelse return;
    const index = self.filename_tip_index orelse return;
    if (index >= self.items.items.len) return;
    const name = self.items.items[index].text();
    var lines: [32][]const u8 = undefined;
    var count: usize = 0;
    var start: usize = 0;
    while (start < name.len and count < lines.len) {
        var end = Editor.next(name, start);
        while (end < name.len) {
            const next = Editor.next(name, end);
            if (measureText(cr, name[start..next], shell_ui.textSize(), false) > rect.w - 20) break;
            end = next;
        }
        lines[count] = name[start..end];
        count += 1;
        start = end;
    }
    roundedRect(cr, 0, 0, rect.w, rect.h, 6);
    setSource(cr, withAlpha(ui_theme.global.app_toolbar, 0.78));
    c.cairo_fill(cr);
    roundedRect(cr, 0.5, 0.5, rect.w - 1, rect.h - 1, 5.5);
    c.cairo_set_line_width(cr, 1);
    setSource(cr, withAlpha(ui_theme.global.app_divider, 0.9));
    c.cairo_stroke(cr);
    setSource(cr, ui_theme.global.window_fg);
    for (lines[0..count], 0..) |line, i| drawText(cr, line, 10, 17 + @as(f64, @floatFromInt(i * 17)), shell_ui.textSize(), false);
}

/// Where an item's icon (or thumbnail) is drawn, in window coordinates.
pub fn itemIconRect(self: *App, index: i32) header.Rect {
    const cols = self.columns();
    const size: f64 = if (self.list_view) 24 else GridCard.icon_size;
    return .{
        .x = @as(f64, @floatFromInt(self.sidebarWidth() + self.itemLeftInset() + @mod(index, cols) * self.cellWidth())) + (if (self.list_view) @as(f64, 12) + torrent_browse.listInset(self) else GridCard.padding_x) - self.horizontalOffset(),
        .y = @as(f64, @floatFromInt(self.viewTop() + self.itemInset() + @divTrunc(index, cols) * self.rowHeight() - self.scroll_y)) + (if (self.list_view) @as(f64, @floatFromInt(self.cardHeight() - 24)) / 2 else GridCard.padding_top),
        .w = size,
        .h = size,
    };
}

/// Files that show a picture of themselves instead of a type icon.
pub fn thumbnailable(item: ViewItem) bool {
    if (item.is_dir or item.is_broken) return false;
    return image_formats.candidate(item.name) or thumb_decode.isVideo(item.name);
}

test "thumbnail candidates include videos and images but exclude other files" {
    const cases = [_]struct {
        name: []const u8,
        expected: bool,
    }{
        .{ .name = "movie.mp4", .expected = true },
        .{ .name = "movie.mkv", .expected = true },
        .{ .name = "movie.webm", .expected = true },
        .{ .name = "photo.png", .expected = true },
        .{ .name = "photo.jpg", .expected = true },
        .{ .name = "song.mp3", .expected = false },
        .{ .name = "document.pdf", .expected = false },
        .{ .name = "notes.txt", .expected = false },
    };

    for (cases) |case| {
        const item: ViewItem = .{
            .name = case.name,
            .path = case.name,
            .is_dir = false,
            .is_symlink = false,
            .is_broken = false,
            .bytes = 1,
            .mtime = 0,
            .icon_name = "",
        };
        try std.testing.expectEqual(
            case.expected,
            thumbnailable(item),
        );
    }
}

test "directories and broken links never request thumbnails" {
    const cases = [_]ViewItem{
        .{
            .name = "movie.mp4",
            .path = "/videos",
            .is_dir = true,
            .is_symlink = false,
            .is_broken = false,
            .bytes = 0,
            .mtime = 0,
            .icon_name = "",
        },
        .{
            .name = "movie.mp4",
            .path = "/broken/movie.mp4",
            .is_dir = false,
            .is_symlink = true,
            .is_broken = true,
            .bytes = 0,
            .mtime = 0,
            .icon_name = "",
        },
    };

    for (cases) |item| {
        try std.testing.expect(!thumbnailable(item));
    }
}

fn thumbFile(item: ViewItem) thumbs_mod.File {
    return .{ .path = item.path, .mtime = item.mtime, .bytes = item.bytes, .is_symlink = item.is_symlink };
}

fn collectThumbRow(self: *App, row: i32, cols: i32) void {
    const limit = 192;
    var col: i32 = 0;
    while (col < cols and self.thumb_wants.items.len < limit) : (col += 1) {
        const index = row * cols + col;
        if (index >= self.items.items.len) return;
        const item = self.items.items[@intCast(index)];
        if (thumbnailable(item)) self.thumb_wants.append(self.allocator, thumbFile(item)) catch return;
    }
}

/// Request visible rows and a screenful on each side. Archive views and
/// empty viewports release the previous request.
pub fn stepThumbs(self: *App) void {
    const shared = self.thumbs orelse return;
    if (!shared.enabled) return;
    const cols = self.columns();
    const row_h = self.rowHeight();
    const height = self.contentBottom() - self.viewTop();
    const top = self.scroll_y - self.itemInset();
    const row0 = @max(0, @divFloor(top - self.cardHeight(), row_h) + 1);
    const show_items = self.history.archive_len == 0 and self.items.items.len > 0 and height > 0;
    const row1 = if (show_items) @max(row0, -@divFloor(-(top + height), row_h)) else row0;
    const request: ThumbRequest = .{
        .revision = self.view_revision,
        .row0 = row0,
        .row1 = row1,
        .cols = cols,
        .size = if (self.scale == 1) .compact else .normal,
    };
    if (std.meta.eql(request, self.thumb_request)) return;

    self.thumb_wants.clearRetainingCapacity();
    var row = row0;
    while (row < row1) : (row += 1) collectThumbRow(self, row, cols);
    const visible = self.thumb_wants.items.len;
    const margin = row1 - row0;
    while (row < row1 + margin) : (row += 1) collectThumbRow(self, row, cols);
    row = row0;
    const prefetch_start = row0 - @min(row0, margin);
    while (row > prefetch_start) {
        row -= 1;
        collectThumbRow(self, row, cols);
    }

    if (self.thumb_wants.items.len > 0 or shared.service != null) {
        const service = shared.getOrStart(self.environ, self.io) orelse return;
        service.request(&self.thumb_viewport, self.thumb_wants.items, visible, request.size) catch return;
    }
    self.thumb_request = request;
}

/// Repaint just the changed thumbnails in this window's viewport.
pub fn damageThumbs(self: *App, changes: []const u64) void {
    if (self.history.archive_len > 0) return;
    const view = self.thumb_request;
    const first = view.row0 * view.cols;
    const last = @min(@as(i32, @intCast(self.items.items.len)), view.row1 * view.cols);
    var index = first;
    while (index < last) : (index += 1) {
        const item = self.items.items[@intCast(index)];
        if (!thumbnailable(item)) continue;
        if (std.mem.indexOfScalar(u64, changes, thumbFile(item).hash()) == null) continue;
        var rect = self.itemIconRect(index);
        rect.x -= 1;
        rect.y -= 1;
        rect.w += 2;
        rect.h += 2;
        self.addDamage(self.clipToViewport(rect));
    }
}

pub fn drawThumb(cr: *c.cairo_t, thumb: thumbs_mod.Thumb, x: f64, y: f64, size: f64) void {
    const tw: f64 = @floatFromInt(thumb.w);
    const th: f64 = @floatFromInt(thumb.h);
    const fit = size / @max(tw, th);
    const w = @max(1, @round(tw * fit));
    const h = @max(1, @round(th * fit));
    const ox = x + @floor((size - w) / 2);
    const oy = y + @floor((size - h) / 2);
    const surface = c.cairo_image_surface_create_for_data(
        @ptrCast(@constCast(thumb.pixels.ptr)),
        c.CAIRO_FORMAT_ARGB32,
        thumb.w,
        thumb.h,
        thumb.w * 4,
    ) orelse return;
    defer c.cairo_surface_destroy(surface);
    c.cairo_save(cr);
    roundedRect(cr, ox, oy, w, h, 3);
    c.cairo_clip(cr);
    c.cairo_translate(cr, ox, oy);
    c.cairo_scale(cr, w / tw, h / th);
    c.cairo_set_source_surface(cr, surface, 0, 0);
    const pattern = c.cairo_get_source(cr);
    c.cairo_pattern_set_filter(pattern, c.CAIRO_FILTER_GOOD);
    c.cairo_pattern_set_extend(pattern, c.CAIRO_EXTEND_PAD);
    c.cairo_paint(cr);
    c.cairo_restore(cr);
    // A hairline keeps pale pictures from dissolving into the list.
    roundedRect(cr, ox + 0.5, oy + 0.5, w - 1, h - 1, 2.5);
    setSource(cr, ui_theme.global.app_item_border);
    c.cairo_set_line_width(cr, 1);
    c.cairo_stroke(cr);
}

pub fn itemIcon(self: *App, item: ViewItem, raster_size: i32) ?icons.Entry {
    for (item.icon_candidates) |name| {
        if (icons.get(self.theme_cfg, self.io, name, raster_size)) |entry| return entry;
    }
    if (icons.get(self.theme_cfg, self.io, item.icon_name, raster_size)) |entry| return entry;
    return if (item.is_dir) icons.get(self.theme_cfg, self.io, "folder", raster_size) else null;
}

pub fn drawItemIcon(self: *App, cr: *c.cairo_t, item: ViewItem, x: f64, y: f64, size: f64) void {
    const thumbs = if (self.thumbs) |shared| shared.service else null;
    if (thumbs) |service| {
        if (self.history.archive_len == 0 and thumbnailable(item)) {
            if (service.lookup(thumbFile(item))) |thumb| {
                drawThumb(cr, thumb, x, y, size);
                if (item.is_symlink) {
                    c.cairo_save(cr);
                    defer c.cairo_restore(cr);
                    c.cairo_translate(cr, x, y);
                    self.drawSymlinkEmblem(cr, size);
                }
                return;
            }
        }
    }
    const raster_size = @as(i32, @intFromFloat(size)) * self.scale;
    const maybe_icon = self.itemIcon(item, raster_size);

    if (maybe_icon) |entry| {
        const surf = c.cairo_image_surface_create_for_data(
            @ptrCast(@constCast(entry.pixels.ptr)),
            c.CAIRO_FORMAT_ARGB32,
            entry.size,
            entry.size,
            entry.size * 4,
        );
        if (surf != null) {
            defer c.cairo_surface_destroy(surf);
            c.cairo_save(cr);
            defer c.cairo_restore(cr);
            c.cairo_translate(cr, x, y);
            const ratio = size / @as(f64, @floatFromInt(entry.size));
            c.cairo_scale(cr, ratio, ratio);
            c.cairo_set_source_surface(cr, surf, 0, 0);
            c.cairo_paint(cr);
            if (item.is_symlink) self.drawSymlinkEmblem(cr, size);
            return;
        }
    }

    // Fallback vector icon
    if (item.is_broken) {
        setSource(cr, ui_theme.global.file_broken);
        roundedRect(cr, x + 2, y + 2, size - 4, size - 4, 4);
        c.cairo_fill(cr);
        setSource(cr, ui_theme.global.window_fg);
        drawText(cr, "!", x + 10, y + 17, 14, true);
    } else if (item.is_dir) {
        // Folder icon
        setSource(cr, ui_theme.global.file_folder_back);
        roundedRect(cr, x + 2, y + size * 0.1, size * 0.42, size * 0.25, size * 0.0625);
        c.cairo_fill(cr);
        setSource(cr, ui_theme.global.file_folder_front);
        roundedRect(cr, x + 2, y + size * 0.29, size - 4, size * 0.625, size * 0.0625);
        c.cairo_fill(cr);
    } else {
        // Document icon
        setSource(cr, ui_theme.global.file_document);
        roundedRect(cr, x + 4, y + 2, size - 8, size - 4, 2);
        c.cairo_fill(cr);
        setSource(cr, ui_theme.global.file_document_lines);
        c.cairo_rectangle(cr, x + 7, y + 8, size - 14, 2);
        c.cairo_rectangle(cr, x + 7, y + 13, size - 14, 2);
        c.cairo_rectangle(cr, x + 7, y + 18, size - 18, 2);
        c.cairo_fill(cr);
    }

    if (item.is_symlink) {
        c.cairo_save(cr);
        defer c.cairo_restore(cr);
        c.cairo_translate(cr, x, y);
        self.drawSymlinkEmblem(cr, size);
    }
}

pub fn drawSymlinkEmblem(_: *App, cr: *c.cairo_t, size: f64) void {
    const lx = size - 9;
    const ly = size - 9;
    const fill = ui_theme.global.app_bg;
    setSource(cr, .{ fill[0], fill[1], fill[2], 0.85 });
    c.cairo_arc(cr, lx + 4, ly + 4, 5, 0, 2 * std.math.pi);
    c.cairo_fill(cr);

    setSource(cr, ui_theme.shellPalette().accent);
    c.cairo_set_line_width(cr, 1.2);
    c.cairo_move_to(cr, lx + 2, ly + 6);
    c.cairo_line_to(cr, lx + 6, ly + 2);
    c.cairo_move_to(cr, lx + 3, ly + 2);
    c.cairo_line_to(cr, lx + 6, ly + 2);
    c.cairo_line_to(cr, lx + 6, ly + 5);
    c.cairo_stroke(cr);
}
