//! Files sidebar painting.

const std = @import("std");
const ui_profile = @import("ui_profile.zig");
const i18n = @import("i18n");
const tr = i18n.tr;
const App = @import("app.zig").App;
const scrollbar = @import("ui").widgets.scrollbar;
const c = @import("c_gfx");
const recent = @import("recent.zig");
const icons = @import("../icon_cache.zig");
const shell_ui = @import("ui").cairo;
const ui_theme = @import("ui").theme;
const header = @import("header.zig");
const pins_mod = @import("pins.zig");
const app_model = @import("app_model.zig");
const places = App.places;
const places_start = App.places_start;
const pin_base = App.pin_base;
const setSource = @import("app_draw.zig").setSource;
const withAlpha = @import("app_draw.zig").withAlpha;
const roundedRect = @import("app_draw.zig").roundedRect;
const drawEllipsis = @import("app_draw.zig").drawEllipsis;
const drawText = @import("app_draw.zig").drawText;
const fontMetrics = @import("app_draw.zig").fontMetrics;
const deviceLabel = App.deviceLabel;

/// A quiet surface separating the sidebar's functional sections — the same
/// card the Drives and Git sections and the audio player wear.
pub fn drawSidebarCard(cr: *c.cairo_t, x: f64, y: f64, w: f64, h: f64) void {
    if (w <= 0 or h <= 0) return;
    roundedRect(cr, x, y, w, h, 9);
    setSource(cr, withAlpha(ui_theme.global.app_item_hover, 0.18));
    c.cairo_fill_preserve(cr);
    setSource(cr, withAlpha(ui_theme.global.sidebarForeground(), 0.08));
    c.cairo_set_line_width(cr, 1);
    c.cairo_stroke(cr);
}

pub fn drawSidebarHeader(
    cr: *c.cairo_t,
    label: []const u8,
    y: i32,
    content_width: f64,
    expanded: bool,
    collapsible: bool,
) void {
    setSource(cr, ui_theme.global.sidebarForeground());
    drawText(cr, label, 24, @as(f64, @floatFromInt(y)) + 21, shell_ui.headingSize(), true);
    if (!collapsible) return;
    if (shell_ui.Layer.begin(cr, .{
        .x = @floatCast(content_width - 28),
        .y = @floatFromInt(y + 9),
        .w = 14,
        .h = 14,
    })) |icon_layer| {
        var layer = icon_layer;
        layer.renderer.drawIcon(0, 0, 14, 14, .{
            .id = if (expanded) .chevron_down else .chevron_right,
            .color = ui_theme.global.sidebarForeground(),
        });
        layer.finish();
    }
}

/// Draws the same theme-configured edge light used by sidebar rows.
fn drawSidebarHeaderProximity(
    self: *App,
    cr: *c.cairo_t,
    bounds: header.Rect,
) void {
    shell_ui.drawProximityGlow(
        cr,
        .{
            .x = 12,
            .y = @floatCast(bounds.y + 2),
            .w = @floatCast(@max(@as(f64, 0), bounds.w - 8)),
            .h = 28,
        },
        ui_theme.global.app_sidebar_item_radius,
        .{ .x = self.mouse_x, .y = self.mouse_y },
        .{
            .x = 8,
            .y = @floatCast(bounds.y),
            .w = @floatCast(bounds.w),
            .h = @floatCast(bounds.h),
        },
    );
}

