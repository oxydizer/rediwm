//! Desktop actions: clipboard, context menus, renaming and deleting.

const std = @import("std");
const i18n = @import("i18n");
const App = @import("app.zig").App;
const watcher = @import("watcher.zig");
const rename = @import("rename.zig");
const deletion = @import("../delete_dialog.zig");
const trash_properties = @import("../files/trash_properties.zig");
const volume_properties = @import("volume_properties.zig");
const a = std.heap.c_allocator;
const notes = @import("notes.zig");
const Menu = @import("menu.zig").Menu;
const accents = [_]@import("note_store.zig").Accent{ .theme, .red, .orange, .purple, .green, .yellow, .blue, .pink };
const opacities = [_]u8{ 40, 60, 80, 100 };

/// Keep the original press even when the menu shifts to fit the output.
pub fn openMenu(self: *App, page: Menu.Page) void {
    openMenuAt(self, page, @intFromFloat(self.x), @intFromFloat(self.y));
}

pub fn openMenuAt(self: *App, page: Menu.Page, x: i32, y: i32) void {
    self.menu_origin = .{ .x = x, .y = y };
    self.menu = true;
    self.menu_page = page;
    self.menu_selected = 0;
    self.menu_glide.reset();
    const area = notes.at(self, @floatFromInt(self.menu_origin.x), @floatFromInt(self.menu_origin.y)).usable;
    const count = self.menuLabels().len;
    self.menu_x = std.math.clamp(self.menu_origin.x, area.x, @max(area.x, area.x + area.w - @import("ui").context_menu.width));
    self.menu_y = std.math.clamp(self.menu_origin.y, area.y, @max(area.y, area.y + area.h - Menu.height(count, page)));
    self.menu_layout.layout(self.menu_x, self.menu_y, count, page);
    self.invalidate();
}

pub fn copy(self: *App, cut: bool) void {
    for (self.clipboard.items) |item| a.free(item);
    self.clipboard.clearRetainingCapacity();
    self.cut = cut;
    for (self.icons.items) |icon| if (icon.selected and icon.removed == null and icon.item.isFile()) {
        self.clipboard.append(a, a.dupe(u8, icon.item.path) catch continue) catch {};
    };
    self.host.publishSelection(self.clipboard.items, cut);
}

pub fn paste(self: *App) void {
    if (self.host.paste(self.worker.dir) == .local) self.pasteLocal();
}

pub fn menuBuiltin(self: *const App) watcher.Builtin {
    const index = self.menu_icon orelse return .none;
    return if (index < self.icons.items.len) self.icons.items[index].item.builtin else .none;
}

fn menuVolume(self: *const App) bool {
    const index = self.menu_icon orelse return false;
    return index < self.icons.items.len and self.icons.items[index].item.volume != null;
}

pub fn menuLabels(self: *App) []const []const u8 {
    const icon_labels = [_]i18n.Message{ i18n.msg("Open"), i18n.msg("Open With…"), i18n.msg("Cut"), i18n.msg("Copy"), i18n.msg("Rename"), i18n.msg("Move to Trash"), i18n.msg("Properties"), i18n.msg("Allow Launching") };
    const desktop_labels = [_]i18n.Message{ i18n.msg("New Folder"), i18n.msg("New File"), i18n.msg("New Sticky Note"), i18n.msg("Add Application…"), i18n.msg("Paste"), i18n.msg("Refresh"), i18n.msg("Change Wallpaper"), i18n.msg("Desktop Settings") };
    const home_labels = [_]i18n.Message{ i18n.msg("Open"), i18n.msg("Properties") };
    const trash_labels = [_]i18n.Message{ i18n.msg("Open"), i18n.msg("Empty Trash…"), i18n.msg("Properties") };
    if (menuVolume(self)) {
        self.menu_labels[0] = i18n.tr("Open");
        self.menu_labels[1] = i18n.tr("Eject");
        self.menu_labels[2] = i18n.tr("Properties");
        return self.menu_labels[0..3];
    }
    const note_labels = [_]i18n.Message{ i18n.msg("Accent colour"), i18n.msg("Background opacity"), i18n.msg("Delete Note") };
    const accent_labels = [_]i18n.Message{ i18n.msg("Theme"), i18n.msg("Red"), i18n.msg("Orange"), i18n.msg("Purple"), i18n.msg("Green"), i18n.msg("Yellow"), i18n.msg("Blue"), i18n.msg("Pink") };
    const opacity_labels = [_]i18n.Message{ i18n.msg("40%"), i18n.msg("60%"), i18n.msg("80%"), i18n.msg("100%") };
    const messages: []const i18n.Message = switch (self.menu_page) {
        .note => &note_labels,
        .accent => &accent_labels,
        .opacity => &opacity_labels,
        else => switch (self.menuBuiltin()) {
            .home => &home_labels,
            .trash => &trash_labels,
            .none => if (self.menu_icon) |index| (if (self.untrustedLauncher(index)) &icon_labels else icon_labels[0 .. icon_labels.len - 1]) else &desktop_labels,
        },
    };
    for (messages, 0..) |message, i| self.menu_labels[i] = message.get();
    return self.menu_labels[0..messages.len];
}

