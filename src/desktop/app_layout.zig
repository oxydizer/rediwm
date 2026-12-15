//! Desktop grid geometry: cells, occupancy and resize.

const std = @import("std");
const App = @import("app.zig").App;
const grid = @import("grid.zig");
const watcher = @import("watcher.zig");
const rename = @import("rename.zig");

/// Re-reads the reserved bottom strip, e.g. after the taskbar resized.
pub fn refreshBottom(self: *App) void {
    self.geometry.bottom = self.bottom_config orelse self.host.bottomExclusion() orelse 64;
}

/// Home and Trash start in the top-left corner (cells count from the right).
pub fn defaultCell(self: *App, builtin: watcher.Builtin) grid.Cell {
    return .{ .col = self.geometry.cols() - 1, .row = switch (builtin) {
        .home => 0,
        .trash => 1,
        .none => unreachable,
    } };
}

pub fn valid(self: *App, cell: grid.Cell) bool {
    return cell.col >= 0 and cell.row >= 0 and cell.col < self.geometry.cols() and cell.row < self.geometry.rows();
}

pub fn occupied(self: *App, cell: grid.Cell, skip: ?usize) bool {
    for (self.icons.items, 0..) |icon, i| if (skip != i and icon.cell.col == cell.col and icon.cell.row == cell.row and icon.removed == null) return true;
    return false;
}

pub fn firstEmpty(self: *App) grid.Cell {
    var i: usize = 0;
    while (i <= self.icons.items.len) : (i += 1) {
        const cell = self.geometry.cell(i);
        if (!self.occupied(cell, null)) return cell;
    }
    return self.geometry.cell(i);
}

pub fn resize(self: *App, w: i32, h: i32) void {
    var unmoved: std.EnumArray(watcher.Builtin, bool) = .initFill(false);
    for (self.icons.items) |icon| if (icon.item.builtin != .none and icon.item.cell == null and icon.removed == null) {
        unmoved.set(icon.item.builtin, std.meta.eql(icon.cell, self.defaultCell(icon.item.builtin)));
    };
    self.geometry.w = w;
    self.geometry.h = h;
    for (self.icons.items) |*icon| if (unmoved.get(icon.item.builtin)) {
        icon.cell = self.defaultCell(icon.item.builtin);
    };
    for (self.icons.items, 0..) |*icon, i| if (!self.valid(icon.cell) or self.occupied(icon.cell, i)) {
        icon.cell = self.firstEmpty();
    };
    self.invalidate();
}

pub fn hit(self: *App, x: f64, y: f64) ?usize {
    // A covered icon cannot be selected or receive a file drop.
    if (self.notes.hit(x, y) != null) return null;
    for (self.icons.items, 0..) |icon, i| if (icon.removed == null and self.geometry.rect(icon.cell).contains(x, y)) return i;
    return null;
}

/// Use the original menu cell even if the menu moved to fit the output.
pub fn newFileCell(self: *App) grid.Cell {
    return .{
        .col = std.math.clamp(self.menu_cell.col, 0, self.geometry.cols() - 1),
        .row = std.math.clamp(self.menu_cell.row, 0, self.geometry.rows() - 1),
    };
}

pub fn renameGeometry(self: *App) ?rename.Geometry {
    if (self.edit == .file or self.edit == .folder) return rename.Geometry.init(self.geometry.rect(self.newFileCell()), self.geometry);
    if (self.edit != .rename) return null;
    for (self.icons.items) |icon| {
        if (icon.selected and icon.removed == null and icon.item.isFile()) return rename.Geometry.init(self.geometry.rect(icon.cell), self.geometry);
    }
    return null;
}