/// Draws the theme-configured edge light in the section's legacy row
/// coordinate space. The pointer is translated to match the Cairo context.
fn drawSidebarRowProximity(
    self: *App,
    cr: *c.cairo_t,
    index: usize,
    card: app_model.SidebarCardGeometry,
    source_top: i32,
) void {
    const row = self.placeRect(index);
    const translation = card.y + card.header_height - source_top;
    const inset: f32 = 10;
    const content_width: f32 = @floatCast(self.sidebarContentWidth());
    const clip: shell_ui.Rect = .{
        .x = 8,
        .y = @floatFromInt(source_top),
        .w = @floatFromInt(@max(0, self.sidebarWidth() - self.scrollbarGutter() - 8)),
        .h = @floatFromInt(card.body_height),
    };
    shell_ui.drawProximityGlow(
        cr,
        .{
            .x = inset,
            .y = @floatCast(row.y + 2),
            .w = @max(0, content_width - inset * 2),
            .h = @floatCast(@max(0, row.h - 4)),
        },
        ui_theme.global.app_sidebar_item_radius,
        .{
            .x = self.mouse_x,
            .y = self.mouse_y - @as(f64, @floatFromInt(translation)),
        },
        clip,
    );
}

/// The shared accordion geometry. Every expanded visible card receives
/// its body, with all cards stacked in section order.
pub fn sidebarLayout(self: *App) app_model.SidebarLayout {
    const profile_started = ui_profile.start();
    defer ui_profile.finish(profile_started, "sidebar_layout", self.items.items.len);

    const top = self.contentTop() - self.sidebar_scroll;
    const pin_bottom = self.pinRowY(self.pins.items.items.len);
    const old_places_top = self.contentTop() - self.sidebar_scroll;
    const places_body = @max(0, pin_bottom + 8 - old_places_top);
    const disks_body = @max(0, self.deviceBlock() - app_model.SidebarLayout.header_height);
    const git_shown = @import("app_git_sidebar.zig").gitCardShown(self);
    const git_body: i32 = if (git_shown) @intFromFloat(self.gitCardHeight()) else 0;

    return app_model.SidebarLayout.init(
        top,
        .{ places_body, disks_body, git_body },
        .{ true, self.device_list.items.len > 0, git_shown },
        self.sidebar_expanded,
    );
}

/// The content width used by sidebar painting: the scrollbar track when it
/// exists, otherwise the final target width while the panel is animating.
pub fn sidebarContentWidth(self: *App) f64 {
    return if (self.sidebarScrollbar()) |bar|
        @as(f64, @floatCast(bar.track.x))
    else
        @as(f64, @floatFromInt(@min(self.sidebarTargetWidth(), self.sidebarWidth())));
}

/// The visible header bounds after applying the same right edge as painting
/// and the sidebar's current animated clip width.
pub fn sidebarHeaderBounds(self: *App, card: app_model.SidebarCardGeometry) ?header.Rect {
    if (!card.visible or self.sidebarWidth() <= 8) return null;
    const right = @min(
        sidebarContentWidth(self) - 8,
        @as(f64, @floatFromInt(self.sidebarWidth())),
    );
    const width = right - 8;
    if (width <= 0) return null;
    return .{
        .x = 8,
        .y = @floatFromInt(card.y),
        .w = width,
        .h = @floatFromInt(card.header_height),
    };
}

/// Returns the visible accordion header under the pointer. Card bodies are
/// deliberately excluded so section selection cannot steal their controls.
pub fn sidebarHeaderAt(self: *App, x: f64, y: f64) ?app_model.SidebarSection {
    if (y < @as(f64, @floatFromInt(self.contentTop())) or
        y >= @as(f64, @floatFromInt(self.h - self.sidebarFooter()))) return null;

    const layout = self.sidebarLayout();
    for (layout.cards, 0..) |card, i| {
        const bounds = sidebarHeaderBounds(self, card) orelse continue;
        if (bounds.contains(x, y)) return @fromBackingInt(@intCast(i));
    }
    return null;
}

pub fn bookmarkLockRect(self: *App) ?header.Rect {
    if (self.chooser != null) return null;
    const card = self.sidebarLayout().cards[@backingInt(app_model.SidebarSection.places)];
    const bounds = sidebarHeaderBounds(self, card) orelse return null;
    if (bounds.w < 110) return null;
    return .{ .x = bounds.x + bounds.w - 24, .y = bounds.y + 4, .w = 24, .h = 24 };
}

