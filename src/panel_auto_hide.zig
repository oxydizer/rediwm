//! Shared dock and taskbar auto-hide decisions in logical output coordinates.
const std = @import("std");

const pointer_margin = 5;
pub const edge_band = 2;
pub const reveal_delay_ms = 120;
pub const hide_delay_ms = 400;

/// Only a shown panel on this output can have additional interactive content
/// beyond its margin (such as a magnified dock button).
pub const Proximity = enum { outside, near, check_content };

pub fn proximity(full: anytype, position: anytype, box: anytype, shown: bool, x: f64, y: f64) Proximity {
    const px: i32 = @intFromFloat(@floor(x));
    const py: i32 = @intFromFloat(@floor(y));
    if (px < full.x or py < full.y or px >= full.x + full.width or py >= full.y + full.height) return .outside;
    const at_edge = switch (position) {
        .top => py < full.y + edge_band,
        .bottom => py >= full.y + full.height - edge_band,
        .left => px < full.x + edge_band,
        .right => px >= full.x + full.width - edge_band,
    };
    if (at_edge) return .near;
    if (!shown) return .outside;
    if (px >= box.x - pointer_margin and px < box.x + box.width + pointer_margin and
        py >= box.y - pointer_margin and py < box.y + box.height + pointer_margin) return .near;
    return .check_content;
}

pub const Decision = union(enum) { disarm, keep, arm: i32 };

/// Repeated motion toward the pending target must preserve the original deadline.
pub fn decide(wanted: bool, shown: bool, pending: ?bool) Decision {
    if (wanted == shown) return .disarm;
    if (pending == wanted) return .keep;
    return .{ .arm = if (wanted) reveal_delay_ms else hide_delay_ms };
}

test "output edge wins while parked and content is checked only when shown" {
    const box = .{ .x = @as(i32, -100), .y = @as(i32, 10), .width = @as(i32, 100), .height = @as(i32, 80) };
    const panel = .{ .x = @as(i32, -80), .y = @as(i32, 70), .width = @as(i32, 60), .height = @as(i32, 20) };
    const Edge = enum { top, bottom, left, right };
    try std.testing.expect(proximity(box, Edge.bottom, panel, false, -1, 88) == .near);
    try std.testing.expect(proximity(box, Edge.bottom, panel, false, -1, 87.9) == .outside);
    try std.testing.expect(proximity(box, Edge.bottom, panel, true, 0, 88) == .outside);
    try std.testing.expect(proximity(box, Edge.bottom, panel, true, -85, 65) == .near);
    try std.testing.expect(proximity(box, Edge.bottom, panel, true, -85.1, 65) == .check_content);
}

test "pending reveal and hide keep their deadlines until intent reverses" {
    try std.testing.expectEqual(@as(i32, 120), decide(true, false, null).arm);
    try std.testing.expectEqual(@as(i32, 400), decide(false, true, null).arm);
    try std.testing.expect(decide(true, false, true) == .keep);
    try std.testing.expect(decide(false, true, false) == .keep);
    try std.testing.expect(decide(false, false, true) == .disarm);
    try std.testing.expect(decide(true, true, false) == .disarm);
}
