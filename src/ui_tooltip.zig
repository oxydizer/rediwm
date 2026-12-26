//! Delayed compositor tooltip for hand-painted icon buttons. One timer and
//! one scene buffer, with no frame polling or pointer hit target.
const std = @import("std");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const sn = @import("node.zig");
const ui = @import("ui");
const PanelBuffer = @import("panel_buffer.zig").PanelBuffer;
const Self = @This();
pub const Side = enum { top, bottom, left, right };
const delay_ms = @import("Dock.zig").tooltip_delay_ms;

node: ?*sn.Buffer = null,
timer: ?*wl.EventSource = null,
owner: ?*anyopaque = null,
show_fn: ?*const fn (*anyopaque) void = null,
box: ?wlr.Box = null,

pub fn create(self: *Self, tree: *sn.Tree) !void {
    const node = try tree.createSceneBuffer(null);
    node.setFilterMode(.bilinear);
    node.point_accepts_input = ignoreInput;
    node.node.setEnabled(false);
    self.node = node;
}

fn ignoreInput(_: *sn.Buffer, _: *f64, _: *f64) callconv(.c) bool {
    return false;
}

/// The scene tree owns the buffer; remove the timer before that tree dies.
pub fn deinit(self: *Self) void {
    if (self.timer) |timer| timer.remove();
    self.* = .{};
}

/// Caller schedules a frame if a visible tooltip disappeared.
pub fn hide(self: *Self) bool {
    if (self.timer) |timer| timer.timerUpdate(0) catch {};
    const was_visible = self.box != null;
    self.box = null;
    if (self.node) |node| node.node.setEnabled(false);
    self.owner = null;
    self.show_fn = null;
    return was_visible;
}

pub fn arm(self: *Self, loop: *wl.EventLoop, owner: *anyopaque, show_fn: *const fn (*anyopaque) void) void {
    if (self.node == null) return;
    self.owner = owner;
    self.show_fn = show_fn;
    if (self.timer == null) self.timer = loop.addTimer(*Self, expired, self) catch null;
    if (self.timer) |timer| {
        timer.timerUpdate(delay_ms) catch {
            self.owner = null;
            self.show_fn = null;
        };
    } else {
        self.owner = null;
        self.show_fn = null;
    }
}

fn expired(self: *Self) c_int {
    const owner = self.owner orelse return 0;
    const show_fn = self.show_fn orelse return 0;
    self.owner = null;
    self.show_fn = null;
    show_fn(owner);
    return 0;
}

fn measure(font_size: f32, label: []const u8) f64 {
    return ui.text.measureWidthF(label, .manrope, font_size, 1) catch 100;
}

pub fn show(self: *Self, label: []const u8, anchor: wlr.Box, bounds: wlr.Box, side: Side, origin_x: i32, origin_y: i32, scale: f32) !void {
    const node = self.node orelse return;
    const palette = ui.theme.shellPalette();
    if (bounds.width <= 26 or bounds.height <= 30) return;
    const width: i32 = @intFromFloat(@min(@as(f32, @floatFromInt(bounds.width - 8)), @ceil(ui.widgets.tooltip.width(ui.text.measureWidthF(label, .manrope, palette.font_size, 1) catch 100))));
    if (width <= 0) return;
    var lines_storage: [3][]const u8 = undefined;
    const lines = ui.widgets.tooltip.wrap(label, ui.widgets.tooltip.textWidth(@floatFromInt(width)), &lines_storage, palette.font_size, measure);
    if (lines.len == 0) return;
    const height: i32 = @intFromFloat(ui.widgets.tooltip.height(lines.len));
    if (height > bounds.height) return;
    const image = try PanelBuffer.create(width, height, scale);
    defer image.base.drop();
    var renderer = ui.paint.Renderer.init(image.pixels, image.width, image.height, scale);
    renderer.palette = palette;
    ui.widgets.tooltip.paint(&renderer, .{ .x = 0, .y = 0, .w = @floatFromInt(width), .h = @floatFromInt(height) }, lines, ui.widgets.tooltip.look(palette.window_bg, palette.window_fg, palette.accent, false), palette.font_size);
    var x = anchor.x + @divTrunc(anchor.width - width, 2);
    var y = anchor.y + @divTrunc(anchor.height - height, 2);
    switch (side) {
        .top => y = anchor.y - height - 8,
        .bottom => y = anchor.y + anchor.height + 8,
        .left => x = anchor.x - width - 8,
        .right => x = anchor.x + anchor.width + 8,
    }
    x = std.math.clamp(x, bounds.x, @max(bounds.x, bounds.x + bounds.width - width));
    y = std.math.clamp(y, bounds.y, @max(bounds.y, bounds.y + bounds.height - height));
    node.setBuffer(&image.base);
    node.setDestSize(width, height);
    node.node.setPosition(x - origin_x, y - origin_y);
    node.node.raiseToTop();
    node.node.setEnabled(true);
    self.box = .{ .x = x, .y = y, .width = width, .height = height };
}
