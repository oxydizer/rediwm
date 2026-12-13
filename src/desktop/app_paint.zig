//! Desktop painting: icons, selection band, prompts and overlays.

const i18n = @import("i18n");
const std = @import("std");
const App = @import("app.zig").App;
const appearance_theme = @import("ui").theme;
const shell_cairo = @import("ui").cairo;
const c = @import("c_gfx");
const grid = @import("grid.zig");
const damage_mod = @import("damage.zig");
const Damage = damage_mod.Damage;
const rename = @import("rename.zig");
const deletion = @import("../delete_dialog.zig");
const context_menu = @import("ui").context_menu;
const menu_glide = @import("ui").menu_glide;
const Menu = @import("menu.zig").Menu;
const iconPattern = @import("app_draw.zig").iconPattern;
const nowMs = @import("app_draw.zig").nowMs;
const rounded = @import("app_draw.zig").rounded;
const IconRaster = @import("app_draw.zig").IconRaster;
const label = @import("app_draw.zig").label;
const button = @import("ui").widgets.button;

/// The selection band rasterized with its own bounds as the only clip. A
/// repair can split the band's corners across several rectangular clips,
/// and Cairo's arc coverage depends on the clip, so drawing it per pass
/// left pixels one level off a freshly drawn band.
pub fn rasterBand(self: *App, cr: *c.cairo_t) ?*c.cairo_pattern_t {
    const bounds = damage_mod.expand(self.selectionRect(), 2);
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_reset_clip(cr);
    c.cairo_rectangle(cr, @floatFromInt(bounds.x), @floatFromInt(bounds.y), @floatFromInt(bounds.w), @floatFromInt(bounds.h));
    c.cairo_clip(cr);
    c.cairo_push_group(cr);
    self.drawBand(cr);
    const band = c.cairo_pop_group(cr) orelse return null;
    if (c.cairo_pattern_status(band) != c.CAIRO_STATUS_SUCCESS) {
        c.cairo_pattern_destroy(band);
        return null;
    }
    return band;
}

pub fn drawBand(self: *App, cr: *c.cairo_t) void {
    const bounds = self.selectionRect();
    const rad: f64 = @min(@as(f64, damage_mod.rubberband_radius), @as(f64, @floatFromInt(@min(bounds.w, bounds.h))) / 2.0);
    rounded(cr, bounds.x, bounds.y, bounds.w, bounds.h, rad);
    shell_cairo.setSource(cr, appearance_theme.global.desktopSelectionColor());
    c.cairo_fill_preserve(cr);
    shell_cairo.setSource(cr, appearance_theme.global.desktopSelectionBorder());
    c.cairo_set_line_width(cr, 1);
    c.cairo_stroke(cr);
}

pub fn paint(self: *App, cr: *c.cairo_t, damage: *const Damage) void {
    self.paintAt(cr, damage, nowMs(), true);
}

pub fn paintAt(self: *App, cr: *c.cairo_t, damage: *const Damage, now: i64, cached: bool) void {
    const context = IconRaster.Context.from(cr);
    // One band raster for every repair pass: see `rasterBand`.
    self.band = if (self.rubber) self.rasterBand(cr) else null;
    defer if (self.band) |band| {
        c.cairo_pattern_destroy(band);
        self.band = null;
    };
    if (damage.full) return self.render(cr, damage, now, context, cached);
    // Union overlapping damage without turning disjoint regions into one
    // complex Cairo clip: each pixel needs one rectangular repaint pass.
    const region = c.cairo_region_create();
    defer c.cairo_region_destroy(region);
    for (damage.rects[0..damage.len]) |damaged| {
        const rect = c.cairo_rectangle_int_t{ .x = damaged.x, .y = damaged.y, .width = damaged.w, .height = damaged.h };
        _ = c.cairo_region_union_rectangle(region, &rect);
    }
    if (c.cairo_region_status(region) != c.CAIRO_STATUS_SUCCESS) {
        for (damage.rects[0..damage.len]) |rect| self.paintRect(cr, rect, now, context, cached);
        return;
    }
    var i: c_int = 0;
    while (i < c.cairo_region_num_rectangles(region)) : (i += 1) {
        var bounds: c.cairo_rectangle_int_t = undefined;
        c.cairo_region_get_rectangle(region, i, &bounds);
        self.paintRect(cr, .{ .x = bounds.x, .y = bounds.y, .w = bounds.width, .h = bounds.height }, now, context, cached);
    }
}

