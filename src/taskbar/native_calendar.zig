//! Native taskbar host for the same calendar content as the wlroots popup.
const std = @import("std");
const c = @import("c");
const gfx = @import("c_gfx");
const ui = @import("ui");
const view = @import("../calendar_view.zig");
const surface_geometry = @import("../shell_surface_geometry.zig");
const controls = @import("../calendar_controls.zig");
const WorldClocks = @import("../calendar_world_clocks.zig");
const Position = @import("config").types.TaskbarPosition;
const Box = @import("native.zig").Box;
const Inspection = ui.client_inspection;
const Popup = @This();

open: bool = false,
io: ?std.Io = null,
env: ?std.process.Environ = null,
prefs: view.Region = .{},
world_clocks: WorldClocks = .{},
year: i32 = 2026,
month: i32 = 1,
geometry: view.Geometry = undefined,
box: Box = .{},
factor: f32 = 1,
pointer: ?[2]f32 = null,
pressed: ?controls.Control = null,
glow: [3]ui.interaction_surface.GlowEntry = @splat(.{}),
next_tick: i64 = 0,
last_timestamp: ?i64 = null,

pub fn show(self: *Popup) void {
    self.dismiss();
    self.open = true;
    self.today();
    if (self.io) |io| if (self.env) |env| self.world_clocks.load(io, env);
    self.next_tick = 0;
    self.last_timestamp = null;
}

pub fn dismiss(self: *Popup) void {
    self.open = false;
    self.box = .{};
    self.world_clocks.deinit();
    self.pointer = null;
    self.pressed = null;
    self.glow = @splat(.{});
}

fn today(self: *Popup) void {
    const local = view.localNow();
    self.year = local.tm_year + 1900;
    self.month = local.tm_mon + 1;
}

pub fn tick(self: *Popup, delay: *c_int) bool {
    if (!self.open) return false;
    const now = ui.anim.nowMs();
    var changed = false;
    if (now >= self.next_tick) {
        const timestamp = c.time(null);
        self.next_tick = now + @import("clock.zig").tickDelay(false);
        const stamp = @divFloor(timestamp, 60);
        changed = self.last_timestamp != stamp;
        self.last_timestamp = stamp;
    }
    // No continuous redraw: only repaint when the displayed time changes.
    const wait: c_int = @intCast(@max(1, self.next_tick - now));
    delay.* = if (delay.* <= 0) wait else @min(delay.*, wait);
    return changed;
}

pub fn layout(self: *Popup, work: Box, anchor: Box, position: Position) void {
    const prior = self.box;
    self.box = .{};
    defer if (!std.meta.eql(prior, self.box)) {
        self.pointer = null;
        self.pressed = null;
    };
    if (!self.open or work.width <= 0 or work.height <= 0 or anchor.width <= 0) return;
    const room_w: f32 = @floatFromInt(@max(1, work.width - 24));
    const room_h: f32 = @floatFromInt(@max(1, work.height - 24));
    self.geometry = view.Geometry.measure(self.year, self.month, self.prefs, self.world_clocks.len, room_h, 0);
    const fit = surface_geometry.LogicalFit.measure(room_w, room_h, 368, self.geometry.body_height);
    self.factor = fit.factor;
    const w = @max(1, fit.width);
    const h = @max(1, fit.height);
    const ax = anchor.x + @divTrunc(anchor.width, 2);
    const ay = anchor.y + @divTrunc(anchor.height, 2);
    const x = switch (position) {
        .left => work.x + 12,
        .right => work.x + work.width - w - 12,
        else => ax - @divTrunc(w, 2),
    };
    const y = switch (position) {
        .top => work.y + 12,
        .bottom => work.y + work.height - h - 12,
        else => ay - @divTrunc(h, 2),
    };
    self.box = .{ .x = std.math.clamp(x, work.x, work.x + @max(0, work.width - w)), .y = std.math.clamp(y, work.y, work.y + @max(0, work.height - h)), .width = w, .height = h };
}

pub fn motion(self: *Popup, x: f64, y: f64, inside: bool) bool {
    if (!self.open) return false;
    const previous = self.pointer;
    self.pointer = if (inside and x >= @as(f64, @floatFromInt(self.box.x)) and y >= @as(f64, @floatFromInt(self.box.y)) and
        x < @as(f64, @floatFromInt(self.box.x + self.box.width)) and y < @as(f64, @floatFromInt(self.box.y + self.box.height)))
        .{ @as(f32, @floatCast(x - @as(f64, @floatFromInt(self.box.x)))) / self.factor, @as(f32, @floatCast(y - @as(f64, @floatFromInt(self.box.y)))) / self.factor }
    else
        null;
    if (std.meta.eql(previous, self.pointer)) return false;
    return ui.interaction_surface.resampleGlow(&self.glow, self.pointer);
}

fn operate(self: *Popup, control: controls.Control) void {
    switch (control) {
        .previous_month => view.navigate(self, -1),
        .next_month => view.navigate(self, 1),
        .today => self.today(),
    }
}

pub fn button(self: *Popup, down: bool) void {
    if (!self.open) return;
    const at = if (self.pointer) |p| controls.at(p[0], p[1]) else null;
    if (down) {
        self.pressed = at;
        return;
    }
    const previous = self.pressed;
    self.pressed = null;
    if (self.pointer == null) return self.dismiss();
    if (at) |control| if (previous == control) self.operate(control);
}

