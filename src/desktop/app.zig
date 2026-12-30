const std = @import("std");
const c = @import("c_gfx");
const grid = @import("grid.zig");
const watcher = @import("watcher.zig");
const config = @import("config.zig");
const damage_mod = @import("damage.zig");
pub const Damage = damage_mod.Damage;
const rename = @import("rename.zig");
const deletion = @import("../delete_dialog.zig");
const trash_properties = @import("../files/trash_properties.zig");
const volume_properties = @import("volume_properties.zig");
const Host = @import("host.zig").Host;
const host_mod = @import("host.zig");
const Menu = @import("menu.zig").Menu;
const a = std.heap.c_allocator;
const app_layout = @import("app_layout.zig");
const app_pointer = @import("app_pointer.zig");
const app_text_field = @import("app_text_field.zig");
const app_keyboard = @import("app_keyboard.zig");
const app_actions = @import("app_actions.zig");
const app_transfer = @import("app_transfer.zig");
const app_paint = @import("app_paint.zig");
const system_icons = @import("app_system_icons.zig");
const mounted_icons = @import("app_mounted_volumes.zig");
const app_draw = @import("app_draw.zig");
const sameImage = app_draw.sameImage;
const copyItem = app_draw.copyItem;
const freeItem = app_draw.freeItem;
pub const nowMs = app_draw.nowMs;
pub const rounded = app_draw.rounded;
const IconRaster = app_draw.IconRaster;
const NameCache = app_draw.NameCache;
pub const label = app_draw.label;
pub const Icon = struct {
    item: watcher.Item,
    cell: grid.Cell,
    selected: bool = false,

    born: i64,
    removed: ?i64 = null,
    hover_amount: f64 = 0,
    selection_amount: f64 = 0,
    name_cache: NameCache = .{},
    raster: IconRaster = .{},

    pub fn replaceItem(self: *Icon, item: watcher.Item) void {
        // Worker snapshots are immutable. A replacement can change the icon
        // pixels or fallback monogram even while rename shows the same text.
        self.raster.deinit();
        freeItem(self.item);
        self.item = item;
    }
};
pub const App = struct {
    worker: *watcher.Worker,
    host: Host = .none,
    /// Embedded hosts present prompts above windows in a separate scene layer.
    separate_overlays: bool = false,
    /// The embedded desktop layers zone wallpapers between the background and icons.
    separate_wallpaper: bool = false,
    wallpaper: ?@import("wallpaper.zig").Image = null,
    /// Bumped whenever `wallpaper` changes to a different image.
    wallpaper_revision: u64 = 0,
    wallpaper_status: @import("native_wallpaper.zig").Status = .{},
    /// Bumped whenever `wallpaper_status` says something else.
    wallpaper_status_revision: u64 = 0,
    notes: @import("notes.zig").Board = .{},
    icon_only: bool = false,
    /// `bottom_exclusion` from the desktop config, which beats the host's.
    bottom_config: ?i32 = null,
    icons: std.ArrayList(Icon) = .empty,
    show_home: bool = true,
    show_trash: bool = true,
    show_mounted_volumes: bool = false,
    hidden_builtins: system_icons.Hidden = .initFill(null),
    /// Borrowed from the icon cache and refreshed with the worker snapshot.
    new_folder_icon: ?@import("../icon_cache.zig").Entry = null,
    new_file_icon: ?@import("../icon_cache.zig").Entry = null,
    geometry: grid.Grid = .{ .w = 1280, .h = 720 },
    x: f64 = 0,
    y: f64 = 0,
    pointer_present: bool = false,
    down_x: f64 = 0,
    down_y: f64 = 0,
    down_at: i64 = 0,
    hover: ?usize = null,
    pressed: ?usize = null,
    down_ctrl: bool = false,
    dragging: bool = false,
    folder_dwell: @import("ui").folder_dwell = .{},
    drag_hand: @import("../ui/drag_preview.zig").Hand = .right,
    rubber: bool = false,
    ctrl: bool = false,
    shift: bool = false,
    rename_editor: rename.Editor = .{},
    /// What an input method is composing in the focused text field.
    preedit: @import("ui").input.Preedit = .{},
    ime_generation: u64 = 0,
    last_click: i64 = 0,
    last_icon: ?usize = null,
    menu: bool = false,
    menu_selected: usize = 0,
    menu_layout: Menu = .{},
    menu_glide: @import("ui").menu_glide.Glide = .{},
    menu_icon: ?usize = null,
    menu_cell: grid.Cell = .{},
    menu_origin: struct { x: i32 = 0, y: i32 = 0 } = .{},
    menu_page: Menu.Page = .background,
    menu_x: i32 = 0,
    menu_y: i32 = 0,
    edit: enum { none, rename, folder, file, trash, trash_properties, volume_properties, properties, add_app, open_with } = .none,
    deletion: deletion.State = .{},
    /// The Trash's Properties window, the one Files shows too.
    trash_card: ?trash_properties.State = null,
    volume_card: ?volume_properties.State = null,
    volume_card_target: ?@import("mounted_volumes.zig").Target = null,
    volume_card_token: u64 = 0,
    properties_dialog: @import("app_properties.zig").Dialog = .{},
    catalog: []const @import("../start_menu/applications.zig").AppEntry = &.{},
    catalog_published: bool = false,
    applications: ?@import("../files/open_with.zig").State = null,
    open_with_token: u64 = 0,
    open_with_pending: bool = false,
    open_with_launch_pending: bool = false,
    open_with_error: [256]u8 = undefined,
    open_with_error_len: usize = 0,
    picker_theme: @import("../icon_theme.zig").Config = .{ .theme_name = "", .base_dirs = &.{} },
    picker_scale: f32 = 1,
    menu_labels: [8][]const u8 = undefined,
    last_tick: i64 = 0,
    last_tick_active: bool = false,
    edit_text: std.ArrayList(u8) = .empty,
    launching_until: i64 = 0,
    /// Last cursor asked of the host.
    cursor: host_mod.Cursor = .normal,
    /// Identifies the launch the busy state waits for; stale worker reports
    /// for earlier launches carry an older token.
    launch_token: u64 = 0,
    launch_after_id: u64 = 0,
    launched: ?watcher.Launched = null,
    dirty: bool = true,
    damage: Damage = .{},
    presented_selection: ?grid.Rect = null,
    /// The selection band's raster during one `paint`.
    band: ?*c.cairo_pattern_t = null,
    clipboard: std.ArrayList([]const u8) = .empty,
    cut: bool = false,
    /// Drop points waiting for what a file operation created
    /// (`app_transfer.zig`).
    /// Ctrl+press landed on a selected icon: unselect it if the button comes
    /// up without a drag (`app_pointer.zig`).
    ctrl_unselect: bool = false,
    placements: std.ArrayList(@import("app_transfer.zig").Placement) = .empty,
    pub fn invalidate(self: *App) void {
        self.dirty = true;
        self.damage.all();
    }
    pub fn prepareDamage(self: *App) void {
        // Pointer events may arrive much faster than the output refreshes.
        // Intermediate rubberbands were never displayed and need no damage.
        self.damage.rubberband(self.presented_selection, if (self.rubber) self.selectionRect() else null);
    }
    pub fn themeChanged(self: *App) void {
        self.notes.invalidate();
        for (self.icons.items) |*icon| {
            icon.raster.deinit();
            icon.name_cache.deinit();
        }
        self.invalidate();
    }

    pub fn presented(self: *App) void {
        self.presented_selection = if (self.rubber) self.selectionRect() else null;
        self.damage.clear();
        self.dirty = false;
    }
    pub fn damageRect(self: *App, rect: grid.Rect) void {
        self.dirty = true;
        self.damage.add(rect);
    }
    pub fn damageIcon(self: *App, index: usize) void {
        if (index >= self.icons.items.len) return;
        self.damageRect(self.iconRect(index));
    }
    pub fn iconRect(self: *App, index: usize) grid.Rect {
        var cell = self.geometry.rect(self.icons.items[index].cell);
        if (self.dragging and self.pressed == index) {
            cell.x = @intFromFloat(self.x - @as(f64, @floatFromInt(cell.w)) / 2);
            cell.y = @intFromFloat(self.y - 40);
        }
        return cell;
    }
    /// Shared membership for the preview and the Trash operation.
    pub fn dragMember(self: *const App, index: usize) bool {
        const source = self.pressed orelse return false;
        if (source >= self.icons.items.len or index >= self.icons.items.len) return false;
        const grabbed = self.icons.items[source];
        const candidate = self.icons.items[index];
        if (grabbed.removed != null or !grabbed.item.isFile() or
            candidate.removed != null or !candidate.item.isFile()) return false;
        return index == source or (grabbed.selected and candidate.selected);
    }

    pub fn damageDrag(self: *App) void {
        if (!self.dragging) return;
        if (self.pressed) |i| self.damageIcon(i);
        self.damageRect(damage_mod.expand(self.geometry.rect(self.geometry.snap(self.x, self.y)), 1));
    }
    pub fn deinit(self: *App) void {
        self.folder_dwell.clear(a);
        @import("notes.zig").deinit(self);
        self.properties_dialog.close();
        app_transfer.deinitPlacements(self);
        self.closePicker();
        self.closeTrashCard();
        self.closeVolumeCard();
        self.deletion.deinit();
        self.rename_editor.deinit();
        if (self.wallpaper) |wallpaper| a.free(wallpaper.pixels);
        self.wallpaper_status.free(a);
        for (self.icons.items) |*icon| {
            icon.name_cache.deinit();
            icon.raster.deinit();
            freeItem(icon.item);
        }
        self.icons.deinit(a);
        system_icons.deinit(self);
        self.edit_text.deinit(a);
        for (self.clipboard.items) |item| a.free(item);
        self.clipboard.deinit(a);
    }
    /// Result acceptance is tied to the current picker request, not merely its
    /// numeric token. A dismissed picker must never consume late work.
    pub fn acceptsOpenWithDiscovery(self: *const App, token: u64) bool {
        return self.edit == .open_with and self.open_with_pending and token == self.open_with_token;
    }

    pub fn acceptsOpenWithLaunch(self: *const App, token: u64) bool {
        return self.edit == .open_with and self.open_with_launch_pending and token == self.open_with_token;
    }

    /// Both ordinary desktop opens and Open With use this single sequence.
    /// Zero is reserved for untracked launches.
    pub fn nextLaunchToken(self: *App) u64 {
        self.launch_token +%= 1;
        if (self.launch_token == 0) self.launch_token = 1;
        return self.launch_token;
    }

    pub fn acceptsVolumeCapacity(self: *const App, result: watcher.VolumeCapacityResult) bool {
        return self.edit == .volume_properties and result.token == self.volume_card_token and
            self.volume_card_target != null and std.meta.eql(self.volume_card_target.?, result.target);
    }

    /// The native desktop's own (`status`) stays when nothing took its place,
    /// like the compositor's in Classic. The desktop's local one goes.
    pub fn takeWallpaper(self: *App, next: ?@import("wallpaper.zig").Image, status: ?@import("native_wallpaper.zig").Status) void {
        // Every rescan reloads the wallpaper; only a different image counts
        // as a change for hosts that draw it elsewhere too.
        var kept = next == null and status != null;
        if (!kept and !sameImage(self.wallpaper, next)) swap: {
            const owned: ?@import("wallpaper.zig").Image = if (next) |image| .{
                .pixels = a.dupe(u32, image.pixels) catch {
                    kept = true;
                    break :swap;
                },
                .w = image.w,
                .h = image.h,
                .mode = image.mode,
            } else null;
            if (self.wallpaper) |old| a.free(old.pixels);
            self.wallpaper = owned;
            self.wallpaper_revision +%= 1;
        }
        // Two files can hold the same picture, so this is no part of the image.
        const told = status orelse return;
        var now = told.copy(a);
        const before = self.wallpaper_status;
        if (kept) {
            if (now.loaded) |path| a.free(path);
            now.loaded = before.loaded;
            now.failed = true;
            now.kept = true;
        }
        if (!now.eql(before)) self.wallpaper_status_revision +%= 1;
        var gone = before;
        if (kept) gone.loaded = null;
        gone.free(a);
        self.wallpaper_status = now;
    }

    pub fn sync(self: *App) void {
        if (self.worker.takeVolumeCapacityResult()) |result| {
            if (self.acceptsVolumeCapacity(result)) {
                if (self.volume_card) |*card| {
                    card.accept(result.filesystemType(), result.capacity, result.failure);
                    self.invalidate();
                }
            }
        }
        if (self.worker.takeOpenWithResult()) |result_value| {
            var result = result_value;
            defer result.deinit();
            if (self.acceptsOpenWithDiscovery(result.token)) {
                self.open_with_pending = false;
                if (result.apps) |apps| {
                    self.applications = @import("../files/open_with.zig").State.fromApplications(apps);
                    result.apps = null;
                    self.open_with_error_len = 0;
                } else {
                    var message: [1024]u8 = undefined;
                    self.notify("{s}", .{@import("i18n").fmt(&message, @import("i18n").tr("Could not load applications: {error}"), .{ .@"error" = result.errorText() }) catch @import("i18n").tr("Could not load applications")});
                    self.edit = .none;
                }
                self.invalidate();
            }
        }
        if (self.worker.takeOpenWithLaunchResult()) |result| {
            if (self.acceptsOpenWithLaunch(result.token)) {
                self.open_with_launch_pending = false;
                if (result.opened()) {
                    if (result.default_failed) self.notify("{s}", .{@import("i18n").tr("Opened, but could not save the default app")});
                    self.closePicker();
                    self.edit = .none;
                } else {
                    if (self.launch_token == result.token) self.endLaunch();
                    const message = result.errorText();
                    self.open_with_error_len = @min(message.len, self.open_with_error.len);
                    @memcpy(self.open_with_error[0..self.open_with_error_len], message[0..self.open_with_error_len]);
                    if (self.applications) |*picker| picker.message = self.open_with_error[0..self.open_with_error_len];
                }
                self.invalidate();
            }
        }
        @import("notes.zig").load(self);
        const snap = self.worker.take() orelse return;
        defer snap.destroy();
        const now = nowMs();
        self.takeWallpaper(snap.wallpaper, snap.wallpaper_status);
        self.bottom_config = snap.bottom;
        self.refreshBottom();
        self.icon_only = snap.icon_only;
        self.new_file_icon = snap.new_file_icon;
        self.new_folder_icon = snap.new_folder_icon;
        self.catalog = snap.catalog;
        self.catalog_published = snap.catalog_published;
        if (self.edit == .add_app) {
            if (self.applications) |*picker| picker.shortcut_catalog = self.catalog;
        }
        if (self.syncIcons(snap.items, now)) self.persist();
    }

    pub fn syncIcons(self: *App, items: []const watcher.Item, now: i64) bool {
        for (self.icons.items) |*icon| {
            if (!icon.item.isFile()) continue;
            var found = false;
            for (items) |item| if (item.isFile() and std.mem.eql(u8, item.path, icon.item.path)) {
                found = true;
                break;
            };
            if (!found and icon.removed == null) {
                icon.removed = now;
                if (self.edit == .rename and icon.selected) self.edit = .none;
            }
        }
        var layout_changed = false;
        for (items) |item| {
            if (item.volume != null) continue;
            if (item.builtin != .none) {
                system_icons.update(self, item);
                continue;
            }
            var found = false;
            for (self.icons.items) |*icon| {
                if (!icon.item.isFile()) continue;
                const same_path = std.mem.eql(u8, item.path, icon.item.path);
                const renamed = icon.removed != null and item.inode != 0 and item.inode == icon.item.inode and item.device == icon.item.device;
                if (!same_path and !renamed) continue;
                const owned = copyItem(item) catch continue;
                if (!same_path) layout_changed = true;
                icon.replaceItem(owned);
                icon.removed = null;
                found = true;
                break;
            }
            if (found) continue;
            const cell = if (item.cell) |pos| if (self.valid(pos) and !self.occupied(pos, null)) pos else self.firstEmpty() else self.firstEmpty();
            const owned = copyItem(item) catch continue;
            self.icons.append(a, .{ .item = owned, .cell = cell, .born = now }) catch {
                freeItem(owned);
                continue;
            };
            layout_changed = true;
        }
        system_icons.reconcile(self, now);
        mounted_icons.sync(self, items, now);
        self.syncCursor();
        self.invalidate();
        return layout_changed;
    }

    pub const setIconVisibility = system_icons.setVisibility;
    pub const rememberSystemPosition = system_icons.rememberPosition;

    pub fn setMountedVolumes(self: *App, enabled: bool) bool {
        if (self.show_mounted_volumes == enabled) return false;
        self.show_mounted_volumes = enabled;
        if (!enabled) mounted_icons.sync(self, &.{}, nowMs());
        self.worker.setMountedVolumes(enabled);
        self.syncCursor();
        self.invalidate();
        return true;
    }
    // app_layout.zig
    pub const refreshBottom = app_layout.refreshBottom;
    pub const defaultCell = app_layout.defaultCell;
    pub const valid = app_layout.valid;
    pub const occupied = app_layout.occupied;
    pub const firstEmpty = app_layout.firstEmpty;
    pub const resize = app_layout.resize;
    pub const hit = app_layout.hit;
    pub const renameGeometry = app_layout.renameGeometry;
    pub const newFileCell = app_layout.newFileCell;

    pub fn editingName(self: *const App) bool {
        return self.edit == .rename or self.edit == .file or self.edit == .folder;
    }

    // app_text_field.zig
    pub const focusedTextField = app_text_field.focusedTextField;
    pub const textFieldItem = app_text_field.textFieldItem;
    pub const pickerHeight = app_text_field.pickerHeight;
    pub const insertComposed = app_text_field.insertComposed;
    pub const setPreedit = app_text_field.setPreedit;
    pub const textFieldCaret = app_text_field.textFieldCaret;

    // app_pointer.zig
    pub const motion = app_pointer.motion;
    pub const pointerMotion = app_pointer.pointerMotion;
    pub const leave = app_pointer.leave;
    pub const selectionRect = app_pointer.selectionRect;
    pub const deselect = app_pointer.deselect;
    pub const button = app_pointer.button;
    pub const pointerButton = app_pointer.pointerButton;
    pub const openSelected = app_pointer.openSelected;
    pub const beginLaunch = app_pointer.beginLaunch;
    pub const endLaunch = app_pointer.endLaunch;
    pub const wantedCursor = app_pointer.wantedCursor;
    pub const syncCursor = app_pointer.syncCursor;
    pub const updateLaunch = app_pointer.updateLaunch;

    // app_keyboard.zig
    pub const keyboardLeft = app_keyboard.keyboardLeft;

    pub fn persist(self: *App) void {
        const data = self.encodePositions() catch return;
        defer a.free(data);
        self.worker.enqueue(.{ .kind = .save, .path = "", .value = data });
    }

    pub fn encodePositions(self: *const App) ![]const u8 {
        var positions: std.ArrayList(config.Position) = .empty;
        defer positions.deinit(a);
        for (self.icons.items) |icon| {
            if (icon.removed != null) continue;
            if (icon.item.volume) |volume| {
                if (volume.layout_key.len != 0) if (icon.item.cell) |saved| {
                    try positions.append(a, .{ .key = .{ .volume = volume.layout_key }, .cell = saved });
                };
            } else if (icon.item.builtin == .none) {
                try positions.append(a, .{ .key = .{ .file = icon.item.path }, .cell = icon.cell });
            } else if (icon.item.cell) |saved| {
                try positions.append(a, .{ .key = .{ .builtin = icon.item.builtin }, .cell = saved });
            }
        }
        for (watcher.Builtin.fixed) |kind| {
            const item = self.hidden_builtins.get(kind) orelse continue;
            if (item.cell) |saved| try positions.append(a, .{ .key = .{ .builtin = kind }, .cell = saved });
        }
        return config.encode(a, positions.items);
    }
    // app_keyboard.zig
    pub const keyRepeats = app_keyboard.keyRepeats;
    pub const key = app_keyboard.key;

    // app_actions.zig
    pub const copy = app_actions.copy;
    pub const paste = app_actions.paste;
    pub const pasteLocal = app_transfer.pasteLocal;
    pub const dropDragged = app_transfer.dropDragged;
    pub const takeDrag = app_transfer.takeDrag;
    pub const dropSnapshot = app_transfer.dropSnapshot;
    pub const paintDragImage = @import("app_paint.zig").paintDragImage;
    pub const stepTransfers = app_transfer.stepTransfers;
    pub const menuBuiltin = app_actions.menuBuiltin;
    pub const menuLabels = app_actions.menuLabels;
    pub const menuIcon = app_actions.menuIcon;
    pub const menuHint = app_actions.menuHint;
    pub const untrustedLauncher = app_actions.untrustedLauncher;
    pub const menuAction = app_actions.menuAction;
    pub const closePicker = app_actions.closePicker;
    pub const pickerAction = app_actions.pickerAction;
    pub const beginEdit = app_actions.beginEdit;
    pub const deleteAction = app_actions.deleteAction;
    pub const beginTrashProperties = app_actions.beginTrashProperties;
    pub const propertiesAction = app_actions.propertiesAction;
    pub const trashPropertiesAction = app_actions.trashPropertiesAction;
    pub const closeTrashCard = app_actions.closeTrashCard;
    pub const beginVolumeProperties = app_actions.beginVolumeProperties;
    pub const closeVolumeCard = app_actions.closeVolumeCard;
    pub const volumePropertiesAction = app_actions.volumePropertiesAction;
    pub const finishEdit = app_actions.finishEdit;

    // app_paint.zig
    pub const rasterBand = app_paint.rasterBand;
    pub const drawBand = app_paint.drawBand;

    /// When the app next needs a tick without input: a note save or a
    /// press becoming a drag. Past the drag threshold, motion drives the rest.
    pub fn nextDeadline(self: *const App, now: i64) ?i64 {
        var deadline = self.notes.save_at;
        if (self.pressed != null and !self.dragging and now < self.down_at + 150) {
            const drag_at = self.down_at + 150;
            deadline = if (deadline) |at| @min(at, drag_at) else drag_at;
        }
        return deadline;
    }
    pub fn notify(self: *App, comptime format: []const u8, args: anytype) void {
        const message = std.fmt.allocPrint(a, format, args) catch |err| {
            std.log.err("desktop notification format: {}", .{err});
            return;
        };
        defer a.free(message);
        self.host.notify(message);
    }
    pub fn tick(self: *App) bool {
        const now = nowMs();
        if (self.notes.save_at) |at| if (now >= at) @import("notes.zig").flush(self);
        if (self.trash_card) |*card| {
            if (card.poll()) self.invalidate();
            if (self.edit != .trash_properties and card.task == null) self.closeTrashCard();
        }
        var notifications = self.worker.takeNotifications();
        defer notifications.deinit(std.heap.c_allocator);
        for (notifications.messages.items) |message| self.host.notify(message);
        self.updateLaunch(now);
        self.stepTransfers(now);
        var active = app_pointer.stepPromptButtons(self, now) or now < self.launching_until;
        if (self.pressed != null and !self.dragging and now - self.down_at >= 150 and (@abs(self.x - self.down_x) > 4 or @abs(self.y - self.down_y) > 4)) {
            self.damageIcon(self.pressed.?);
            self.dragging = true;
            self.damageDrag();
        }
        const previous_tick = self.last_tick;
        // The event loop sleeps while nothing animates, so the first step
        // after a quiet stretch is one frame, not the whole idle gap (which
        // would jump a new hover straight to its end).
        const step_ms = if (self.last_tick_active) now - previous_tick else @min(now - previous_tick, 16);
        const delta = std.math.clamp(@as(f64, @floatFromInt(step_ms)) / 150.0, 0, 1);
        self.last_tick = now;
        for (self.icons.items, 0..) |*icon, index| {
            const target_hover: f64 = if (self.hover == index) 1 else 0;
            const target_selection: f64 = if (icon.selected) 1 else 0;
            const previous_hover = icon.hover_amount;
            const previous_selection = icon.selection_amount;
            icon.hover_amount += std.math.clamp(target_hover - icon.hover_amount, -delta, delta);
            icon.selection_amount += std.math.clamp(target_selection - icon.selection_amount, -delta, delta);
            if (previous_hover != icon.hover_amount or previous_selection != icon.selection_amount or (now < self.launching_until and icon.selected)) self.damageIcon(index);
            if (icon.hover_amount != target_hover or icon.selection_amount != target_selection) active = true;
        }
        var i: usize = 0;
        while (i < self.icons.items.len) {
            const icons = self.icons.items[i];
            if (icons.removed) |removed_value| {
                if (now - removed_value >= 150) {
                    var removed = self.icons.orderedRemove(i);
                    removed.name_cache.deinit();
                    removed.raster.deinit();
                    freeItem(removed.item);
                    self.hover = null;
                    self.pressed = null;
                    self.dragging = false;
                    self.down_ctrl = false;
                    self.last_icon = null;
                    if (self.menu_icon != null) self.menu = false;
                    self.invalidate();
                    self.persist();
                    continue;
                }
                active = true;
                self.damageIcon(i);
            } else if (previous_tick - icons.born < 200) {
                active = now - icons.born < 200 or active;
                self.damageIcon(i);
            }
            i += 1;
        }
        active = app_paint.stepMenu(self, now) or active;
        self.last_tick_active = active;
        return active;
    }
    // app_paint.zig
    pub const paint = app_paint.paint;
    pub const paintAt = app_paint.paintAt;
    pub const paintRect = app_paint.paintRect;
    pub const render = app_paint.render;
    pub const promptRect = app_paint.promptRect;
    pub const overlayRect = app_paint.overlayRect;
    pub const paintOverlay = app_paint.paintOverlay;
};

test {
    _ = @import("app_tests.zig");
    _ = @import("volume_capacity.zig");
    _ = @import("volume_properties.zig");
}
