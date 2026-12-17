//! The tab strip's tab list and the controls' hover feedback.
const std = @import("std");
const c = @import("c_gfx");
const ui = @import("ui").cairo;
const theme = @import("ui").theme;
const button = @import("ui").widgets.button;
const Rect = @import("ui").context_menu.Rect;
const app = @import("app.zig");
const App = app.App;
const app_search = @import("app_search.zig");
const SearchControl = app_search.Control;
const ui_theme = @import("ui").theme;
const ui_tab_strip = @import("ui").tab_strip;
const ClientTab = @import("ui").client_tabs.Tab;
const tr = @import("i18n").tr;

const dialog_footer = @import("ui").widgets.dialog_footer;
/// The close prompt's actions; `App.close_choice` holds one as its backing int.
pub const CloseAction = enum(usize) { cancel, discard, save };
pub const CloseFooter = dialog_footer.Footer(CloseAction);

/// The close prompt's buttons, in the user's order. Painting, pointer hits,
/// hover, glow and keyboard focus all read this one layout.
pub fn closeFooter(self: *const App) CloseFooter.Layout {
    const x: f32 = @as(f32, @floatFromInt(self.w - 420)) / 2;
    const y: f32 = @as(f32, @floatFromInt(self.h - 170)) / 2;
    const actions = [_]CloseFooter.Action{
        .{ .id = .save, .role = .primary },
        .{ .id = .discard, .role = .secondary, .destructive = true },
        .{ .id = .cancel, .role = .cancel },
    };
    return CloseFooter.layout(&actions, dialog_footer.preferred, .{ .x = x + 20, .y = y + 112, .w = 380, .h = 38 }, .{ .arrangement = .fill, .gap = 10, .height = 38 });
}

pub fn buttonProximity(self: *const App, box: Rect) button.ProximitySample {
    return button.sampleProximity(
        .{ .x = @floatCast(box.x), .y = @floatCast(box.y), .w = @floatCast(box.w), .h = @floatCast(box.h) },
        @floatCast(self.px),
        @floatCast(self.py),
        .{ .x = 0, .y = 0, .w = @floatFromInt(self.w), .h = @floatFromInt(self.h) },
    );
}

fn nearestButton(self: *App, x: f64, y: f64) f32 {
    if (self.menu_open) return std.math.inf(f32);
    var nearest = std.math.inf(f32);
    if (self.close_tab != null) {
        if (self.operation == null) {
            const placed = closeFooter(self);
            for (placed.displayed()) |slot| {
                const sample = button.sampleProximity(
                    slot.rect,
                    @floatCast(x), @floatCast(y),
                    .{ .x = 0, .y = 0, .w = @floatFromInt(self.w), .h = @floatFromInt(self.h) },
                );
                nearest = @min(nearest, sample.distance);
            }
        }
        return nearest;
    }
    const resolved = self.editorLayout();
    const rail = resolved.search_rail;
    nearest = @min(nearest, button.sampleProximity(
        .{ .x = @floatCast(rail.x), .y = @floatCast(rail.y), .w = @floatCast(rail.w), .h = @floatCast(rail.h) },
        @floatCast(x), @floatCast(y),
        .{ .x = 0, .y = 0, .w = @floatFromInt(self.w), .h = @floatFromInt(self.h) },
    ).distance);
    const drop = resolved.search_drop;
    nearest = @min(nearest, button.sampleProximity(
        .{ .x = @floatCast(drop.x), .y = @floatCast(drop.y), .w = @floatCast(drop.w), .h = @floatCast(drop.h) },
        @floatCast(x), @floatCast(y),
        .{ .x = 0, .y = 0, .w = @floatFromInt(self.w), .h = @floatFromInt(self.h) },
    ).distance);
    if (self.find_open) {
        // Search fields use the same proximity reach as their adjacent buttons.
        for ([_]SearchControl{ .query, .replacement }) |control| {
            if (control == .replacement and !self.replace_open) continue;
            const box = app_search.searchBoxInLayout(resolved, control);
            const sample = button.sampleProximity(
                .{ .x = @floatCast(box.x), .y = @floatCast(box.y), .w = @floatCast(box.w), .h = @floatCast(box.h) },
                @floatCast(x), @floatCast(y),
                .{ .x = 0, .y = 0, .w = @floatFromInt(self.w), .h = @floatFromInt(self.h) },
            );
            nearest = @min(nearest, sample.distance);
        }

        const controls = [_]SearchControl{ .previous, .next, .toggle, .replace, .replace_all };
        for (controls) |control| {
            if (!self.replace_open and (control == .replace or control == .replace_all)) continue;
            const box = app_search.searchBoxInLayout(resolved, control);
            const sample = button.sampleProximity(
                .{ .x = @floatCast(box.x), .y = @floatCast(box.y), .w = @floatCast(box.w), .h = @floatCast(box.h) },
                @floatCast(x), @floatCast(y),
                .{ .x = 0, .y = 0, .w = @floatFromInt(self.w), .h = @floatFromInt(self.h) },
            );
            nearest = @min(nearest, sample.distance);
        }
    }
    return nearest;
}

