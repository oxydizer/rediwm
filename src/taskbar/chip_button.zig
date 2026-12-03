//! Taskbar window chips drawn as the shell's themed button: the shared
//! `ui.widgets.button` background (fill, border, relief, adaptive hover
//! elevation, selected tint, pointer-proximity glow) under the chip's own icon
//! tile and title. The taskbar keeps its rasters, caching and interaction;
//! this file only says which button a chip is and paints its body.
//!
//! Colours come from the taskbar palette (`[taskbar_theme]` may differ from the
//! main theme): `taskbar_surface`, `taskbar_hover` and `taskbar_border` stand in
//! for the button's `surface`, `surface_hover` and `border_soft`.
//! `taskbar_chip_relief` and `taskbar_chip_active_relief` stand in for
//! `button_relief` and `button_pressed_relief`, so themes that tuned the bar's
//! relief keep it.

const std = @import("std");
const ui = @import("ui");
const ui_theme = ui.theme;
const button = ui.widgets.button;
const relief = ui.relief;
const Renderer = ui.paint.Renderer;

/// Where the pointer is relative to one chip, as the glow reads it: the
/// shared button sample, snapped to the device grid so motion inside a device
/// pixel repaints nothing. `distance` is infinite when out of reach.
pub const Proximity = struct {
    distance: f32 = std.math.inf(f32),
    x: f32 = 0,
    y: f32 = 0,

    pub const none: Proximity = .{};
};

/// The proximity sample of a chip occupying `box` (bar-local logical px) for
/// a pointer at (`px`, `py`), or `none` when the glow is off or out of reach.
pub fn sampleProximity(box: button.Rect, bar_box: button.Rect, px: f32, py: f32, scale: f32, t: ui_theme.Theme) Proximity {
    if (!button.proximityGlowVisible(t)) return .none;
    const sample = ui.interaction_surface.sampleButtonProximity(box, px, py, bar_box, t.border_glow_reach);
    if (std.math.isInf(sample.distance)) return .none;
    const s = @max(scale, 0.01);
    return .{
        .distance = @round(sample.distance * s) / s,
        .x = @round(sample.x * s) / s,
        .y = @round(sample.y * s) / s,
    };
}

/// The button palette a chip paints with: the main theme (relief, glow, accent,
/// radius) with the taskbar's colour tokens over it.
pub fn palette() ui_theme.Theme {
    var t = ui_theme.global;
    t.surface = ui_theme.taskbar(.taskbar_surface);
    t.surface_hover = ui_theme.taskbar(.taskbar_hover);
    t.border_soft = ui_theme.taskbar(.taskbar_border);
    // The hovered outline: the taskbar border brought forward, as chips always
    // brightened it, rather than the main theme's `border`.
    const border = ui_theme.taskbar(.taskbar_border);
    t.border = .{ border[0], border[1], border[2], @min(1, border[3] * 2) };
    t.fg = ui_theme.taskbar(.window_fg);
    t.danger = ui_theme.taskbar(.danger);
    t.window_fg = ui_theme.taskbar(.window_fg);
    t.window_dim = ui_theme.taskbar(.window_dim);
    t.button_relief = t.taskbar_chip_relief;
    t.button_pressed_relief = t.taskbar_chip_active_relief;
    return t;
}

/// Everything of a palette a chip raster depends on, for `ChipMemo`: a theme
/// change that alters any of it repaints the chips, nothing else does.
pub const Look = struct {
    surface: [4]f32,
    surface_hover: [4]f32,
    border: [4]f32,
    border_soft: [4]f32,
    accent: [4]f32,
    fg: [4]f32,
    dim: [4]f32,
    danger: [4]f32,
    selected_alpha: [2]f32,
    radius: f32,
    relief: [2]ui_theme.Relief,
    relief_look: [3]f32,
    relief_colors: [2][4]f32,
    glow_enabled: bool,
    glow: [4]f32,
    glow_shape: [3]f32,

    pub fn of(t: ui_theme.Theme) Look {
        return .{
            .surface = t.surface,
            .surface_hover = t.surface_hover,
            .border = t.border,
            .border_soft = t.border_soft,
            .accent = t.accent,
            .fg = t.window_fg,
            .dim = t.window_dim,
            .danger = t.danger,
            .selected_alpha = .{ t.button_selected_alpha, t.button_selected_hover_alpha },
            .radius = t.radius,
            .relief = .{ t.button_relief, t.button_pressed_relief },
            .relief_look = .{ t.relief_depth, t.relief_softness, t.relief_light_angle },
            .relief_colors = .{ t.relief_dark, t.relief_light },
            .glow_enabled = t.button_hover_glow_enabled,
            .glow = t.border_glow,
            .glow_shape = .{ t.border_glow_length, t.border_glow_reach, t.border_glow_depth },
        };
    }
};