pub fn paintRect(self: *App, cr: *c.cairo_t, rect: grid.Rect, now: i64, context: IconRaster.Context, cached: bool) void {
    // Complex clips change Cairo stroke coverage. Keep one timestamp and a
    // rectangular clip per pass, while sharing icon rasters across passes.
    c.cairo_save(cr);
    c.cairo_new_path(cr);
    // Snap the clip outward to whole device pixels. At a fractional scale
    // a logical edge would otherwise blend half-covered pixels with the
    // stale contents underneath. Paths live in device space, so building
    // it under the identity matrix survives restoring the transform.
    var x0: f64 = @floatFromInt(rect.x);
    var y0: f64 = @floatFromInt(rect.y);
    var x1: f64 = @floatFromInt(rect.x + rect.w);
    var y1: f64 = @floatFromInt(rect.y + rect.h);
    c.cairo_user_to_device(cr, &x0, &y0);
    c.cairo_user_to_device(cr, &x1, &y1);
    c.cairo_save(cr);
    c.cairo_identity_matrix(cr);
    c.cairo_rectangle(cr, @floor(@min(x0, x1)), @floor(@min(y0, y1)), @ceil(@max(x0, x1)) - @floor(@min(x0, x1)), @ceil(@max(y0, y1)) - @floor(@min(y0, y1)));
    c.cairo_restore(cr);
    c.cairo_clip(cr);
    var part = Damage{};
    part.clear();
    // Snapping can reach up to a device pixel past the logical rect.
    part.add(damage_mod.expand(rect, 1));
    self.render(cr, &part, now, context, cached);
    c.cairo_restore(cr);
}

