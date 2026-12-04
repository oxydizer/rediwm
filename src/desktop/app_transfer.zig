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

/// Releases an internal drag of icon `index` at the pointer: one answer
/// from `dnd.dropAction`, with Ctrl as it is now.
pub fn dropDragged(self: *App, index: usize) void {
    const target_index = self.hit(self.x, self.y);
    const target: ?dnd.DropTarget = if (target_index) |i| .{
        .builtin = switch (self.icons.items[i].item.builtin) {
            .none => .none,
            .home => .home,
            .trash => .trash,
        },
        .folder = self.icons.items[i].item.folder,
        .dragged = self.dragMember(i),
    } else null;
    const action = dnd.dropAction(target, self.ctrl);
    const operation: transfers.Operation = switch (action) {
        .reposition => return reposition(self, index),
        .trash => .trash,
        .move_into => .move,
        .copy_into => .copy,
        .duplicate => .duplicate,
    };
    const sources = draggedPaths(self) orelse return;
    // Built-ins alone (Home dragged onto Trash): never a file operation.
    if (sources.len == 0) {
        a.free(sources);
        return reposition(self, index);
    }
    const destination: ?[]const u8 = switch (action) {
        .move_into, .copy_into => a.dupe(u8, self.icons.items[target_index.?].item.path) catch {
            freePaths(sources);
            return;
        },
        else => null,
    };
    self.worker.transfers.submit(.{
        .operation = operation,
        .sources = sources,
        .destination = destination,
        // Copies beside the originals appear where they were dropped.
        .place = if (action == .duplicate) self.geometry.snap(self.x, self.y) else null,
    });
}

/// The grid swap internal drags have always done.
fn reposition(self: *App, index: usize) void {
    const cell = self.geometry.snap(self.x, self.y);
    const old = self.icons.items[index].cell;
    for (self.icons.items, 0..) |*ic, i| {
        if (i != index and ic.cell.col == cell.col and ic.cell.row == cell.row) ic.cell = old;
    }
    self.icons.items[index].cell = cell;
    self.persist();
}

/// The real files being dragged, owned; virtual icons never among them.
fn draggedPaths(self: *App) ?[]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    for (self.icons.items, 0..) |ic, i| if (self.dragMember(i)) {
        const path = a.dupe(u8, ic.item.path) catch {
            freePaths(list.items);
            list.deinit(a);
            return null;
        };
        list.append(a, path) catch {
            a.free(path);
            freePaths(list.items);
            list.deinit(a);
            return null;
        };
    };
    return list.toOwnedSlice(a) catch {
        freePaths(list.items);
        list.deinit(a);
        return null;
    };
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
    self.worker.transfers.submit(.{ .operation = if (self.cut) .move else .copy, .sources = sources, .destination = destination });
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
    var notice: [256]u8 = undefined;
    const n = self.worker.transfers.takeNotice(&notice);
    if (n > 0) self.notify("{s}", .{notice[0..n]});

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
    for (self.icons.items, 0..) |*ic, i| {
        if (ic.removed != null or !std.mem.eql(u8, ic.item.path, path)) continue;
        if (@import("app_draw.zig").nowMs() - ic.born > placement_ttl_ms) return true;
        if (nearestFree(self, place, i)) |cell| {
            ic.cell = cell;
            self.persist();
            self.invalidate();
        }
        return true;
    }
    return false;
}

/// The free cell nearest `place` (rings outward), ignoring icon `skip`.
fn nearestFree(self: *App, place: grid.Cell, skip: usize) ?grid.Cell {
    const cols = self.geometry.cols();
    const rows = self.geometry.rows();
    var radius: i32 = 0;
    while (radius < @max(cols, rows)) : (radius += 1) {
        var dc: i32 = -radius;
        while (dc <= radius) : (dc += 1) {
            var dr: i32 = -radius;
            while (dr <= radius) : (dr += 1) {
                if (@max(@abs(dc), @abs(dr)) != radius) continue;
                const cell: grid.Cell = .{ .col = place.col + dc, .row = place.row + dr };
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
