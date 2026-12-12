//! Home and Trash stay in the worker's snapshots across visibility changes.
//! Only visible items enter App.icons, where input and painting look for them.
const std = @import("std");
const App = @import("app.zig").App;
const draw = @import("app_draw.zig");
const watcher = @import("watcher.zig");
const Builtin = watcher.Builtin;
const a = std.heap.c_allocator;

pub const Hidden = std.EnumArray(Builtin, ?watcher.Item);

fn visibleIndex(self: *const App, kind: Builtin) ?usize {
    for (self.icons.items, 0..) |icon, index| {
        if (icon.item.builtin == kind) return index;
    }
    return null;
}

pub fn update(self: *App, item: watcher.Item) void {
    var owned = draw.copyItem(item) catch return;
    if (visibleIndex(self, item.builtin)) |index| {
        const icon = &self.icons.items[index];
        owned.cell = icon.item.cell;
        icon.replaceItem(owned);
        return;
    }
    const slot = self.hidden_builtins.getPtr(item.builtin);
    if (slot.*) |previous| {
        owned.cell = previous.cell;
        draw.freeItem(previous);
    }
    slot.* = owned;
}

fn enabled(self: *const App, kind: Builtin) bool {
    return switch (kind) {
        .home => self.show_home,
        .trash => self.show_trash,
        .none => unreachable,
    };
}

pub fn reconcile(self: *App, now: i64) void {
    for (Builtin.fixed) |kind| {
        if (!enabled(self, kind)) if (visibleIndex(self, kind)) |index| hide(self, kind, index);
    }
    for (Builtin.fixed) |kind| {
        if (!enabled(self, kind)) continue;
        const slot = self.hidden_builtins.getPtr(kind);
        const item = slot.* orelse continue;
        const default = self.defaultCell(kind);
        const preferred = item.cell orelse default;
        const cell = if (self.valid(preferred) and !self.occupied(preferred, null))
            preferred
        else if (self.valid(default) and !self.occupied(default, null))
            default
        else
            self.firstEmpty();
        const index: usize = if (kind == .trash and visibleIndex(self, .home) != null) 1 else 0;
        self.icons.insert(a, index, .{ .item = item, .cell = cell, .born = now }) catch continue;
        slot.* = null;
        for (iconReferences(self)) |reference| {
            if (reference.*) |old| if (old >= index) {
                reference.* = old + 1;
            };
        }
    }
}

fn hide(self: *App, kind: Builtin, index: usize) void {
    self.hidden_builtins.set(kind, detach(self, index));
    if (kind == .home and self.edit == .properties and self.properties_dialog.protected_home) {
        self.properties_dialog.close();
        self.edit = .none;
    }
    if (kind == .trash) {
        if (self.edit == .trash and self.deletion.empty_trash) {
            self.deletion.deinit();
            self.edit = .none;
        }
        // Close the overlay immediately. Tick cleans up the card when its
        // count returns, so toggling visibility never waits for that read.
        if (self.edit == .trash_properties) self.edit = .none;
    }
}

pub fn detach(self: *App, index: usize) watcher.Item {
    cancelRubber(self);
    var icon = self.icons.orderedRemove(index);
    icon.name_cache.deinit();
    icon.raster.deinit();
    if (self.pressed == index) {
        self.dragging = false;
        self.down_ctrl = false;
        self.ctrl_unselect = false;
    }
    if (self.menu_icon == index) {
        self.menu = false;
        self.menu_layout = .{};
        self.menu_glide.reset();
    }
    for (iconReferences(self)) |reference| {
        if (reference.*) |old| {
            if (old == index) reference.* = null else if (old > index) reference.* = old - 1;
        }
    }
    return icon.item;
}

fn iconReferences(self: *App) [4]*?usize {
    return .{ &self.hover, &self.pressed, &self.last_icon, &self.menu_icon };
}

pub fn cancelRubber(self: *App) void {
    if (self.rubber) {
        self.rubber = false;
        self.down_ctrl = false;
        self.ctrl_unselect = false;
    }
}

pub fn setVisibility(self: *App, home: bool, trash: bool) bool {
    if (self.show_home == home and self.show_trash == trash) return false;
    cancelRubber(self);
    self.show_home = home;
    self.show_trash = trash;
    reconcile(self, draw.nowMs());
    self.syncCursor();
    self.invalidate();
    return true;
}

pub fn rememberPosition(self: *App, index: usize) void {
    const icon = &self.icons.items[index];
    if (icon.item.volume != null) {
        icon.item.cell = icon.cell;
        return;
    }
    if (icon.item.builtin == .none) return;
    const at_default = std.meta.eql(icon.cell, self.defaultCell(icon.item.builtin));
    icon.item.cell = if (at_default) null else icon.cell;
}

pub fn deinit(self: *App) void {
    for (Builtin.fixed) |kind| {
        if (self.hidden_builtins.get(kind)) |item| draw.freeItem(item);
    }
}

test {
    _ = @import("app_system_icons_tests.zig");
}