pub fn render(self: *App, cr: *c.cairo_t, damage: *const Damage, now: i64, context: IconRaster.Context, cached: bool) void {
    c.cairo_set_operator(cr, c.CAIRO_OPERATOR_SOURCE);
    c.cairo_set_source_rgba(cr, 0, 0, 0, 0);
    c.cairo_paint(cr);
    c.cairo_set_operator(cr, c.CAIRO_OPERATOR_OVER);
    if (!self.separate_wallpaper) if (self.wallpaper) |image| @import("wallpaper.zig").render(image, cr, self.geometry.w, self.geometry.h);
    // Keep pointer-dependent lighting out of IconRaster: the cached icon,
    // label and hover/selection decoration remain independent of pointer motion.
    if (self.pointer_present and button.proximityGlowVisible(appearance_theme.global)) {
        for (self.icons.items, 0..) |_, i| {
            if (self.dragging and self.dragMember(i)) continue;
            const bounds = self.iconRect(i);
            if (bounds.contains(self.x, self.y) or !damage.intersects(bounds)) continue;
            shell_cairo.drawProximityGlowWithPalette(
                @ptrCast(cr),
                .{
                    .x = @floatFromInt(bounds.x),
                    .y = @floatFromInt(bounds.y),
                    .w = @floatFromInt(bounds.w),
                    .h = @floatFromInt(bounds.h),
                },
                8,
                .{ .x = self.x, .y = self.y },
                null,
                appearance_theme.global.desktopGlowPalette(),
            );
        }
    }

    const drag_index = if (self.dragging) self.pressed else null;
    var drag_count: usize = 0;
    var stack: [3]usize = undefined;
    var stack_len: usize = 0;
    if (drag_index) |index| {
        if (self.dragMember(index)) {
            stack[0] = index;
            stack_len = 1;
            drag_count = 1;
            for (self.icons.items, 0..) |_, i| {
                if (i == index or !self.dragMember(i)) continue;
                drag_count += 1;
                if (stack_len < stack.len) {
                    stack[stack_len] = i;
                    stack_len += 1;
                }
            }
        }
    }

    for (self.icons.items, 0..) |*icon, i| {
        if (drag_count > 1 and drag_index == i) continue;
        const bounds = self.iconRect(i);
        if (!damage.intersects(bounds)) continue;
        const alpha = if (icon.removed) |since| 1 - std.math.clamp(@as(f64, @floatFromInt(now - since)) / 150, 0, 1) else std.math.clamp(@as(f64, @floatFromInt(now - icon.born)) / 200, 0, 1);
        const opacity = alpha * (if (self.dragging and self.pressed == i) @as(f64, 0.85) else 1);
        const name = icon.item.name;
        const raster_key = IconRaster.Key{
            .context = context,
            .rect = bounds,
            .hover = icon.hover_amount,
            .selection = icon.selection_amount,
            .pulse = if (now < self.launching_until and icon.selected) 1 + 0.035 * @sin(@as(f64, @floatFromInt(@mod(now, 800))) / 800.0 * 2 * std.math.pi) else 1,
            .renaming = self.edit == .rename and icon.selected,
            .hand = if (drag_index == i) self.drag_hand else .right,
        };
        const group = iconPattern(cr, icon, raster_key, name, cached);
        c.cairo_set_source(cr, group);
        c.cairo_paint_with_alpha(cr, opacity);
        c.cairo_pattern_destroy(group);
    }
    if (self.edit == .file or self.edit == .folder) {
        const bounds = self.geometry.rect(self.newFileCell());
        if (damage.intersects(bounds)) {
            const x = bounds.x + @divTrunc(bounds.w - 56, 2);
            const y = bounds.y + 8;
            var painted = false;
            if (if (self.edit == .folder) self.new_folder_icon else self.new_file_icon) |icon| {
                if (c.cairo_image_surface_create_for_data(@ptrCast(@constCast(icon.pixels.ptr)), c.CAIRO_FORMAT_ARGB32, icon.size, icon.size, icon.size * 4)) |surface| {
                    defer c.cairo_surface_destroy(surface);
                    if (c.cairo_surface_status(surface) == c.CAIRO_STATUS_SUCCESS) {
                        const raster = @import("app_draw.zig").RasterScale.of(cr);
                        if (raster.aligned and raster.pixels(56) == icon.size) {
                            @import("app_draw.zig").paintRaster(cr, surface, x, y, raster);
                        } else {
                            c.cairo_save(cr);
                            c.cairo_translate(cr, @floatFromInt(x), @floatFromInt(y));
                            c.cairo_scale(cr, 56.0 / @as(f64, @floatFromInt(icon.size)), 56.0 / @as(f64, @floatFromInt(icon.size)));
                            c.cairo_set_source_surface(cr, surface, 0, 0);
                            c.cairo_paint(cr);
                            c.cairo_restore(cr);
                        }
                        painted = true;
                    }
                }
            }
            if (!painted) {
                // Some themes have no generic-file raster. Draw a document
                // outline rather than the shell's missing-glyph circle.
                const left: f64 = @floatFromInt(x + 12);
                const top: f64 = @floatFromInt(y + 4);
                c.cairo_save(cr);
                c.cairo_set_source_rgba(cr, 0.85, 0.85, 0.85, 0.85);
                c.cairo_set_line_width(cr, 2.5);
                if (self.edit == .folder) {
                    c.cairo_move_to(cr, left - 5, top + 12);
                    c.cairo_line_to(cr, left - 5, top + 5);
                    c.cairo_line_to(cr, left + 10, top + 5);
                    c.cairo_line_to(cr, left + 17, top + 12);
                    c.cairo_line_to(cr, left + 39, top + 12);
                    c.cairo_line_to(cr, left + 39, top + 44);
                    c.cairo_line_to(cr, left - 5, top + 44);
                    c.cairo_close_path(cr);
                    c.cairo_stroke(cr);
                } else {
                c.cairo_move_to(cr, left, top);
                c.cairo_line_to(cr, left + 22, top);
                c.cairo_line_to(cr, left + 34, top + 12);
                c.cairo_line_to(cr, left + 34, top + 48);
                c.cairo_line_to(cr, left, top + 48);
                c.cairo_close_path(cr);
                c.cairo_stroke(cr);
                c.cairo_move_to(cr, left + 22, top);
                c.cairo_line_to(cr, left + 22, top + 12);
                c.cairo_line_to(cr, left + 34, top + 12);
                c.cairo_stroke(cr);
                }
                c.cairo_restore(cr);
            }
        }
    }
    if (self.dragging) {
        const bounds = self.geometry.rect(self.geometry.snap(self.x, self.y));
        rounded(cr, bounds.x, bounds.y, bounds.w, bounds.h, 8);
        shell_cairo.setSource(cr, appearance_theme.global.desktopDropBorder());
        c.cairo_set_line_width(cr, 1);
        c.cairo_stroke(cr);
    }
    if (drag_count > 1) {
        const bounds = self.iconRect(drag_index.?);
        if (damage.intersects(bounds)) drawStack(self, cr, bounds, context, stack[0..stack_len], drag_count);
    }
    if (self.dragging and self.ctrl) {
        if (drag_index) |index| {
            const bounds = self.iconRect(index);
            if (damage.intersects(bounds)) drawCopyBadge(cr, bounds, self.drag_hand);
        }
    }
    if (self.rubber) {
        if (self.band) |band| {
            c.cairo_set_source(cr, band);
            c.cairo_paint(cr);
        } else self.drawBand(cr);
    }
    if (!self.separate_overlays) self.paintOverlay(cr, now);
}

