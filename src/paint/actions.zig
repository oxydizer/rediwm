//! App-level document, layer, color and raster commands. Each content edit
//! updates the document's saved-state marker only after the model commits it.
const std = @import("std");
const kit = @import("app_kit");
const App = @import("app.zig").App;
const view = @import("view.zig");
const model = @import("model.zig");
const raster = @import("raster_tools.zig");
const brush = @import("brush_tools.zig");
const documents = @import("documents.zig");
const a = std.heap.c_allocator;

pub fn syncDocument(self: *App) void {
    self.documents.activeDocument().syncDirty(self.canvas.state_id);
    self.layer_scroll = @min(self.layer_scroll, self.canvas.layers.items.len -| 1);
    self.history_scroll = @min(self.history_scroll, self.canvas.historyCount() + self.canvas.redoCount());
    if (self.selection) |selection| {
        // Document-sized operations, history and resize can change its bounds.
        const x = @max(0, @as(i64, selection.x));
        const y = @max(0, @as(i64, selection.y));
        const right = @min(@as(i64, self.canvas.width), @as(i64, selection.x) + selection.w);
        const bottom = @min(@as(i64, self.canvas.height), @as(i64, selection.y) + selection.h);
        self.selection = if (right > x and bottom > y) .{
            .x = @intCast(x),
            .y = @intCast(y),
            .w = @intCast(right - x),
            .h = @intCast(bottom - y),
        } else null;
    }
    self.dirty = true;
}

pub fn stripTabs(self: *const App, storage: *[kit.ui.tab_strip.max_tabs]kit.ui.client_tabs.Tab) []const kit.ui.client_tabs.Tab {
    for (self.documents.documents(), 0..) |*doc, i| storage[i] = .{
        .id = doc.id,
        .title = doc.title(),
        .modified = doc.dirty,
    };
    return storage[0..self.documents.len];
}

fn clearTransient(self: *App) void {
    self.hex_edit = null;
    self.selection = null;
    self.text_len = 0;
    self.text_point = null;
    self.layer_scroll = 0;
    self.history_scroll = 0;
}

pub fn adoptDocument(self: *App, canvas: model.Canvas, name: []const u8) !void {
    self.commitText();
    self.cancelDrag();
    self.syncDocument();
    _ = try self.documents.add(&self.canvas, canvas, name);
    self.documents.activeDocument().markSaved(self.canvas.state_id);
    clearTransient(self);
    self.dirty = true;
}

pub fn newDocument(self: *App) void {
    if (self.chooser != null or self.close_confirmation != null or self.resize_state != null or self.export_state != null or self.rename_state != null or self.palette.visible) return;
    var canvas = model.Canvas.init(a, 720, 480) catch {
        self.setStatus("Could not create a canvas", .{});
        return;
    };
    canvas.brush_size = self.canvas.brush_size;
    canvas.brush_opacity = self.canvas.brush_opacity;
    self.adoptDocument(canvas, "Untitled") catch {
        canvas.deinit();
        self.setStatus("Could not add another document", .{});
    };
}

pub fn switchDocument(self: *App, id: u32) void {
    if (id == self.documents.active or self.chooser != null or self.close_confirmation != null or self.resize_state != null or self.export_state != null or self.rename_state != null or self.palette.visible) return;
    self.commitText();
    self.cancelDrag();
    self.syncDocument();
    if (!self.documents.switchTo(&self.canvas, id)) return;
    clearTransient(self);
    self.file_menu = null;
    self.dirty = true;
}

pub fn cycleDocument(self: *App, backwards: bool) void {
    const docs = self.documents.documents();
    for (docs, 0..) |doc, i| if (doc.id == self.documents.active) {
        const next = if (backwards) (i + docs.len - 1) % docs.len else (i + 1) % docs.len;
        self.switchDocument(docs[next].id);
        return;
    };
}

pub fn closeDocument(self: *App, id: u32, discard: bool) void {
    if (self.chooser != null or self.resize_state != null or self.export_state != null or self.rename_state != null or self.palette.visible or
        (!discard and self.close_confirmation != null)) return;
    self.commitText();
    self.cancelDrag();
    self.syncDocument();
    const active = self.documents.active;
    switch (self.documents.close(&self.canvas, id, discard)) {
        .confirm => {
            self.close_confirmation = id;
            self.close_focus_confirm = false;
        },
        .last => self.closed = true,
        .closed => if (active != self.documents.active) clearTransient(self),
        .missing => {},
    }
    self.dirty = true;
}

pub fn requestClose(self: *App) void {
    self.commitText();
    self.cancelDrag();
    self.palette.close();
    self.resize_state = null;
    self.export_state = null;
    self.rename_state = null;
    self.syncDocument();
    for (self.documents.documents()) |doc| if (doc.dirty) {
        self.close_confirmation = 0;
        self.close_focus_confirm = false;
        self.file_menu = null;
        self.dirty = true;
        return;
    };
    self.closed = true;
}

