const std = @import("std");
const interaction = @import("button_interaction.zig");
const anim = @import("anim.zig");
const theme = @import("theme.zig");
const Rect = interaction.Rect;
const Control = interaction.Control;
const Frame = interaction.Frame;

test "dialog feedback uses clipped fractional bounds and stops repainting at rest" {
    const saved_theme = theme.global;
    defer theme.global = saved_theme;
    theme.global = .{ .button_relief = .inset, .relief_depth = 3, .border_glow_reach = 8, .border_glow = .{ 1, 0, 0, 1 } };
    const settings = anim.currentSettings();
    defer anim.applySettings(settings);
    anim.applySettings(.{ .reduced_motion = .off });

    const panel: Rect = .{ .x = 84.5, .y = 62.25, .w = 200, .h = 80 };
    const box: Rect = .{ .x = 12.25, .y = 10, .w = 40, .h = 30 };
    const clip: Rect = .{ .x = 20, .y = 12, .w = 40, .h = 20 };
    var control: Control = .{};
    // Inside the clipped-off part, just outside the visible left edge.
    var frame = Frame.init(100, panel, panel.x + 18, panel.y + 20);
    frame.clip = clip;
    frame.update(&control, box, .secondary, .{});
    try std.testing.expectEqual(.idle, control.state.pointer);
    try std.testing.expectEqual(@as(f32, 2), control.state.proximity_distance);
    try std.testing.expectEqual(@as(f32, 5.75), control.state.proximity_x);
    try std.testing.expect(!frame.damage.isEmpty() and !frame.active);
    frame.damage.clear();
    frame.update(&control, box, .secondary, .{});
    try std.testing.expect(frame.damage.isEmpty());

    frame = Frame.init(110, panel, panel.x + 25, panel.y + 18);
    frame.clip = clip;
    frame.update(&control, box, .secondary, .{});
    try std.testing.expect(frame.active);
    frame.now += 16;
    frame.update(&control, box, .secondary, .{});
    try std.testing.expect(control.state.hover_elevation > 0 and control.state.hover_elevation < 1);
    frame = Frame.init(3000, panel, panel.x + 25, panel.y + 18);
    frame.clip = clip;
    frame.update(&control, box, .secondary, .{});
    try std.testing.expectEqual(@as(f32, 1), control.state.hover_elevation);
    try std.testing.expect(!frame.active);
    frame.damage.clear();
    frame.update(&control, box, .secondary, .{});
    try std.testing.expect(frame.damage.isEmpty());

    frame.update(&control, box, .secondary, .{ .pointer = .disabled });
    try std.testing.expectEqual(.disabled, control.state.pointer);
    try std.testing.expectEqual(@as(f32, 0), control.state.hover_elevation);
    try std.testing.expect(std.math.isInf(control.state.proximity_distance));
    try std.testing.expect(!frame.active);
    frame.update(&control, null, .secondary, .{});
    try std.testing.expect(control.bounds == null);

    frame.update(&control, box, .primary, .{});
    try std.testing.expectEqual(.hover, control.state.pointer);
    try std.testing.expect(!frame.active and control.state.hover_elevation == 0);
    try std.testing.expectEqual(@as(f32, 0), control.state.proximity_distance);
    theme.global.button_hover_glow_enabled = false;
    frame.damage.clear();
    frame.update(&control, box, .primary, .{});
    try std.testing.expect(std.math.isInf(control.state.proximity_distance) and !frame.damage.isEmpty());
}