pub fn menuIcon(self: *App, row: usize) ?@import("ui").layout.IconId {
    const IconId = @import("ui").layout.IconId;
    if (menuVolume(self)) return ([_]IconId{ .chevron_right, .eject, .view_list })[row];
    switch (self.menu_page) {
        .note => return ([_]IconId{ .edit, .layers, .trash })[row],
        .accent => return if (self.notes.front().card.accent == accents[row]) .checkmark else null,
        .opacity => return if (self.notes.front().card.opacity == opacities[row]) .checkmark else null,
        else => {},
    }
    if (self.menuBuiltin() == .home) return ([_]IconId{ .chevron_right, .view_list })[row];
    if (self.menuBuiltin() != .none) return ([_]IconId{ .chevron_right, .trash, .view_list })[row];
    return if (self.menu_icon != null)
        ([_]IconId{ .chevron_right, .grid, .cut, .copy, .edit, .trash, .view_list, .checkmark })[row]
    else
        ([_]IconId{ .plus, .edit, .sticky_note, .grid, .paste, .refresh, .display, .settings })[row];
}

pub fn menuHint(self: *App, row: usize) ?[]const u8 {
    if (menuVolume(self)) return if (row == 0) "ENTER" else null;
    if (self.menuBuiltin() != .none) return if (row == 0) "ENTER" else null;
    return if (self.menu_icon != null)
        ([_]?[]const u8{ "ENTER", null, "CTRL+X", "CTRL+C", "F2", "DELETE", null, null })[row]
    else if (self.menu_page == .background and row == 4) "CTRL+V" else null;
}

pub fn untrustedLauncher(self: *const App, index: usize) bool {
    return index < self.icons.items.len and self.icons.items[index].item.untrusted;
}

pub fn menuAction(self: *App, row: usize) void {
    self.menu = false;
    switch (self.menu_page) {
        .note => return switch (row) {
            0 => openMenuAt(self, .accent, self.menu_origin.x, self.menu_origin.y),
            1 => openMenuAt(self, .opacity, self.menu_origin.x, self.menu_origin.y),
            else => notes.askDelete(self),
        },
        .accent, .opacity => {
            const card = &self.notes.front().card;
            if (self.menu_page == .accent) card.accent = accents[row] else card.opacity = opacities[row];
            self.notes.damageFront();
            self.notes.changed(false);
            return;
        },
        else => {},
    }
    if (menuVolume(self)) {
        if (row == 0) self.openSelected() else if (row == 1) {
            const index = self.menu_icon orelse return;
            const item = self.icons.items[index].item;
            const volume = item.volume orelse return;
            if (!self.worker.requestVolumeEject(item.path, item.name, volume.target))
                self.notify("{s}", .{i18n.tr("Could not start device operation")});
        } else if (row == 2) self.beginVolumeProperties();
        return;
    }
    const builtin = self.menuBuiltin();
    if (builtin != .none) {
        if (row == 0) self.openSelected() else if (builtin == .trash and row == 1) {
            self.deletion.deinit();
            self.deletion = .{ .permanent = true, .empty_trash = true };
            self.edit = .trash;
        } else if (builtin == .trash and row == 2) self.beginTrashProperties() else if (builtin == .home and row == 1) self.beginEdit(.properties);
        return;
    }
    if (self.menu_icon != null) {
        switch (row) {
            0 => self.openSelected(),
            1 => self.beginEdit(.open_with),
            2 => self.copy(true),
            3 => self.copy(false),
            4 => self.beginEdit(.rename),
            5 => self.beginEdit(.trash),
            6 => self.beginEdit(.properties),
            // Allow Launching: the user marks the launcher executable,
            // after which it shows and runs as the application it names.
            7 => for (self.icons.items) |icon| if (icon.selected and icon.removed == null and icon.item.isFile() and icon.item.untrusted) {
                self.worker.enqueue(.{ .kind = .trust, .path = icon.item.path });
            },
            else => {},
        }
    } else {
        switch (row) {
            0 => self.beginEdit(.folder),
            1 => self.beginEdit(.file),
            2 => notes.create(self),
            3 => self.beginEdit(.add_app),
            4 => self.paste(),
            5 => self.worker.requestRefresh(),
            6 => self.host.openAppearance() catch |err| switch (err) {
                error.Unsupported => self.worker.enqueue(.{ .kind = .settings, .path = "" }),
                else => {
                    var message: [512]u8 = undefined;
                    self.notify("{s}", .{i18n.fmt(&message, i18n.tr("Could not open Appearance: {error}"), .{ .@"error" = @errorName(err) }) catch return});
                },
            },
            7 => self.host.openDesktopSettings() catch |err| switch (err) {
                error.Unsupported => self.worker.enqueue(.{ .kind = .settings, .path = "" }),
                else => {
                    var message: [512]u8 = undefined;
                    self.notify("{s}", .{i18n.fmt(&message, i18n.tr("Could not open Desktop Settings: {error}"), .{ .@"error" = @errorName(err) }) catch return});
                },
            },
            else => {},
        }
    }
}

