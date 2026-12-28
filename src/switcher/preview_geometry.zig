//! Actual Classic preview geometry shared by Start, taskbar and switcher.
//! Node ownership and surface binding remain in each presenter.
const std = @import("std");

/// Where one layer lands in a thumbnail of `pw`×`ph` px showing the whole
/// stack, cut to the window's own bounds like the scene cuts a real one:
/// its box inside the thumbnail and the part of its buffer that shows there.
/// Null when nothing of it is inside.
pub fn PlacementFor(comptime FBox: type) type {
    return struct { left: i32, top: i32, right: i32, bottom: i32, crop: FBox };
}

pub fn placement(comptime FBox: type, stack_width: i32, stack_height: i32, layer: anytype, pw: i32, ph: i32) ?PlacementFor(FBox) {
    if (stack_width <= 0 or stack_height <= 0 or layer.width <= 0 or layer.height <= 0) return null;
    const fx = @as(f64, @floatFromInt(pw)) / @as(f64, @floatFromInt(stack_width));
    const fy = @as(f64, @floatFromInt(ph)) / @as(f64, @floatFromInt(stack_height));
    const x1 = @max(layer.x, 0);
    const y1 = @max(layer.y, 0);
    const x2 = @min(layer.x + layer.width, stack_width);
    const y2 = @min(layer.y + layer.height, stack_height);
    const left: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(x1)) * fx));
    const top: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(y1)) * fy));
    const right: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(x2)) * fx));
    const bottom: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(y2)) * fy));
    if (right <= left or bottom <= top) return null;
    const w: f64 = @floatFromInt(layer.width);
    const h: f64 = @floatFromInt(layer.height);
    return .{ .left = left, .top = top, .right = right, .bottom = bottom, .crop = .{
        .x = layer.source.x + layer.source.width * @as(f64, @floatFromInt(x1 - layer.x)) / w,
        .y = layer.source.y + layer.source.height * @as(f64, @floatFromInt(y1 - layer.y)) / h,
        .width = layer.source.width * @as(f64, @floatFromInt(x2 - x1)) / w,
        .height = layer.source.height * @as(f64, @floatFromInt(y2 - y1)) / h,
    } };
}

pub fn boxOf(comptime Box: type, widget: anytype, inset: i32) Box {
    const x: i32 = @intFromFloat(@ceil(widget.computed_x));
    const y: i32 = @intFromFloat(@ceil(widget.computed_y));
    const r: i32 = @intFromFloat(@floor(widget.computed_x + widget.computed_width));
    const b: i32 = @intFromFloat(@floor(widget.computed_y + widget.computed_height));
    return .{ .x = x + inset, .y = y + inset, .width = r - x - inset * 2, .height = b - y - inset * 2 };
}

pub fn intersection(a: anytype, b: @TypeOf(a)) ?@TypeOf(a) {
    const x = @max(a.x, b.x);
    const y = @max(a.y, b.y);
    const r = @min(a.x + a.width, b.x + b.width);
    const bottom = @min(a.y + a.height, b.y + b.height);
    if (r <= x or bottom <= y) return null;
    return .{ .x = x, .y = y, .width = r - x, .height = bottom - y };
}

pub fn aspectFit(comptime Box: type, w: i32, h: i32, max_w: i32, max_h: i32) Box {
    const scale = @min(@as(f64, @floatFromInt(max_w)) / @as(f64, @floatFromInt(w)), @as(f64, @floatFromInt(max_h)) / @as(f64, @floatFromInt(h)));
    const width = @max(1, @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(w)) * scale))));
    const height = @max(1, @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(h)) * scale))));
    return .{ .x = @divTrunc(max_w - width, 2), .y = @divTrunc(max_h - height, 2), .width = width, .height = height };
}

/// Reveal an intersection in node-local coordinates, exactly as Classic's scene adapter does.
pub fn revealClip(dst: anytype, visible: @TypeOf(dst)) ?@TypeOf(dst) {
    return if (std.meta.eql(visible, dst)) null else .{
        .x = visible.x - dst.x,
        .y = visible.y - dst.y,
        .width = visible.width,
        .height = visible.height,
    };
}

pub const taskbar_pad: f32 = 8;
pub const taskbar_title_height = 24;
pub const max_start_visible = 12;

pub fn taskbarNatural(content_size: [2]f32, show_title: bool) [2]f32 {
    return .{ content_size[0] + 2 * taskbar_pad, content_size[1] + 2 * taskbar_pad + (if (show_title) @as(f32, taskbar_title_height) else 0) };
}
pub fn taskbarRoom(width: i32, height: i32) bool {
    return width >= 2 * @as(i32, @intFromFloat(taskbar_pad)) + 8 and height >= 2 * @as(i32, @intFromFloat(taskbar_pad)) + 8;
}

