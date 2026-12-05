//! A client window's pointer cursor, and which resize edge asks for which one.
//! The compositor draws the shape where it offers wp_cursor_shape, so it follows
//! its theme and output scale; otherwise the session's theme is drawn on a
//! surface of the client's own.
const std = @import("std");
const wl = @import("wayland").client.wl;
const wp = @import("wayland").client.wp;
const xdg = @import("wayland").client.xdg;
const Self = @This();

manager: ?*wp.CursorShapeManagerV1 = null,
device: ?*wp.CursorShapeDeviceV1 = null,
/// What `show` draws on and from without the shape protocol (`createFallback`).
surface: ?*wl.Surface = null,
theme: ?*wl.CursorTheme = null,
/// The latest wl_pointer.enter serial, and what `show` has set since.
serial: u32 = 0,
shown: [*:0]const u8 = "",

pub fn bind(self: *Self, registry: *wl.Registry, name: u32, interface: []const u8, version: u32) void {
    if (std.mem.eql(u8, interface, "wp_cursor_shape_manager_v1") and self.manager == null) {
        self.manager = registry.bind(name, wp.CursorShapeManagerV1, @min(version, 1)) catch null;
    }
}

/// Without the shape protocol, `show` draws the session's theme on a surface of
/// the client's own: this makes both. Call once the registry globals are bound;
/// `deinit` releases them.
pub fn createFallback(self: *Self, compositor: *wl.Compositor, shm: *wl.Shm) !void {
    if (self.manager != null) return;
    self.surface = try compositor.createSurface();
    self.theme = loadFallback(shm);
}

pub fn clearPointer(self: *Self) void {
    if (self.device) |device| device.destroy();
    self.device = null;
}

pub fn deinit(self: *Self) void {
    self.clearPointer();
    if (self.manager) |manager| manager.destroy();
    self.manager = null;
    if (self.theme) |theme| theme.destroy();
    self.theme = null;
    if (self.surface) |surface| surface.destroy();
    self.surface = null;
}

/// The pointer entered the surface. What was shown before is stale: another
/// surface may have changed the seat's one pointer cursor meanwhile.
pub fn entered(self: *Self, serial: u32) void {
    self.serial = serial;
    self.shown = "";
}

/// Shows the cursor called `name`, unless it is the one already showing. `name`
/// is kept, so pass a literal.
pub fn show(self: *Self, pointer: *wl.Pointer, name: [*:0]const u8) void {
    if (std.mem.eql(u8, std.mem.span(self.shown), std.mem.span(name))) return;
    if (!self.set(pointer, self.serial, std.mem.span(name))) {
        const theme = self.theme orelse return;
        const surface = self.surface orelse return;
        const cursor = theme.getCursor(name) orelse theme.getCursor("default") orelse theme.getCursor("left_ptr") orelse return;
        if (cursor.image_count == 0) return;
        const image = cursor.images[0];
        const buffer = image.getBuffer() catch return;
        pointer.setCursor(self.serial, surface, @intCast(image.hotspot_x), @intCast(image.hotspot_y));
        surface.attach(buffer, 0, 0);
        surface.damage(0, 0, @intCast(image.width), @intCast(image.height));
        surface.commit();
    }
    self.shown = name;
}

/// No cursor over this surface until the next `show`.
pub fn hide(self: *Self, pointer: *wl.Pointer) void {
    pointer.setCursor(self.serial, null, 0, 0);
    self.shown = "";
}

/// How close to a window's edge the pointer resizes it, in surface pixels.
pub const resize_margin: f64 = 6;

/// The resize edge at (`x`, `y`) in a `width` x `height` window, if any.
pub fn edgeAt(x: f64, y: f64, width: f64, height: f64) ?xdg.Toplevel.ResizeEdge {
    const left = x <= resize_margin;
    const right = x >= width - resize_margin;
    const top = y <= resize_margin;
    const bottom = y >= height - resize_margin;
    if (top and left) return .top_left;
    if (top and right) return .top_right;
    if (bottom and left) return .bottom_left;
    if (bottom and right) return .bottom_right;
    if (top) return .top;
    if (bottom) return .bottom;
    if (left) return .left;
    if (right) return .right;
    return null;
}

pub fn nameForEdge(edge: xdg.Toplevel.ResizeEdge) [*:0]const u8 {
    return switch (edge) {
        .top => "n-resize",
        .bottom => "s-resize",
        .left => "w-resize",
        .right => "e-resize",
        .top_left => "nw-resize",
        .top_right => "ne-resize",
        .bottom_left => "sw-resize",
        .bottom_right => "se-resize",
        .none => "default",
        else => "default",
    };
}

pub fn set(self: *Self, pointer: *wl.Pointer, serial: u32, name: []const u8) bool {
    const manager = self.manager orelse return false;
    var buf: [64]u8 = undefined;
    if (name.len > buf.len) return false;
    for (name, 0..) |char, i| buf[i] = if (char == '-') '_' else char;
    const shape = std.meta.stringToEnum(wp.CursorShapeDeviceV1.Shape, buf[0..name.len]) orelse return false;
    if (self.device == null) self.device = manager.getPointer(pointer) catch return false;
    self.device.?.setShape(serial, shape);
    return true;
}

/// Older compositors use client surfaces; honour the session's theme and size.
pub fn loadFallback(shm: *wl.Shm) ?*wl.CursorTheme {
    const size = if (std.c.getenv("XCURSOR_SIZE")) |value|
        std.fmt.parseInt(u32, std.mem.span(value), 10) catch 24
    else
        24;
    return wl.CursorTheme.load(std.c.getenv("XCURSOR_THEME"), @intCast(std.math.clamp(size, 1, 256)), shm) catch null;
}