pub fn key(self: *Popup, sym: u32) void {
    switch (sym) {
        gfx.XKB_KEY_Escape => self.dismiss(),
        gfx.XKB_KEY_Left, gfx.XKB_KEY_Page_Up => self.operate(.previous_month),
        gfx.XKB_KEY_Right, gfx.XKB_KEY_Page_Down => self.operate(.next_month),
        gfx.XKB_KEY_Home => self.operate(.today),
        else => {},
    }
}

pub fn paint(self: *Popup, ptr: [*c]u32) bool {
    if (!self.open or self.box.width <= 0 or self.box.height <= 0) return false;
    const locale = view.timeLocale(std.heap.c_allocator, self.prefs.formats) orelse return false;
    defer c.freelocale(locale);
    // This host still paints the logical raster. A physical menu route is
    // a separate change; do not silently alter its current density here.
    const raster = surface_geometry.Raster.atDensity(self.box.width, self.box.height, 1) orelse return false;
    const frame = surface_geometry.SurfaceFrame.init(raster, self.factor) orelse return false;
    const pixels = ptr[0 .. frame.pixelCount() orelse return false];
    @memset(pixels, 0);
    var renderer = ui.paint.Renderer.init(pixels, raster.width, raster.height, frame.paintScale());
    var tokens = ui.theme.shellPalette();
    renderer.palette = tokens;
    const fill = tokens.popup_bg orelse [4]f32{ tokens.window_bg[0], tokens.window_bg[1], tokens.window_bg[2], tokens.calendar_opacity };
    renderer.fillRect(0, 0, 368, self.geometry.body_height, .{ .color = fill, .radius = tokens.calendar_radius, .border_width = 1, .border_color = tokens.calendar_border });
    if (tokens.popup_bg != null or tokens.popup_blur) {
        tokens.text_secondary = tokens.window_fg;
        tokens.faint = tokens.window_dim;
    }
    view.draw(self, &renderer, null, self.prefs, locale, self.geometry, tokens);
    return true;
}

pub fn snapshot(self: *const Popup, a: std.mem.Allocator) ?Inspection.MenuState {
    if (!self.open or self.box.width <= 0) return null;
    const rows = a.alloc(Inspection.MenuRow, controls.controls.len) catch return null;
    for (controls.controls, rows) |control, *row| {
        const rect = control.rect();
        row.* = .{ .id = std.fmt.allocPrint(a, "calendar/{s}", .{@tagName(control)}) catch return null, .enabled = true, .rect = .{ .x = @as(f64, @floatFromInt(self.box.x)) + rect.x * self.factor, .y = @as(f64, @floatFromInt(self.box.y)) + rect.y * self.factor, .w = rect.w * self.factor, .h = rect.h * self.factor } };
    }
    return .{ .kind = "calendar", .rows = rows };
}

test "native calendar paints shared content and steps months with actual hit boxes" {
    var popup: Popup = .{};
    defer popup.dismiss();
    popup.show();
    popup.year = 2026;
    popup.month = 12;
    const work = Box{ .width = 800, .height = 550 };
    const anchor = Box{ .x = 700, .y = 550, .width = 80, .height = 40 };
    popup.layout(work, anchor, .bottom);
    const pixels = try std.testing.allocator.alloc(u32, @intCast(popup.box.width * popup.box.height));
    defer std.testing.allocator.free(pixels);
    try std.testing.expect(popup.paint(pixels.ptr));
    try std.testing.expect(pixels[pixels.len / 2 + @as(usize, @intCast(@divTrunc(popup.box.width, 2)))] != 0);
    const rect = controls.Control.next_month.rect();
    _ = popup.motion(@as(f64, @floatFromInt(popup.box.x)) + (rect.x + 10) * popup.factor, @as(f64, @floatFromInt(popup.box.y)) + (rect.y + 10) * popup.factor, true);
    popup.button(true);
    popup.button(false);
    try std.testing.expectEqual(@as(i32, 2027), popup.year);
    try std.testing.expectEqual(@as(i32, 1), popup.month);
    popup.key(gfx.XKB_KEY_Left);
    try std.testing.expectEqual(@as(i32, 12), popup.month);
    popup.key(gfx.XKB_KEY_Escape);
    try std.testing.expect(!popup.open);
}

test "native calendar fits four taskbar edges and tiny outputs" {
    var popup: Popup = .{};
    defer popup.dismiss();
    popup.show();
    for (std.enums.values(Position)) |position| {
        const work = Box{ .x = 40, .y = 30, .width = 200, .height = 180 };
        popup.layout(work, .{ .x = 0, .y = 0, .width = 20, .height = 20 }, position);
        try std.testing.expect(popup.box.x >= work.x and popup.box.x + popup.box.width <= work.x + work.width);
        try std.testing.expect(popup.box.y >= work.y and popup.box.y + popup.box.height <= work.y + work.height);
    }
    var delay: c_int = 0;
    try std.testing.expect(popup.tick(&delay));
    try std.testing.expect(!popup.tick(&delay));
}
