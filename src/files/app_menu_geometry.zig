//! Shared measurements, hit boxes, hints, and icons for Files menus.

const std = @import("std");
const i18n = @import("i18n");
const tr = i18n.tr;
const App = @import("app.zig").App;
const header = @import("header.zig");
const context_menu = @import("ui").context_menu;
const IconId = @import("ui").layout.IconId;
const app_menu = @import("app_menu.zig");
const AppAction = app_menu.AppAction;
const newActions = app_menu.newActions;
const detailsActions = app_menu.detailsActions;
const overflowActions = app_menu.overflowActions;
const sort_options = app_menu.sort_options;
const hasFileClipboard = app_menu.hasFileClipboard;

pub fn menuRowHeight(self: *App) usize {
    const count = self.menuLabels().len;
    if (count == 0) return 0;
    const context = self.isContextMenu();
    if (context or self.menu == .app) {
        // Keep all actions reachable at the client's minimum height.
        const available: usize = @intCast(@max(0, self.h - 8));
        const spacing = 2 * self.menuPadding() + self.menuSeparatorSpace();
        const maximum: usize = if (context) context_menu.row_height else 30;
        return @min(maximum, (available -| spacing) / count);
    }
    return if (self.menu == .sort) 24 else 30;
}

pub fn isContextMenu(self: *App) bool {
    return self.menu == .file or self.menu == .background or self.menu == .sidebar or self.menu == .device;
}

fn minimumMenuWidth(self: *App) f64 {
    if (self.menu == .file and @import("app_folder_selection.zig").eligible(self))
        return 300;
    if (self.menu == .app) return 252;
    return if (self.isContextMenu()) context_menu.width else 220;
}

pub fn menuWidth(self: *App) f64 {
    const requested = if (self.menu_preferred_width > 0) self.menu_preferred_width else minimumMenuWidth(self);
    return @min(requested, @as(f64, @floatFromInt(@max(1, self.w - 8))));
}

pub fn preferredMenuWidth(self: *App) f64 {
    var width = minimumMenuWidth(self);
    const context = self.isContextMenu();
    if (context or self.menu == .app) {
        const scale: f32 = @floatFromInt(@max(1, self.scale));
        for (self.menuLabels(), 0..) |label, i|
            width = @max(width, context_menu.preferredRowWidth(label, menuHintFor(self, i, label), false, context, scale));
    }
    return width;
}

pub fn menuPadding(_: *App) usize {
    return context_menu.padding;
}

pub fn menuSeparatorBefore(self: *App, row: usize) bool {
    return switch (self.menu orelse return false) {
        .file => switch (self.fileActions()[row]) {
            .cut, .extract, .extract_to, .restore, .remove_from_history, .properties => true,
            // Git View: the Git actions, then the opening ones.
            .open, .open_containing_folder => row > 0 and switch (self.fileActions()[row - 1]) {
                .commit_selected, .view_changes => true,
                else => false,
            },
            else => false,
        },
        .background => row == 2,
        .sidebar => switch (self.placeActions()[row]) {
            .clear_history, .properties => true,
            else => false,
        },
        .sort => row == 2 or row == 4 or row == 6 or row == sort_options.len or row == sort_options.len + 1,
        .new => newActions(self)[row] == .branch,
        .details => detailsActions(self)[row] == .init_repository,
        .overflow => switch (overflowActions(self)[row]) {
            .sort => row > 0,
            .empty_trash => row > 0,
            else => false,
        },
        .app => row == @backingInt(AppAction.select_all) or row == @backingInt(AppAction.show_hidden) or row == @backingInt(AppAction.terminal) or
            row == @backingInt(AppAction.always_on_top),
        else => false,
    };
}

pub fn menuSeparatorSpace(self: *App) usize {
    var count: usize = 0;
    for (0..self.menuLabels().len) |row| {
        if (self.menuSeparatorBefore(row)) count += 7;
    }
    return count;
}

pub fn menuHeight(self: *App) f64 {
    const count = self.menuLabels().len;
    if (count == 0) return 0;
    return @floatFromInt(count * self.menuRowHeight() +
        2 * self.menuPadding() + self.menuSeparatorSpace());
}

/// The highlight's box at fractional row `pos`, separator gaps included.
pub fn menuGlideRect(self: *App, pos: f32) ?header.Rect {
    const count = self.menuLabels().len;
    if (self.menu == null or count == 0) return null;
    const span = @import("ui").menu_glide.ends(count, pos);
    const low = self.menuRowRect(span.index);
    const high = self.menuRowRect(span.next);
    const box = context_menu.glideBox(.{ .x = low.x, .y = low.y, .w = low.w, .h = low.h }, .{ .x = high.x, .y = high.y, .w = high.w, .h = high.h }, span.fraction);
    return .{ .x = box.x, .y = box.y, .w = box.w, .h = box.h };
}

