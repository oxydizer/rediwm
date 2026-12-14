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
//! relief keep it. Light presets can instead opt into flat, softly tinted
//! chips with enough backing to keep the title readable over a clear bar.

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
pub fn sampleProximity(box: button.Rect, bar_box: button.Rect, px: f32, py: f32, scale: f32, theme: ui_theme.Theme) Proximity {
    if (!button.proximityGlowVisible(theme)) return .none;
    const sample = ui.interaction_surface.sampleButtonProximity(box, px, py, bar_box, theme.border_glow_reach);
    if (std.math.isInf(sample.distance)) return .none;
    const density = @max(scale, 0.01);
    return .{
        .distance = @round(sample.distance * density) / density,
        .x = @round(sample.x * density) / density,
        .y = @round(sample.y * density) / density,
    };
}

/// The button palette a chip paints with: the main theme (relief, glow, accent,
/// radius) with the taskbar's colour tokens over it.
pub fn palette() ui_theme.Theme {
    var global = ui_theme.global;
    global.surface = ui_theme.taskbar(.taskbar_surface);
    global.surface_hover = ui_theme.taskbar(.taskbar_hover);
    global.border_soft = ui_theme.taskbar(.taskbar_border);
    // The hovered outline: the taskbar border brought forward, as chips always
    // brightened it, rather than the main theme's `border`.
    const border = ui_theme.taskbar(.taskbar_border);
    global.border = .{ border[0], border[1], border[2], @min(1, border[3] * 2) };
    global.fg = ui_theme.taskbar(.window_fg);
    global.danger = ui_theme.taskbar(.danger);
    global.window_fg = ui_theme.taskbar(.window_fg);
    global.window_dim = ui_theme.taskbar(.window_dim);
    global.button_relief = global.taskbar_chip_relief;
    global.button_pressed_relief = global.taskbar_chip_active_relief;
    global.taskbar_chip_soft = ui_theme.taskbar(.taskbar_chip_soft);
    if (global.taskbar_chip_soft) {
        const base = ui_theme.taskbar(.taskbar_bg);
        const surface = global.surface;
        const hover = global.surface_hover;
        // Resolve the preset's translucent tokens against its base rather
        // than the wallpaper. Keep a small amount of translucency.
        global.surface = tint(base, surface, surface[3], 0.90);
        global.surface_hover = tint(base, hover, hover[3], 0.96);
        // A retro preset can use a nearly white divider elsewhere on the
        // bar. Keep its chip outline from looking like another bevel.
        global.border_soft[3] = @min(global.border_soft[3], 0.20);
        global.border[3] = @min(global.border[3], 0.34);
        global.button_edge_shading = false;
        global.button_relief = .flat;
        global.button_pressed_relief = .flat;
    }
    return global;
}

fn tint(base: [4]f32, color: [4]f32, amount: f32, alpha: f32) [4]f32 {
    return .{
        std.math.lerp(base[0], color[0], amount),
        std.math.lerp(base[1], color[1], amount),
        std.math.lerp(base[2], color[2], amount),
        alpha,
    };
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
    edge_shading: bool,
    soft: bool,
    relief: [2]ui_theme.Relief,
    relief_look: [3]f32,
    relief_colors: [2][4]f32,
    glow_enabled: bool,
    glow: [4]f32,
    glow_shape: [3]f32,

    pub fn of(theme: ui_theme.Theme) Look {
        return .{
            .surface = theme.surface,
            .surface_hover = theme.surface_hover,
            .border = theme.border,
            .border_soft = theme.border_soft,
            .accent = theme.accent,
            .fg = theme.window_fg,
            .dim = theme.window_dim,
            .danger = theme.danger,
            .selected_alpha = .{ theme.button_selected_alpha, theme.button_selected_hover_alpha },
            .radius = theme.radius,
            .edge_shading = theme.button_edge_shading,
            .soft = theme.taskbar_chip_soft,
            .relief = .{ theme.button_relief, theme.button_pressed_relief },
            .relief_look = .{ theme.relief_depth, theme.relief_softness, theme.relief_light_angle },
            .relief_colors = .{ theme.relief_dark, theme.relief_light },
            .glow_enabled = theme.button_hover_glow_enabled,
            .glow = theme.border_glow,
            .glow_shape = .{ theme.border_glow_length, theme.border_glow_reach, theme.border_glow_depth },
        };
    }
};

