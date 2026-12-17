//! The Material layer: what makes a theme flat or neumorphic, apart from the
//! per-item colours and sizes. Neumorphic means `relief_depth > 0`; each
//! item's Shape is its `*_relief` token. Going flat only zeroes the depth and
//! keeps the shapes, so switching back restores the look. Only depends on
//! `ui`.
const std = @import("std");
const ui = @import("ui");
const Theme = ui.theme.Theme;
const Relief = ui.theme.Relief;

/// The global light and finishing keys the Material panel edits, in order.
pub const keys = [_][]const u8{
    "relief_light_angle",
    "relief_depth",
    "relief_softness",
    "relief_light",
    "relief_dark",
    "button_edge_shading",
    "toggle_shaded",
    "slider_shaded",
    "scrollbar_glow",
    "shadow_size",
    "shadow_offset_y",
    "shadow_follows_light",
};

/// The shape each item takes when a flat theme turns neumorphic: controls
/// you press stand out, what you type into or that holds a value sinks in.
/// Only shapes still flat are filled in; a shape already chosen stays.
pub const neumorphic_shapes = [_]struct { []const u8, Relief }{
    .{ "button_relief", .raised },
    .{ "button_pressed_relief", .inset },
    .{ "field_relief", .inset },
    .{ "select_relief", .raised },
    .{ "select_popup_relief", .raised },
    .{ "checkbox_relief", .inset },
    .{ "toggle_track_relief", .inset },
    .{ "toggle_thumb_relief", .raised },
    .{ "slider_track_relief", .inset },
    .{ "slider_thumb_relief", .raised },
    .{ "segmented_relief", .inset },
    .{ "segmented_selected_relief", .raised },
    .{ "stepper_relief", .raised },
    .{ "taskbar_chip_relief", .raised },
    .{ "taskbar_chip_active_relief", .inset },
    .{ "row_hover_relief", .inset },
    .{ "row_selected_relief", .inset },
    .{ "scrollbar_track_relief", .inset },
    .{ "dialog_inset_relief", .inset },
    .{ "settings_card_relief", .inset },
    .{ "window_band_relief", .raised },
    .{ "window_band_hover_relief", .inset },
};

/// Depth and softness a theme gets when it first turns neumorphic, logical
/// px (what most shipped neumorphic themes use).
pub const default_depth: f32 = 2;
pub const default_softness: f32 = 3.5;

pub fn neumorphic(t: Theme) bool {
    return t.relief_depth > 0;
}

/// Flat: no relief, shapes kept for the way back.
pub fn toFlat(t: Theme) Theme {
    var out = t;
    out.relief_depth = 0;
    return out;
}

/// Neumorphic at `depth` (the depth the theme last had, or the default),
/// filling in the shapes of items that have none.
pub fn toNeumorphic(t: Theme, depth: f32) Theme {
    var out = t;
    out.relief_depth = if (depth > 0) depth else default_depth;
    if (out.relief_softness <= 0) out.relief_softness = default_softness;
    for (neumorphic_shapes) |shape| inline for (@typeInfo(Theme).@"struct".field_names) |name| {
        if (@FieldType(Theme, name) == Relief and std.mem.eql(u8, name, shape[0]) and @field(out, name) == .flat) @field(out, name) = shape[1];
    };
    return out;
}

/// Relief light and dark colours that read on `surface`, by its
/// luminance: on dark surfaces a faint white highlight and a strong dark
/// shadow, on light ones a bright highlight and a shadow of the surface's
/// own hue.
pub fn derive(surface: [4]f32) struct { light: [4]f32, dark: [4]f32 } {
    const lum = luminance(surface);
    if (lum < 0.08) return .{ .light = .{ 1, 1, 1, 0.07 }, .dark = .{ 0, 0, 0, 0.5 } };
    if (lum < 0.3) return .{ .light = .{ 1, 1, 1, 0.1 }, .dark = .{ 0, 0, 0, 0.38 } };
    const shade: [4]f32 = .{ surface[0] * 0.55, surface[1] * 0.55, surface[2] * 0.6, 0.45 };
    return .{ .light = .{ 1, 1, 1, if (lum < 0.6) 0.45 else 0.8 }, .dark = shade };
}

/// What raised and inset controls mostly sit on: the translucent `surface`
/// over the app background, opaque.
pub fn surfaceOf(t: Theme) [4]f32 {
    const alpha = t.surface[3];
    var out: [4]f32 = .{ 0, 0, 0, 1 };
    for (0..3) |i| out[i] = t.surface[i] * alpha + t.app_bg[i] * (1 - alpha);
    return out;
}

/// Relative luminance (WCAG) of an sRGB colour.
pub fn luminance(value: [4]f32) f32 {
    var sum: f32 = 0;
    for (value[0..3], [_]f32{ 0.2126, 0.7152, 0.0722 }) |channel, weight| {
        const linear = if (channel <= 0.04045) channel / 12.92 else std.math.pow(f32, (channel + 0.055) / 1.055, 2.4);
        sum += weight * linear;
    }
    return sum;
}

test "flat and back keeps every shape and the depth" {
    const flat: Theme = .{};
    const neu = toNeumorphic(flat, 0);
    try std.testing.expect(neumorphic(neu));
    try std.testing.expectEqual(default_depth, neu.relief_depth);
    try std.testing.expectEqual(Relief.raised, neu.button_relief);
    try std.testing.expectEqual(Relief.inset, neu.field_relief);
    var chosen = neu;
    chosen.button_relief = .inset;
    chosen.relief_depth = 1.4;
    const back = toNeumorphic(toFlat(chosen), 1.4);
    try std.testing.expect(!neumorphic(toFlat(chosen)));
    try std.testing.expectEqual(Relief.inset, toFlat(chosen).button_relief);
    try std.testing.expect(std.meta.eql(chosen, back));
}

test "every material key and shape names a token of its kind" {
    for (keys) |key| try std.testing.expect(ui.theme_catalogue.find(key) != null);
    for (neumorphic_shapes) |shape| try std.testing.expectEqual(ui.theme_catalogue.Kind.relief, ui.theme_catalogue.find(shape[0]).?.kind);
}

test "derived relief colours suit dark and light surfaces" {
    // The default glass surface over a dark app background is dark.
    try std.testing.expect(luminance(surfaceOf(.{})) < 0.08);
    const dark = derive(.{ 0.1, 0.1, 0.12, 1 });
    try std.testing.expect(dark.light[3] < 0.2 and dark.dark[3] >= 0.38);
    const light = derive(.{ 0.92, 0.92, 0.9, 1 });
    try std.testing.expect(light.light[3] >= 0.8 and light.dark[0] < 0.92);
}
