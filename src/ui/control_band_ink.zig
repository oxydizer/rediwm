//! Shared control-band colors and directional relief in logical frame units.
//! No scene, protocol, theme-global, raster allocation or scheduling ownership.
const std = @import("std");

pub const Relief = enum(u32) { flat, raised, inset };

/// Adapt theme enums by name, never by an implied numeric order.
pub fn reliefFor(mode: anytype) Relief {
    return switch (mode) {
        .flat => .flat,
        .raised => .raised,
        .inset => .inset,
    };
}

pub const State = struct {
    active: bool = false,
    hovered: bool = false,
    pressed: bool = false,
    disabled: bool = false,
};

pub const Ink = struct {
    fill: [4]f32,
    active: [4]f32,
    hover: [4]f32,
    pressed: [4]f32,
    disabled: [4]f32,

    // The native presenter has already composited its fill over its backing.
    // Classic draws into a transparent overlay and paints its fill here.
    pub fn paint(self: Ink, pixel: *u32, coverage: f32, state: State, include_fill: bool) void {
        if (include_fill) blend(pixel, self.fill, coverage);
        if (state.disabled) {
            blend(pixel, self.disabled, coverage);
            return;
        }
        if (state.active) blend(pixel, self.active, coverage);
        if (state.pressed) blend(pixel, self.pressed, coverage) else if (state.hovered) blend(pixel, self.hover, coverage);
    }
};

pub const Lighting = struct {
    rest: Relief = .flat,
    hover: Relief = .flat,
    depth: f32 = 0,
    angle: f32 = 0,
    dark: [4]f32 = @splat(0),
    light: [4]f32 = @splat(0),

    pub fn prepare(self: Lighting) Bevel {
        const radians = self.angle * (std.math.pi / 180.0);
        return .{
            .tokens = self,
            .light_x = @cos(radians),
            .light_y = -@sin(radians),
        };
    }
};

pub const Bevel = struct {
    tokens: Lighting,
    light_x: f32,
    light_y: f32,

    pub fn mode(self: Bevel, state: State) Relief {
        if (!(self.tokens.depth > 0)) return .flat;
        return if (!state.disabled and (state.hovered or state.pressed)) self.tokens.hover else self.tokens.rest;
    }

    /// Outline's outward normal; across is -1 at the band's outer edge and
    /// +1 at its inner edge. The caller supplies its actual outline geometry.
    pub fn paint(self: Bevel, pixel: *u32, state: State, across: f32, nx: f32, ny: f32, coverage: f32) void {
        const facing: f32 = switch (self.mode(state)) {
            .flat => return,
            .raised => -across,
            .inset => across,
        };
        const strength: f32 = if (state.pressed and !state.disabled) 1.4 else 1;
        const shade = std.math.clamp(facing * (nx * self.light_x + ny * self.light_y), -1, 1) * strength;
        if (shade > 0) blend(pixel, withAlpha(self.tokens.light, 4), @min(1, shade) * coverage);
        if (shade < 0) blend(pixel, withAlpha(self.tokens.dark, 1.3), @min(1, -shade) * coverage);
    }
};

pub fn withAlpha(color: [4]f32, multiplier: f32) [4]f32 {
    return .{ color[0], color[1], color[2], color[3] * multiplier };
}

pub fn pressedColor(hover: [4]f32) [4]f32 {
    return .{ hover[0], hover[1], hover[2], @min(1, hover[3] * 1.5) };
}

/// Uses the same channel arithmetic/rounding as ui.text.blendPixel (ARGB32).
pub const blend = @import("blend.zig").blendArgb;

/// Fixture and native committed tints are stored as premultiplied bytes.
pub fn straight(argb: u32) [4]f32 {
    const a: f32 = @floatFromInt(argb >> 24);
    if (a == 0) return @splat(0);
    return .{
        @as(f32, @floatFromInt((argb >> 16) & 255)) / a,
        @as(f32, @floatFromInt((argb >> 8) & 255)) / a,
        @as(f32, @floatFromInt(argb & 255)) / a,
        a / 255,
    };
}

test "raised and inset swap the bright and dark side; flat has no relief" {
    const lighting: Lighting = .{
        .rest = .raised,
        .hover = .inset,
        .depth = 1,
        .angle = 0,
        .light = .{ 1, 1, 1, 0.15 },
        .dark = .{ 0, 0, 0, 0.6 },
    };
    const bevel = lighting.prepare();
    const base: u32 = 0xff808080;
    var raised = base;
    var inset = base;
    bevel.paint(&raised, .{}, -1, 1, 0, 1);
    bevel.paint(&inset, .{ .hovered = true }, -1, 1, 0, 1);
    try std.testing.expect((raised & 255) > (base & 255));
    try std.testing.expect((inset & 255) < (base & 255));
    var rotated = base;
    bevel.paint(&rotated, .{}, -1, -1, 0, 1);
    try std.testing.expectEqual(inset, rotated);
    var flat = base;
    (Lighting{}).prepare().paint(&flat, .{}, -1, 1, 0, 1);
    try std.testing.expectEqual(base, flat);
}

test "segment inks preserve transparent backing and disabled wins" {
    const ink: Ink = .{
        .fill = .{ 1, 1, 1, 0.06 },
        .hover = .{ 0, 1, 0, 0.4 },
        .pressed = .{ 0, 1, 0, 0.6 },
        .active = .{ 0, 0, 1, 0.4 },
        .disabled = .{ 1, 1, 1, 0.12 },
    };
    var pixel: u32 = 0;
    ink.paint(&pixel, 1, .{}, true);
    try std.testing.expectEqual(@as(u32, 0x0f0f0f0f), pixel);
    var hover = pixel;
    var pressed = pixel;
    var disabled = pixel;
    var unavailable = pixel;
    ink.paint(&hover, 1, .{ .hovered = true }, false);
    ink.paint(&pressed, 1, .{ .pressed = true }, false);
    ink.paint(&disabled, 1, .{ .disabled = true }, false);
    ink.paint(&unavailable, 1, .{ .disabled = true, .active = true, .hovered = true, .pressed = true }, false);
    try std.testing.expect((pressed & 0xff00) > (hover & 0xff00));
    try std.testing.expectEqual(disabled, unavailable);
}
