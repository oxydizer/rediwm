//! Move a selected part of the active layer as a single atomic edit.
//! Preview never changes the saved composite or the undo stack.
const std = @import("std");
const App = @import("app.zig").App;
const raster = @import("raster_tools.zig");
const move = @import("selection_move.zig");
const a = std.heap.c_allocator;

pub fn containsSelection(self: *const App, point: raster.Point) bool {
    const selection = self.selection orelse return false;
    return point.x >= selection.x and point.y >= selection.y and
        @as(i64, point.x) < @as(i64, selection.x) + selection.w and
        @as(i64, point.y) < @as(i64, selection.y) + selection.h;
}

fn target(self: *const App, pixels: []u32) raster.Raster {
    return .{ .width = self.canvas.width, .height = self.canvas.height, .pixels = pixels };
}

pub fn beginSelectionMove(self: *App, point: raster.Point) bool {
    const selection = self.selection orelse return false;
    if (!self.containsSelection(point)) return false;
    const current = self.canvas.activeLayer();
    if (!current.editable()) {
        self.setStatus("Select an editable layer", .{});
        return true;
    }
    self.clearPreview();
    var state = move.State.init(a, target(self, current.pixels), selection, point) catch return true;
    const active = a.alloc(u32, current.pixels.len) catch {
        state.deinit(a);
        return true;
    };
    const composite = a.alloc(u32, current.pixels.len) catch {
        a.free(active);
        state.deinit(a);
        return true;
    };
    self.selection_move = state;
    self.preview_active = active;
    self.preview_pixels = composite;
    self.drag = .move_selection;
    self.updateSelectionMove(point);
    return true;
}

pub fn updateSelectionMove(self: *App, point: raster.Point) void {
    const state = if (self.selection_move) |*selected| selected else return;
    _ = state.update(point);
    const active = self.preview_active orelse return;
    const composite = self.preview_pixels orelse return;
    _ = state.renderInto(self.canvas.activeLayer().pixels, target(self, active));
    self.canvas.compositeWithActivePixels(composite, active) catch {
        self.cancelSelectionMove();
        return;
    };
    self.selection = state.current;
    self.dirty = true;
}

pub fn cancelSelectionMove(self: *App) void {
    if (self.selection_move) |*selected| {
        self.selection = selected.original;
        selected.deinit(a);
        self.selection_move = null;
    }
    self.clearPreview();
    self.dirty = true;
}

pub fn commitSelectionMove(self: *App) void {
    var state = self.selection_move orelse return;
    self.selection_move = null;
    defer state.deinit(a);
    defer self.clearPreview();
    const pixels = self.canvas.beginEdit("Move selection") catch {
        self.selection = state.original;
        self.setStatus("Could not move the selection", .{});
        return;
    };
    const before = self.canvas.editOriginal() orelse {
        self.canvas.cancelEdit();
        self.selection = state.original;
        return;
    };
    _ = state.renderInto(before, target(self, pixels));
    _ = self.canvas.finishEdit();
    self.selection = state.current;
    self.syncDocument();
}
