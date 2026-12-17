//! Files sidebar rows: Places, pins and devices, their drops and actions.

const std = @import("std");
const io_thread_guard = @import("io_thread_guard.zig");
const i18n = @import("i18n");
const tr = i18n.tr;
const App = @import("app.zig").App;
const c = @import("c_gfx");
const platform = @import("platform");
const recent = @import("recent.zig");
const volumes_mod = @import("../storage/volumes.zig");
const header = @import("header.zig");
const pins_mod = @import("pins.zig");
const pins_store = @import("pins_store.zig");
const app_requests = @import("app_requests.zig");
const places_start = App.places_start;
const pin_base = App.pin_base;
const Row = App.Row;

pub fn deviceBase(self: *const App) usize {
    return pin_base + self.pins.items.items.len;
}

pub fn rowCount(self: *const App) usize {
    return self.deviceBase() + self.device_list.items.len;
}

pub fn rowKind(self: *const App, index: usize) Row {
    if (index < pin_base) return .{ .builtin = index };
    if (index < self.deviceBase()) return .{ .pin = index - pin_base };
    return .{ .device = index - self.deviceBase() };
}

pub fn pinIndex(self: *const App, index: usize) ?usize {
    return switch (self.rowKind(index)) {
        .pin => |j| j,
        else => null,
    };
}

pub fn isDeviceRow(self: *const App, index: usize) bool {
    return switch (self.rowKind(index)) {
        .device => true,
        else => false,
    };
}

pub fn placeStep(self: *App) i32 {
    return if (self.place_px >= 0) self.place_px else self.placeTargetStep();
}

// Fill each row's pitch, centered on the existing icon and label, so adjacent
// entries share a hit boundary instead of briefly fading out between rows.
pub fn placeRect(self: *App, index: usize) header.Rect {
    const height = self.placeStep();
    return .{
        .x = 10,
        .y = @floatFromInt(self.placeY(index) - @divTrunc(height - 30, 2)),
        .w = @floatFromInt(self.sidebarWidth() - 20 - (if (self.sidebarScrollbar() != null) self.scrollbarGutter() else @as(i32, 0))),
        .h = @floatFromInt(height),
    };
}

pub fn placePinnable(index: usize) bool {
    return index >= places_start and index < pin_base;
}

pub fn placeVisible(self: *App, index: usize) bool {
    return switch (self.rowKind(index)) {
        .builtin => if (index == 2 and !self.recentAvailable()) false else !placePinnable(index) or (!self.pins.versioned and self.unpinned_places & (@as(u8, 1) << @as(u3, @intCast(index - places_start))) == 0),
        .pin => true,
        .device => |k| k < self.device_list.items.len,
    };
}

pub fn openPlace(self: *App, index: usize) void {
    if (index == 2) {
        self.navigate(recent.location);
        self.focus = .file_view;
        return;
    }
    switch (self.rowKind(index)) {
        .device => |k| {
            self.activateDevice(k);
            return;
        },
        .pin => |j| {
            self.openPin(j);
            return;
        },
        else => {},
    }
    var buf: [4096]u8 = undefined;
    if (self.placePath(index, &buf)) |path| {
        // The Trash folder may not exist yet: the service makes it first.
        if (index == 1) {
            const owned = self.allocator.dupe(u8, path) catch return;
            _ = app_requests.send(self, .{ .make_directory = .{ .path = path } }, .{ .open_trash = .{ .path = owned, .navigation = self.navigation_count } });
        } else self.navigate(path);
    }
    self.focus = .file_view;
}

pub fn openPlaceWindow(self: *App, index: usize) void {
    if (self.chooser != null) return;
    var buf: [4096]u8 = undefined;
    const path = if (self.deviceAt(index)) |volume|
        volume.mount orelse return
    else
        self.placePath(index, &buf) orelse return;
    if (recent.isLocation(path)) return self.openPlaceWindowNow(path);
    // Only a folder opens: the service makes the Trash folder, or looks.
    const owned = self.allocator.dupe(u8, path) catch return;
    const request: @import("io_requests.zig").Request = if (index == 1)
        .{ .make_directory = .{ .path = path } }
    else
        .{ .path_kinds = .{ .paths = &.{path} } };
    _ = app_requests.send(self, request, .{ .place_window = .{ .path = owned } });
}