/// Logical px a chip raster extends past each side of its chip: room for a
/// raised chip's shadows (`relief.Spec.reach`) and at least the 2 px edge
/// feather chips always had. Neighbouring rasters overlap by this much; their
/// shadows are translucent, so the overlap blends.
pub fn rasterPad(t: ui_theme.Theme) i32 {
    const min_pad: i32 = 2;
    if (t.taskbar_chip_relief != .raised and t.taskbar_chip_active_relief != .raised) return min_pad;
    const spec = relief.Spec.from(t, 1);
    if (!spec.enabled()) return min_pad;
    return @max(min_pad, @as(i32, @intFromFloat(@ceil(spec.reach()))) + 1);
}

/// What `paintBody` needs to know about one chip at one moment, sampled once
/// per raster so every pixel (and the title-only repaint) agrees.
pub const Sample = struct {
    active: bool,
    attention: bool,
    /// Eased hover, 0 to 1.
    hover: f32,
    /// Press strength, 0 at rest to 1 at the bottom of the click pulse.
    press: f32,
    proximity: Proximity = .none,

    /// The shared button state this sample stands for. The press pulse is
    /// short, so it is shown as the button's discrete pressed look while it is
    /// past halfway; hover is eased (`hover_amount`) as chips always were.
    pub fn state(s: Sample) button.State {
        const pointer: ui.layout.ButtonState = if (s.press > 0.5) .press else if (s.hover >= 0.5) .hover else .idle;
        return .{
            .pointer = pointer,
            .selected = s.active,
            .hover_amount = s.hover,
            .hover_elevation = s.hover,
            .proximity_distance = s.proximity.distance,
            .proximity_x = s.proximity.x,
            .proximity_y = s.proximity.y,
        };
    }
};

/// The chip's button background into a raster that is otherwise blank:
/// `pixels` is cleared first. `box` is the chip in raster-local logical px.
pub fn paintBody(pixels: []u32, width: i32, height: i32, scale: f32, box: button.Rect, t: ui_theme.Theme, sample: Sample) void {
    @memset(pixels, 0);
    var r = Renderer.init(pixels, width, height, scale);
    r.palette = t;
    r.clean = true;
    button.paintBackground(&r, box, .{ .variant = .secondary, .radius = t.radius }, sample.state());
    if (sample.attention) {
        // A window asking for attention keeps its danger outline over
        // whatever the button state draws.
        const a = @min(1, t.danger[3] * (2.5 + 0.8 * sample.hover));
        r.fillRect(box.x, box.y, box.w, box.h, .{
            .color = .{ 0, 0, 0, 0 },
            .radius = t.radius,
            .border_width = 1,
            .border_color = .{ t.danger[0], t.danger[1], t.danger[2], a },
        });
    }
}

test "proximity samples snap to device pixels and drop out of reach" {
    var t: ui_theme.Theme = .{};
    t.border_glow_reach = 20;
    const box: button.Rect = .{ .x = 100, .y = 8, .w = 120, .h = 38 };
    const bar: button.Rect = .{ .x = 0, .y = 0, .w = 1000, .h = 54 };
    const a = sampleProximity(box, bar, 150.1, 20.2, 1, t);
    const b = sampleProximity(box, bar, 150.3, 20.4, 1, t);
    try std.testing.expectEqual(a, b);
    try std.testing.expectEqual(@as(f32, 50), a.x);
    try std.testing.expectEqual(Proximity.none, sampleProximity(box, bar, 300, 20, 1, t));
    t.button_hover_glow_enabled = false;
    try std.testing.expectEqual(Proximity.none, sampleProximity(box, bar, 150, 20, 1, t));
}

test "raster padding covers a raised chip's shadows" {
    var t: ui_theme.Theme = .{};
    try std.testing.expectEqual(@as(i32, 2), rasterPad(t));
    t.relief_depth = 2;
    t.taskbar_chip_relief = .raised;
    const reach = relief.Spec.from(t, 1).reach();
    try std.testing.expect(@as(f32, @floatFromInt(rasterPad(t))) > reach);
    t.taskbar_chip_relief = .inset;
    try std.testing.expectEqual(@as(i32, 2), rasterPad(t));
}