pub fn closePicker(self: *App) void {
    if (self.applications) |*picker| picker.deinit();
    self.applications = null;
    // Dismissal invalidates UI results, not an already submitted launch.
    self.open_with_token +%= 1;
    self.open_with_pending = false;
    self.open_with_launch_pending = false;
}

pub fn pickerAction(self: *App, action: @import("../files/open_with.zig").Action) void {
    switch (action) {
        .cancel => {
            self.closePicker();
            self.edit = .none;
        },
        .open => self.finishEdit(),
        .none => {},
    }
    self.invalidate();
}

pub fn beginEdit(self: *App, kind: @FieldType(App, "edit")) void {
    self.deletion.deinit();
    self.closePicker();
    self.closeTrashCard();
    self.closeVolumeCard();
    self.properties_dialog.close();
    self.edit = kind;
    if (kind == .properties) {
        var paths: std.ArrayList([]const u8) = .empty;
        defer paths.deinit(a);
        var preview: ?@import("../icon_cache.zig").Entry = null;
        var protected_home = false;
        for (self.icons.items) |ic| {
            if (!ic.selected or ic.removed != null or ic.item.builtin == .trash or ic.item.volume != null) continue;
            protected_home = protected_home or ic.item.builtin == .home;
            paths.append(a, ic.item.path) catch {
                self.edit = .none;
                return;
            };
            if (paths.items.len == 1) preview = ic.item.icon;
        }
        if (paths.items.len == 0) {
            self.edit = .none;
            return;
        }
        const executor = self.host.vtable.propertiesExecutor(self.host.ctx) catch {
            self.edit = .none;
            self.notify("{s}", .{i18n.tr("Could not read file properties")});
            return;
        };
        self.properties_dialog.open(executor, paths.items, if (paths.items.len == 1) preview else null) catch {
            self.edit = .none;
            self.notify("{s}", .{i18n.tr("Could not read file properties")});
        };
        self.properties_dialog.protected_home = protected_home;
        self.invalidate();
        return;
    }
    if (kind == .trash) {
        for (self.icons.items) |icon| {
            if (!icon.selected or icon.removed != null or !icon.item.isFile()) continue;
            self.deletion.add(icon.item.path, icon.item.name, icon.item.folder, icon.item.bytes, if (self.deletion.paths.items.len == 0) icon.item.icon else null) catch {
                self.deletion.deinit();
                self.edit = .none;
                return;
            };
        }
        if (self.deletion.paths.items.len == 0) self.edit = .none;
        return;
    }
    if (kind == .add_app) self.applications = @import("../files/open_with.zig").State.initShortcuts(a, self.catalog);
    if (kind == .open_with) {
        var paths: std.ArrayList([]const u8) = .empty;
        defer paths.deinit(a);
        for (self.icons.items) |ic| {
            if (ic.selected and ic.removed == null and ic.item.isFile()) paths.append(a, ic.item.path) catch {
                self.edit = .none;
                return;
            };
        }
        if (paths.items.len == 0) {
            self.edit = .none;
            return;
        }
        self.open_with_token +%= 1;
        self.open_with_pending = self.worker.requestOpenWith(paths.items, self.open_with_token);
        if (!self.open_with_pending) {
            self.notify("{s}", .{i18n.tr("Could not prepare the application list")});
            self.edit = .none;
        }
    }
    if (kind == .add_app) self.worker.enqueue(.{ .kind = .catalog, .path = "" });
    self.edit_text.clearRetainingCapacity();
    if (kind == .rename) {
        for (self.icons.items, 0..) |icon, i| if (icon.selected and icon.removed == null and icon.item.isFile()) {
            self.rename_editor.begin(std.fs.path.basename(icon.item.path), icon.item.folder) catch {
                self.edit = .none;
                return;
            };
            self.deselect();
            self.icons.items[i].selected = true;
            self.pressed = null;
            self.dragging = false;
            self.rubber = false;
            self.last_icon = null;
            return;
        };
        self.edit = .none;
    }
    if (kind == .file or kind == .folder) {
        self.rename_editor.begin(if (kind == .folder) i18n.tr("New folder") else i18n.tr("New file"), true) catch {
            self.edit = .none;
            return;
        };
        if (kind == .file) self.rename_editor.field.kind.text_input.selection_mode = .filename;
        const preferred = self.newFileCell();
        self.menu_cell = @import("app_transfer.zig").nearestFree(self, preferred, null) orelse preferred;
        self.invalidate();
    }
}

