//! Desktop drops and pastes that change files, done by the Files I/O service
//! (`transfers.zig`), and the placement of what they create at the drop
//! point. Methods of `App`, aliased there.
const std = @import("std");
const App = @import("app.zig").App;
const grid = @import("grid.zig");
const dnd = @import("dnd.zig");
const transfers = @import("transfers.zig");
const a = std.heap.c_allocator;

/// How long a landed item may wait to appear on the grid (the watcher's
/// rescan) before its drop-point placement is forgotten.
const placement_ttl_ms = 10_000;

/// A drop point waiting for its item to appear.
pub const Placement = struct { path: []u8, place: grid.Cell, until: i64 };

/// The real files of a drag, owned, with the cells they were dragged from;
/// the grabbed icon first. It outlives the drag's icon indices, so a drag
/// that left for a window and came back still knows what it carries.
pub const DragSnapshot = struct {
    paths: []const []const u8,
    cells: []grid.Cell,

    pub fn deinit(self: DragSnapshot) void {
        freePaths(self.paths);
        a.free(self.cells);
    }

    fn holds(self: DragSnapshot, path: []const u8) bool {
        for (self.paths) |entry| if (std.mem.eql(u8, entry, path)) return true;
        return false;
    }
};

/// The drag of icon `index` as a snapshot, or null when it carries no real
/// file (Home or Trash alone) or memory ran out.
fn snapshot(self: *App, index: usize) ?DragSnapshot {
    var count: usize = 0;
    for (self.icons.items, 0..) |_, i| {
        if (self.dragMember(i)) count += 1;
    }
    if (count == 0) return null;
    const paths = a.alloc([]const u8, count) catch return null;
    const cells = a.alloc(grid.Cell, count) catch {
        a.free(paths);
        return null;
    };
    var taken: usize = 0;
    // Grabbed first, then the rest in grid order.
    for ([_]bool{ true, false }) |grabbed| for (self.icons.items, 0..) |icon, i| {
        if (!self.dragMember(i) or (i == index) != grabbed) continue;
        paths[taken] = a.dupe(u8, icon.item.path) catch {
            for (paths[0..taken]) |done| a.free(done);
            a.free(paths);
            a.free(cells);
            return null;
        };
        cells[taken] = icon.cell;
        taken += 1;
    };
    return .{ .paths = paths, .cells = cells };
}

/// Releases an internal drag of icon `index` at the pointer: one answer
/// from `dnd.dropAction`, with Ctrl as it is now.
pub fn dropDragged(self: *App, index: usize) void {
    const snap = snapshot(self, index) orelse return reposition(self, index);
    defer snap.deinit();
    dropAt(self, snap, self.ctrl, index);
}

/// Ends the desktop's own drag and hands over what it carries, for a drag
/// that continues outside the desktop. Null (the drag stays the desktop's)
/// when it carries no real file.
pub fn takeDrag(self: *App) ?DragSnapshot {
    const index = self.pressed orelse return null;
    if (!self.dragging) return null;
    const snap = snapshot(self, index) orelse return null;
    self.damageDrag();
    self.pressed = null;
    self.dragging = false;
    self.down_ctrl = false;
    self.ctrl_unselect = false;
    self.last_icon = null;
    self.invalidate();
    return snap;
}

/// A drag the desktop handed over came back and was released over the
/// desktop at the pointer.
pub fn dropSnapshot(self: *App, snap: DragSnapshot, ctrl: bool) void {
    dropAt(self, snap, ctrl, null);
}