/// Prompt geometry is shared by painting, scene allocation and input.
pub fn promptRect(self: *App) ?grid.Rect {
    if (self.renameGeometry()) |placed| return damage_mod.expand(placed.panel, 2);
    if (self.edit == .trash) {
        const placed = self.deletion.geometry(self.geometry.w, self.geometry.h - self.geometry.bottom);
        return .{ .x = @intFromFloat(@floor(placed.x)), .y = @intFromFloat(@floor(placed.y)), .w = @intFromFloat(@ceil(placed.width)), .h = @intFromFloat(@ceil(placed.height)) };
    }
    if (self.edit == .properties) {
        const w = self.geometry.w;
        const h = self.geometry.h - self.geometry.bottom;
        const g = if (self.properties_dialog.state) |*card| card.geometry(w, h) else @import("../files/properties.zig").Geometry.init(w, h, 0);
        return .{ .x = @intFromFloat(@floor(g.box.x)), .y = @intFromFloat(@floor(g.box.y)), .w = @intFromFloat(@ceil(g.box.x + g.box.w) - @floor(g.box.x)), .h = @intFromFloat(@ceil(g.box.y + g.box.h) - @floor(g.box.y)) };
    }
    if (self.edit == .volume_properties) {
        const card = self.volume_card orelse return null;
        const placed = card.geometry(self.geometry.w, self.geometry.h - self.geometry.bottom);
        return .{ .x = @intFromFloat(@floor(placed.box.x)), .y = @intFromFloat(@floor(placed.box.y)), .w = @intFromFloat(@ceil(placed.box.w)), .h = @intFromFloat(@ceil(placed.box.h)) };
    }
    if (self.edit == .trash_properties) {
        const card = self.trash_card orelse return null;
        const placed = card.geometry(self.geometry.w, self.geometry.h - self.geometry.bottom);
        return .{ .x = @intFromFloat(@floor(placed.box.x)), .y = @intFromFloat(@floor(placed.box.y)), .w = @intFromFloat(@ceil(placed.box.w)), .h = @intFromFloat(@ceil(placed.box.h)) };
    }
    if (self.edit == .add_app or self.edit == .open_with) {
        if (self.applications) |*picker| {
            const bounds = picker.geometry(self.geometry.w, self.geometry.h - self.geometry.bottom).box;
            return .{ .x = @intFromFloat(@floor(bounds.x)), .y = @intFromFloat(@floor(bounds.y)), .w = @intFromFloat(@ceil(bounds.x + bounds.w) - @floor(bounds.x)), .h = @intFromFloat(@ceil(bounds.y + bounds.h) - @floor(bounds.y)) };
        }
    }
    if (self.edit == .open_with) return .{ .x = @divTrunc(self.geometry.w - 420, 2), .y = @divTrunc(self.geometry.h - 120, 2), .w = 420, .h = 120 };
    if (self.menu) return .{ .x = self.menu_x, .y = self.menu_y, .w = context_menu.width, .h = Menu.height(self.menuLabels().len, self.menu_icon != null) };
    return null;
}