/// The whole visible preview during projection. The presenter retains reveal clipping.
pub fn taskbarContent(shown: [4]i32, final_width: i32, show_title: bool, stack_width: i32, stack_height: i32, visible: bool) ?[4]i32 {
    const shrink = if (final_width > 0) @as(f32, @floatFromInt(shown[2])) / @as(f32, @floatFromInt(final_width)) else 1;
    const inset = taskbar_pad * shrink;
    const inner_w = @as(f32, @floatFromInt(shown[2])) - 2 * inset;
    const title: i32 = if (show_title) @intFromFloat(@round(taskbar_title_height * shrink)) else 0;
    const inner_h = @as(f32, @floatFromInt(shown[3] - title)) - 2 * inset;
    if (!visible or inner_w < 1 or inner_h < 1 or stack_width <= 0 or stack_height <= 0) return null;
    const fit = @min(inner_w / @as(f32, @floatFromInt(stack_width)), inner_h / @as(f32, @floatFromInt(stack_height)));
    const pw: i32 = @max(1, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(stack_width)) * fit))));
    const ph: i32 = @max(1, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(stack_height)) * fit))));
    const x = shown[0] + @divTrunc(shown[2] - pw, 2);
    const y = shown[1] + @divTrunc(shown[3] + title - ph, 2);
    return .{ x, y, pw, ph };
}

pub const Claim = union(enum) { reuse: usize, vacant: usize, create, full };
/// Preserve a visible card's slot before looking for an empty or new one.
pub fn claim(slots: anytype, id: u64) Claim {
    for (slots, 0..) |slot, index| if (slot.id == id and !slot.used) return .{ .reuse = index };
    for (slots, 0..) |slot, index| if (slot.id == null) return .{ .vacant = index };
    return if (slots.len < max_start_visible) .create else .full;
}
pub fn stillVisible(visible: anytype, id: u64) bool {
    for (visible) |card| if (card.id == id) return true;
    return false;
}

test "Classic preview crop accounts for off-window subsurfaces" {
    const FBox = struct { x: f64, y: f64, width: f64, height: f64 };
    const Layer = struct { x: i32, y: i32, width: i32, height: i32, source: FBox };
    const layer: Layer = .{ .x = -20, .y = 30, .width = 110, .height = 100, .source = .{ .x = 5, .y = 7, .width = 220, .height = 200 } };
    const p = placement(FBox, 100, 100, layer, 200, 200).?;
    try std.testing.expectEqualDeep(PlacementFor(FBox){ .left = 0, .top = 60, .right = 180, .bottom = 200, .crop = .{ .x = 45, .y = 7, .width = 180, .height = 140 } }, p);
    var outside = layer;
    outside.x = 110;
    try std.testing.expect(placement(FBox, 100, 100, outside, 200, 200) == null);
}

test "Start fit and partial-card crop keep actual geometry" {
    const Box = struct { x: i32, y: i32, width: i32, height: i32 };
    try std.testing.expectEqualDeep(Box{ .x = 20, .y = 0, .width = 160, .height = 90 }, aspectFit(Box, 1920, 1080, 200, 90));
    try std.testing.expectEqualDeep(Box{ .x = 75, .y = 0, .width = 50, .height = 100 }, aspectFit(Box, 500, 1000, 200, 100));
    const card: Box = .{ .x = 10, .y = 10, .width = 200, .height = 148 };
    const viewport: Box = .{ .x = 5, .y = 30, .width = 210, .height = 55 };
    const visible = intersection(card, viewport).?;
    try std.testing.expectEqualDeep(Box{ .x = 0, .y = 20, .width = 200, .height = 55 }, revealClip(card, visible).?);
    try std.testing.expect(revealClip(card, card) == null);
    try std.testing.expectEqualDeep(Box{ .x = 8, .y = 10, .width = 187, .height = 86 }, boxOf(Box, .{ .computed_x = @as(f32, 1.25), .computed_y = @as(f32, 3.8), .computed_width = @as(f32, 199.9), .computed_height = @as(f32, 98.8) }, 6));
}

test "taskbar preview projects with proportional padding and optional title" {
    try std.testing.expectEqual([2]f32{ 816, 640 }, taskbarNatural(.{ 800, 600 }, true));
    try std.testing.expect(!taskbarRoom(23, 100));
    try std.testing.expect(taskbarRoom(24, 24));
    try std.testing.expectEqual([4]i32{ 13, 56, 284, 160 }, taskbarContent(.{ 5, 20, 300, 208 }, 300, true, 1920, 1080, true).?);
    try std.testing.expect(taskbarContent(.{ 5, 20, 300, 208 }, 300, true, 1920, 1080, false) == null);
    try std.testing.expect(taskbarContent(.{ 0, 0, 0, 0 }, 300, false, 1920, 1080, false) == null);
}

test "visible Start previews keep live slot identity under the cap" {
    const S = struct { id: ?u64 = null, used: bool = false };
    const slots = [_]S{ .{}, .{ .id = 20 }, .{ .id = 10, .used = true } };
    try std.testing.expectEqualDeep(Claim{ .reuse = 1 }, claim(&slots, 20));
    try std.testing.expectEqualDeep(Claim{ .vacant = 0 }, claim(&slots, 10));
    const full: [max_start_visible]S = @splat(.{ .id = 10, .used = true });
    try std.testing.expectEqualDeep(Claim.full, claim(&full, 20));
    try std.testing.expectEqualDeep(Claim.create, claim(@as([]const S, &.{}), 20));
    try std.testing.expect(stillVisible(&[_]struct { id: u64 }{ .{ .id = 10 }, .{ .id = 20 } }, 20));
}