fn drawBookmarkLock(self: *App, cr: *c.cairo_t, box: header.Rect) void {
    if (shell_ui.Layer.begin(cr, .{ .x = @floatCast(box.x), .y = @floatCast(box.y), .w = 24, .h = 24 })) |begun| {
        var layer = begun;
        @import("ui").widgets.button.paint(&layer.renderer, layer.local(), .{
            .variant = if (self.bookmarks_locked) .ghost else .secondary,
            .icon = if (self.bookmarks_locked) .lock else null,
            .icon_scale = 0.65,
            .label = if (self.bookmarks_locked) tr("Unlock Bookmarks") else "",
        }, .{ .pointer = if (box.contains(self.mouse_x, self.mouse_y)) .hover else .idle });
        layer.finish();
    }
    if (self.bookmarks_locked) return;
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_translate(cr, box.x + 12, box.y + 12);
    setSource(cr, ui_theme.global.sidebarForeground());
    c.cairo_set_line_width(cr, 1.5);
    c.cairo_set_line_cap(cr, c.CAIRO_LINE_CAP_ROUND);
    c.cairo_move_to(cr, -3, 0);
    c.cairo_line_to(cr, -3, -4);
    c.cairo_arc(cr, 0, -4, 3, std.math.pi, 2 * std.math.pi);
    c.cairo_stroke(cr);
    roundedRect(cr, -5, 0, 10, 7, 1.5);
    c.cairo_stroke(cr);
}

/// Maps a pointer position in an expanded card body back to the coordinate
/// space used by that section's existing content. Sections already rendered
/// in accordion coordinates (Git and Transfers) pass through unchanged.
pub fn sidebarBodyY(self: *App, section: app_model.SidebarSection, x: f64, y: f64) ?f64 {
    const layout = self.sidebarLayout();
    const card = layout.cards[@backingInt(section)];
    if (!card.visible or !card.expanded or card.body_height <= 0) return null;

    const left: f64 = 8;
    const right = @as(f64, @floatFromInt(self.sidebarWidth() - self.scrollbarGutter() - 8));
    if (x < left or x >= right) return null;

    const body_top: f64 = @floatFromInt(card.y + card.header_height);
    const body_bottom = body_top + @as(f64, @floatFromInt(card.body_height));
    if (y < body_top or y >= body_bottom) return null;

    const source_top: i32 = switch (section) {
        .places => self.contentTop() - self.sidebar_scroll,
        .disks => self.deviceBodyOrigin(),
        .git => card.y + card.header_height,
    };
    return y - body_top + @as(f64, @floatFromInt(source_top));
}