pub fn confirmClose(self: *App, discard: bool) void {
    const close_id = self.close_confirmation orelse return;
    self.close_confirmation = null;
    if (discard) {
        if (close_id == 0) self.closed = true else self.closeDocument(close_id, true);
    }
    self.dirty = true;
}

pub fn tabAction(self: *App, action: kit.ui.tab_strip.Action) void {
    if (self.close_confirmation != null or self.chooser != null) return;
    switch (action) {
        .none => {},
        .select => |id| self.switchDocument(id),
        .close => |id| self.closeDocument(id, false),
        .new_tab => self.newDocument(),
        .leading => |rect| {
            self.cancelDrag();
            self.menu_anchor_x = rect.x;
            self.file_menu = if (self.file_menu == null) .open else null;
        },
    }
    self.dirty = true;
}

pub fn activeColor(self: *const App) u32 {
    return if (self.color_slot == .foreground) self.color else self.background_color;
}

pub fn paintColor(self: *const App) u32 {
    return if (self.secondary_stroke) self.background_color else self.color;
}

pub fn setColor(self: *App, color: u32) void {
    if (self.color_slot == .foreground) self.color = color else self.background_color = color;
    self.color_picker.set(view.toColor(color));
    if (self.color_picker.dragging == null) self.rememberColor();
    self.dirty = true;
}

/// Keep a small MRU palette. Picker suggestions retain the active alpha.
pub fn rememberColor(self: *App) void {
    const rgb = self.activeColor() | 0xff000000;
    var previous: usize = self.recent_colors.len - 1;
    for (self.recent_colors, 0..) |other, index| {
        if ((view.fromColor(other) | 0xff000000) == rgb) {
            previous = index;
            break;
        }
    }
    while (previous > 0) : (previous -= 1)
        self.recent_colors[previous] = self.recent_colors[previous - 1];
    self.recent_colors[0] = view.toColor(rgb);
}

pub fn chooseColorSlot(self: *App, slot: view.ColorSlot) void {
    self.color_slot = slot;
    self.color_picker = .init(view.toColor(self.activeColor()));
    self.hex_edit = null;
    self.dirty = true;
}

pub fn straight(pixel: u32) u32 {
    const alpha = pixel >> 24;
    if (alpha == 0) return 0;
    var out = alpha << 24;
    inline for (.{ 16, 8, 0 }) |shift| {
        out |= @as(u32, @min(255, (((pixel >> shift) & 255) * 255 + alpha / 2) / alpha)) << shift;
    }
    return out;
}

pub fn shapeOf(tool: view.Tool) ?raster.Shape {
    return switch (tool) {
        .line => .line,
        .arrow => .arrow,
        .rect => .rect,
        .rounded_rect => .rounded_rect,
        .ellipse => .ellipse,
        .polygon => .polygon,
        else => null,
    };
}

fn shapeOptions(self: *const App) raster.ShapeOptions {
    return .{
        .stroke_color = raster.premultiply(self.paintColor()),
        .fill_color = raster.premultiply(if (self.secondary_stroke) self.color else self.background_color),
        .opacity = self.canvas.brush_opacity,
        .stroke_width = @floatFromInt(self.canvas.brush_size),
        .mode = self.shape_mode,
        .dashed = self.shape_dashed,
        .lock_aspect = self.shift,
        .corner_radius = self.corner_radius,
        .polygon_sides = self.polygon_sides,
        .star = self.star_mode,
    };
}

fn target(self: *App, pixels: []u32) raster.Raster {
    return .{ .width = self.canvas.width, .height = self.canvas.height, .pixels = pixels };
}

pub fn clearPreview(self: *App) void {
    if (self.preview_pixels) |pixels| a.free(pixels);
    if (self.preview_active) |pixels| a.free(pixels);
    if (self.preview_damage) |rows| a.free(rows);
    self.preview_pixels = null;
    self.preview_active = null;
    self.preview_damage = null;
}

pub fn beginShape(self: *App, origin: raster.Point) void {
    const layer = self.canvas.activeLayer();
    if (layer.locked or !layer.visible) {
        self.setStatus("Select an unlocked visible layer", .{});
        return;
    }
    clearPreview(self);
    const active = a.dupe(u32, layer.pixels) catch return;
    const composite = a.dupe(u32, self.canvas.pixels) catch {
        a.free(active);
        return;
    };
    const rows = a.alloc(raster.RowSpan, self.canvas.height) catch {
        a.free(active);
        a.free(composite);
        return;
    };
    @memset(rows, .{});
    self.preview_active = active;
    self.preview_pixels = composite;
    self.preview_damage = rows;
    self.shape_origin = origin;
    self.shape_end = origin;
    self.drag = .shape;
    self.updateShape(origin);
}

