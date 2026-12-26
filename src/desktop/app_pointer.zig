//! Desktop pointer input: motion, selection, clicks, launch feedback and cursor.

const std = @import("std");
const App = @import("app.zig").App;
const grid = @import("grid.zig");
const text = @import("ui").text;
const damage_mod = @import("damage.zig");
const rename = @import("rename.zig");
const deletion = @import("../delete_dialog.zig");
const host_mod = @import("host.zig");
const note_input = @import("note_input.zig");
const nowMs = @import("app_draw.zig").nowMs;
const ui_theme = @import("ui").theme;
const widget_button = @import("ui").widgets.button;

fn proximityDistance(self: *App, index: usize, x: f64, y: f64) f32 {
    const cell = self.iconRect(index);
    const sample = widget_button.sampleProximity(
        .{
            .x = @floatFromInt(cell.x),
            .y = @floatFromInt(cell.y),
            .w = @floatFromInt(cell.w),
            .h = @floatFromInt(cell.h),
        },
        @floatCast(x),
        @floatCast(y),
        .{
            .x = 0,
            .y = 0,
            .w = @floatFromInt(self.geometry.w),
            .h = @floatFromInt(self.geometry.h),
        },
    );
    return sample.distance;
}

fn damageProximityAt(self: *App, x: f64, y: f64) void {
    const tokens = ui_theme.global;
    if (!widget_button.proximityGlowVisible(tokens)) return;

    for (self.icons.items, 0..) |_, i| {
        if (self.iconRect(i).contains(x, y)) continue;
        if (proximityDistance(self, i, x, y) < tokens.border_glow_reach) {
            self.damageIcon(i);
        }
    }
}

/// Keep pointer-dependent desktop lighting current even while an overlay
/// handles the pointer event instead of the desktop.
fn updateProximityPointer(self: *App, x: f64, y: f64) void {
    const moved = self.x != x or self.y != y;
    const newly_present = !self.pointer_present;
    if (moved and self.pointer_present) damageProximityAt(self, self.x, self.y);
    self.x = x;
    self.y = y;
    self.pointer_present = true;
    if (moved or newly_present) damageProximityAt(self, x, y);
}

pub fn motion(self: *App, x: f64, y: f64) void {
    self.pointerMotion(x, y);
    self.syncCursor();
}

pub fn stepPromptButtons(self: *App, now: i64) bool {
    const w = self.geometry.w;
    const h = self.geometry.h - self.geometry.bottom;
    const x = if (self.pointer_present) self.x else -1;
    const y = if (self.pointer_present) self.y else -1;
    const frame = switch (self.edit) {
        .open_with, .add_app => if (self.applications) |*picker| picker.stepButtons(now, w, h, x, y) else return false,
        .rename, .file, .folder => if (self.renameGeometry()) |geo| self.rename_editor.stepButtons(now, geo, x, y) else return false,
        .trash => self.deletion.stepButtons(now, w, h, x, y),
        .properties => if (self.properties_dialog.state) |*card| card.stepButtons(now, w, h, x, y) else return false,
        .trash_properties => if (self.trash_card) |*card| card.stepButtons(now, w, h, x, y) else return false,
        .volume_properties => if (self.volume_card) |*card| card.stepButtons(now, w, h, x, y) else return false,
        else => return false,
    };
    for (frame.damage.slice()) |rect| self.damageRect(.{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h });
    return frame.active;
}

