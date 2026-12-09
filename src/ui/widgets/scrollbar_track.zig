//! Static hatching in track-local coordinates: scrolling never animates it.
const scrollbar = @import("scrollbar.zig");
const paint_mod = @import("../paint.zig");
const sdf = @import("../sdf.zig");
const Color = @import("../text.zig").Color;

/// Antialiased coverage of the scrollbar track's repeating bands. Both
/// coordinates are in logical pixels, measured across and along the track.
pub const Stripes = struct {
    period: f32,
    half_width: f32,
    slope: f32,
    scale: f32,
    normal: f32,

    pub fn init(period: f32, width: f32, slope: f32, scale: f32) ?Stripes {
        if (period <= 0 or width <= 0) return null;
        return .{ .period = period, .half_width = @min(width, period) / 2, .slope = slope, .scale = scale, .normal = @sqrt(1 + slope * slope) };
    }

    pub inline fn coverage(self: Stripes, across: f32, along: f32) f32 {
        const band = @abs(phase(across * self.slope + along, self.period) - self.period / 2);
        return sdf.coverage((band - self.half_width) * self.scale / self.normal);
    }
};

pub fn paint(renderer: *paint_mod.Renderer, look: scrollbar.Look) void {
    const box = look.track;
    renderer.fillRect(box.x, box.y, box.w, box.h, .{ .color = look.track_fill, .radius = look.track_radius });
    if (look.track_stripe[3] <= 0) return;
    const scale = renderer.scale;
    const stripes = Stripes.init(look.stripe_period, look.stripe_width, look.stripe_slope, scale) orelse return;
    var left = box.x;
    var top = box.y;
    var right = box.x + box.w;
    var bottom = box.y + box.h;
    if (renderer.effectiveClip()) |clip| {
        left = @max(left, clip.x);
        top = @max(top, clip.y);
        right = @min(right, clip.x + clip.w);
        bottom = @min(bottom, clip.y + clip.h);
    }
    const x0: i32 = @intFromFloat(@floor(@max(0, left * scale)));
    const y0: i32 = @intFromFloat(@floor(@max(0, top * scale)));
    const x1: i32 = @intFromFloat(@ceil(@min(@as(f32, @floatFromInt(renderer.width)), right * scale)));
    const y1: i32 = @intFromFloat(@ceil(@min(@as(f32, @floatFromInt(renderer.height)), bottom * scale)));
    const color: Color = .{ .r = look.track_stripe[0], .g = look.track_stripe[1], .b = look.track_stripe[2], .a = look.track_stripe[3] };
    var solid: u32 = 0;
    paint_mod.blendPixel(&solid, color, 1);
    // Away from the rounded ends the channel's edge is a straight side: a pixel
    // this far inside both sides is wholly covered, with no distance to work out.
    const radius = @min(look.track_radius, @min(box.w, box.h) / 2);
    const clear = 0.5 / scale + 1e-3;
    renderer.clean = false;
    var py = y0;
    while (py < y1) : (py += 1) {
        const y = (@as(f32, @floatFromInt(py)) + 0.5) / scale - box.y;
        const side_y = @abs(y - box.h / 2) - box.h / 2;
        var px = x0;
        while (px < x1) : (px += 1) {
            const x = (@as(f32, @floatFromInt(px)) + 0.5) / scale - box.x;
            const along = if (look.axis == .vertical) y else x;
            const across = if (look.axis == .vertical) x else y;
            const stripe = stripes.coverage(across, along);
            if (stripe <= 0) continue;
            const side_x = @abs(x - box.w / 2) - box.w / 2;
            const inside = side_x <= -clear and side_y <= -clear and !(side_x > -radius and side_y > -radius);
            const cover = if (inside) stripe else stripe * sdf.coverage(sdf.sdRoundedBox(x, y, 0, 0, box.w, box.h, look.track_radius) * scale);
            if (cover <= 0) continue;
            const pixel = &renderer.pixels[@intCast(py * renderer.width + px)];
            if (cover >= 1 and color.a >= 1) pixel.* = solid else paint_mod.blendPixel(pixel, color, cover);
        }
    }
}

/// `@mod(v, period)`, without the soft-float remainder a baseline x86_64 build
/// calls for it: the quotient's whole part, then the exact remainder in f64.
fn phase(value: f32, period: f32) f32 {
    if (!(value >= 0) or value / period > 1e9) return @mod(value, period);
    const whole: f64 = @floatFromInt(@as(i64, @intFromFloat(value / period)));
    var rem = @as(f64, value) - whole * @as(f64, period);
    if (rem < 0) rem += period else if (rem >= period) rem -= period;
    return @floatCast(rem);
}

test "the hatching matches a raster that works out every pixel" {
    const std = @import("std");
    for ([_]f32{ 0.37, 4.2, 9.999, 10, 10.001, 123.456, 9999.5 }) |v| {
        for ([_]f32{ 10, 3.3, 0.7 }) |period| try std.testing.expectEqual(@mod(v, period), phase(v, period));
    }
    for ([_]f32{ 1, 1.25, 1.5, 2 }) |scale| {
        for ([_]scrollbar.Axis{ .vertical, .horizontal }) |axis| {
            for ([_][4]f32{ .{ 0.2, 0.3, 0.4, 1 }, .{ 0.2, 0.3, 0.4, 0.5 } }) |stripe| {
                const track: scrollbar.Rect = if (axis == .vertical) .{ .x = 3.25, .y = 2, .w = 8, .h = 60 } else .{ .x = 2, .y = 3.25, .w = 60, .h = 8 };
                const look: scrollbar.Look = .{ .track = track, .track_radius = 3.5, .track_color = @splat(0), .track_fill = .{ 0.1, 0.1, 0.1, 1 }, .track_stripe = stripe, .stripe_period = 10, .stripe_width = 5, .stripe_slope = 1, .rect = track, .radius = 3, .color = @splat(1), .axis = axis, .highlight = @splat(0), .shine = 0, .glow = 0 };
                var got: [140 * 140]u32 = @splat(0);
                var want: [140 * 140]u32 = @splat(0);
                var renderer = paint_mod.Renderer.init(&got, 140, 140, scale);
                paint(&renderer, look);
                var reference = paint_mod.Renderer.init(&want, 140, 140, scale);
                reference.fillRect(track.x, track.y, track.w, track.h, .{ .color = look.track_fill, .radius = look.track_radius });
                for (0..140) |py| for (0..140) |px| {
                    const x = (@as(f32, @floatFromInt(px)) + 0.5) / scale - track.x;
                    const y = (@as(f32, @floatFromInt(py)) + 0.5) / scale - track.y;
                    if (x < -1 or y < -1 or x > track.w + 1 or y > track.h + 1) continue;
                    const edge = sdf.coverage(sdf.sdRoundedBox(x, y, 0, 0, track.w, track.h, look.track_radius) * scale);
                    const along = if (axis == .vertical) y else x;
                    const across = if (axis == .vertical) x else y;
                    const hatch = sdf.coverage((@abs(@mod(across + along, 10) - 5) - 2.5) * scale / @sqrt(2.0));
                    if (edge * hatch > 0) paint_mod.blendPixel(&want[py * 140 + px], .{ .r = stripe[0], .g = stripe[1], .b = stripe[2], .a = stripe[3] }, edge * hatch);
                };
                try std.testing.expectEqualSlices(u32, &want, &got);
            }
        }
    }
}