/// DEVICES: a heading and one row per volume, dimmed while unmounted, with
/// an eject button on the mounted ones.
pub fn renderDevices(self: *App, cr: *c.cairo_t, content_width: f64) void {
    if (self.device_list.items.len == 0) return;
    const hovered = self.hoverKey();
    const disks_card = self.sidebarLayout().cards[@backingInt(app_model.SidebarSection.disks)];
    const metrics = fontMetrics(cr, shell_ui.textSize());
    for (self.device_list.items, 0..) |*volume, k| {
        const index = self.deviceBase() + k;
        const y: f64 = @floatFromInt(self.placeY(index));
        const mounted = volume.mount != null;
        const alpha: f32 = if (mounted) 1 else 0.5;
        if (self.placeActive(index)) {
            const row = self.placeRect(index);
            shell_ui.drawSidebarSelected(cr, .{ .x = @floatCast(row.x), .y = @floatCast(row.y), .w = @floatCast(row.w), .h = @floatCast(row.h) });
        }
        drawSidebarRowProximity(self, cr, index, disks_card, self.deviceBodyOrigin());
        if (shell_ui.Layer.begin(cr, .{ .x = 21, .y = @floatCast(y + 3), .w = 24, .h = 24 })) |icon_layer| {
            var layer = icon_layer;
            layer.renderer.drawIcon(0, 0, 24, 24, .{ .id = if (volume.kind == .stick) .usb_stick else .drive, .color = withAlpha(ui_theme.global.app_icon, alpha) });
            layer.finish();
        }
        setSource(cr, withAlpha(ui_theme.global.sidebarForeground(), alpha));
        var label_buf: [96]u8 = undefined;
        const reserve: f64 = if (mounted) 28 else 0;
        drawEllipsis(cr, deviceLabel(volume, &label_buf), 54, y + (30 - metrics.ascent - metrics.descent) / 2 + metrics.ascent, content_width - 64 - reserve, shell_ui.textSize(), false);
        if (!mounted) continue;
        const button = self.ejectRect(index);
        if (hovered == 700 + k) {
            roundedRect(cr, button.x, button.y, button.w, button.h, 5);
            setSource(cr, ui_theme.global.app_item_hover);
            c.cairo_fill(cr);
        }
        if (self.dialog == null and self.menu == null and self.device_op == null) {
            const translation = disks_card.y + disks_card.header_height - self.deviceBodyOrigin();
            shell_ui.drawProximityGlow(
                cr,
                .{ .x = @floatCast(button.x), .y = @floatCast(button.y), .w = @floatCast(button.w), .h = @floatCast(button.h) },
                5,
                .{ .x = self.mouse_x, .y = self.mouse_y - @as(f64, @floatFromInt(translation)) },
                .{
                    .x = 8,
                    .y = @floatFromInt(self.deviceBodyOrigin()),
                    .w = @floatFromInt(@max(0, self.sidebarWidth() - self.scrollbarGutter() - 8)),
                    .h = @floatFromInt(disks_card.body_height),
                },
            );
        }
        if (shell_ui.Layer.begin(cr, .{ .x = @floatCast(button.x + 5), .y = @floatCast(button.y + 5), .w = 16, .h = 16 })) |icon_layer| {
            var layer = icon_layer;
            layer.renderer.drawIcon(0, 0, 16, 16, .{ .id = .eject, .color = ui_theme.global.app_icon });
            layer.finish();
        }
    }
}

pub fn placeY(self: *App, index: usize) i32 {
    const step = self.placeStep();
    switch (self.rowKind(index)) {
        .pin => |j| return self.pinRowY(j),
        .device => |k| return self.pinRowY(self.pins.items.items.len) + 20 + @as(i32, @intCast(k)) * step,
        .builtin => {},
    }
    var hidden: i32 = 0;
    for (0..index) |i| {
        if (!self.placeVisible(i)) hidden += 1;
    }
    return self.contentTop() - self.sidebar_scroll - hidden * step + (if (index < places_start) 8 + @as(i32, @intCast(index)) * step else 48 + @as(i32, @intCast(index - 1)) * step);
}

/// Where pin `j` is drawn; `j` == the pin count is the slot under the last
/// one, where the next section's heading gap starts.
pub fn pinRowY(self: *App, j: usize) i32 {
    const step = self.placeStep();
    var hidden: i32 = 0;
    for (0..pin_base) |i| {
        if (!self.placeVisible(i)) hidden += 1;
    }
    return self.contentTop() - self.sidebar_scroll - hidden * step + 48 + @as(i32, @intCast(pin_base - 1 + j)) * step;
}

/// The sidebar's bar, along its right edge; null while its places fit.
pub fn sidebarScrollbar(self: *App) ?scrollbar.Geometry {
    const width = self.sidebarWidth();
    if (width == 0) return null;
    const viewport: f32 = @floatCast(self.sidebarViewport().h);
    const gutter: f32 = @floatFromInt(self.scrollbarGutter());
    const track: scrollbar.Rect = .{ .x = @as(f32, @floatFromInt(width)) - gutter, .y = @floatCast(self.sidebarViewport().y), .w = gutter, .h = viewport };
    return scrollbar.Geometry.compute(.vertical, track, viewport, @floatFromInt(self.sidebarExtent() - self.contentTop()), @floatFromInt(self.sidebar_scroll));
}