pub fn pointerMotion(self: *App, x: f64, y: f64) void {
    if (self.edit == .volume_properties) {
        if (self.volume_card) |*card| {
            const w = self.geometry.w;
            const h = self.geometry.h - self.geometry.bottom;
            const old_hit = card.hit(w, h, self.x, self.y);
            if (card.motion(w, h, x, y) or old_hit != card.hit(w, h, x, y)) self.invalidate();
        }
        updateProximityPointer(self, x, y);
        _ = stepPromptButtons(self, nowMs());
        return;
    }
    if (self.edit == .properties) {
        if (self.properties_dialog.state) |*card| {
            const w = self.geometry.w;
            const h = self.geometry.h - self.geometry.bottom;
            const old_hit = card.hit(w, h, self.x, self.y);
            if (card.motion(w, h, x, y) or !std.meta.eql(old_hit, card.hit(w, h, x, y))) self.invalidate();
        }
        updateProximityPointer(self, x, y);
        _ = stepPromptButtons(self, nowMs());
        return;
    }
    if (self.edit == .add_app or self.edit == .open_with) {
        if (self.applications) |*picker| {
            const w = self.geometry.w;
            const h = self.geometry.h - self.geometry.bottom;
            const old_hit = picker.hit(w, h, self.x, self.y);
            if (picker.motion(w, h, x, y) or !std.meta.eql(old_hit, picker.hit(w, h, x, y))) self.invalidate();
            if (picker.search_dragging and picker.focus == .search and x != self.x) {
                picker.placeSearchCaret(w, h, self.picker_scale, x, true, "");
                self.invalidate();
            }
        }
        updateProximityPointer(self, x, y);
        _ = stepPromptButtons(self, nowMs());
        return;
    }
    if (self.edit == .trash_properties) {
        if (self.trash_card) |*card| {
            const w = self.geometry.w;
            const h = self.geometry.h - self.geometry.bottom;
            const old_hit = card.hit(w, h, self.x, self.y);
            if (card.motion(w, h, x, y) or old_hit != card.hit(w, h, x, y)) self.invalidate();
        }
        updateProximityPointer(self, x, y);
        _ = stepPromptButtons(self, nowMs());
        return;
    }
    if (self.edit == .trash) {
        if (self.deletion.motion(self.geometry.w, self.geometry.h - self.geometry.bottom, x, y)) self.invalidate();
        const geo = self.deletion.geometry(self.geometry.w, self.geometry.h - self.geometry.bottom);
        const changed = geo.target(self.x, self.y) != geo.target(x, y);
        updateProximityPointer(self, x, y);
        _ = stepPromptButtons(self, nowMs());
        if (changed) self.invalidate();
        return;
    }
    const moved = self.x != x or self.y != y;
    if (moved) self.damageDrag();
    updateProximityPointer(self, x, y);
    const over_note = !self.menu and self.edit == .none and self.pressed == null and !self.rubber and note_input.motion(self);
    const hover = if (over_note or self.editingName()) null else self.hit(x, y);
    if (self.hover != hover) {
        if (self.hover) |i| self.damageIcon(i);
        self.hover = hover;
        if (hover) |i| self.damageIcon(i);
    }
    if (self.renameGeometry()) |geo| {
        if (self.rename_editor.selecting) {
            _ = self.rename_editor.clicks.dragMotion(x, y, @import("ui").text_selection.multi_click_slop);
            self.rename_editor.point(geo, x, true);
        }
        _ = stepPromptButtons(self, nowMs());
        if (moved and self.rename_editor.selecting) self.damageRect(damage_mod.expand(geo.panel, 2));
        return;
    }
    if (self.menu) {
        if (self.menu_layout.hit(x, y)) |row| {
            if (self.menu_selected != row) {
                self.menu_selected = row;
                if (self.overlayRect()) |rect| self.damageRect(rect);
            }
        }
    }
    if (!self.dragging and self.pressed != null and nowMs() - self.down_at >= 150 and (@abs(x - self.down_x) > 4 or @abs(y - self.down_y) > 4)) {
        self.damageIcon(self.pressed.?);
        self.dragging = true;
        self.damageDrag();
    }
    if (self.rubber) {
        const band = self.selectionRect();
        for (self.icons.items) |*icon| {
            icon.selected = icon.removed == null and band.intersects(self.geometry.rect(icon.cell));
        }
    }
    if (moved) {
        self.damageDrag();
        if (self.rubber) {
            self.dirty = true;
        }
    }
}

pub fn leave(self: *App) void {
    note_input.clearHover(&self.notes);
    if (self.pointer_present) damageProximityAt(self, self.x, self.y);
    if (self.applications) |*picker| {
        const hit = picker.hit(self.geometry.w, self.geometry.h - self.geometry.bottom, self.x, self.y);
        if (hit == .row) if (self.promptRect()) |rect| self.damageRect(rect);
    }
    self.rename_editor.interrupt();
    self.pointer_present = false;
    _ = stepPromptButtons(self, nowMs());
    self.deletion.placement.grab = null;
    if (self.trash_card) |*card| card.placement.grab = null;
    if (self.applications) |*picker| {
        picker.placement.grab = null;
        picker.search_dragging = false;
    }
    if (self.hover != null) {
        self.damageIcon(self.hover.?);
        self.hover = null;
    }
}

