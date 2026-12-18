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

pub const MenuAction = enum {
    open,
    open_with,
    cut,
    copy,
    rename,
    move_to_trash,
    properties,
    allow_launching,
    new_folder,
    new_file,
    new_note,
    add_application,
    paste,
    change_wallpaper,
    desktop_settings,
    empty_trash,
    eject,
    note_accent,
    note_opacity,
    delete_note,
    accent_theme,
    accent_red,
    accent_orange,
    accent_purple,
    accent_green,
    accent_yellow,
    accent_blue,
    accent_pink,
    opacity_40,
    opacity_60,
    opacity_80,
    opacity_100,
};

const MenuEntry = struct { action: MenuAction, label: i18n.Message };

const icon_menu = [_]MenuEntry{
    .{ .action = .open, .label = i18n.msg("Open") },
    .{ .action = .open_with, .label = i18n.msg("Open With…") },
    .{ .action = .cut, .label = i18n.msg("Cut") },
    .{ .action = .copy, .label = i18n.msg("Copy") },
    .{ .action = .rename, .label = i18n.msg("Rename") },
    .{ .action = .move_to_trash, .label = i18n.msg("Move to Trash") },
    .{ .action = .properties, .label = i18n.msg("Properties") },
    .{ .action = .allow_launching, .label = i18n.msg("Allow Launching") },
};

// Keep these tables at file scope: menuEntries returns borrowed slices.
const volume_menu = [_]MenuEntry{
    icon_menu[0],
    .{ .action = .eject, .label = i18n.msg("Eject") },
    icon_menu[6],
};
const note_menu = [_]MenuEntry{
    .{ .action = .note_accent, .label = i18n.msg("Accent color") },
    .{ .action = .note_opacity, .label = i18n.msg("Background opacity") },
    .{ .action = .delete_note, .label = i18n.msg("Delete Note") },
};
const accent_menu = [_]MenuEntry{
    .{ .action = .accent_theme, .label = i18n.msg("Theme") },
    .{ .action = .accent_red, .label = i18n.msg("Red") },
    .{ .action = .accent_orange, .label = i18n.msg("Orange") },
    .{ .action = .accent_purple, .label = i18n.msg("Purple") },
    .{ .action = .accent_green, .label = i18n.msg("Green") },
    .{ .action = .accent_yellow, .label = i18n.msg("Yellow") },
    .{ .action = .accent_blue, .label = i18n.msg("Blue") },
    .{ .action = .accent_pink, .label = i18n.msg("Pink") },
};
const opacity_menu = [_]MenuEntry{
    .{ .action = .opacity_40, .label = i18n.msg("40%") },
    .{ .action = .opacity_60, .label = i18n.msg("60%") },
    .{ .action = .opacity_80, .label = i18n.msg("80%") },
    .{ .action = .opacity_100, .label = i18n.msg("100%") },
};
const home_menu = [_]MenuEntry{ icon_menu[0], icon_menu[6] };
const trash_menu = [_]MenuEntry{ icon_menu[0], .{ .action = .empty_trash, .label = i18n.msg("Empty Trash…") }, icon_menu[6] };
const background_menu = [_]MenuEntry{
    .{ .action = .new_folder, .label = i18n.msg("New Folder") },
    .{ .action = .new_file, .label = i18n.msg("New File") },
    .{ .action = .new_note, .label = i18n.msg("New Sticky Note") },
    .{ .action = .add_application, .label = i18n.msg("Add Application…") },
    .{ .action = .paste, .label = i18n.msg("Paste") },
    .{ .action = .change_wallpaper, .label = i18n.msg("Change Wallpaper") },
    .{ .action = .desktop_settings, .label = i18n.msg("Desktop Settings") },
};

pub fn menuEntries(self: *const App) []const MenuEntry {
    if (menuVolume(self)) return &volume_menu;
    return switch (self.menu_page) {
        .note => &note_menu,
        .accent => &accent_menu,
        .opacity => &opacity_menu,
        else => switch (self.menuBuiltin()) {
            .home => &home_menu,
            .trash => &trash_menu,
            .none => if (self.menu_icon) |index|
                if (self.untrustedLauncher(index)) &icon_menu else icon_menu[0 .. icon_menu.len - 1]
            else
                &background_menu,
        },
    };
}

pub fn menuLabels(self: *App) []const []const u8 {
    const entries = menuEntries(self);
    for (entries, 0..) |entry, i| self.menu_labels[i] = entry.label.get();
    return self.menu_labels[0..entries.len];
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
        ([_]IconId{ .plus, .edit, .sticky_note, .grid, .paste, .display, .settings })[row];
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
    const entries = menuEntries(self);
    if (row >= entries.len) return;
    switch (entries[row].action) {
        .note_accent => openMenuAt(self, .accent, self.menu_origin.x, self.menu_origin.y),
        .note_opacity => openMenuAt(self, .opacity, self.menu_origin.x, self.menu_origin.y),
        .delete_note => notes.askDelete(self),
        .accent_theme,
        .accent_red,
        .accent_orange,
        .accent_purple,
        .accent_green,
        .accent_yellow,
        .accent_blue,
        .accent_pink,
        .opacity_40,
        .opacity_60,
        .opacity_80,
        .opacity_100,
        => {
            const card = &self.notes.front().card;
            if (self.menu_page == .accent) card.accent = accents[row] else card.opacity = opacities[row];
            self.notes.damageFront();
            self.notes.changed(false);
        },
        .open => self.openSelected(),
        .open_with => self.beginEdit(.open_with),
        .cut => self.copy(true),
        .copy => self.copy(false),
        .rename => self.beginEdit(.rename),
        .move_to_trash => self.beginEdit(.trash),
        .properties => if (menuVolume(self))
            self.beginVolumeProperties()
        else if (self.menuBuiltin() == .trash)
            self.beginTrashProperties()
        else
            self.beginEdit(.properties),
        .eject => {
            const index = self.menu_icon orelse return;
            const item = self.icons.items[index].item;
            const volume = item.volume orelse return;
            if (!self.worker.requestVolumeEject(item.path, item.name, volume.target))
                self.notify("{s}", .{i18n.tr("Could not start device operation")});
        },
        .empty_trash => {
            self.deletion.deinit();
            self.deletion = .{ .permanent = true, .empty_trash = true };
            self.edit = .trash;
        },
        // Allow Launching marks the launcher executable.
        .allow_launching => for (self.icons.items) |item| {
            if (item.selected and item.removed == null and item.item.isFile() and item.item.untrusted)
                self.worker.enqueue(.{ .kind = .trust, .path = item.item.path });
        },
        .new_folder => self.beginEdit(.folder),
        .new_file => self.beginEdit(.file),
        .new_note => notes.create(self),
        .add_application => self.beginEdit(.add_app),
        .paste => self.paste(),
        .change_wallpaper => self.host.openAppearance() catch |err| switch (err) {
            error.Unsupported => self.worker.enqueue(.{ .kind = .settings, .path = "" }),
            else => {
                var message: [512]u8 = undefined;
                self.notify("{s}", .{i18n.fmt(&message, i18n.tr("Could not open Appearance: {error}"), .{ .@"error" = @errorName(err) }) catch return});
            },
        },
        .desktop_settings => self.host.openDesktopSettings() catch |err| switch (err) {
            error.Unsupported => self.worker.enqueue(.{ .kind = .settings, .path = "" }),
            else => {
                var message: [512]u8 = undefined;
                self.notify("{s}", .{i18n.fmt(&message, i18n.tr("Could not open Desktop Settings: {error}"), .{ .@"error" = @errorName(err) }) catch return});
            },
        },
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