pub fn overlayRect(self: *App) ?grid.Rect {
    var rect = self.promptRect();
    if (self.notice_until > nowMs()) {
        const notice_rect = grid.Rect{ .x = 24, .y = @max(24, self.geometry.h - self.geometry.bottom - 50), .w = @min(500, self.geometry.w - 48), .h = 36 };
        if (rect) |bounds| {
            const x = @min(bounds.x, notice_rect.x);
            const y = @min(bounds.y, notice_rect.y);
            rect = .{ .x = x, .y = y, .w = @max(bounds.x + bounds.w, notice_rect.x + notice_rect.w) - x, .h = @max(bounds.y + bounds.h, notice_rect.y + notice_rect.h) - y };
        } else rect = notice_rect;
    }
    // Context-menu shadows extend five pixels sideways and eight below.
    return if (rect) |bounds| damage_mod.expand(bounds, 8) else null;
}

fn rowBox(row: *const @import("ui").layout.Widget) context_menu.Rect {
    return .{
        .x = row.computed_x,
        .y = row.computed_y,
        .w = row.computed_width,
        .h = row.computed_height,
    };
}

/// Samples the context-menu highlight. Closing the menu resets it.
pub fn stepMenu(self: *App, now: i64) bool {
    if (!self.menu or self.menu_layout.count == 0) {
        self.menu_glide.reset();
        return false;
    }
    const target: ?usize = if (self.menu_selected < self.menu_layout.count) self.menu_selected else null;
    if (self.menu_glide.follow(now, target, context_menu.row_height, @max(self.picker_scale, 1))) {
        const h = Menu.height(self.menu_layout.count, self.menu_icon != null);
        self.damageRect(.{ .x = self.menu_x - 8, .y = self.menu_y - 8, .w = context_menu.width + 16, .h = h + 16 });
    }
    return self.menu_glide.animating(now);
}