/// `grabbed` is the dragged icon's index while the drag is still the
/// desktop's own; otherwise it is found again by path.
fn dropAt(self: *App, snap: DragSnapshot, ctrl: bool, grabbed: ?usize) void {
    const target_index = self.hit(self.x, self.y);
    const target: ?dnd.DropTarget = if (target_index) |i| classifyDropTarget(self.icons.items[i].item, snap) else null;
    const action = dnd.dropAction(target, ctrl);
    const operation: transfers.Operation = switch (action) {
        .refuse => return,
        .reposition => {
            const index = grabbed orelse iconOf(self, snap.paths[0]) orelse return;
            return reposition(self, index);
        },
        .trash => .trash,
        .move_into => .move,
        .copy_into => .copy,
        .duplicate => .duplicate,
    };
    // A folder that is part of the drag is the destination, not a source.
    // Moving it into itself would be refused and the other icons would stay.
    const sources = if (action == .move_into or action == .copy_into)
        dupePathsExcept(snap.paths, self.icons.items[target_index.?].item.path) orelse return
    else
        dupePaths(snap.paths) orelse return;
    if (sources.len == 0) {
        a.free(sources);
        const index = grabbed orelse iconOf(self, snap.paths[0]) orelse return;
        return reposition(self, index);
    }
    // Copies beside the originals keep the group's arrangement, anchored
    // where the grabbed icon was dropped.
    const places: ?[]const grid.Cell = if (action == .duplicate) dropPlaces(self, snap.cells) orelse {
        freePaths(sources);
        return;
    } else null;
    const destination: ?[]const u8 = switch (action) {
        .move_into, .copy_into => a.dupe(u8, self.icons.items[target_index.?].item.path) catch {
            freePaths(sources);
            if (places) |owned| a.free(owned);
            return;
        },
        else => null,
    };
    if (target_index) |i| {
        if (self.icons.items[i].item.volume) |volume| {
            defer a.free(destination.?);
            self.worker.enqueue(.{
                .kind = .volume_drop,
                .path = destination.?,
                .volume = volume.target,
                .drop_operation = operation,
                .paths = .{ .items = @constCast(sources), .len = sources.len },
            });
            return;
        }
    }
    self.worker.transfers.submit(.{
        .operation = operation,
        .sources = sources,
        .destination = destination,
        .places = places,
    });
}

fn classifyDropTarget(item: @import("watcher.zig").Item, snap: DragSnapshot) dnd.DropTarget {
    return .{
        .blocked = item.volume != null,
        .builtin = switch (item.builtin) {
            .none => .none,
            .home => .home,
            .trash => .trash,
        },
        .folder = dnd.destination(item.builtin == .trash, item.folder, item.volume != null) == .folder,
        .dragged = item.isFile() and snap.holds(item.path),
    };
}

test "internal mounted destination refuses both actions without becoming a source" {
    const item: @import("watcher.zig").Item = .{
        .path = "/mnt/Backup",
        .name = "Backup",
        .icon = null,
        .volume = .{ .target = .{ .mount_id = 41, .revision = 1 } },
    };
    const snap: DragSnapshot = .{ .paths = &.{item.path}, .cells = &.{} };
    const target = classifyDropTarget(item, snap);
    try std.testing.expect(!target.dragged);
    try std.testing.expectEqual(dnd.DropAction.refuse, dnd.dropAction(target, false));
    try std.testing.expectEqual(dnd.DropAction.refuse, dnd.dropAction(target, true));
}

fn iconOf(self: *App, path: []const u8) ?usize {
    for (self.icons.items, 0..) |icon, i| {
        if (icon.removed == null and icon.item.isFile() and std.mem.eql(u8, icon.item.path, path)) return i;
    }
    return null;
}

/// One cell per dragged icon: the drop cell plus each icon's offset from
/// the grabbed one (`cells[0]`).
fn dropPlaces(self: *App, cells: []const grid.Cell) ?[]const grid.Cell {
    const out = a.alloc(grid.Cell, cells.len) catch return null;
    const drop = self.geometry.snap(self.x, self.y);
    for (out, cells) |*place, cell| {
        place.* = .{ .col = drop.col + cell.col - cells[0].col, .row = drop.row + cell.row - cells[0].row };
    }
    return out;
}

/// The grid swap internal drags have always done.
fn reposition(self: *App, index: usize) void {
    const cell = self.geometry.snap(self.x, self.y);
    const old = self.icons.items[index].cell;
    if (std.meta.eql(old, cell)) return;
    for (self.icons.items, 0..) |*icon, i| {
        if (i != index and icon.removed == null and std.meta.eql(icon.cell, cell)) {
            icon.cell = old;
            self.rememberSystemPosition(i);
        }
    }
    self.icons.items[index].cell = cell;
    self.rememberSystemPosition(index);
    self.persist();
}