pub fn placePath(self: *App, index: usize, buf: []u8) ?[]const u8 {
    return switch (self.rowKind(index)) {
        .builtin => |i| switch (i) {
            0 => self.home_dir,
            1 => self.trash_dir orelse std.fmt.bufPrint(buf, "{s}/.local/share/Trash/files", .{self.home_dir}) catch null,
            2 => recent.location,
            else => std.fmt.bufPrint(buf, "{s}/{s}", .{ self.home_dir, places[i] }) catch null,
        },
        .pin => |j| self.pins.items.items[j].path,
        .device => null,
    };
}

pub fn bookmarkLabel(pin: pins_mod.Pin) []const u8 {
    return pin.label orelse if (pin.default_id) |id| App.place_labels[id].get() else pin.name();
}

pub fn drawPackPlaceIcon(self: *App, cr: *c.cairo_t, index: usize, y: f64, alpha: f32) bool {
    const builtins = [_][]const u8{ "user-home", "user-trash", "document-open-recent", "user-desktop", "folder-documents", "folder-download", "folder-pictures", "folder-music", "folder-videos", "folder" };
    const name: []const u8 = switch (self.rowKind(index)) {
        .builtin => |i| builtins[i],
        .pin => |i| blk: {
            const pin = self.pins.items.items[i];
            if (pin.kind == .file) break :blk "text-x-generic";
            break :blk if (pin.default_id) |id| builtins[id] else "folder";
        },
        .device => return false,
    };
    const size = 24 * self.scale;
    const entry = icons.get(self.theme_cfg, self.io, name, size) orelse
        (if (index >= places_start and std.mem.startsWith(u8, name, "folder-")) icons.get(self.theme_cfg, self.io, "folder", size) else null) orelse return false;
    const surface = c.cairo_image_surface_create_for_data(@ptrCast(@constCast(entry.pixels.ptr)), c.CAIRO_FORMAT_ARGB32, entry.size, entry.size, entry.size * 4) orelse return false;
    defer c.cairo_surface_destroy(surface);
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_translate(cr, 21, y + 3);
    const scale = 24 / @as(f64, @floatFromInt(entry.size));
    c.cairo_scale(cr, scale, scale);
    c.cairo_set_source_surface(cr, surface, 0, 0);
    c.cairo_paint_with_alpha(cr, alpha);
    return true;
}