pub fn paintOverlay(self: *App, cr: *c.cairo_t, now: i64) void {
    if (self.renameGeometry()) |placed| {
        // Rasterize the complete overlay independently of the repair clip,
        // just like icons: clipping Cairo arcs changes their edge coverage.
        const bounds = damage_mod.expand(placed.panel, 2);
        c.cairo_save(cr);
        c.cairo_reset_clip(cr);
        c.cairo_rectangle(cr, @floatFromInt(bounds.x), @floatFromInt(bounds.y), @floatFromInt(bounds.w), @floatFromInt(bounds.h));
        c.cairo_clip(cr);
        c.cairo_push_group(cr);
        self.rename_editor.draw(cr, placed, self.edit != .rename);
        const overlay = c.cairo_pop_group(cr);
        c.cairo_restore(cr);
        c.cairo_set_source(cr, overlay);
        c.cairo_paint(cr);
        c.cairo_pattern_destroy(overlay);
    }
    if (self.menu) {
        const labels = self.menuLabels();
        context_menu.frame(cr, .{
            .x = @floatFromInt(self.menu_x),
            .y = @floatFromInt(self.menu_y),
            .w = context_menu.width,
            .h = @floatFromInt(Menu.height(labels.len, self.menu_icon != null)),
        }, true);
        const count = @min(labels.len, self.menu_layout.count);
        if (self.menu_glide.frame.alpha > 0 and count > 0) {
            const span = menu_glide.ends(count, self.menu_glide.frame.pos);
            const low = rowBox(&self.menu_layout.rows[span.index]);
            const high = rowBox(&self.menu_layout.rows[span.next]);
            context_menu.highlight(cr, context_menu.glideBox(low, high, span.fraction), self.menu_glide.frame.alpha, true);
        }
        for (labels, 0..) |text_label, i| {
            const row = self.menu_layout.rows[i];
            context_menu.row(cr, .{ .x = row.computed_x, .y = row.computed_y, .w = row.computed_width, .h = row.computed_height }, .{
                .label = text_label,
                .icon = self.menuIcon(i),
                .hint = self.menuHint(i),
                .selected = false,
                .separator = Menu.separatorBefore(self.menu_icon != null, i),
            }, true);
        }
    }
    if (self.edit == .add_app or self.edit == .open_with) {
        if (self.applications) |*picker| {
            picker.drawWindow(@ptrCast(cr), self.geometry.w, self.geometry.h - self.geometry.bottom, if (self.pointer_present) self.x else -1, if (self.pointer_present) self.y else -1, self.picker_theme, self.worker.io);
        } else if (self.edit == .open_with) {
            const px = @divTrunc(self.geometry.w - 420, 2);
            const py = @divTrunc(self.geometry.h - 120, 2);
            rounded(cr, px, py, 420, 120, 10);
            shell_cairo.setSource(cr, appearance_theme.global.desktop_dialog_bg);
            c.cairo_fill(cr);
            label(cr, i18n.tr("Finding applications…"), px + 16, py + 16, 388, 36, false);
            label(cr, i18n.tr("Escape to cancel"), px + 16, py + 60, 388, 28, false);
        }
    } else if (self.edit == .trash) {
        if (self.separate_overlays)
            self.deletion.drawWindow(cr, self.geometry.w, self.geometry.h - self.geometry.bottom, null)
        else
            self.deletion.draw(cr, self.geometry.w, self.geometry.h - self.geometry.bottom, null);
    } else if (self.edit == .properties) {
        if (self.properties_dialog.state) |*card| {
            card.drawWindow(cr, self.geometry.w, self.geometry.h - self.geometry.bottom, self.x, self.y, self.picker_theme, self.worker.io);
        } else if (self.promptRect()) |r| {
            rounded(cr, r.x, r.y, r.w, r.h, 10);
            shell_cairo.setSource(cr, appearance_theme.global.desktop_dialog_bg);
            c.cairo_fill(cr);
            label(cr, i18n.tr("Properties"), r.x + 12, r.y + 12, r.w - 24, 32, false);
            label(cr, i18n.tr("Loading…"), r.x + 12, r.y + 56, r.w - 24, 32, false);
        }
    } else if (self.edit == .volume_properties) {
        if (self.volume_card) |*card| {
            const w = self.geometry.w;
            const h = self.geometry.h - self.geometry.bottom;
            if (self.separate_overlays)
                card.drawWindow(cr, w, h, null, self.picker_theme, self.worker.io)
            else
                card.draw(cr, w, h, null, self.picker_theme, self.worker.io);
        }
    } else if (self.edit == .trash_properties) {
        if (self.trash_card) |*card| {
            const w = self.geometry.w;
            const h = self.geometry.h - self.geometry.bottom;
            if (self.separate_overlays)
                card.drawWindow(cr, w, h, null, self.picker_theme, self.worker.io)
            else
                card.draw(cr, w, h, null, self.picker_theme, self.worker.io);
        }
    }
    if (self.notice_until > now) {
        const w = @min(500, self.geometry.w - 48);
        const y = @max(24, self.geometry.h - self.geometry.bottom - 50);
        rounded(cr, 24, y, w, 36, 8);
        shell_cairo.setSource(cr, appearance_theme.global.desktop_notice_bg);
        c.cairo_fill(cr);
        label(cr, self.notice[0..self.notice_len], 32, y, w - 16, 36, false);
    }
}

