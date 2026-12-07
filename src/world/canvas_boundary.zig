//! A stationary, hatched light along a canvas limit. The edge raster is
//! retained. Only its scene opacity changes during the fade.
const std = @import("std");
const ui = @import("ui");
const sn = @import("../node.zig");
const Output = @import("../Output.zig");
const PanelBuffer = @import("../panel_buffer.zig").PanelBuffer;
const Straight = @import("../color.zig").Straight;
const scrollbar = ui.widgets.scrollbar;
const Self = @This();

const thickness = 30;
const fade_ms = 700;
const Key = struct {
    axis: scrollbar.Axis,
    sign: i32,
    width: i32,
    height: i32,
    scale: f32,
    accent: [4]f32,
    period: f32,
    stripe_width: f32,
    slope: f32,
};

node: ?*sn.Buffer = null,
key: ?Key = null,
contact: i32 = 0,
started_ms: i64 = 0,

pub fn reset(self: *Self) void {
    self.contact = 0;
    if (self.node) |node| node.node.setEnabled(false);
}

pub fn deinit(self: *Self) void {
    if (self.node) |node| node.node.destroy();
}

pub fn update(self: *Self, output: *Output, axis: scrollbar.Axis, sign: i32, now_ms: i64) bool {
    if (sign == 0) {
        self.reset();
        return false;
    }
    if (sign != self.contact) {
        self.contact = sign;
        self.started_ms = now_ms;
    }
    const animate = ui.anim.enabled() and !ui.anim.reducedMotion();
    const progress = std.math.clamp(@as(f32, @floatFromInt(now_ms - self.started_ms)) / fade_ms, 0, 1);
    if (animate and progress >= 1) {
        // Remember the contact: resting against the edge does not retrigger it.
        if (self.node) |node| node.node.setEnabled(false);
        return false;
    }
    const box = output.cached_box;
    const palette = ui.theme.shellPalette();
    const key: Key = .{
        .axis = axis,
        .sign = sign,
        .width = if (axis == .vertical) @min(thickness, box.width) else box.width,
        .height = if (axis == .horizontal) @min(thickness, box.height) else box.height,
        .scale = output.wlr_output.scale,
        .accent = palette.accent,
        .period = palette.scrollbar_track_stripe_period,
        .stripe_width = palette.scrollbar_track_stripe_width,
        .slope = palette.scrollbar_track_stripe_slope,
    };
    if (self.node == null) {
        const node = output.server.overlay_tree.createSceneBuffer(null) catch return false;
        node.point_accepts_input = ignoreInput;
        node.setFilterMode(.bilinear);
        self.node = node;
    }
    const node = self.node.?;
    if (self.key == null or !std.meta.eql(self.key.?, key)) {
        paint(node, key) catch {
            node.node.setEnabled(false);
            return false;
        };
        self.key = key;
    }
    node.node.setPosition(box.x + (if (sign > 0) box.width - key.width else 0), box.y + (if (sign > 0) box.height - key.height else 0));
    // Smoothstep holds the initial impression and lands softly at zero.
    node.setOpacity(if (animate) 1 - progress * progress * (3 - 2 * progress) else 0.75);
    node.node.setEnabled(true);
    return animate;
}

fn ignoreInput(_: *sn.Buffer, _: *f64, _: *f64) callconv(.c) bool {
    return false;
}

fn paint(node: *sn.Buffer, key: Key) !void {
    const image = try PanelBuffer.createUnpooled(key.width, key.height, key.scale);
    defer image.base.drop();
    const stripes = scrollbar.TrackStripes.init(key.period, key.stripe_width, key.slope, key.scale);
    const vertical = key.axis == .vertical;
    const depth: f32 = @floatFromInt(if (vertical) image.width else image.height);
    const length: f32 = @floatFromInt(if (vertical) image.height else image.width);
    const accent = Straight.fromRgba(key.accent);
    for (0..@intCast(image.height)) |y| {
        for (0..@intCast(image.width)) |x| {
            const along = @as(f32, @floatFromInt(if (vertical) y else x)) + 0.5;
            const across = @as(f32, @floatFromInt(if (vertical) x else y)) + 0.5;
            const inset = if (key.sign < 0) across else depth - across;
            const falloff = 1 - inset / depth;
            const hatch = if (stripes) |pattern| pattern.coverage(inset / key.scale, along / key.scale) else 0;
            // A fine rim catches the edge. Softer diagonal bands dissolve
            // toward the desktop, and taper at the two monitor corners.
            const rim = std.math.clamp(1.5 * key.scale - inset, 0, 1);
            const ends = 0.55 + 0.45 * @min(1, @min(along, length - along) / (32 * key.scale));
            var color = accent;
            color.a *= ends * (0.36 * rim + falloff * falloff * (0.24 + 0.28 * hatch));
            image.pixels[y * @as(usize, @intCast(image.width)) + x] = color.argb();
        }
    }
    node.setBuffer(&image.base);
    node.setDestSize(key.width, key.height);
}
