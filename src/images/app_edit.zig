//! Editing: pending close or select, replacing the image, undo and cropping.

const std = @import("std");
const i18n = @import("i18n");
const tr = i18n.tr;
const c = @import("../files/c.zig").api;
const decoder = @import("loader.zig");
const view = @import("view.zig");
const Rect = view.Rect;
const edit = @import("edit.zig");
const ui_theme = @import("ui").theme;
const app_mod = @import("app.zig");
const App = app_mod.App;
const setSource = app_mod.setSource;

pub fn requestClose(self: *App) void {
    if (self.operation != null) {
        self.message(tr("Please wait for the file operation to finish."));
        return;
    }
    self.cancelDrag();
    if (self.modified or self.hasCropSelection()) {
        self.pending = .close;
        self.dialog = .discard;
        self.notice_len = 0;
        self.dirty = true;
    } else self.closed = true;
}

pub fn requestSelect(self: *App, index: usize) void {
    if (index == self.selected or self.operation != null) return;
    self.cancelDrag();
    if (self.modified or self.hasCropSelection()) {
        self.pending = .{ .select = index };
        self.dialog = .discard;
        self.notice_len = 0;
        self.dirty = true;
    } else self.select(index);
}

pub fn finishPending(self: *App) void {
    const pending = self.pending;
    self.pending = .none;
    self.dialog = .none;
    switch (pending) {
        .none => {},
        .close => self.closed = true,
        .select => |index| self.select(index),
    }
    self.dirty = true;
}

pub fn replaceImage(self: *App, image: decoder.Image) void {
    self.cancelDrag();
    if (self.original == null) self.original = self.image else if (self.image) |image_value| image_value.deinit();
    self.image = image;
    self.modified = true;
    self.crop_mode = false;
    self.crop_drag = false;
    self.view.reset();
    self.storeThumb(self.selected, decoder.makeThumbnail(image) catch null);
    self.notice_len = 0;
    self.setTitle();
    self.dirty = true;
}

pub fn undo(self: *App) void {
    const original = self.original orelse return;
    if (self.image) |image| image.deinit();
    self.image = original;
    self.original = null;
    self.modified = false;
    self.crop_mode = false;
    self.crop_drag = false;
    self.view.reset();
    self.storeThumb(self.selected, decoder.makeThumbnail(original) catch null);
    self.message(tr("Edits undone."));
    self.setTitle();
}

pub fn imageRect(self: *const App) Rect {
    const box = self.canvas();
    const image = self.image orelse return box;
    const zoom = self.view.scale(box, @floatFromInt(image.w), @floatFromInt(image.h));
    const w = @as(f64, @floatFromInt(image.w)) * zoom;
    const h = @as(f64, @floatFromInt(image.h)) * zoom;
    return .{ .x = box.x + (box.w - w) / 2 + self.view.pan_x, .y = box.y + (box.h - h) / 2 + self.view.pan_y, .w = w, .h = h };
}

pub fn imagePoint(self: *const App, x: f64, y: f64) [2]f64 {
    const image = self.image.?;
    const shown = self.imageRect();
    return .{ std.math.clamp((x - shown.x) * @as(f64, @floatFromInt(image.w)) / shown.w, 0, @as(f64, @floatFromInt(image.w))), std.math.clamp((y - shown.y) * @as(f64, @floatFromInt(image.h)) / shown.h, 0, @as(f64, @floatFromInt(image.h))) };
}

pub fn beginCrop(self: *App) void {
    const image = self.image orelse return;
    self.crop_mode = true;
    self.view.reset();
    self.dragging = false;
    self.crop_rect = .{ .x = 0, .y = 0, .w = @floatFromInt(image.w), .h = @floatFromInt(image.h) };
    self.notice_len = 0;
    self.dirty = true;
}

pub fn hasCropSelection(self: *const App) bool {
    const image = self.image orelse return false;
    const crop_rect = self.crop_rect;
    return self.crop_mode and crop_rect.w >= 1 and crop_rect.h >= 1 and
        (crop_rect.x >= 1 or crop_rect.y >= 1 or @ceil(crop_rect.x + crop_rect.w) < @as(f64, @floatFromInt(image.w)) or @ceil(crop_rect.y + crop_rect.h) < @as(f64, @floatFromInt(image.h)));
}

pub fn applyCrop(self: *App) void {
    const image = self.image orelse return;
    const crop_rect = self.crop_rect;
    const x: i32 = @intFromFloat(@floor(crop_rect.x));
    const y: i32 = @intFromFloat(@floor(crop_rect.y));
    const w: i32 = @min(image.w, @as(i32, @intFromFloat(@ceil(crop_rect.x + crop_rect.w)))) - x;
    const h: i32 = @min(image.h, @as(i32, @intFromFloat(@ceil(crop_rect.y + crop_rect.h)))) - y;
    if (crop_rect.w < 1 or crop_rect.h < 1) {
        self.message(tr("Drag a larger crop selection."));
        return;
    }
    if (x == 0 and y == 0 and w == image.w and h == image.h) {
        self.crop_mode = false;
        self.dirty = true;
        return;
    }
    self.replaceImage(edit.crop(image, x, y, w, h) catch {
        self.message(tr("Could not crop this selection."));
        return;
    });
}

pub fn drawCrop(self: *const App, cr: *c.cairo_t) void {
    const source = self.image orelse return;
    const image = self.imageRect();
    const zoom = image.w / @as(f64, @floatFromInt(source.w));
    const rect = Rect{ .x = image.x + self.crop_rect.x * zoom, .y = image.y + self.crop_rect.y * zoom, .w = self.crop_rect.w * zoom, .h = self.crop_rect.h * zoom };
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    const box = self.canvas();
    c.cairo_rectangle(cr, box.x, box.y, box.w, box.h);
    c.cairo_clip(cr);
    c.cairo_set_fill_rule(cr, c.CAIRO_FILL_RULE_EVEN_ODD);
    c.cairo_rectangle(cr, image.x, image.y, image.w, image.h);
    c.cairo_rectangle(cr, rect.x, rect.y, rect.w, rect.h);
    setSource(cr, ui_theme.global.image_crop_shade);
    c.cairo_fill(cr);
    setSource(cr, ui_theme.global.image_crop_border);
    c.cairo_set_line_width(cr, 1.5);
    c.cairo_rectangle(cr, rect.x, rect.y, rect.w, rect.h);
    c.cairo_stroke(cr);
    setSource(cr, ui_theme.global.image_crop_grid);
    c.cairo_set_line_width(cr, 1);
    for (1..3) |third| {
        const fraction = @as(f64, @floatFromInt(third)) / 3;
        c.cairo_move_to(cr, rect.x + rect.w * fraction, rect.y);
        c.cairo_line_to(cr, rect.x + rect.w * fraction, rect.y + rect.h);
        c.cairo_move_to(cr, rect.x, rect.y + rect.h * fraction);
        c.cairo_line_to(cr, rect.x + rect.w, rect.y + rect.h * fraction);
    }
    c.cairo_stroke(cr);
}