/// Opens a Files process on `path`, which was checked to be a folder.
pub fn openPlaceWindowNow(self: *App, path: []const u8) void {
    var exe: [platform.exe.max_path]u8 = undefined;
    const executable: []const u8 = platform.exe.path(&exe) orelse "rediwm-files";
    var child = std.process.spawn(self.io, .{
        .argv = &.{ executable, path },
    }) catch {
        self.setStatusNotice(tr("Could not open new window"), true);
        return;
    };
    self.children.add(self.allocator, child.id.?) catch {
        child.kill(self.io);
        self.setStatusNotice(tr("Could not open new window"), true);
    };
}

/// A new Files window on `path`. The event loop opens it in this process, beside
/// this one, so that tabs can move between them.
pub fn openWindowAt(self: *App, path: []const u8) void {
    if (self.chooser != null or self.new_window != null) return;
    self.new_window = self.allocator.dupe(u8, path) catch {
        self.setStatusNotice(tr("Could not open new window"), true);
        return;
    };
}

/// A click on a pin: a folder is browsed, a file opened as a double-click
/// would (a file chooser browses the folder holding it instead). The service
/// looks at the target first: pins come and go with removable drives.
pub fn openPin(self: *App, j: usize) void {
    if (j >= self.pins.items.items.len) return;
    const path = self.pins.items.items[j].path;
    self.focus = .file_view;
    const owned = self.allocator.dupe(u8, path) catch return;
    _ = app_requests.send(self, .{ .path_kinds = .{ .paths = &.{path} } }, .{ .open_pin = .{ .path = owned } });
}

pub fn openPinNow(self: *App, path: []const u8, kind: pins_mod.Kind) void {
    switch (kind) {
        .dir => self.navigate(path),
        .file => {
            if (self.chooser != null) {
                self.navigate(std.fs.path.dirname(path) orelse "/");
            } else {
                _ = self.openFile(path);
            }
        },
        .missing => {
            var buf: [160]u8 = undefined;
            const name = std.fs.path.basename(path);
            self.setStatusNotice(i18n.fmt(&buf, tr("{name} is no longer there"), .{ .name = if (name.len > 0) name else path }) catch tr("Not found"), true);
            self.invalidate();
        },
    }
}

/// Records what a pin's target is now. Whether it changed.
pub fn setPinKind(self: *App, path: []const u8, kind: pins_mod.Kind) bool {
    const index = self.pins.find(path) orelse return false;
    const pin = &self.pins.items.items[index];
    if (pin.kind == kind) return false;
    pin.kind = kind;
    if (self.menu == .sidebar and self.menu_place == pin_base + index) self.dismissMenu();
    return true;
}

pub fn placeAt(self: *App, x: f64, y: f64) ?usize {
    // The queue replaced the sidebar rows, and the player section sits below
    // the viewport: neither region answers place clicks.
    if (@import("app_audio_playlist.zig").mode(self)) return null;
    const viewport = self.sidebarViewport();
    if (x < 0 or x >= viewport.w or
        y < viewport.y or y >= viewport.y + viewport.h) return null;
    if (self.sidebarScrollbar()) |bar| {
        if (bar.overTrack(@floatCast(x), @floatCast(y))) return null;
    }
    if (self.sidebarBodyY(.places, x, y)) |body_y| {
        for (0..self.deviceBase()) |i| {
            if (!self.placeVisible(i)) continue;
            const row = self.placeRect(i);
            if (body_y >= row.y and body_y < row.y + row.h) return i;
        }
    }
    if (self.sidebarBodyY(.disks, x, y)) |body_y| {
        for (self.deviceBase()..self.rowCount()) |i| {
            if (!self.placeVisible(i)) continue;
            const row = self.placeRect(i);
            if (body_y >= row.y and body_y < row.y + row.h) return i;
        }
    }
    return null;
}

/// Whether place `index` is the folder being shown; a device also when the
/// folder is inside it.
pub fn placeActive(self: *App, index: usize) bool {
    if (self.deviceAt(index)) |volume| {
        const mount = volume.mount orelse return false;
        return volumes_mod.contains(mount, self.history.current);
    }
    var buf: [4096]u8 = undefined;
    const path = self.placePath(index, &buf) orelse return false;
    return std.mem.eql(u8, path, self.history.current);
}

