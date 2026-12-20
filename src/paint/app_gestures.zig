//! Raster gestures with one model transaction from pointer press to release.
const std = @import("std");
const kit = @import("app_kit");
const c = kit.c;
const App = @import("app.zig").App;
const raster = @import("raster_tools.zig");
const brush = @import("brush_tools.zig");
const view = @import("view.zig");

fn target(self: *App) ?raster.Raster {
    return .{
        .width = self.canvas.width,
        .height = self.canvas.height,
        .pixels = self.stroke_pixels orelse return null,
    };
}

pub fn beginSpecialty(self: *App, point: raster.Point) void {
    self.stroke_pixels = self.canvas.beginEdit(if (self.tool == .calligraphy) "Calligraphy" else "Airbrush") catch {
        self.setStatus("Select an editable layer", .{});
        return;
    };
    self.drag = .specialty;
    self.shape_end = point;
    self.last_spray_ms = kit.ui.anim.nowMs();
    self.extendSpecialty(point);
}

pub fn extendSpecialty(self: *App, point: raster.Point) void {
    const image = target(self) orelse return;
    const color = raster.premultiply(self.color);
    const size: f64 = @floatFromInt(self.canvas.brush_size);
    const opacity = self.canvas.brush_opacity;
    const changed = if (self.tool == .calligraphy)
        brush.calligraphySegment(image, self.canvas.editOriginal() orelse return, self.shape_end, point, color, opacity, size, self.brush_angle)
    else
        brush.airbrushSegment(image, self.shape_end, point, color, opacity, size, self.airbrush_density, &self.brush_seed);
    self.shape_end = point;
    if (changed) {
        self.canvas.refreshEdit();
        self.dirty = true;
    }
}

pub fn sprayTick(self: *App, now: i64) void {
    if (self.drag != .specialty or self.tool != .airbrush) return;
    if (now - self.last_spray_ms < 40) return;
    self.last_spray_ms = now;
    const image = target(self) orelse return;
    const size: f64 = @floatFromInt(self.canvas.brush_size);
    if (brush.airbrushDab(image, self.shape_end, raster.premultiply(self.color), self.canvas.brush_opacity, size, self.airbrush_density, &self.brush_seed)) {
        self.canvas.refreshEdit();
        self.dirty = true;
    }
}

pub fn finishSpecialty(self: *App) void {
    self.stroke_pixels = null;
    _ = self.canvas.finishEdit();
    self.syncDocument();
}

pub fn commitText(self: *App) void {
    const point = self.text_point orelse return;
    defer {
        self.text_point = null;
        self.text_len = 0;
        self.dirty = true;
    }
    if (self.text_len == 0) return;
    const pixels = self.canvas.beginEdit("Text") catch {
        self.setStatus("Select an editable layer", .{});
        return;
    };
    const width: c_int = @intCast(self.canvas.width);
    const height: c_int = @intCast(self.canvas.height);
    const surface = c.cairo_image_surface_create_for_data(@ptrCast(pixels.ptr), c.CAIRO_FORMAT_ARGB32, width, height, width * 4) orelse {
        self.canvas.cancelEdit();
        return;
    };
    {
        defer c.cairo_surface_destroy(surface);
        const cr = c.cairo_create(surface) orelse {
            self.canvas.cancelEdit();
            return;
        };
        defer c.cairo_destroy(cr);
        if (c.cairo_status(cr) != c.CAIRO_STATUS_SUCCESS) {
            self.canvas.cancelEdit();
            return;
        }
        var color = view.toColor(self.color);
        color[3] *= @as(f32, @floatFromInt(self.canvas.brush_opacity)) / 255;
        kit.ui.cairo.setSource(cr, color);
        const size: f64 = @max(8, @as(f64, @floatFromInt(self.canvas.brush_size)));
        kit.ui.cairo.drawStyledText(cr, self.text_bytes[0..self.text_len], @floatFromInt(point.x), @as(f64, @floatFromInt(point.y)) + size, size, view.textFont(self), self.text_italic);
        c.cairo_surface_flush(surface);
    }
    _ = self.canvas.finishEdit();
    self.syncDocument();
    self.setStatus("Text applied", .{});
}

pub fn handleTextKey(self: *App, symbol: u32, utf8: []const u8) void {
    if (self.ctrl or self.alt) return;
    switch (symbol) {
        c.XKB_KEY_Escape => {
            self.text_point = null;
            self.text_len = 0;
            self.setStatus("Text canceled", .{});
        },
        c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => commitText(self),
        c.XKB_KEY_BackSpace => if (self.text_len > 0) {
            self.text_len -= 1;
            while (self.text_len > 0 and (self.text_bytes[self.text_len] & 0xc0) == 0x80)
                self.text_len -= 1;
        },
        else => if (utf8.len > 0 and self.text_len + utf8.len <= self.text_bytes.len and
            std.unicode.utf8ValidateSlice(utf8) and utf8[0] >= 0x20)
        {
            @memcpy(self.text_bytes[self.text_len..][0..utf8.len], utf8);
            self.text_len += utf8.len;
        },
    }
    self.dirty = true;
}
