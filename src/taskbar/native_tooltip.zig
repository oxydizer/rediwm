//! Retained, noninteractive native tooltip. Geometry, wrap and painting use the
//! same tooltip widget as the default compositor and client applications.
const std = @import("std");
const ui = @import("ui");
const Box = @import("native.zig").Box;
const Tip = @This();

pub const Side = enum { top, bottom, left, right };
pub const Target = struct {
    label: []const u8,
    anchor: Box,
    bounds: Box,
    side: Side,
    head: u32 = 0,

    fn eql(a: Target, b: Target) bool {
        return a.head == b.head and a.side == b.side and std.meta.eql(a.anchor, b.anchor) and
            std.meta.eql(a.bounds, b.bounds) and std.mem.eql(u8, a.label, b.label);
    }
};

pub const delay_ms = ui.widgets.tooltip.delay_ms;
target: ?Target = null,
due: i64 = 0,
box: Box = .{},
visible: bool = false,

fn f(x: i32) f32 {
    return @floatFromInt(x);
}

fn measure(font: f32, label: []const u8) f64 {
    return ui.text.measureWidthF(label, .manrope, font, 1) catch 100;
}

fn lines(label: []const u8, width: i32, font: f32, storage: *[3][]const u8) [][]const u8 {
    return ui.widgets.tooltip.wrap(label, ui.widgets.tooltip.textWidth(f(width)), storage, font, measure);
}

fn place(target: Target) Box {
    const bounds = target.bounds;
    if (bounds.width <= 26 or bounds.height <= 30 or target.anchor.width <= 0 or target.anchor.height <= 0) return .{};
    const palette = ui.theme.shellPalette();
    const width: i32 = @intFromFloat(@min(f(bounds.width - 8), @ceil(ui.widgets.tooltip.width(ui.text.measureWidthF(target.label, .manrope, palette.font_size, 1) catch 100))));
    if (width <= 0) return .{};
    var storage: [3][]const u8 = undefined;
    const wrapped = lines(target.label, width, palette.font_size, &storage);
    if (wrapped.len == 0) return .{};
    const height: i32 = @intFromFloat(ui.widgets.tooltip.height(wrapped.len));
    if (height > bounds.height) return .{};
    const anchor = target.anchor;
    var x = anchor.x + @divTrunc(anchor.width - width, 2);
    var y = anchor.y + @divTrunc(anchor.height - height, 2);
    switch (target.side) {
        .top => y = anchor.y - height - 8,
        .bottom => y = anchor.y + anchor.height + 8,
        .left => x = anchor.x - width - 8,
        .right => x = anchor.x + anchor.width + 8,
    }
    x = std.math.clamp(x, bounds.x, @max(bounds.x, bounds.x + bounds.width - width));
    y = std.math.clamp(y, bounds.y, @max(bounds.y, bounds.y + bounds.height - height));
    return .{ .x = x, .y = y, .width = width, .height = height };
}

fn same(a: ?Target, b: ?Target) bool {
    if (a) |first| return if (b) |second| first.eql(second) else false;
    return b == null;
}

/// Returns true only when displayed pixels/visibility change. A single
/// deadline wakes the shell, then no periodic tooltip timer remains.
pub fn step(self: *Tip, desired: ?Target, now: i64, delay: *c_int) bool {
    var dirty = false;
    if (!same(self.target, desired)) {
        dirty = self.visible;
        self.visible = false;
        self.box = .{};
        self.target = desired;
        self.due = if (desired != null) now + delay_ms else 0;
    }
    if (self.due != 0) {
        if (now >= self.due) {
            self.due = 0;
            self.box = if (self.target) |target| place(target) else .{};
            self.visible = self.box.width > 0 and self.box.height > 0;
            dirty = dirty or self.visible;
        } else {
            const wait: c_int = @intCast(@max(1, self.due - now));
            delay.* = if (delay.* <= 0) wait else @min(delay.*, wait);
        }
    }
    return dirty;
}

/// Revalidate immediately on scene reorder, before a deferred update can run.
pub fn visibleFor(self: *const Tip, desired: ?Target) bool {
    return self.visible and desired != null and same(self.target, desired);
}

pub fn paint(self: *const Tip, ptr: [*c]u32) bool {
    const target = self.target orelse return false;
    if (!self.visible or self.box.width <= 0 or self.box.height <= 0) return false;
    const pixels = ptr[0..@intCast(self.box.width * self.box.height)];
    @memset(pixels, 0);
    var renderer = ui.paint.Renderer.init(pixels, self.box.width, self.box.height, 1);
    const palette = ui.theme.shellPalette();
    renderer.palette = palette;
    var storage: [3][]const u8 = undefined;
    const wrapped = lines(target.label, self.box.width, palette.font_size, &storage);
    ui.widgets.tooltip.paint(&renderer, .{ .x = 0, .y = 0, .w = f(self.box.width), .h = f(self.box.height) }, wrapped, ui.widgets.tooltip.look(palette.window_bg, palette.window_fg, palette.accent, false), palette.font_size);
    return true;
}

test "native capture tooltip delays, revalidates, paints and becomes idle" {
    var tip: Tip = .{};
    const target: Target = .{ .label = "Open screenshots folder", .side = .top, .anchor = .{ .x = 400, .y = 460, .width = 30, .height = 40 }, .bounds = .{ .width = 500, .height = 500 } };
    var delay: c_int = 0;
    try std.testing.expect(!tip.step(target, 10, &delay));
    try std.testing.expectEqual(@as(c_int, delay_ms), delay);
    delay = 0;
    try std.testing.expect(!tip.step(target, 1000, &delay));
    try std.testing.expectEqual(@as(c_int, 510), delay);
    delay = 0;
    try std.testing.expect(tip.step(target, 1510, &delay));
    try std.testing.expect(tip.visibleFor(target));
    try std.testing.expectEqual(@as(c_int, 0), delay);
    try std.testing.expect(tip.box.x >= 0 and tip.box.x + tip.box.width <= 500);
    try std.testing.expect(tip.box.y + tip.box.height <= target.anchor.y);
    const pixels = try std.testing.allocator.alloc(u32, @intCast(tip.box.width * tip.box.height));
    defer std.testing.allocator.free(pixels);
    try std.testing.expect(tip.paint(pixels.ptr));
    try std.testing.expect(pixels[pixels.len / 2] != 0);
    var changed = target;
    changed.anchor.x -= 100;
    try std.testing.expect(!tip.visibleFor(changed));
    try std.testing.expect(tip.step(changed, 1511, &delay));
    try std.testing.expect(!tip.visible);
    delay = 0;
    try std.testing.expect(!tip.step(null, 3000, &delay));
    try std.testing.expectEqual(@as(c_int, 0), delay);
}