pub fn updateShape(self: *App, endpoint: raster.Point) void {
    self.shape_end = endpoint;
    const shape = shapeOf(self.tool) orelse return;
    const active = self.preview_active orelse return;
    const composite = self.preview_pixels orelse return;
    const rows = self.preview_damage orelse return;
    @import("shape_preview.zig").update(&self.canvas, target(self, active), composite, rows, shape, self.shape_origin, endpoint, shapeOptions(self)) catch clearPreview(self);
}

pub fn commitShape(self: *App) void {
    defer clearPreview(self);
    const shape = shapeOf(self.tool) orelse return;
    const pixels = self.canvas.beginEdit(@tagName(shape)) catch {
        self.setStatus("Could not edit this layer", .{});
        return;
    };
    _ = raster.drawShape(target(self, pixels), shape, self.shape_origin, self.shape_end, shapeOptions(self));
    _ = self.canvas.finishEdit();
    self.syncDocument();
}

pub fn fillAt(self: *App, point: raster.Point) void {
    const pixels = self.canvas.beginEdit("Fill") catch {
        self.setStatus("Could not edit this layer", .{});
        return;
    };
    const color = raster.premultiply(self.paintColor());
    const tolerance: u8 = @intCast((@as(u16, self.fill_tolerance) * 255 + 50) / 100);
    const result = if (self.sample_all_layers)
        raster.floodFillSampled(a, target(self, pixels), self.canvas.pixels, point, color, self.canvas.brush_opacity, tolerance, self.fill_contiguous)
    else
        raster.floodFill(a, target(self, pixels), point, color, self.canvas.brush_opacity, tolerance, self.fill_contiguous);
    _ = result catch {
        self.canvas.cancelEdit();
        self.setStatus("Could not fill the selected area", .{});
        return;
    };
    _ = self.canvas.finishEdit();
    self.syncDocument();
}

pub fn layerAction(self: *App, button: view.Button) void {
    const active = self.canvas.activeLayer();
    const id = active.id;
    const index = for (self.canvas.layers.items, 0..) |layer, i| {
        if (layer.id == id) break i;
    } else return;
    const result: anyerror!void = switch (button) {
        .add_layer => blk: {
            var name: [32]u8 = undefined;
            const label = std.fmt.bufPrint(&name, "Layer {d}", .{self.canvas.layers.items.len + 1}) catch "Layer";
            _ = self.canvas.addLayer(label) catch |err| break :blk err;
            break :blk {};
        },
        .duplicate_layer => blk: {
            _ = self.canvas.duplicateLayer(id) catch |err| break :blk err;
            break :blk {};
        },
        .delete_layer => self.canvas.deleteLayer(id),
        .move_layer_up => if (index + 1 < self.canvas.layers.items.len) self.canvas.moveLayer(id, index + 1) else {},
        .move_layer_down => if (index > 0) self.canvas.moveLayer(id, index - 1) else {},
        .merge_layer_down => self.canvas.mergeDown(id),
        .clear_layer => self.canvas.clearLayer(id),
        .layer_visible => self.canvas.setLayerVisible(id, !active.visible),
        .layer_locked => self.canvas.setLayerLocked(id, !active.locked),
        .layer_blend => blk: {
            const Mode = @TypeOf(active.blend_mode);
            const next = (@as(usize, @backingInt(active.blend_mode)) + 1) % std.enums.values(Mode).len;
            break :blk self.canvas.setLayerBlendMode(id, @fromBackingInt(@intCast(next)));
        },
        else => return,
    };
    result catch {
        self.setStatus("Layer action unavailable", .{});
        return;
    };
    self.layer_scroll = @min(self.layer_scroll, self.canvas.layers.items.len -| 1);
    self.history_scroll = 0;
    self.syncDocument();
}

pub fn previewLayerOpacity(self: *App, opacity: u8) void {
    self.pending_layer_opacity = opacity;
    if (self.preview_pixels == null) self.preview_pixels = a.alloc(u32, self.canvas.pixels.len) catch return;
    self.canvas.compositeWithActiveOpacity(self.preview_pixels.?, opacity) catch self.clearPreview();
    self.dirty = true;
}

pub fn layerOpacity(self: *App, opacity: u8) void {
    self.canvas.setLayerOpacity(self.canvas.activeLayer().id, opacity) catch {
        self.setStatus("Could not change layer opacity", .{});
        return;
    };
    self.syncDocument();
}

pub fn selectLayer(self: *App, slot: usize) void {
    const index = self.layer_scroll + slot;
    if (index >= self.canvas.layers.items.len) return;
    const id = self.canvas.layers.items[self.canvas.layers.items.len - 1 - index].id;
    self.canvas.selectLayer(id) catch return;
    self.dirty = true;
}