pub fn deviceAt(self: *App, index: usize) ?*const volumes_mod.Volume {
    return switch (self.rowKind(index)) {
        .device => |k| if (k < self.device_list.items.len) &self.device_list.items[k] else null,
        else => null,
    };
}

/// Drives body origin in the legacy sidebar coordinate space.
pub fn deviceBodyOrigin(self: *App) i32 {
    return self.pinRowY(self.pins.items.items.len) + 12;
}

/// Height of the Drives card, including its header and symmetric insets.
pub fn deviceBlock(self: *App) i32 {
    const count: i32 = @intCast(self.device_list.items.len);
    const header_height = @import("app_model.zig").SidebarLayout.header_height;
    if (count == 0) return header_height;

    const step = self.placeStep();
    const source_top = self.deviceBodyOrigin();
    const first_row_top = self.placeY(self.deviceBase()) -
        @divTrunc(step - 30, 2);
    const inset = @max(0, first_row_top - source_top);
    return header_height + count * step + 2 * inset;
}

/// The eject button at a mounted device row's right edge.
pub fn ejectRect(self: *App, index: usize) header.Rect {
    const row = self.placeRect(index);
    // Leave room for the proximity glow between the button and the
    // sidebar's right-side scrollbar gutter.
    return .{ .x = row.x + row.w - 38, .y = row.y + (row.h - 26) / 2, .w = 26, .h = 26 };
}

/// The device whose eject button is at (`x`, `y`).
pub fn ejectAt(self: *App, x: f64, y: f64) ?usize {
    const index = self.placeAt(x, y) orelse return null;
    const volume = self.deviceAt(index) orelse return null;
    const body_y = self.sidebarBodyY(.disks, x, y) orelse return null;
    if (volume.mount == null or !self.ejectRect(index).contains(x, body_y)) return null;
    return index - self.deviceBase();
}

/// The y between pin rows `slot - 1` and `slot`: where the drop line sits.
pub fn pinBoundary(self: *App, slot: usize) f64 {
    return @floatFromInt(self.pinRowY(slot) - @divTrunc(self.placeStep() - 30, 2));
}

/// The gap among the pins where a drop at (`x`, `y`) would land, or null
/// off PLACES. Anywhere on the section snaps to the nearest gap, so the
/// first pin can be dropped without aiming at the strip under Projects.
pub fn pinSlotAt(self: *App, x: f64, y: f64) ?usize {
    if (self.dialog != null or self.menu != null) return null;
    // Hidden pins do not take drops while the queue shows.
    if (@import("app_audio_playlist.zig").mode(self)) return null;
    const viewport = self.sidebarViewport();
    if (x < 0 or x >= viewport.w) return null;
    if (y < viewport.y or y >= viewport.y + viewport.h) return null;
    if (self.sidebarScrollbar()) |bar| {
        if (x >= @as(f64, bar.track.x)) return null;
    }
    const body_y = self.sidebarBodyY(.places, x, y) orelse return null;
    const step: f64 = @floatFromInt(self.placeStep());
    const count = self.pins.items.items.len;
    const top: f64 = @floatFromInt(self.placeY(places_start) - 30);
    if (body_y < top or body_y >= self.pinBoundary(count) + 16) return null;
    const nearest = @round((body_y - self.pinBoundary(0)) / step);
    return @intFromFloat(std.math.clamp(nearest, 0, @as(f64, @floatFromInt(count))));
}

pub fn setPinDrop(self: *App, slot: ?usize) void {
    if (std.meta.eql(self.pin_drop, slot)) return;
    const card = self.sidebarLayout().cards[0];
    const translation: f64 = @floatFromInt(card.y + card.header_height - (self.contentTop() - self.sidebar_scroll));
    const area = self.sidebarViewport();
    for ([_]?usize{ self.pin_drop, slot }) |gap| {
        const at = gap orelse continue;
        self.damageHighlight(area, .{ .x = 0, .y = self.pinBoundary(at) + translation - 6, .w = area.w, .h = 12 }, null);
    }
    self.pin_drop = slot;
}

/// A drag is over the window at (`x`, `y`). True when a drop there pins.
pub fn dropMotion(self: *App, x: f64, y: f64) bool {
    const slot = if (!self.bookmarks_locked and self.chooser == null) self.pinSlotAt(x, y) else null;
    self.setPinDrop(slot);
    return slot != null;
}