fn freePaths(paths: []const []const u8) void {
    for (paths) |path| a.free(path);
    a.free(paths);
}

/// Paste of the desktop's own clipboard into the desktop folder.
pub fn pasteLocal(self: *App) void {
    const sources = dupePaths(self.clipboard.items) orelse return;
    if (sources.len == 0) return a.free(sources);
    const destination = a.dupe(u8, self.worker.dir) catch return freePaths(sources);
    const places = a.alloc(grid.Cell, sources.len) catch null;
    if (places) |cells| {
        const anchor = self.geometry.snap(self.x, self.y);
        const first = iconOf(self, sources[0]);
        for (cells, sources) |*cell, source| {
            cell.* = anchor;
            if (first) |origin| {
                if (iconOf(self, source)) |index| {
                    const from = self.icons.items[origin].cell;
                    const to = self.icons.items[index].cell;
                    cell.* = .{ .col = anchor.col + to.col - from.col, .row = anchor.row + to.row - from.row };
                }
            }
        }
    }
    self.worker.transfers.submit(.{ .operation = if (self.cut) .move else .copy, .sources = sources, .destination = destination, .places = places });
}

fn dupePathsExcept(paths: []const []const u8, skip: []const u8) ?[]const []const u8 {
    var count: usize = 0;
    for (paths) |path| {
        if (!std.mem.eql(u8, path, skip)) count += 1;
    }
    const out = a.alloc([]const u8, count) catch return null;
    var taken: usize = 0;
    for (paths) |path| {
        if (std.mem.eql(u8, path, skip)) continue;
        out[taken] = a.dupe(u8, path) catch {
            for (out[0..taken]) |done| a.free(done);
            a.free(out);
            return null;
        };
        taken += 1;
    }
    return out;
}

fn dupePaths(paths: []const []const u8) ?[]const []const u8 {
    const out = a.alloc([]const u8, paths.len) catch return null;
    for (paths, 0..) |path, i| {
        out[i] = a.dupe(u8, path) catch {
            for (out[0..i]) |done| a.free(done);
            a.free(out);
            return null;
        };
    }
    return out;
}

/// Each tick: messages from file operations, and drop points for what they
/// created.
pub fn stepTransfers(self: *App, now: i64) void {
    var notifications = self.worker.transfers.takeNotifications();
    defer notifications.deinit(a);
    for (notifications.messages.items) |message| self.host.notify(message);

    var landed: [16]transfers.Landed = undefined;
    const count = self.worker.transfers.takeLanded(&landed);
    for (landed[0..count]) |item| {
        if (placeNow(self, item.path, item.place)) {
            a.free(item.path);
            continue;
        }
        self.placements.append(a, .{ .path = item.path, .place = item.place, .until = now + placement_ttl_ms }) catch a.free(item.path);
    }
    var i: usize = 0;
    while (i < self.placements.items.len) {
        const placement = self.placements.items[i];
        if (now >= placement.until or placeNow(self, placement.path, placement.place)) {
            a.free(placement.path);
            _ = self.placements.swapRemove(i);
        } else i += 1;
    }
}

/// Moves the icon of `path` to the free cell nearest `place`, if the icon
/// is on the grid yet. A fresh icon only: one the user placed meanwhile
/// stays where they put it.
fn placeNow(self: *App, path: []const u8, place: grid.Cell) bool {
    for (self.icons.items, 0..) |*icon, i| {
        if (icon.removed != null or !icon.item.isFile() or !std.mem.eql(u8, icon.item.path, path)) continue;
        if (@import("app_draw.zig").nowMs() - icon.born > placement_ttl_ms) return true;
        if (nearestFree(self, place, i)) |cell| {
            icon.cell = cell;
            self.persist();
            self.invalidate();
        }
        return true;
    }
    return false;
}