pub fn selectionRect(self: *App) grid.Rect {
    return .{ .x = @intFromFloat(@min(self.x, self.down_x)), .y = @intFromFloat(@min(self.y, self.down_y)), .w = @intFromFloat(@abs(self.x - self.down_x)), .h = @intFromFloat(@abs(self.y - self.down_y)) };
}

pub fn deselect(self: *App) void {
    for (self.icons.items) |*icon| icon.selected = false;
    self.invalidate();
}

pub fn button(self: *App, button_code: u32, pressed: bool) void {
    const completing_lasso = !pressed and button_code == 272 and self.rubber;
    const was_menu = self.menu;
    const was_delete_dialog = self.edit == .trash or self.edit == .trash_properties or self.edit == .volume_properties;
    const was_editing_name = self.editingName();
    const menu_hit = was_menu and self.menu_layout.hit(self.x, self.y) != null;
    if (pressed) self.endLaunch();
    if (!self.menu and self.edit == .none and self.pressed == null and !self.rubber and note_input.button(self, button_code, pressed)) {
        if (pressed) {
            for (self.icons.items, 0..) |*icon, index| {
                if (icon.selected) self.damageIcon(index);
                icon.selected = false;
            }
            self.host.keyboard(true);
        }
        self.syncCursor();
        return;
    }
    self.pointerButton(button_code, pressed);
    self.syncCursor();
    if (pressed) {
        // An empty desktop click must accept keyboard shortcuts as well:
        // clipboard paste has no selected-icon prerequisite.
        self.host.keyboard(button_code == 272 or self.hit(self.x, self.y) != null or self.menu or self.edit != .none or menu_hit or was_delete_dialog or was_editing_name);
    } else if (completing_lasso and !self.rubber) {
        for (self.icons.items) |item| {
            if (item.selected and item.removed == null) {
                self.host.keyboard(true);
                break;
            }
        }
    }
}