fn linearChannel(channel: f32) f32 {
    const value = std.math.clamp(channel, 0, 1);
    return if (value <= 0.04045) value / 12.92 else std.math.pow(f32, (value + 0.055) / 1.055, 2.4);
}

/// The dragged group: the back cards under the grabbed icon, and the count
/// badge, in the grabbed icon's rect `r`.
fn drawStack(self: *App, cr: *c.cairo_t, rect: grid.Rect, context: IconRaster.Context, stack: []const usize, drag_count: usize) void {
    const ox = rect.x + @divTrunc(rect.w - grid.width, 2);
    c.cairo_save(cr);
    c.cairo_rectangle(cr, @floatFromInt(rect.x), @floatFromInt(rect.y), @floatFromInt(rect.w), @floatFromInt(rect.h));
    c.cairo_clip(cr);
    c.cairo_save(cr);
    if (self.drag_hand == .left) {
        const transform = @import("../ui/drag_preview.zig").artworkTransform(self.drag_hand, rect.w);
        c.cairo_translate(cr, @floatFromInt(2 * rect.x + transform.translate_x), 0);
        c.cairo_scale(cr, @floatFromInt(transform.scale_x), 1);
    }
    // Draw the back cards first, leaving the grabbed icon on top.
    var remaining = stack.len;
    while (remaining > 0) {
        remaining -= 1;
        const offset: i32 = @as(i32, @intCast(remaining)) * 8;
        var card = rect;
        card.x += offset;
        card.y += 8 - offset;
        const icon = &self.icons.items[stack[remaining]];
        const group = iconPattern(cr, icon, .{
            .context = context,
            .rect = card,
            .hover = 0,
            .selection = 0,
            .pulse = 1,
            .renaming = true,
        }, icon.item.name, false);
        c.cairo_save(cr);
        c.cairo_rectangle(cr, @floatFromInt(ox + 20 + offset), @floatFromInt(card.y + 8), 56, 56);
        c.cairo_clip(cr);
        c.cairo_set_source(cr, group);
        c.cairo_paint_with_alpha(cr, 0.9);
        c.cairo_restore(cr);
        c.cairo_pattern_destroy(group);
    }
    c.cairo_restore(cr);
    var buf: [48]u8 = undefined;
    const count = std.fmt.bufPrint(&buf, "{d}", .{drag_count}) catch "";
    const tokens = appearance_theme.global;
    const badge_w: i32 = @min(88, @max(24, @as(i32, @intCast(count.len)) * 10 + 12));
    const badge_x = rect.x + @import("../ui/drag_preview.zig").localX(self.drag_hand, ox + 84 - badge_w - rect.x, badge_w, rect.w);
    const badge_y = rect.y + 52;
    rounded(cr, badge_x, badge_y, badge_w, 24, 12);
    var accent = tokens.shell_accent orelse tokens.start_menu_selected_marker;
    accent[3] = 1;
    shell_cairo.setSource(cr, accent);
    c.cairo_fill(cr);
    @import("app_draw.zig").labelWithColor(cr, count, badge_x, badge_y, badge_w, 24, false, badgeForeground(accent));
    c.cairo_restore(cr);
}