/// Opens the Trash's Properties window for the Trash icon the menu belongs to.
pub fn beginTrashProperties(self: *App) void {
    const index = self.menu_icon orelse return;
    if (index >= self.icons.items.len or self.icons.items[index].item.builtin != .trash) return;
    self.deletion.deinit();
    self.closePicker();
    self.closeTrashCard();
    self.closeVolumeCard();
    self.trash_card = trash_properties.State.init(self.icons.items[index].item.path, self.worker.wake_main) catch {
        self.notify("{s}", .{i18n.tr("Could not read file properties")});
        return;
    };
    self.edit = .trash_properties;
    self.invalidate();
}

/// The menu points at one mounted volume; keep the runtime mount target
/// separately from the label and path displayed by the dialog.
pub fn beginVolumeProperties(self: *App) void {
    const index = self.menu_icon orelse return;
    if (index >= self.icons.items.len) return;
    const item = self.icons.items[index].item;
    const volume = item.volume orelse return;
    self.deletion.deinit();
    self.closePicker();
    self.closeTrashCard();
    self.properties_dialog.close();
    self.closeVolumeCard();
    self.volume_card = volume_properties.State.init(item.path, item.name) catch {
        self.notify("{s}", .{i18n.tr("Could not read file properties")});
        return;
    };
    self.volume_card_target = volume.target;
    self.volume_card_token +%= 1;
    if (self.volume_card_token == 0) self.volume_card_token = 1;
    self.edit = .volume_properties;
    if (!self.worker.requestVolumeCapacity(item.path, volume.target, self.volume_card_token)) {
        if (self.volume_card) |*card| card.accept("", null, error.CapacityUnavailable);
    }
    self.invalidate();
}

pub fn closeVolumeCard(self: *App) void {
    if (self.volume_card) |*card| card.deinit();
    self.volume_card = null;
    self.volume_card_target = null;
    self.volume_card_token +%= 1;
}

pub fn volumePropertiesAction(self: *App, action: volume_properties.Action) void {
    switch (action) {
        .none => {},
        .close => {
            self.closeVolumeCard();
            self.edit = .none;
        },
        .open => {
            const target = self.volume_card_target orelse return;
            const card = self.volume_card orelse return;
            for (self.icons.items) |*icon| {
                if (icon.removed != null) continue;
                const entry = icon.item.volume orelse continue;
                if (!std.meta.eql(entry.target, target) or !std.mem.eql(u8, icon.item.path, card.path)) continue;
                for (self.icons.items) |*other| other.selected = other == icon;
                self.closeVolumeCard();
                self.edit = .none;
                self.openSelected();
                break;
            }
        },
    }
    self.invalidate();
}

pub fn closeTrashCard(self: *App) void {
    if (self.trash_card) |*card| card.deinit();
    self.trash_card = null;
}

