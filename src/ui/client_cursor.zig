//! A client window's pointer cursor, and which resize edge asks for which one.
//! The compositor draws the shape where it offers wp_cursor_shape, so it follows
//! its theme and output scale; otherwise the session's theme is drawn on a
//! surface of the client's own.
const std = @import("std");
const wl = @import("wayland").client.wl;
const wp = @import("wayland").client.wp;
const xdg = @import("wayland").client.xdg;
const Self = @This();
const xcursor = @import("xcursor.zig");
const Pool = @import("window_buffer.zig").Pool;
const clock = @import("platform").clock;
const c = @import("c_gfx");

const Playback = struct {
    pointer: *wl.Pointer,
    cursor: xcursor.Cursor,
    started_ms: i64,
    displayed: ?usize = null,
};

manager: ?*wp.CursorShapeManagerV1 = null,
device: ?*wp.CursorShapeDeviceV1 = null,
/// What `show` draws on and from without the shape protocol (`createFallback`).
surface: ?*wl.Surface = null,
theme: ?xcursor.Theme = null,
buffers: Pool = .{ .name = "rediwm-cursor" },
playback: ?Playback = null,
/// The latest wl_pointer.enter serial, and what `show` has set since.
serial: u32 = 0,
shown: [*:0]const u8 = "",

pub fn bind(self: *Self, registry: *wl.Registry, name: u32, interface: []const u8, version: u32) void {
    if (std.mem.eql(u8, interface, "wp_cursor_shape_manager_v1") and self.manager == null) {
        self.manager = registry.bind(name, wp.CursorShapeManagerV1, @min(version, 1)) catch null;
    }
}

/// Called after binding globals. The protocol path needs neither a surface
/// nor any theme files.
pub fn createFallback(self: *Self, compositor: *wl.Compositor, shm: *wl.Shm) !void {
    if (self.manager != null) return;
    self.surface = try compositor.createSurface();
    self.buffers.shm = shm;
    self.loadTheme();
}

fn loadTheme(self: *Self) void {
    if (self.theme == null) {
        self.theme = xcursor.Theme.init(std.heap.c_allocator, .environment()) catch return;
    }
}

/// For clients that will lose filesystem access, cache the content cursors
/// and the resize edges before entering the sandbox.
pub fn preload(self: *Self, names: []const []const u8) void {
    if (self.manager != null) return;
    self.loadTheme();
    const theme = if (self.theme) |*theme| theme else return;
    for (names) |name| _ = theme.get(name);
    for (std.meta.tags(xdg.Toplevel.ResizeEdge)) |edge| _ = theme.get(std.mem.span(nameForEdge(edge)));
}

pub fn clearPointer(self: *Self) void {
    self.reset();
    if (self.device) |device| device.destroy();
    self.device = null;
}

pub fn deinit(self: *Self) void {
    self.clearPointer();
    if (self.manager) |manager| manager.destroy();
    self.manager = null;
    if (self.theme) |*theme| theme.deinit();
    self.theme = null;
    if (self.surface) |surface| surface.destroy();
    self.surface = null;
    self.buffers.deinit();
}

/// Another surface may have changed the seat's one pointer cursor meanwhile.
pub fn entered(self: *Self, serial: u32) void {
    self.reset();
    self.serial = serial;
}

/// Stop any animation on pointer leave, hide or a change of shape.
pub fn reset(self: *Self) void {
    self.playback = null;
    self.shown = "";
}

/// Shows the cursor called `name`, unless it is the one already showing. `name`
/// is kept, so pass a literal.
pub fn show(self: *Self, pointer: *wl.Pointer, name: [*:0]const u8) void {
    const wanted = std.mem.span(name);
    if (std.mem.eql(u8, std.mem.span(self.shown), wanted)) return;
    self.reset();
    if (self.set(pointer, self.serial, wanted)) {
        self.shown = name;
        return;
    }
    if (self.surface == null) return;
    const cursor = if (self.theme) |*theme| theme.get(wanted) orelse theme.get("default") orelse arrow else arrow;
    self.shown = name;
    const now = clock.monotonicMs();
    self.playback = .{ .pointer = pointer, .cursor = cursor, .started_ms = now };
    _ = self.step(now);
}

/// Call before flushing the display. Return the time until the next frame,
/// or null when a static cursor is ready or both buffers await release.
pub fn step(self: *Self, now_ms: i64) ?i64 {
    const active = if (self.playback) |*active| active else return null;
    const phase = active.cursor.phase(@max(0, now_ms - active.started_ms));
    if (phase.index != active.displayed) {
        const frame = active.cursor.frames[phase.index];
        const buffer = self.buffers.acquire(@intCast(frame.width), @intCast(frame.height)) catch {
            self.reset();
            return null;
        } orelse return null;
        c.cairo_surface_flush(buffer.image);
        @memcpy(@as([*]u32, @ptrCast(@alignCast(buffer.memory))), frame.pixels);
        c.cairo_surface_mark_dirty(buffer.image);
        const surface = self.surface.?;
        active.pointer.setCursor(self.serial, surface, @intCast(frame.hotspot_x), @intCast(frame.hotspot_y));
        self.buffers.submit(buffer);
        surface.attach(buffer.wl_buffer, 0, 0);
        surface.damage(0, 0, buffer.w, buffer.h);
        surface.commit();
        active.displayed = phase.index;
    }
    const remaining = phase.remaining_ms orelse {
        self.playback = null;
        return null;
    };
    return remaining;
}

/// Fold a cursor frame into an existing poll timeout (-1 for no deadline).
pub fn pollTimeout(self: *Self, now_ms: i64, timeout: i32) i32 {
    const wait: i32 = @intCast(@min(self.step(now_ms) orelse return timeout, std.math.maxInt(i32)));
    return if (timeout < 0) wait else @min(timeout, wait);
}

/// No cursor over this surface until the next `show`.
pub fn hide(self: *Self, pointer: *wl.Pointer) void {
    self.reset();
    pointer.setCursor(self.serial, null, 0, 0);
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

// Keep a visible pointer even on installations with no usable Xcursor files.
const arrow_pixels = blk: {
    const rows = [_][]const u8{
        "#",           "##",          "#.#",         "#..#",
        "#...#",       "#....#",      "#.....#",     "#......#",
        "#.......#",   "#........#",  "#.........#", "#.....#####",
        "#...#..#",    "#..# #..#",   "#.#   #..#",  "##    #..#",
        "#      #..#", "       #..#", "        ##",
    };
    var pixels: [12 * rows.len]u32 = @splat(0);
    for (rows, 0..) |row, y| {
        for (row, 0..) |char, x| {
            pixels[y * 12 + x] = switch (char) {
                '#' => 0xffffffff,
                '.' => 0xff000000,
                else => 0,
            };
        }
    }
    break :blk pixels;
};
pub const arrow: xcursor.Cursor = .{
    .nominal = 20,
    .cycle_ms = 0,
    .frames = &.{.{
        .width = 12,
        .height = arrow_pixels.len / 12,
        .hotspot_x = 0,
        .hotspot_y = 0,
        .delay_ms = 0,
        .pixels = &arrow_pixels,
    }},
};