/// Content drops use the folder under the pointer, or the displayed folder
/// on empty space. Archives, dialogs, and file choosers are not targets.
pub fn dropDirectoryAt(self: *App, x: f64, y: f64) ?[]const u8 {
    if (self.chooser != null or self.dialog != null or self.menu != null) return null;
    // The queue replaced the bookmarks: their rows are not drop targets,
    // but the file view keeps its folder drops.
    if (!@import("app_audio_playlist.zig").mode(self)) {
        if (self.bookmarkDropAt(x, y)) |index| return self.bookmarkDirectory(index);
    }
    // Sidebar destinations are real folders, but the archive itself is read-only.
    if (self.history.archive_len > 0) return null;
    if (x < @as(f64, @floatFromInt(self.sidebarWidth())) or x >= @as(f64, @floatFromInt(self.w - self.scrollbarGutter())) or
        y < @as(f64, @floatFromInt(self.viewTop())) or y >= @as(f64, @floatFromInt(self.contentBottom()))) return null;
    if (self.itemAt(x, y)) |idx| {
        const item = self.items.items[idx];
        if (!item.is_dir or item.missing or item.is_broken) return null;
        return item.path;
    }
    return if (self.isRecent()) null else self.history.current;
}

pub fn highlightDrop(self: *App, x: f64, y: f64, accepted: bool) void {
    const sidebar = if (accepted and !@import("app_audio_playlist.zig").mode(self)) self.bookmarkDropAt(x, y) else null;
    if (sidebar != self.sidebar_drop) {
        self.sidebar_drop = sidebar;
        self.invalidate();
    }
    const idx = if (accepted) self.itemAt(x, y) else null;
    if (self.folder_drop == idx) return;
    for ([_]?usize{ self.folder_drop, idx }) |index| if (index) |i| damageFolderDrop(self, i);
    self.folder_drop = idx;
}

pub fn damageFolderDrop(self: *App, index: usize) void {
    const per_row: usize = @intCast(self.columns());
    var rect = self.itemHighlight(.{ .col = @floatFromInt(index % per_row), .row = @floatFromInt(index / per_row) });
    rect.x -= 2;
    rect.y -= 2;
    rect.w += 4;
    rect.h += 4;
    self.addDamage(self.clipToViewport(rect));
}

pub fn dropLeave(self: *App) void {
    self.folder_dwell.clear(self.allocator);
    self.highlightDrop(0, 0, false);
    self.setPinDrop(null);
    self.setTrashDrop(false);
}

/// The drop happened: the gap it chose, with the line gone.
pub fn takePinDrop(self: *App) ?usize {
    const slot = self.pin_drop;
    self.setPinDrop(null);
    return slot;
}

/// A directory bookmark or Home. Trash and Recent have their own semantics.
pub fn bookmarkDirectory(self: *App, index: usize) ?[]const u8 {
    return switch (self.rowKind(index)) {
        .builtin => |i| if (i == 0) self.home_dir else null,
        .pin => |j| if (self.pins.items.items[j].kind == .dir) self.pins.items.items[j].path else null,
        .device => null,
    };
}

pub fn bookmarkDropAt(self: *App, x: f64, y: f64) ?usize {
    if (!self.bookmarks_locked) return null;
    const index = self.placeAt(x, y) orelse return null;
    return if (self.bookmarkDirectory(index) != null) index else null;
}

/// Path of the insertion anchor, or null for the gap after the last bookmark.
pub fn pinBefore(self: *App, slot: usize) ?[]const u8 {
    return if (slot < self.pins.items.items.len) self.pins.items.items[slot].path else null;
}

pub fn changeBookmarks(self: *App, change: pins_store.Change) bool {
    if (change != .load and (self.bookmarks_locked or self.chooser != null)) return false;
    const file = self.pins_path orelse return false;
    if (app_requests.waiting(self, .bookmarks)) {
        if (change != .load) self.setStatusNotice(tr("Busy, try again"), true);
        return false;
    }
    return app_requests.send(self, .{ .bookmarks = .{
        .file = file,
        .home = self.home_dir,
        .config_home = self.environ.getPosix("XDG_CONFIG_HOME"),
        .hidden = self.unpinned_places,
        .change = change,
    } }, .{ .bookmarks = change != .load });
}