test "a raised chip's shadow stays inside its raster" {
    const saved = ui_theme.global;
    defer ui_theme.global = saved;
    ui_theme.global = .{};
    ui_theme.global.relief_depth = 2;
    ui_theme.global.taskbar_chip_relief = .raised;
    ui_theme.global.taskbar_chip_active_relief = .inset;
    const t = palette();
    for ([_]f32{ 1, 1.25, 1.5, 2 }) |scale| {
        const pad = rasterPad(t);
        const chip_w: f32 = 140;
        const logical_w = @as(i32, @intFromFloat(chip_w)) + 2 * pad;
        const w: i32 = @intFromFloat(@ceil(@as(f32, @floatFromInt(logical_w)) * scale));
        const h: i32 = @intFromFloat(@ceil(54 * scale));
        const pixels = try std.testing.allocator.alloc(u32, @intCast(w * h));
        defer std.testing.allocator.free(pixels);
        paintBody(pixels, w, h, scale, .{ .x = @floatFromInt(pad), .y = 8, .w = chip_w, .h = 38 }, t, .{ .active = false, .attention = false, .hover = 0, .press = 0 });
        var shaded = false;
        for (0..@intCast(h)) |row| {
            const stride: usize = @intCast(w);
            try std.testing.expectEqual(@as(u32, 0), pixels[row * stride]);
            try std.testing.expectEqual(@as(u32, 0), pixels[row * stride + stride - 1]);
            // Something lands outside the chip: the shadow is really drawn.
            const outside: usize = @intFromFloat(@floor((@as(f32, @floatFromInt(pad)) - 1) * scale));
            if (pixels[row * stride + outside] != 0) shaded = true;
        }
        try std.testing.expect(shaded);
    }
}

test "glow and attention change only what they light" {
    var t: ui_theme.Theme = .{};
    t.border_glow_reach = 40;
    const w: i32 = 160;
    const h: i32 = 54;
    var plain: [160 * 54]u32 = undefined;
    var lit: [160 * 54]u32 = undefined;
    var alert: [160 * 54]u32 = undefined;
    const box: button.Rect = .{ .x = 2, .y = 8, .w = 150, .h = 38 };
    const rest: Sample = .{ .active = false, .attention = false, .hover = 1, .press = 0 };
    paintBody(&plain, w, h, 1, box, t, rest);
    var glowing = rest;
    glowing.proximity = sampleProximity(box, .{ .x = 0, .y = 0, .w = 160, .h = 54 }, 10, 27, 1, t);
    paintBody(&lit, w, h, 1, box, t, glowing);
    try std.testing.expect(!std.mem.eql(u32, &plain, &lit));
    // The glow stays inside the chip: the raster's margin is untouched.
    const stride: usize = @intCast(w);
    for (0..@intCast(h)) |row| {
        try std.testing.expectEqual(plain[row * stride], lit[row * stride]);
        try std.testing.expectEqual(plain[row * stride + 155], lit[row * stride + 155]);
    }
    var asking = rest;
    asking.attention = true;
    paintBody(&alert, w, h, 1, box, t, asking);
    try std.testing.expect(!std.mem.eql(u32, &plain, &alert));
}

test "eased hover lands on the discrete idle and hover looks" {
    const t = palette();
    var eased: [120 * 40]u32 = undefined;
    var discrete: [120 * 40]u32 = undefined;
    const box: button.Rect = .{ .x = 2, .y = 1, .w = 110, .h = 38 };
    for ([_]ui.layout.ButtonState{ .idle, .hover }) |pointer| {
        const amount: f32 = if (pointer == .hover) 1 else 0;
        var r = Renderer.init(&discrete, 120, 40, 1);
        r.palette = t;
        @memset(&discrete, 0);
        r.clean = true;
        button.paintBackground(&r, box, .{ .variant = .secondary, .radius = t.radius }, .{ .pointer = pointer, .hover_elevation = amount });
        paintBody(&eased, 120, 40, 1, box, t, .{ .active = false, .attention = false, .hover = amount, .press = 0 });
        try std.testing.expectEqualSlices(u32, &discrete, &eased);
    }
}