pub fn historySelect(self: *App, slot: usize) void {
    const index = self.history_scroll + slot;
    const redo = self.canvas.redoCount();
    if (index < redo) {
        for (0..redo - index) |_| _ = self.canvas.redo();
    } else {
        for (0..@min(index - redo, self.canvas.historyCount())) |_| _ = self.canvas.undo();
    }
    self.syncDocument();
}

pub fn zoomBy(self: *App, multiplier: f64) void {
    const doc = self.documents.activeDocument();
    doc.zoom = std.math.clamp(doc.zoom * multiplier, 0.125, 16);
    self.dirty = true;
}

pub fn zoomAt(self: *App, multiplier: f64, x: f64, y: f64) void {
    const before = self.geometry().canvas;
    const doc = self.documents.activeDocument();
    const previous = doc.zoom;
    doc.zoom = std.math.clamp(previous * multiplier, 0.125, 16);
    const ratio = doc.zoom / previous;
    const center_x = before.x + before.w / 2;
    const center_y = before.y + before.h / 2;
    doc.pan_x += (x - center_x) * (1 - ratio);
    doc.pan_y += (y - center_y) * (1 - ratio);
    self.dirty = true;
}

pub fn resetView(self: *App) void {
    const doc = self.documents.activeDocument();
    doc.zoom = 1;
    doc.pan_x = 0;
    doc.pan_y = 0;
    self.dirty = true;
}

pub fn updateSelection(self: *App, point: raster.Point) void {
    const max_x: i32 = @intCast(self.canvas.width);
    const max_y: i32 = @intCast(self.canvas.height);
    const x1 = std.math.clamp(self.shape_origin.x, 0, max_x);
    const y1 = std.math.clamp(self.shape_origin.y, 0, max_y);
    const x2 = std.math.clamp(point.x, 0, max_x);
    const y2 = std.math.clamp(point.y, 0, max_y);
    self.selection = .{ .x = @min(x1, x2), .y = @min(y1, y2), .w = @intCast(@abs(x2 - x1)), .h = @intCast(@abs(y2 - y1)) };
}

pub fn copySelection(self: *App, cut: bool) void {
    const selection = self.selection orelse return;
    if (selection.w == 0 or selection.h == 0) return;
    const layer = self.canvas.activeLayer();
    if (cut and !layer.editable()) {
        self.setStatus("Select an editable layer", .{});
        return;
    }
    const image = raster.crop(a, .{ .width = self.canvas.width, .height = self.canvas.height, .pixels = @constCast(layer.pixels) }, selection) catch return;
    if (self.copied_pixels) |*old| old.deinit(a);
    self.copied_pixels = image;
    if (cut) {
        const pixels = self.canvas.beginEdit("Cut selection") catch return;
        _ = brush.eraseRect(target(self, pixels), selection);
        _ = self.canvas.finishEdit();
        self.syncDocument();
    }
}

pub fn pasteSelection(self: *App) void {
    const source = self.copied_pixels orelse return;
    const pixels = self.canvas.beginEdit("Paste selection") catch return;
    const at: raster.Point = if (self.selection) |sel| .{ .x = sel.x, .y = sel.y } else .{ .x = 0, .y = 0 };
    _ = raster.paste(target(self, pixels), source.raster(), at, 255);
    _ = self.canvas.finishEdit();
    self.syncDocument();
}

pub fn cropSelection(self: *App) void {
    const selection = self.selection orelse return;
    if (selection.w == 0 or selection.h == 0) return;
    self.canvas.crop(@intCast(selection.x), @intCast(selection.y), selection.w, selection.h) catch {
        self.setStatus("Could not crop this document", .{});
        return;
    };
    self.selection = null;
    self.resetView();
    self.syncDocument();
}

pub fn transform(self: *App, command: enum { flip_h, flip_v, rotate_cw, rotate_ccw, invert, grayscale, warm }) void {
    switch (command) {
        .flip_h => self.canvas.flipHorizontal() catch {
            self.setStatus("Could not flip this document", .{});
            return;
        },
        .flip_v => self.canvas.flipVertical() catch {
            self.setStatus("Could not flip this document", .{});
            return;
        },
        .rotate_cw, .rotate_ccw => self.canvas.rotate90(command == .rotate_cw) catch {
            self.setStatus("Could not rotate this document", .{});
            return;
        },
        else => {
            const pixels = self.canvas.beginEdit(@tagName(command)) catch return;
            const image = target(self, pixels);
            _ = switch (command) {
                .invert => raster.filter(image, .invert),
                .grayscale => raster.filter(image, .grayscale),
                .warm => raster.filter(image, .warm),
                else => unreachable,
            };
            _ = self.canvas.finishEdit();
        },
    }
    self.selection = null;
    self.syncDocument();
}