pub fn pinDropped(self: *App, slot: usize, paths: []const []const u8) void {
    _ = self.changeBookmarks(.{ .add = .{ .paths = paths, .before = self.pinBefore(slot) } });
}

pub fn removePin(self: *App, j: usize) void {
    if (j >= self.pins.items.items.len) return;
    _ = self.changeBookmarks(.{ .remove = self.pins.items.items[j].path });
}

pub fn refreshPins(self: *App) void {
    _ = self.changeBookmarks(.load);
}

pub fn syncBookmarkGeneration(self: *App) void {
    const generation = pins_store.generation();
    if (self.bookmarks_generation == generation) return;
    if (self.changeBookmarks(.load)) self.bookmarks_generation = generation;
}

pub fn applyBookmarks(self: *App, result: anyerror!pins_store.Result, edited: bool) void {
    const value = result catch |err| {
        if (edited) self.setStatusNotice(switch (err) {
            error.Duplicate => tr("Already in Places"),
            error.Missing, error.Invalid => tr("Bookmark location is unavailable"),
            error.Full => tr("Places is full"),
            error.InvalidLabel => tr("Invalid bookmark label"),
            error.BookmarkChanged => tr("Places changed in another window"),
            else => tr("Could not save Places"),
        }, true);
        if (err == error.BookmarkChanged) self.refreshPins();
        return;
    };
    if (value.generation != pins_store.generation()) {
        self.refreshPins();
        return;
    }
    self.bookmarks_generation = value.generation;
    const old = self.pins.items.items;
    const updated = value.list.items.items;
    const rows_changed = changed: {
        if (self.pins.versioned != value.list.versioned or old.len != updated.len) break :changed true;
        for (old, updated) |before, after| {
            if (!std.mem.eql(u8, before.path, after.path)) break :changed true;
        }
        break :changed false;
    };
    if (!rows_changed) {
        for (old, updated) |before, after| {
            if (before.kind != after.kind or before.default_id != after.default_id or
                !std.mem.eql(u8, before.label orelse "", after.label orelse "")) break;
        } else return;
    }

    var fresh: pins_mod.List = .{ .versioned = value.list.versioned };
    defer fresh.deinit(self.allocator);
    for (updated, 0..) |pin, index| {
        fresh.insertStored(self.allocator, index, pin.path, pin.kind, pin.default_id) catch return;
        if (pin.label) |label| fresh.rename(self.allocator, pin.path, label) catch return;
    }
    if (rows_changed) {
        self.cancelBookmarkPress();
        self.setPinDrop(null);
        self.sidebar_drop = null;
    }
    std.mem.swap(pins_mod.List, &self.pins, &fresh);
    if (rows_changed) self.pinsChanged() else self.invalidate();
    if (value.added != 0) self.setStatusNotice(tr("Added to Places"), false);
}

/// Rows moved: nothing indexed by one may outlive this.
pub fn pinsChanged(self: *App) void {
    if (self.menu == .sidebar or self.menu == .device) self.dismissMenu();
    self.nav_hover = .{};
    self.clampSidebarScroll();
    self.invalidate();
}

pub fn toggleBookmarksLocked(self: *App) void {
    if (self.chooser != null) return;
    self.cancelBookmarkPress();
    self.dropLeave();
    self.bookmarks_locked = !self.bookmarks_locked;
    self.invalidate();
}

pub fn beginBookmarkPress(self: *App, index: usize, x: f64, y: f64) bool {
    if (self.bookmarks_locked or self.chooser != null) return false;
    const pin = self.pinIndex(index) orelse return false;
    self.bookmark_press = .{ .pin = pin, .x = x, .y = y };
    return true;
}

pub fn bookmarkMotion(self: *App, x: f64, y: f64) void {
    const press = if (self.bookmark_press) |*value| value else return;
    if (@abs(x - press.x) >= 6 or @abs(y - press.y) >= 6) press.dragging = true;
    if (press.dragging) self.setPinDrop(self.pinSlotAt(x, y));
}