/// Logical px a chip raster extends past each side of its chip: room for a
/// raised chip's shadows (`relief.Spec.reach`) and at least the 2 px edge
/// feather chips always had. Neighbouring rasters overlap by this much; their
/// shadows are translucent, so the overlap blends.
pub fn rasterPad(theme: ui_theme.Theme) i32 {
    const min_pad: i32 = 2;
    if (theme.taskbar_chip_relief != .raised and theme.taskbar_chip_active_relief != .raised) return min_pad;
    const spec = relief.Spec.from(theme, 1);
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
    pub fn state(sample: Sample) button.State {
        const pointer: ui.layout.ButtonState = if (sample.press > 0.5) .press else if (sample.hover >= 0.5) .hover else .idle;
        return .{
            .pointer = pointer,
            .selected = sample.active,
            .hover_amount = sample.hover,
            .hover_elevation = sample.hover,
            .proximity_distance = sample.proximity.distance,
            .proximity_x = sample.proximity.x,
            .proximity_y = sample.proximity.y,
        };
    }
};

/// The chip's button background into a raster that is otherwise blank:
/// `pixels` is cleared first. `box` is the chip in raster-local logical px.
pub fn paintBody(pixels: []u32, width: i32, height: i32, scale: f32, box: button.Rect, theme: ui_theme.Theme, sample: Sample) void {
    @memset(pixels, 0);
    var renderer = Renderer.init(pixels, width, height, scale);
    var body_theme = theme;
    if (theme.taskbar_chip_soft and sample.active) {
        // A light selection, not a transparent full-accent wash. The accent
        // outline keeps the active window identifiable without a shadow.
        const hover = std.math.clamp(sample.hover, 0, 1);
        body_theme.accent = tint(theme.surface, theme.accent, std.math.lerp(0.20, 0.27, hover), 1);
        body_theme.button_selected_alpha = 0.96;
        body_theme.button_selected_hover_alpha = 0.98;
        body_theme.border_soft = tint(theme.accent, theme.window_fg, 0.42, 0.95);
        body_theme.border = tint(theme.accent, theme.window_fg, 0.50, 1);
    }
    renderer.palette = body_theme;
    renderer.clean = true;
    button.paintBackground(&renderer, box, .{ .variant = .secondary, .radius = theme.radius }, sample.state());
    if (sample.attention) {
        // A window asking for attention keeps its danger outline over
        // whatever the button state draws.
        const alpha = @min(1, theme.danger[3] * (2.5 + 0.8 * sample.hover));
        renderer.fillRect(box.x, box.y, box.w, box.h, .{
            .color = .{ 0, 0, 0, 0 },
            .radius = theme.radius,
            .border_width = 1,
            .border_color = .{ theme.danger[0], theme.danger[1], theme.danger[2], alpha },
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

test "soft taskbar chips use the chosen bar theme and keep a flat, backed raster" {
    const saved_theme = ui_theme.global;
    const saved_override = ui_theme.taskbar_override;
    defer ui_theme.global = saved_theme;
    defer ui_theme.taskbar_override = saved_override;
    ui_theme.global = .{
        .taskbar_chip_relief = .raised,
        .taskbar_chip_active_relief = .inset,
        .relief_depth = 2,
        .accent = .{ 0.93, 0.58, 0.19, 1 },
    };
    ui_theme.taskbar_override = ui_theme.taskbarTokens(.{
        .taskbar_chip_soft = true,
        .taskbar_bg = .{ 0.88, 0.87, 0.85, 0.97 },
        .taskbar_surface = .{ 1, 1, 1, 0.4 },
        .taskbar_border = .{ 1, 1, 1, 0.9 },
        .window_fg = .{ 0.15, 0.14, 0.13, 1 },
    });
    const soft = palette();
    try std.testing.expect(soft.taskbar_chip_soft and !soft.button_edge_shading);
    try std.testing.expectEqual(@as(f32, 0.20), soft.border_soft[3]);
    try std.testing.expectEqual(ui_theme.Relief.flat, soft.button_relief);
    try std.testing.expectEqual(ui_theme.Relief.flat, soft.button_pressed_relief);

    const w = 120;
    const h = 48;
    const box: button.Rect = .{ .x = 5, .y = 5, .w = 110, .h = 38 };
    var idle: [w * h]u32 = undefined;
    var active: [w * h]u32 = undefined;
    const rest: Sample = .{ .active = false, .attention = false, .hover = 0, .press = 0 };
    paintBody(&idle, w, h, 1, box, soft, rest);
    var selected = rest;
    selected.active = true;
    paintBody(&active, w, h, 1, box, soft, selected);

    const center = 24 * w + 60;
    try std.testing.expect(idle[center] != active[center]);
    try std.testing.expect(idle[center] >> 24 >= 225 and active[center] >> 24 >= 240);
    try std.testing.expectEqual(idle[center], idle[7 * w + 60]);
    try std.testing.expectEqual(active[center], active[7 * w + 60]);
    try std.testing.expectEqual(@as(u32, 0), active[4 * w + 60]);

    ui_theme.taskbar_override = null;
    const classic = palette();
    try std.testing.expect(!classic.taskbar_chip_soft and classic.button_edge_shading);
    try std.testing.expectEqual(ui_theme.Relief.raised, classic.button_relief);
    try std.testing.expectEqual(ui_theme.Relief.inset, classic.button_pressed_relief);
}