pub fn renderSidebar(self: *App, cr: *c.cairo_t) void {
    const width: f64 = @floatFromInt(self.sidebarWidth());
    if (width == 0) return;
    // Labels keep their final layout while the panel grows or shrinks.
    const content_width = sidebarContentWidth(self);
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    const viewport = self.sidebarViewport();
    c.cairo_rectangle(cr, viewport.x, viewport.y, width, viewport.h);
    c.cairo_clip(cr);
    setSource(cr, ui_theme.global.app_sidebar);
    // Playlist mode replaces the cards with the queue; the normal sidebar
    // keeps its scroll and expansion state untouched underneath.
    if (@import("app_audio_playlist.zig").mode(self)) {
        // The sidebar's alpha describes the window, not a tint over app_bg.
        c.cairo_set_operator(cr, c.CAIRO_OPERATOR_SOURCE);
        c.cairo_paint(cr);
        c.cairo_set_operator(cr, c.CAIRO_OPERATOR_OVER);
        @import("app_audio_playlist.zig").paint(self, cr);
        return;
    }
    // The sidebar's alpha describes the window, not a tint over app_bg.
    c.cairo_set_operator(cr, c.CAIRO_OPERATOR_SOURCE);
    c.cairo_paint(cr);
    c.cairo_set_operator(cr, c.CAIRO_OPERATOR_OVER);

    const layout = self.sidebarLayout();
    const section_names = [_][]const u8{
        tr("PLACES"),
        tr("DRIVES"),
        "GIT",
    };
    for (layout.cards, 0..) |card, i| {
        if (!card.visible) continue;
        const height = card.height();
        const collapsible = i != @backingInt(app_model.SidebarSection.places);
        if (collapsible) {
            drawSidebarCard(
                cr,
                8,
                @floatFromInt(card.y),
                @max(0, content_width - 16),
                @floatFromInt(height),
            );
            if (sidebarHeaderBounds(self, card)) |bounds| {
                drawSidebarHeaderProximity(self, cr, bounds);
            }
        }
        drawSidebarHeader(cr, section_names[i], card.y, content_width, card.expanded, collapsible);
    }
    if (bookmarkLockRect(self)) |box| drawBookmarkLock(self, cr, box);

    const places_card = layout.cards[@backingInt(app_model.SidebarSection.places)];
    if (places_card.expanded) {
        const old_top = self.contentTop() - self.sidebar_scroll;
        c.cairo_save(cr);
        c.cairo_translate(cr, 0, @floatFromInt(places_card.y + places_card.header_height - old_top));
        const divider_y: f64 = @floatFromInt(self.placeY(places_start) - 8);
        setSource(cr, withAlpha(ui_theme.global.sidebarForeground(), 0.16));
        c.cairo_rectangle(cr, 16, divider_y, @max(0, content_width - 32), 1);
        c.cairo_fill(cr);
        for (0..self.deviceBase()) |i| {
            if (!self.placeVisible(i)) continue;
            const y: f64 = @floatFromInt(self.placeY(i));
            var buf: [4096]u8 = undefined;
            const path = self.placePath(i, &buf) orelse continue;
            const pin: ?pins_mod.Pin = if (self.pinIndex(i)) |j| self.pins.items.items[j] else null;
            const label = switch (self.rowKind(i)) {
                .builtin => |builtin| App.place_labels[builtin].get(),
                .pin => bookmarkLabel(pin.?),
                .device => unreachable,
            };
            const alpha: f32 = if (pin != null and pin.?.kind == .missing) 0.5 else 1;
            const active = std.mem.eql(u8, path, self.history.current);
            if (active) {
                const row = self.placeRect(i);
                shell_ui.drawSidebarSelected(cr, .{ .x = @floatCast(row.x), .y = @floatCast(row.y), .w = @floatCast(row.w), .h = @floatCast(row.h) });
            }
            drawSidebarRowProximity(self, cr, i, places_card, old_top);
            setSource(cr, withAlpha(ui_theme.global.app_icon, alpha));
            if (!self.drawPackPlaceIcon(cr, i, y, alpha)) {
                if (i < places_start) {
                    if (shell_ui.Layer.begin(cr, .{ .x = 21, .y = @floatCast(y + 3), .w = 24, .h = 24 })) |icon_layer| {
                        var layer = icon_layer;
                        layer.renderer.drawIcon(0, 0, 24, 24, .{ .id = switch (i) {
                            0 => .home,
                            1 => .trash,
                            else => .clock,
                        }, .color = withAlpha(ui_theme.global.app_icon, alpha) });
                        layer.finish();
                    }
                } else if (pin != null and pin.?.kind == .file) {
                    c.cairo_save(cr);
                    c.cairo_set_line_width(cr, 1.5);
                    c.cairo_set_line_join(cr, c.CAIRO_LINE_JOIN_ROUND);
                    c.cairo_move_to(cr, 29, y + 6.5);
                    c.cairo_line_to(cr, 34.5, y + 6.5);
                    c.cairo_line_to(cr, 39.5, y + 11.5);
                    c.cairo_line_to(cr, 39.5, y + 21.5);
                    c.cairo_line_to(cr, 29, y + 21.5);
                    c.cairo_close_path(cr);
                    c.cairo_fill_preserve(cr);
                    c.cairo_stroke(cr);
                    setSource(cr, withAlpha(ui_theme.global.app_icon, alpha * 0.5));
                    c.cairo_move_to(cr, 34.5, y + 6.5);
                    c.cairo_line_to(cr, 39.5, y + 11.5);
                    c.cairo_line_to(cr, 34.5, y + 11.5);
                    c.cairo_close_path(cr);
                    c.cairo_fill(cr);
                    c.cairo_restore(cr);
                } else {
                    roundedRect(cr, 25, y + 7.5, 8, 5, 1);
                    c.cairo_fill(cr);
                    roundedRect(cr, 25, y + 10.5, 17, 12, 2);
                    c.cairo_fill(cr);
                }
            }
            setSource(cr, withAlpha(ui_theme.global.sidebarForeground(), alpha));
            const metrics = fontMetrics(cr, shell_ui.textSize());
            drawEllipsis(cr, label, 54, y + (30 - metrics.ascent - metrics.descent) / 2 + metrics.ascent, content_width - 64, shell_ui.textSize(), false);
        }
        self.renderPinDrop(cr);
        if (self.sidebar_drop orelse (if (self.trash_drop) @as(?usize, App.trash_place) else null)) |index| {
            const row = self.placeRect(index);
            roundedRect(cr, row.x, row.y, row.w, row.h, @min(@as(f64, ui_theme.global.app_sidebar_item_radius), @min(row.w, row.h) / 2));
            setSource(cr, ui_theme.shellPalette().accent);
            c.cairo_set_line_width(cr, 2);
            c.cairo_stroke(cr);
        }
        c.cairo_restore(cr);
    }

    const disks_card = layout.cards[@backingInt(app_model.SidebarSection.disks)];
    if (disks_card.expanded) {
        const old_top = self.deviceBodyOrigin();
        c.cairo_save(cr);
        c.cairo_translate(cr, 0, @floatFromInt(disks_card.y + disks_card.header_height - old_top));
        self.renderDevices(cr, content_width);
        c.cairo_restore(cr);
    }

    const git_card = layout.cards[@backingInt(app_model.SidebarSection.git)];
    if (git_card.expanded) self.renderGitSidebar(cr, content_width);
}