pub fn endBookmarkPress(self: *App) bool {
    const press = self.bookmark_press orelse return false;
    self.cancelBookmarkPress();
    if (press.pin >= self.pins.items.items.len or self.bookmarks_locked) return true;
    const index = pin_base + press.pin;
    if (!press.dragging) {
        if (self.placeAt(self.mouse_x, self.mouse_y) == index) self.openPlace(index);
        return true;
    }
    const gap = self.pinSlotAt(self.mouse_x, self.mouse_y) orelse return true;
    if (gap == press.pin or gap == press.pin + 1) return true;
    _ = self.changeBookmarks(.{ .move = .{
        .path = self.pins.items.items[press.pin].path,
        .before = self.pinBefore(gap),
    } });
    return true;
}

pub fn cancelBookmarkPress(self: *App) void {
    if (self.bookmark_press == null) return;
    self.bookmark_press = null;
    self.setPinDrop(null);
}

/// What the sidebar and status line call a volume.
pub fn deviceLabel(volume: *const volumes_mod.Volume, buf: []u8) []const u8 {
    return volumes_mod.deviceLabel(volume.label, volume.size, buf);
}

/// Starts watching for volumes. Once, after the window exists.
pub fn startDevices(self: *App) void {
    if (self.devices != null or volumes_mod.disabled(self.environ)) return;
    self.devices = volumes_mod.Monitor.start();
}

/// Readable when `drainDevices` has news; -1 before `startDevices`.
pub fn devicesWakeFd(self: *const App) c_int {
    return if (self.devices) |monitor| monitor.wakeFd() else -1;
}

pub fn drainDevices(self: *App) void {
    const monitor = self.devices orelse return;
    // Clear first: anything that lands after is a wake for the next loop.
    monitor.clearWake();
    const changed = monitor.take(self.allocator, &self.device_list) catch false;
    if (changed) devicesChanged(self);
    while (monitor.nextResult()) |result| self.deviceResult(&result);
}

fn closeStorageIpc(self: *App) void {
    if (self.storage_ipc) |*connection| connection.deinit(self.allocator);
    self.storage_ipc = null;
}

fn storageFailure(self: *App) void {
    const ambiguous = if (self.storage_ipc) |connection| connection.phase == .operation and connection.offset != 0 else false;
    closeStorageIpc(self);
    if (self.device_op) |operation| self.allocator.free(operation.id);
    self.device_op = null;
    self.setStatusNotice(if (ambiguous) tr("Device operation outcome unknown") else tr("Could not start device operation"), true);
}

pub fn drainStorageIpc(self: *App, events: c_short) void {
    const connection = if (self.storage_ipc) |*value| value else return;
    if (@import("app.zig").nowMs() - connection.started > 310000) {
        storageFailure(self);
        return;
    }
    const operation = self.device_op orelse {
        closeStorageIpc(self);
        return;
    };
    if (events & c.POLLOUT != 0) connection.flush() catch {
        storageFailure(self);
        return;
    };
    if (events & (c.POLLIN | c.POLLHUP | c.POLLERR) != 0) {
        const event = connection.receive(self.allocator, operation.id, operation.unmount) catch {
            storageFailure(self);
            return;
        };
        switch (event) {
            .waiting => {
                if (events & (c.POLLHUP | c.POLLERR) != 0) storageFailure(self);
            },
            .unsupported => {
                closeStorageIpc(self);
                const monitor = self.devices orelse {
                    storageFailure(self);
                    return;
                };
                const accepted = if (operation.unmount) monitor.tryUnmount(operation.id) else monitor.tryMount(operation.id);
                if (!accepted) storageFailure(self);
            },
            .completed => |completion| {
                defer self.allocator.free(completion.path);
                defer self.allocator.free(completion.code);
                var result = std.mem.zeroes(volumes_mod.Result);
                if (completion.object.len >= result.object.len or completion.path.len >= result.path.len or completion.code.len >= result.code.len) {
                    storageFailure(self);
                    return;
                }
                @memcpy(result.object[0..completion.object.len], completion.object);
                @memcpy(result.path[0..completion.path.len], completion.path);
                @memcpy(result.code[0..completion.code.len], completion.code);
                result.unmount = @intFromBool(completion.unmount);
                result.ok = @intFromBool(completion.ok);
                closeStorageIpc(self);
                self.deviceResult(&result);
            },
        }
    } else if (events & c.POLLNVAL != 0) storageFailure(self);
}

pub fn devicesChanged(self: *App) void {
    // Row indices can move whenever the device list is replaced.
    if (self.menu == .device) self.dismissMenu();
    self.nav_hover = .{};
    self.clampSidebarScroll();
    self.invalidate();
}