pub fn propertiesAction(self: *App, action: @import("../files/properties.zig").Action) void {
    switch (action) {
        .none => {},
        .close => {
            self.properties_dialog.close();
            self.edit = .none;
        },
        .open => {
            const card = if (self.properties_dialog.state) |*state| state else return;
            // Resolve the snapshot against the current desktop item, preserving
            // launcher trust and the existing desktop opening policy.
            for (self.icons.items) |ic| {
                if (ic.removed == null and ic.item.volume == null and std.mem.eql(u8, ic.item.path, card.path)) {
                    for (self.icons.items) |*item| item.selected = item.removed == null and item.item.volume == null and std.mem.eql(u8, item.item.path, card.path);
                    self.properties_dialog.close();
                    self.edit = .none;
                    self.openSelected();
                    break;
                }
            }
        },
        .permission => |bit| {
            const executor = self.host.vtable.propertiesExecutor(self.host.ctx) catch {
                if (self.properties_dialog.state) |*state| state.permissionFailed();
                self.invalidate();
                return;
            };
            self.properties_dialog.requestPermission(executor, bit);
        },
    }
    self.invalidate();
}

pub fn trashPropertiesAction(self: *App, action: trash_properties.Action) void {
    switch (action) {
        .none => {},
        .close => {
            self.closeTrashCard();
            self.edit = .none;
        },
        // The Trash icon stays selected under the window, as Open from its menu expects.
        .open => {
            self.closeTrashCard();
            self.edit = .none;
            self.openSelected();
        },
    }
    self.invalidate();
}

pub fn deleteAction(self: *App, action: deletion.Action) void {
    switch (action) {
        .cancel => {
            self.deletion.deinit();
            self.edit = .none;
        },
        .toggle => {
            if (self.deletion.empty_trash) return;
            self.deletion.permanent = !self.deletion.permanent;
            self.deletion.focus = .toggle;
        },
        .confirm => if (self.deletion.sticky_note) {
            self.deletion.deinit();
            self.edit = .none;
            notes.removeFront(self);
        } else self.finishEdit(),
        .none => {},
    }
    self.invalidate();
}

pub fn finishEdit(self: *App) void {
    if (self.editingName() and self.renameGeometry() == null) {
        self.edit = .none;
        return;
    }
    if (self.edit == .add_app) {
        const entry = if (self.applications) |*picker| picker.shortcut() orelse return else return;
        const dest = std.fmt.allocPrint(a, "{s}/{s}", .{ self.worker.dir, std.fs.path.basename(entry.desktop_file_path) }) catch return;
        defer a.free(dest);
        self.worker.enqueue(.{ .kind = .copy, .path = entry.desktop_file_path, .value = dest });
        self.closePicker();
        self.edit = .none;
        return;
    }
    if (self.edit == .open_with) {
        if (self.open_with_pending or self.open_with_launch_pending) return;
        if (self.applications) |*picker| {
            const intent = picker.prepareLaunch() catch {
                picker.message = "Could not prepare this application launch.";
                return;
            } orelse return;
            self.open_with_token = self.nextLaunchToken();
            self.launch_after_id = self.host.newestWindow();
            self.launched = null;
            self.launching_until = @import("app_draw.zig").nowMs() + 30000;
            self.syncCursor();
            self.open_with_launch_pending = self.worker.enqueueLaunchIntent(intent, self.open_with_token);
            if (!self.open_with_launch_pending) {
                self.endLaunch();
                picker.message = "Could not queue the application launch.";
            }
        }
        return;
    }
    if (self.edit == .trash) {
        defer self.edit = .none;
        if (self.deletion.empty_trash) {
            self.worker.enqueue(.{ .kind = .empty_trash, .path = "" });
        } else {
            for (self.deletion.paths.items) |path| {
                self.worker.enqueue(.{ .kind = if (self.deletion.permanent) .delete else .trash, .path = path });
            }
        }
        self.deletion.deinit();
        return;
    }
    if (self.edit == .volume_properties) {
        self.closeVolumeCard();
        self.edit = .none;
        return;
    }
    if (self.edit == .properties) {
        self.properties_dialog.close();
        self.edit = .none;
        return;
    }
    if (!self.editingName()) return;
    const name = self.rename_editor.value();
    if (name.len == 0 or std.mem.indexOfAny(u8, name, "/\x00") != null or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return;
    const dest = std.fmt.allocPrint(a, "{s}/{s}", .{ self.worker.dir, name }) catch return;
    defer a.free(dest);
    if (self.edit == .rename) {
        defer self.edit = .none;
        for (self.icons.items) |icon| if (icon.selected and icon.removed == null and icon.item.isFile()) {
            if (std.mem.eql(u8, icon.item.path, dest)) return;
            self.worker.enqueue(.{ .kind = .rename, .path = icon.item.path, .value = dest });
            break;
        };
    } else {
        if (self.worker.enqueueCreation(dest, self.newFileCell(), self.edit == .folder)) {
            self.edit = .none;
        } else {
            self.notify("{s}", .{i18n.tr("File operation failed")});
        }
    }
}