/// The free cell nearest `place` (rings outward), ignoring icon `skip`.
pub fn nearestFree(self: *App, place: grid.Cell, skip: ?usize) ?grid.Cell {
    const cols = self.geometry.cols();
    const rows = self.geometry.rows();
    var radius: i32 = 0;
    while (radius < @max(cols, rows)) : (radius += 1) {
        var column_offset: i32 = -radius;
        while (column_offset <= radius) : (column_offset += 1) {
            var row_offset: i32 = -radius;
            while (row_offset <= radius) : (row_offset += 1) {
                if (@max(@abs(column_offset), @abs(row_offset)) != radius) continue;
                const cell: grid.Cell = .{ .col = place.col + column_offset, .row = place.row + row_offset };
                if (self.valid(cell) and !self.occupied(cell, skip)) return cell;
            }
        }
    }
    return null;
}

pub fn deinitPlacements(self: *App) void {
    for (self.placements.items) |placement| a.free(placement.path);
    self.placements.deinit(a);
}

test "Ctrl+drag copies keep the group's arrangement at the drop point" {
    const Icon = @import("app.zig").Icon;
    var icons = [_]Icon{
        .{ .item = .{ .path = "a", .name = "A", .icon = null }, .cell = .{ .col = 0, .row = 0 }, .born = 0, .selected = true },
        .{ .item = .{ .path = "b", .name = "B", .icon = null }, .cell = .{ .col = 0, .row = 1 }, .born = 0, .selected = true },
        .{ .item = .{ .path = "c", .name = "C", .icon = null }, .cell = .{ .col = 1, .row = 1 }, .born = 0, .selected = true },
    };
    var app = App{ .worker = undefined, .icons = .fromOwnedSlice(&icons), .pressed = 1, .dragging = true };
    const snap = snapshot(&app, 1).?;
    defer snap.deinit();
    // Grabbed first, then grid order.
    try std.testing.expectEqualStrings("b", snap.paths[0]);
    try std.testing.expectEqualStrings("a", snap.paths[1]);
    const drop: grid.Cell = .{ .col = 4, .row = 2 };
    const r = app.geometry.rect(drop);
    app.x = @floatFromInt(r.x + 20);
    app.y = @floatFromInt(r.y + 20);
    const places = dropPlaces(&app, snap.cells).?;
    defer a.free(places);
    try std.testing.expectEqualSlices(grid.Cell, &.{ drop, .{ .col = 4, .row = 1 }, .{ .col = 5, .row = 2 } }, places);
}

test "a folder in the drag is left out of the move into itself" {
    const paths = [_][]const u8{ "/Desktop/Folder", "/Desktop/a.desktop", "/Desktop/b.desktop" };
    const kept = dupePathsExcept(&paths, "/Desktop/Folder").?;
    defer freePaths(kept);
    try std.testing.expectEqual(@as(usize, 2), kept.len);
    try std.testing.expectEqualStrings("/Desktop/a.desktop", kept[0]);
    try std.testing.expectEqualStrings("/Desktop/b.desktop", kept[1]);
    const alone = dupePathsExcept(paths[0..1], "/Desktop/Folder").?;
    defer a.free(alone);
    try std.testing.expectEqual(@as(usize, 0), alone.len);
}

test "handing a drag over ends the desktop's drag and keeps its files" {
    const Icon = @import("app.zig").Icon;
    var icons = [_]Icon{
        .{ .item = .{ .path = "a", .name = "A", .icon = null }, .cell = .{}, .born = 0, .selected = true },
        .{ .item = .{ .path = "", .name = "Home", .icon = null, .builtin = .home }, .cell = .{ .col = 1 }, .born = 0, .selected = true },
    };
    var app = App{ .worker = undefined, .icons = .fromOwnedSlice(&icons), .pressed = 0, .dragging = true };
    const snap = takeDrag(&app).?;
    defer snap.deinit();
    try std.testing.expectEqual(@as(usize, 1), snap.paths.len);
    try std.testing.expect(!app.dragging and app.pressed == null);
    // Home alone carries no file: the drag stays the desktop's.
    app.pressed = 1;
    app.dragging = true;
    try std.testing.expect(takeDrag(&app) == null);
    try std.testing.expect(app.dragging);
}
