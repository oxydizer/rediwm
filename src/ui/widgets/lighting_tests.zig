//! The hand-shaded controls follow `relief_light_angle` (`ui/light.zig`).
//! At the default 135° they are unchanged, which was checked byte for byte
//! against the painters from before the light could move; these tests keep
//! the light turning them at all.
const std = @import("std");
const theme = @import("../theme.zig");
const Renderer = @import("../paint.zig").Renderer;
const layout = @import("../layout.zig");
const button = @import("button.zig");
const toggle = @import("toggle.zig");
const slider = @import("slider.zig");

const width = 200;
const height = 60;
const Pixels = [width * height]u32;

const Control = enum { button, toggle, slider };

fn render(pixels: *Pixels, control: Control, angle: f32) void {
    @memset(pixels, 0xff404448);
    var renderer = Renderer.init(pixels, width, height, 1.5);
    renderer.palette = theme.Theme{
        .relief_light_angle = angle,
        .button_edge_shading = true,
        .toggle_shaded = true,
        .slider_shaded = true,
    };
    switch (control) {
        .button => button.paintBackground(&renderer, .{ .x = 4, .y = 4, .w = 80, .h = 30 }, .{}, .{}),
        .toggle => toggle.paint(&renderer, .{ .x = 4, .y = 4, .w = 44, .h = 24 }, .{ .on = true }),
        .slider => {
            const widget = layout.Widget{
                .kind = .{ .slider = .{ .value = 0.5, .min = 0, .max = 1, .on_change = struct {
                    fn call(_: ?*anyopaque, _: usize, _: f32) void {}
                }.call } },
                .computed_x = 4,
                .computed_y = 4,
                .computed_width = 150,
                .computed_height = 24,
            };
            slider.paintShaded(&widget, widget.kind.slider, &renderer);
        },
    }
}

test "shaded controls turn with the light and a full turn changes nothing" {
    var default_light: Pixels = undefined;
    var other: Pixels = undefined;
    for (std.enums.values(Control)) |control| {
        render(&default_light, control, 135);
        render(&other, control, 135 + 360);
        try std.testing.expectEqualSlices(u32, &default_light, &other);
        for ([_]f32{ 225, 315 }) |angle| {
            render(&other, control, angle);
            try std.testing.expect(!std.mem.eql(u32, &default_light, &other));
        }
    }
}

test "the window shadow follows the light only when asked" {
    var tokens = theme.Theme{ .shadow_offset_y = 8, .relief_light_angle = 225 };
    try std.testing.expectEqual([2]f32{ 0, 8 }, tokens.shadowOffset());
    tokens.shadow_follows_light = true;
    try std.testing.expectEqual([2]f32{ 8, 0 }, tokens.shadowOffset());
    tokens.relief_light_angle = 135;
    try std.testing.expectEqual([2]f32{ 0, 8 }, tokens.shadowOffset());
}