/// The line a drag shows between pins: where a drop would put its pin.
pub fn renderPinDrop(self: *App, cr: *c.cairo_t) void {
    const slot = self.pin_drop orelse return;
    const y = self.pinBoundary(slot);
    const row = self.placeRect(0);
    setSource(cr, ui_theme.shellPalette().accent);
    roundedRect(cr, row.x + 5, y - 1.5, row.w - 10, 3, 1.5);
    c.cairo_fill(cr);
    c.cairo_arc(cr, row.x + 5, y, 3.5, 0, 2 * std.math.pi);
    c.cairo_fill(cr);
}

// Bottom of the sidebar content in scrolled coordinates: the Git card is the last section.
pub fn sidebarExtent(self: *App) i32 {
    const layout = self.sidebarLayout();
    var bottom = self.contentTop() - self.sidebar_scroll;
    for (layout.cards) |card| {
        if (card.visible) bottom = @max(bottom, card.y + card.height());
    }
    return bottom + self.sidebar_scroll + app_model.SidebarLayout.gap;
}

pub fn renderSidebarScrollbar(self: *App, cr: *c.cairo_t) void {
    // The queue draws its own scrollbar inside the region it replaced.
    if (@import("app_audio_playlist.zig").mode(self)) return;
    const bar = self.sidebarScrollbar() orelse return;
    shell_ui.drawScrollbar(cr, scrollbar.look(bar, self.sidebar_scroll_appearance, self.scrollbar_width, ui_theme.shellPalette()));
}