// Painting and hit testing share the row geometry, including separator gaps.
pub fn menuRowRect(self: *App, row: usize) header.Rect {
    const row_height = self.menuRowHeight();
    if (row_height == 0) return .{ .x = self.menu_x, .y = self.menu_y, .w = 0, .h = 0 };
    var offset = self.menuPadding() + row * row_height;
    for (0..row + 1) |i| {
        if (self.menuSeparatorBefore(i)) offset += 7;
    }
    const pad: f64 = @floatFromInt(self.menuPadding());
    return .{
        .x = self.menu_x + pad,
        .y = self.menu_y + @as(f64, @floatFromInt(offset)),
        .w = self.menuWidth() - 2 * pad,
        .h = @floatFromInt(row_height),
    };
}

pub fn menuIcon(self: *App, row: usize) ?IconId {
    // Reuse the shell glyphs until dedicated file-action artwork is available.
    return switch (self.menu orelse return null) {
        .file => self.fileActions()[row].icon(),
        .background => switch (self.backgroundMenu()) {
            .refresh_only => .refresh,
            .trash => ([_]IconId{ .trash, .undo, .refresh })[row],
            .normal => ([_]IconId{ .plus, .edit, .paste, .refresh })[row],
        },
        .overflow => switch (overflowActions(self)[row]) {
            .file_view => IconId.view_list,
            .grid_view => IconId.view_grid,
            .git_view, .init_repository => IconId.git_branch,
            .sort => IconId.sort,
            .new => IconId.plus,
            .empty_trash => IconId.trash,
        },
        else => null,
    };
}

/// What the empty-space menu offers: Recent and archives only refresh, the
/// Trash view manages its contents, other folders create and paste.
pub fn backgroundMenu(self: *App) enum { normal, refresh_only, trash } {
    if (self.history.archive_len > 0 or self.isRecent()) return .refresh_only;
    return switch (self.trashRelation()) {
        .none => .normal,
        .root => .trash,
        .inside => .refresh_only,
    };
}

/// Restore stays visible but faded when no selected entry has the metadata
/// to say where it belongs.
pub fn menuDisabled(self: *App, row: usize) bool {
    return switch (self.menu orelse return false) {
        .file => row < self.fileActions().len and self.fileActions()[row] == .restore and !self.trash_restorable,
        .sidebar => row < self.placeActions().len and self.placeActions()[row] == .paste_folder and !hasFileClipboard(self),
        // Grid or list, sort and folders-first back to the defaults.
        .sort => row == sort_options.len and self.folderViewIsDefault(),
        // One Git operation at a time.
        .details => detailsActions(self)[row] == .init_repository and @import("app_requests.zig").waiting(self, .git),
        .overflow => overflowActions(self)[row] == .init_repository and @import("app_requests.zig").waiting(self, .git),
        .app => switch (@as(AppAction, @fromBackingInt(@intCast(row)))) {
            .select_all, .invert_selection => self.items.items.len == 0 or !self.canBulkSelect(),
            .auto_sizes => self.auto_sizes_save_pending,
            else => false,
        },
        else => false,
    };
}

// Faint shortcut text shown on the right of a menu row.
pub fn menuHint(self: *App, row: usize) ?[]const u8 {
    return menuHintFor(self, row, self.menuLabels()[row]);
}

pub fn menuHintFor(self: *App, row: usize, label: []const u8) ?[]const u8 {
    if (self.menu == .app) return switch (@as(AppAction, @fromBackingInt(@intCast(row)))) {
        .select_all => "CTRL+A",
        .invert_selection => "CTRL+SHIFT+I",
        else => null,
    };
    if (std.mem.eql(u8, label, tr("Properties"))) return "ALT+ENTER";
    if (self.menu != .file and self.menu != .background) return null;
    const hints = [_][2][]const u8{
        .{ tr("Open"), "CTRL+O" },
        .{ tr("Cut"), "CTRL+X" },
        .{ tr("Copy"), "CTRL+C" },
        .{ tr("Paste"), "CTRL+V" },
        .{ tr("Rename"), "F2" },
        .{ tr("Move to Trash"), "DELETE" },
        .{ tr("Refresh"), "F5" },
    };
    for (hints) |hint| {
        if (std.mem.eql(u8, label, hint[0])) return hint[1];
    }
    return null;
}