/// The picture that follows the pointer once a desktop drag leaves for a
/// window: what the desktop draws for the drag, at the origin, in a
/// `geometry.rect`-sized image. Call while the drag is still the desktop's.
pub fn paintDragImage(self: *App, cr: *c.cairo_t) void {
    const index = self.pressed orelse return;
    const rect = grid.Rect{ .x = 0, .y = 0, .w = self.geometry.rect(.{}).w, .h = self.geometry.rect(.{}).h };
    const context = IconRaster.Context.from(cr);
    var stack: [3]usize = .{ index, 0, 0 };
    var stack_len: usize = 1;
    var count: usize = 1;
    for (self.icons.items, 0..) |_, i| {
        if (i == index or !self.dragMember(i)) continue;
        count += 1;
        if (stack_len < stack.len) {
            stack[stack_len] = i;
            stack_len += 1;
        }
    }
    if (count > 1) return drawStack(self, cr, rect, context, stack[0..stack_len], count);
    const icons = &self.icons.items[index];
    const group = iconPattern(cr, icons, .{ .context = context, .rect = rect, .hover = 0, .selection = icons.selection_amount, .pulse = 1, .renaming = false, .hand = self.drag_hand }, icons.item.name, false);
    c.cairo_set_source(cr, group);
    c.cairo_paint_with_alpha(cr, 0.85);
    c.cairo_pattern_destroy(group);
}

fn badgeForeground(background: [4]f32) [4]f32 {
    const luminance = 0.2126 * linearChannel(background[0]) +
        0.7152 * linearChannel(background[1]) +
        0.0722 * linearChannel(background[2]);
    const black_contrast = (luminance + 0.05) / 0.05;
    const white_contrast = 1.05 / (luminance + 0.05);
    return if (black_contrast >= white_contrast) .{ 0, 0, 0, 1 } else .{ 1, 1, 1, 1 };
}

test "desktop drag badge chooses the higher contrast foreground" {
    try std.testing.expectEqual([4]f32{ 0, 0, 0, 1 }, badgeForeground(.{ 1, 0.75, 0, 1 }));
    try std.testing.expectEqual([4]f32{ 1, 1, 1, 1 }, badgeForeground(.{ 0, 0, 0.5, 1 }));
    try std.testing.expectEqual([4]f32{ 0, 0, 0, 1 }, badgeForeground(.{ 1, 1, 1, 1 }));
    try std.testing.expectEqual([4]f32{ 1, 1, 1, 1 }, badgeForeground(.{ 0, 0, 0, 1 }));
}

/// Copy feedback occupies a separate corner from the stack count.
pub fn drawCopyBadge(cr: *c.cairo_t, rect: grid.Rect, hand: @import("../ui/drag_preview.zig").Hand) void {
    const x: f64 = @floatFromInt(rect.x + @import("../ui/drag_preview.zig").localX(hand, @divTrunc(rect.w - grid.width, 2) + 68, 16, rect.w) + 8);
    const y: f64 = @floatFromInt(rect.y + 20);
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_arc(cr, x, y, 8, 0, 2 * std.math.pi);
    c.cairo_set_source_rgba(cr, 0.08, 0.48, 0.24, 1);
    c.cairo_fill_preserve(cr);
    c.cairo_set_source_rgba(cr, 1, 1, 1, 1);
    c.cairo_set_line_width(cr, 1.5);
    c.cairo_stroke(cr);
    c.cairo_move_to(cr, x - 3.5, y);
    c.cairo_line_to(cr, x + 3.5, y);
    c.cairo_move_to(cr, x, y - 3.5);
    c.cairo_line_to(cr, x, y + 3.5);
    c.cairo_set_line_width(cr, 2);
    c.cairo_stroke(cr);
}