pub fn startDeviceOp(self: *App, volume: *const volumes_mod.Volume, unmount: bool, open: bool) void {
    const monitor = self.devices orelse return;
    if (self.device_op != null) return;
    const id = self.allocator.dupe(u8, volume.id) catch return;
    const accepted = blk: {
        if (@import("builtin").os.tag != .linux) break :blk if (unmount) monitor.tryUnmount(id) else monitor.tryMount(id);
        const explicit = self.environ.getPosix("REDIWM_SOCKET");
        const path = explicit orelse path: {
            const runtime = self.environ.getPosix("XDG_RUNTIME_DIR") orelse break :blk if (unmount) monitor.tryUnmount(id) else monitor.tryMount(id);
            const display = self.environ.getPosix("WAYLAND_DISPLAY") orelse break :blk if (unmount) monitor.tryUnmount(id) else monitor.tryMount(id);
            break :path std.fmt.allocPrint(self.allocator, "{s}/rediwm-{s}.sock", .{ runtime, display }) catch break :blk false;
        };
        defer if (explicit == null) self.allocator.free(path);
        self.storage_ipc = @import("storage_ipc_client.zig").Connection.connect(self.allocator, path, id, unmount) catch |err| {
            if (err == error.SocketAbsent and explicit == null) break :blk if (unmount) monitor.tryUnmount(id) else monitor.tryMount(id);
            break :blk false;
        };
        self.storage_ipc.?.started = @import("app.zig").nowMs();
        break :blk true;
    };
    if (!accepted) {
        self.allocator.free(id);
        self.setStatusNotice(tr("Could not start device operation"), true);
        return;
    }
    self.device_op = .{ .id = id, .unmount = unmount, .open = open, .navigation = self.navigation_count };
    // Unmounting waits for pending writes, which can take a while.
    self.setStatusNotice(if (unmount) tr("Ejecting…") else tr("Mounting…"), false);
}

/// A click on a device row: browse it, mounting it first when it is not.
pub fn activateDevice(self: *App, k: usize) void {
    if (k >= self.device_list.items.len) return;
    const volume = &self.device_list.items[k];
    self.focus = .file_view;
    if (volume.mount) |mount| {
        self.navigate(mount);
    } else {
        self.startDeviceOp(volume, false, true);
    }
}

/// Unmounts a device. It stays listed, unmounted, while it is attached.
pub fn ejectDevice(self: *App, k: usize) void {
    if (k >= self.device_list.items.len) return;
    const volume = &self.device_list.items[k];
    const mount = volume.mount orelse return;
    if (self.device_op != null) return;
    // Any running service job may be using the volume, whichever window
    // started it.
    if (@import("app_service.zig").liveJobCount(self) > 0) {
        self.setStatusNotice(tr("Finish the running file operation first"), true);
        return;
    }
    // The window must not be what keeps the volume busy.
    if (volumes_mod.contains(mount, self.history.current)) self.home();
    self.startDeviceOp(volume, true, false);
}

pub fn deviceResult(self: *App, result: *const volumes_mod.Result) void {
    const device_op = self.device_op orelse return;
    if (device_op.unmount != (result.unmount != 0) or !std.mem.eql(u8, device_op.id, volumes_mod.resultId(result))) return;
    self.device_op = null;
    defer self.allocator.free(device_op.id);
    var label_buf: [96]u8 = undefined;
    const name = if (self.device_list.find(volumes_mod.resultId(result))) |volume| deviceLabel(volume, &label_buf) else tr("Device");
    var buf: [160]u8 = undefined;
    if (result.ok == 0) {
        self.setStatusNotice(volumes_mod.failureMessage(&buf, result, name), true);
    } else if (device_op.unmount) {
        self.setStatusNotice(i18n.fmt(&buf, tr("{name} can be safely removed"), .{ .name = name }) catch tr("Ejected"), false);
    } else if (device_op.open and device_op.navigation == self.navigation_count and volumes_mod.resultPath(result).len > 0) {
        self.navigate(volumes_mod.resultPath(result));
    } else {
        self.setStatusNotice(i18n.fmt(&buf, tr("{name} mounted"), .{ .name = name }) catch tr("Mounted"), false);
    }
}
