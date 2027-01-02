//! Native taskbar host for the same calendar content as the wlroots popup.
const std = @import("std");
const c = @import("c");
const gfx = @import("c_gfx");
const ui = @import("ui");
const view = @import("../calendar_view.zig");
const surface_geometry = @import("../shell_surface_geometry.zig");
const controls = @import("../calendar_controls.zig");
const WorldClocks = @import("../calendar_world_clocks.zig");
const placement = @import("native_popup.zig");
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
tail: placement.Tail = .{},
factor: f32 = 1,
painted: ?surface_geometry.Raster = null,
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
    self.painted = null;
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
    self.painted = null;
    const prior = self.box;
    self.box = .{};
    defer if (!std.meta.eql(prior, self.box)) {
        self.pointer = null;
        self.pressed = null;
    };
    if (!self.open or work.width <= 0 or work.height <= 0 or anchor.width <= 0) return;
    const room_w: f32 = @floatFromInt(@max(1, work.width - 24));
    const room_h: f32 = @floatFromInt(@max(1, work.height - 24));
    var tail: placement.Tail = .on(position, 16);
    self.geometry = view.Geometry.measure(self.year, self.month, self.prefs, self.world_clocks.len, room_h, tail.height);
    const full_height = self.geometry.body_height + tail.height;
    self.factor = @min(1, @min(room_w / 368, room_h / full_height));
    const w: i32 = @max(1, @as(i32, @intFromFloat(@round(368 * self.factor))));
    const h: i32 = @max(1, @as(i32, @intFromFloat(@round(full_height * self.factor))));
    self.box = placement.place(work, anchor, position, w, h, .difference);
    tail.aim(anchor, self.box, self.factor, 368);
    self.tail = tail;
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
    self.painted = null;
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

// Classic's calendar-specific pointed border is not a rounded popup
// material. Keep it and its own text palette on the ordinary path.
pub fn supportsSmoke(self: *const Popup) bool {
    const tokens = ui.theme.shellPalette();
    return self.open and self.box.width > 0 and self.box.height > 0 and
        (self.tail.height == 0 or tokens.popup_bg != null or tokens.popup_blur);
}

pub fn paint(self: *Popup, ptr: [*c]u32) bool {
    self.painted = null;
    const raster = surface_geometry.Raster.atDensity(self.box.width, self.box.height, 1) orelse return false;
    return self.paintLayer(ptr, raster, false);
}

pub fn paintAtScale(self: *Popup, ptr: [*c]u32, width: i32, height: i32, density: f32) bool {
    self.painted = null;
    const raster = surface_geometry.Raster.forMenu(self.box, Box{ .width = width, .height = height }) orelse return false;
    if (raster.scale != density or !self.paintLayer(ptr, raster, false)) return false;
    self.painted = raster;
    return true;
}

pub fn paintControls(self: *Popup, ptr: [*c]u32, raster: surface_geometry.Raster) bool {
    if (!self.supportsSmoke() or !std.meta.eql(self.painted orelse return false, raster)) return false;
    return self.paintLayer(ptr, raster, true);
}

fn paintLayer(self: *Popup, ptr: [*c]u32, raster: surface_geometry.Raster, edge_only: bool) bool {
    if (!self.open or ptr == null or self.box.width <= 0 or self.box.height <= 0) return false;
    const locale = view.timeLocale(std.heap.c_allocator, self.prefs.formats) orelse return false;
    defer c.freelocale(locale);
    const frame = surface_geometry.SurfaceFrame.init(raster, self.factor) orelse return false;
    const pixels = ptr[0 .. frame.pixelCount() orelse return false];
    @memset(pixels, 0);
    var renderer = ui.paint.Renderer.init(pixels, raster.width, raster.height, frame.paintScale());
    var tokens = ui.theme.shellPalette();
    renderer.palette = tokens;
    const tail = self.tail;
    if (tail.height != 0 and tokens.popup_bg == null and !tokens.popup_blur) {
        @import("../popup_background.zig").paintCalendar(&renderer, self.geometry.body_height, tail.height, tail.tip, tail.top);
    } else {
        const full_height = self.geometry.body_height + tail.height;
        if (edge_only) {
            @import("preview_frame.zig").paintEdge(&renderer, 368, full_height, .{ 0, 0, 0, 0 });
        } else {
            tail.paint(&renderer, 368, full_height);
        }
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