pub fn pointerButton(self: *App, button_code: u32, pressed: bool) void {
    self.invalidate();
    if (self.edit == .volume_properties) {
        if (button_code == 272) if (self.volume_card) |*card| {
            const w = self.geometry.w;
            const h = self.geometry.h - self.geometry.bottom;
            if (card.pointerButton(w, h, self.x, self.y, pressed)) return;
            if (pressed) self.volumePropertiesAction(card.click(w, h, self.x, self.y));
        };
        if (pressed and self.edit == .volume_properties) {
            if (self.promptRect()) |r| {
                if (!r.contains(self.x, self.y)) self.volumePropertiesAction(.close);
            }
        }
        return;
    }
    if (self.edit == .properties) {
        if (button_code != 272) return;
        if (self.properties_dialog.state) |*card| {
            const w = self.geometry.w;
            const h = self.geometry.h - self.geometry.bottom;
            if (card.pointerButton(w, h, self.x, self.y, pressed)) return;
            if (pressed) self.propertiesAction(card.click(w, h, self.x, self.y));
        }
        if (pressed and self.edit == .properties) {
            if (self.promptRect()) |r| {
                if (!r.contains(self.x, self.y)) self.propertiesAction(.close);
            }
        }
        return;
    }
    if (self.edit == .add_app or self.edit == .open_with) return pickerButton(self, button_code, pressed);
    if (self.edit == .trash_properties) {
        if (button_code == 272) if (self.trash_card) |*card| {
            const w = self.geometry.w;
            const h = self.geometry.h - self.geometry.bottom;
            if (card.pointerButton(w, h, self.x, self.y, pressed)) return;
            if (pressed) self.trashPropertiesAction(card.click(w, h, self.x, self.y));
        };
        return;
    }
    if (self.edit == .trash and button_code == 272 and self.deletion.pointerButton(self.geometry.w, self.geometry.h - self.geometry.bottom, self.x, self.y, pressed)) return;
    if (self.renameGeometry()) |geo| {
        if (button_code != 272) {
            if (pressed) self.rename_editor.interrupt();
            return;
        }
        if (!pressed) {
            self.rename_editor.selecting = false;
            return;
        }
        if (!geo.field.contains(self.x, self.y)) self.rename_editor.interrupt();
        if (geo.confirm.contains(self.x, self.y)) {
            self.finishEdit();
        } else if (geo.cancel.contains(self.x, self.y)) {
            self.edit = .none;
        } else if (geo.field.contains(self.x, self.y)) {
            self.rename_editor.press(geo, self.x, self.y, nowMs(), self.shift, &self.preedit);
            _ = self.preedit.interrupt();
            self.damageRect(damage_mod.expand(geo.panel, 2));
        } else if (!geo.panel.contains(self.x, self.y)) {
            self.edit = .none;
        }
        return;
    }
    if (!pressed) {
        if (button_code != 272) return;
        if (self.dragging) {
            if (self.pressed) |index| {
                if (self.icons.items[index].removed != null) {
                    self.pressed = null;
                    self.dragging = false;
                    self.down_ctrl = false;
                    self.ctrl_unselect = false;
                    self.last_icon = null;
                    return;
                }
                // Ctrl as it is at release (`app_transfer.dropDragged`).
                self.dropDragged(index);
            }
            self.last_icon = null;
        } else if (!self.down_ctrl) {
            if (self.pressed) |index| {
                self.deselect();
                self.icons.items[index].selected = true;
            }
        } else if (self.ctrl_unselect) {
            // Ctrl+click on a selected icon, no drag: now it leaves the
            // selection.
            if (self.pressed) |index| self.icons.items[index].selected = false;
        }
        self.ctrl_unselect = false;
        self.pressed = null;
        self.dragging = false;
        self.down_ctrl = false;
        self.rubber = false;
        return;
    }
    if (self.edit == .trash) {
        if (button_code == 272) self.deleteAction(self.deletion.geometry(self.geometry.w, self.geometry.h - self.geometry.bottom).hit(self.x, self.y));
        return;
    }
    if (self.edit != .none) return;
    if (self.menu) {
        self.menu = false;
        if (button_code == 272) {
            if (self.menu_layout.hit(self.x, self.y)) |row| self.menuAction(row);
        }
        return;
    }
    const hit_icon = self.hit(self.x, self.y);
    if (button_code == 273) {
        self.menu_icon = hit_icon;
        self.menu_cell = self.geometry.snap(self.x, self.y);
        if (hit_icon) |i| {
            if (!self.icons.items[i].selected) {
                self.deselect();
                self.icons.items[i].selected = true;
            }
        } else self.deselect();
        @import("app_actions.zig").openMenu(self, if (hit_icon != null) .icon else .background);
        return;
    }
    if (button_code != 272) return;
    self.down_x = self.x;
    self.down_y = self.y;
    self.down_at = nowMs();
    self.down_ctrl = self.ctrl;
    self.pressed = hit_icon;
    if (hit_icon) |i| {
        const was_selected = self.icons.items[i].selected;
        if (!self.ctrl and !was_selected) self.deselect();
        // Ctrl on a selected icon unselects it at release, and only if it
        // was a click: Ctrl+drag carries the whole selection.
        self.ctrl_unselect = self.ctrl and was_selected;
        self.icons.items[i].selected = true;
        if (!self.ctrl and self.last_icon == i and self.down_at - self.last_click <= 400) {
            self.deselect();
            self.icons.items[i].selected = true;
            self.openSelected();
            self.last_icon = null;
            self.pressed = null;
        } else {
            self.last_icon = i;
            self.last_click = self.down_at;
        }
    } else {
        if (!self.ctrl) self.deselect();
        self.rubber = true;
        self.last_icon = null;
    }
}

