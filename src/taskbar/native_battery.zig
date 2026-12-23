//! Native host of the shared battery-details presentation. Power-profile
//! controls are deliberately absent until a native profile service owns them.
const std = @import("std");
const ui = @import("ui");
const battery = @import("battery.zig");
const view = @import("../battery_view.zig");
const Box = @import("native.zig").Box;
const Position = @import("config").types.TaskbarPosition;
const Inspection = ui.client_inspection;
const Popup = @This();
const width: f32 = 368;
const height: f32 = 356;

open: bool = false,
box: Box = .{},
factor: f32 = 1,
pointer_inside: bool = false,
state: battery.State = .{},

pub fn show(self: *Popup) void {
    if (self.state.percent == null) return;
    self.open = true;
}

pub fn dismiss(self: *Popup) void {
    self.open = false;
    self.box = .{};
    self.pointer_inside = false;
}

pub fn update(self: *Popup, state: battery.State) bool {
    if (std.meta.eql(self.state, state)) return false;
    self.state = state;
    if (state.percent == null) self.dismiss();
    return true;
}

pub fn layout(self: *Popup, work: Box, anchor: Box, position: Position) void {
    self.box = .{};
    if (!self.open or work.width <= 0 or work.height <= 0 or anchor.width <= 0) return;
    self.factor = @min(1, @min(@as(f32, @floatFromInt(@max(1, work.width - 24))) / width, @as(f32, @floatFromInt(@max(1, work.height - 24))) / height));
    const w: i32 = @max(1, @as(i32, @intFromFloat(@round(width * self.factor))));
    const h: i32 = @max(1, @as(i32, @intFromFloat(@round(height * self.factor))));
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

pub fn motion(self: *Popup, x: f64, y: f64, inside: bool) void {
    self.pointer_inside = self.open and inside and self.box.contains(x, y);
}

pub fn button(self: *Popup, pressed: bool) void {
    if (pressed and !self.pointer_inside) self.dismiss();
}

pub fn paint(self: *Popup, ptr: [*c]u32) bool {
    if (!self.open or self.box.width <= 0 or self.box.height <= 0) return false;
    const pixels = ptr[0..@intCast(self.box.width * self.box.height)];
    @memset(pixels, 0);
    var renderer = ui.paint.Renderer.init(pixels, self.box.width, self.box.height, self.factor);
    const palette = ui.theme.shellPalette();
    renderer.palette = palette;
    const fill = palette.popup_bg orelse palette.window_bg;
    renderer.fillRect(0, 0, width, height, .{ .color = fill, .radius = palette.calendar_radius, .border_width = 1, .border_color = palette.border });
    view.drawDetails(&renderer, self.state, palette);
    return true;
}

pub fn snapshot(self: *const Popup) ?Inspection.MenuState {
    if (!self.open or self.box.width <= 0) return null;
    return .{ .kind = "battery", .rows = &.{} };
}