pub fn proximityChanged(self: *App, old_x: f64, old_y: f64, new_x: f64, new_y: f64) bool {
    const reach = ui_theme.global.border_glow_reach;
    if (!ui_theme.global.button_hover_glow_enabled or reach <= 0) return false;
    return @min(nearestButton(self, old_x, old_y), nearestButton(self, new_x, new_y)) <= reach;
}

/// The tabs as both strips list them: the titlebar's and the window's own.
pub fn stripTabs(self: *const App, storage: *[ui_tab_strip.max_tabs]ClientTab) []const ClientTab {
    const count = @min(self.tabs.items.len, ui_tab_strip.max_tabs);
    for (self.tabs.items[0..count], 0..) |tab, i| {
        const name = tab.name();
        storage[i] = .{
            .id = @truncate(tab.id),
            .title = if (std.unicode.utf8ValidateSlice(name)) name else tr("Text file"),
            .modified = tab.doc.modified(),
        };
    }
    return storage[0..count];
}

/// Does what a press or wheel turn on the window's own strip asked.
pub fn stripAction(self: *App, action: ui_tab_strip.Action) void {
    switch (action) {
        .none => {},
        .select => |id| if (self.findTab(id)) |i| {
            self.selected = i;
            self.changed();
        },
        .close => |id| if (self.findTab(id)) |i| {
            self.selected = i;
            self.changed();
            self.closeSelected();
        },
        .new_tab => self.act(.new),
        .leading => |area| self.openMenuAt(area.x),
    }
}

/// Follows the pointer over the window's own strip; repaints a changed hover.
pub fn stripMotion(self: *App) void {
    // Discarding the last tab leaves none while the window is closing, and the
    // button release that did it is still followed by this motion update.
    if (self.strip_in_titlebar or self.tabs.items.len == 0) return;
    var storage: [ui_tab_strip.max_tabs]ClientTab = undefined;
    const over = !self.menu_open and self.close_tab == null and self.py >= 0 and self.py < self.topInset();
    const point: ?[2]f64 = if (over) .{ self.px, self.py } else null;
    if (self.strip.motion(@floatFromInt(self.w), self.stripTabs(&storage), @truncate(self.current().id), point)) self.dirty = true;
}

const Hover = union(enum) { none, search: SearchControl, dialog: usize };

pub fn hoverTarget(self: *App) Hover {
    if (self.close_tab != null) {
        if (closeFooter(self).hit(self.px, self.py)) |action| return .{ .dialog = @intFromEnum(action) };
        return .none;
    }
    if (self.menu_open) return .none;
    if (self.searchHit(self.px, self.py)) |hit| return .{ .search = hit };
    return .none;
}

pub fn paintIcon(self: *App, cr: *c.cairo_t, box: Rect, icon: @import("ui").layout.IconId, label: []const u8, selected: bool) void {
    var layer = ui.Layer.begin(cr, .{ .x = @floatCast(box.x), .y = @floatCast(box.y), .w = @floatCast(box.w), .h = @floatCast(box.h) }) orelse return;
    defer layer.finish();
    layer.renderer.palette = theme.shellPalette();
    const active = !self.menu_open and self.close_tab == null;
    const proximity: button.ProximitySample = if (active) self.buttonProximity(box) else .{ .distance = std.math.inf(f32), .x = 0, .y = 0 };
    button.paint(&layer.renderer, layer.local(), .{ .label = label, .icon = icon, .variant = .ghost, .size = .sm }, .{
        .selected = selected,
        .pointer = if (active and box.contains(self.px, self.py)) .hover else .idle,
        .proximity_distance = proximity.distance,
        .proximity_x = proximity.x,
        .proximity_y = proximity.y,
    });
}