fn pickerButton(self: *App, button_code: u32, pressed: bool) void {
    if (button_code == 272) {
        const w = self.geometry.w;
        const h = self.geometry.h - self.geometry.bottom;
        if (self.applications) |*picker| {
            if (!pressed) picker.search_dragging = false;
            if (picker.pointerButton(w, h, self.x, self.y, pressed)) return;
            if (pressed) {
                const bounds = picker.geometry(w, h).box;
                const outside = self.x < bounds.x or self.y < bounds.y or self.x >= bounds.x + bounds.w or self.y >= bounds.y + bounds.h;
                if (self.edit == .open_with and outside) {
                    self.closePicker();
                    self.edit = .none;
                } else {
                    const search = picker.searchRect(w, h);
                    if (search.contains(self.x, self.y)) {
                        if (picker.focus != .search) picker.search_edit.scroll = 0;
                        picker.focus = .search;
                        picker.placeSearchCaret(w, h, self.picker_scale, self.x, self.shift, self.preedit.text());
                        // The text moves as a composition goes: no drag.
                        picker.search_dragging = !self.preedit.interrupt();
                    } else {
                        const action = picker.click(w, h, self.x, self.y);
                        self.pickerAction(action);
                    }
                }
            }
        } else if (self.edit == .open_with and pressed) {
            const px = @divTrunc(w - 420, 2);
            const py = @divTrunc(h - 120, 2);
            if (self.x < px or self.y < py or self.x >= px + 420 or self.y >= py + 120) {
                self.closePicker();
                self.edit = .none;
            }
        }
    }
}

pub fn beginLaunch(self: *App) u64 {
    const token = self.nextLaunchToken();
    self.launch_after_id = self.host.newestWindow();
    self.launched = null;
    showLaunch(self);
    return token;
}

pub fn openSelected(self: *App) void {
    _ = self.nextLaunchToken();
    self.launch_after_id = self.host.newestWindow();
    self.launched = null;
    var launching = false;
    for (self.icons.items) |icon| if (icon.selected and icon.removed == null) {
        if (icon.item.untrusted) {
            self.notify("{s}", .{@import("i18n").tr("This launcher is not trusted. Right-click it and choose Allow Launching.")});
            continue;
        }
        self.worker.enqueue(.{ .kind = .launch, .path = icon.item.path, .value = icon.item.exec, .terminal = icon.item.terminal, .folder = icon.item.folder, .prepare_trash = icon.item.builtin == .trash, .volume = if (icon.item.volume) |volume| volume.target else null, .token = self.launch_token });
        launching = true;
    };
    if (launching) showLaunch(self);
}

fn showLaunch(self: *App) void {
    const launch_timeout_ms = 30000;
    self.launching_until = nowMs() + launch_timeout_ms;
    self.syncCursor();
}

/// Stops the busy state: its window appeared, it timed out, or the user
/// moved on.
pub fn endLaunch(self: *App) void {
    if (self.launching_until != 0) self.invalidate();
    self.launching_until = 0;
    self.launched = null;
    self.syncCursor();
}

pub fn wantedCursor(self: *App) host_mod.Cursor {
    if (self.dragging) return .normal;
    if (note_input.cursor(self)) |shape| return shape;
    if (self.edit == .open_with and self.pointer_present) {
        if (self.applications) |*picker| {
            const search = picker.searchRect(self.geometry.w, self.geometry.h - self.geometry.bottom);
            if (picker.search_dragging or search.contains(self.x, self.y)) return .text;
        }
    }
    if (self.renameGeometry()) |geo| {
        if (self.rename_editor.selecting or geo.field.contains(self.x, self.y)) return .text;
    }
    return if (self.launching_until != 0) .busy else .normal;
}

pub fn syncCursor(self: *App) void {
    const wanted = self.wantedCursor();
    if (wanted == self.cursor and wanted != .resize) return;
    self.cursor = wanted;
    self.host.cursor(wanted);
}

pub fn updateLaunch(self: *App, now: i64) void {
    if (self.worker.takeLaunched()) |launched| {
        if (self.host.vtable.launchAccepted) |accepted| accepted(self.host.ctx, launched.token);
        if (launched.token == self.launch_token) self.launched = launched;
    }
    if (self.launching_until == 0) return;
    if (now >= self.launching_until) return self.endLaunch();
    const launched = &(self.launched orelse return);
    if (self.host.windowAppeared(launched.pid, launched.app(), self.launch_after_id)) self.endLaunch();
}
