//! Popup background materials: a shader background behind a popup's controls
//! (the Start menu and taskbar popups) in place of its theme fill. The laser
//! projects controls suspended in lit air, not a solid window; a material is
//! the air. It works with or without the projection.
//!
//! Pure: settings in, a `Look` and its mesh out. The scene side is
//! `material_scene.zig`; the ribbon program draws it (mode 5, w 12 + v) on a
//! node of its own right below the popup's buffer, whose root fill
//! `popup_style.zig` then leaves out. Widgets keep their own backgrounds, so
//! only empty layout space shows the material.
//!
//! A new preset is one `registry` entry (and its config name in
//! `types.PopupMaterial`); no popup changes.
const std = @import("std");
const types = @import("config").types;
const CompositorConfig = @import("config").loader.CompositorConfig;
const ribbon = @import("ribbon.zig");
const laser = @import("laser.zig");

pub const Preset = types.PopupMaterial;

/// What a preset draws, by intensity (0 to 1).
pub const Spec = struct {
    /// Fill in the theme's popup color: alpha at intensity 0 and at 1.
    tint: [2]f32 = .{ 0, 0 },
    /// Procedural smoke density at intensity 1.
    smoke: f32 = 0,
    /// Backdrop blur in logical px at intensity 0 and at 1; 0 for none.
    blur: [2]f32 = .{ 0, 0 },
    /// Drifts while animation is on.
    moves: bool = false,
};

pub const registry = std.EnumArray(Preset, Spec).init(.{
    .smoke = .{ .tint = .{ 0.04, 0.16 }, .smoke = 1, .moves = true },
    .frosted = .{ .tint = .{ 0.28, 0.62 }, .blur = .{ 8, 24 } },
    .clear = .{},
});

/// The ribbon mesh's rows for a material: w 12 + v.
pub const mesh_offset: f32 = 12;
/// Rows across each rounded end of the background strip.
pub const corner_rows = 8;

pub const Settings = struct {
    enabled: bool = false,
    preset: Preset = .smoke,
    intensity: f32 = 0.65,
    animated: bool = true,

    pub fn from(config: CompositorConfig) Settings {
        return .{
            .enabled = config.popup_material_enabled,
            .preset = config.popup_material,
            .intensity = std.math.clamp(config.popup_material_intensity, 0, 1),
            .animated = config.popup_material_animated,
        };
    }
};

/// What a popup's material draws this frame.
pub const Look = struct {
    preset: Preset,
    /// Alpha of the fill in the theme's popup color.
    tint: f32,
    /// Smoke density.
    smoke: f32,
    /// Backdrop blur, logical px; 0 for none.
    blur: f32,
    /// The smoke drifts (scheduling frames while it shows).
    moving: bool,

    /// Whether a mesh draws anything; clear air has none.
    pub fn drawn(self: Look) bool {
        return self.tint > 0 or self.smoke > 0;
    }
};

pub fn look(settings: Settings, motion_allowed: bool) Look {
    const spec = registry.get(settings.preset);
    const i = std.math.clamp(settings.intensity, 0, 1);
    const smoke = spec.smoke * i;
    return .{
        .preset = settings.preset,
        .tint = std.math.lerp(spec.tint[0], spec.tint[1], i),
        .smoke = smoke,
        .blur = if (spec.blur[1] > 0) std.math.lerp(spec.blur[0], spec.blur[1], i) else 0,
        .moving = spec.moves and smoke > 0 and settings.animated and motion_allowed,
    };
}

/// The window menu's material, whatever the popups' setting.
pub const window_menu = look(.{ .enabled = true, .preset = .frosted, .intensity = 1, .animated = false }, false);

/// `GLASS_PANEL`'s saturation in `glass.c`, for a renderer without it.
pub const blur_saturation: f32 = 1.6;

/// The material a popup shows, or null for its own solid background (the
/// theme's, or the projection's one opacity on a projected surface). Smoke
/// exists only as a material: with popup background effects off there is
/// none, over a popup or in the beam (`beamHaze`).
///
/// `available`: the ribbon program is running; without it every popup falls
/// back to its conventional background.
pub fn resolve(config: CompositorConfig, available: bool, motion_allowed: bool) ?Look {
    if (!available or !config.popup_material_enabled) return null;
    return look(.from(config), motion_allowed);
}

/// The smoke density in the laser's beam: `projection_haze`, only while
/// popup background effects are on (the Control Center disables the haze
/// and drift controls otherwise).
pub fn resolveTaskbar(config: CompositorConfig, available: bool) ?Look {
    if (!available or !config.taskbar_material_enabled) return null;
    return look(.{
        .enabled = true,
        .preset = switch (config.taskbar_material) {
            .frosted => .frosted,
            .clear => .clear,
        },
        .intensity = config.taskbar_material_intensity,
        .animated = false,
    }, false);
}

pub fn beamHaze(config: CompositorConfig) f32 {
    if (!config.popup_material_enabled) return 0;
    return std.math.clamp(config.projection_haze, 0, 1);
}

/// The material's mesh over `rect` (layout px) with corners of `radius`:
/// one strip covering both rounded ends and the full-height middle, its v
/// fixed to the surface so the smoke does not slide as it grows. `tint` and
/// `smoke` are straight RGB; `drift` in radians; `opacity` fades the whole
/// material with its popup. Null when nothing shows.
pub fn geometry(rect: laser.Rect, radius: f32, material: Look, tint: [3]f32, smoke: [3]f32, drift: f32, opacity: f32) ?ribbon.Geometry {
    if (rect.w <= 0 or rect.h <= 0 or opacity <= 0 or !material.drawn()) return null;
    var g: ribbon.Geometry = .{};
    const m = &g.mesh;
    m.edge = laser.beam_mode;
    m.color = .{ tint[0], tint[1], tint[2], std.math.clamp(material.tint, 0, 1) };
    m.core_color = .{ smoke[0], smoke[1], smoke[2], std.math.clamp(material.smoke, 0, 1) };
    m.fade = .{ std.math.clamp(opacity, 0, 1), drift };
    const r = std.math.clamp(radius, 0, @min(rect.w, rect.h) / 2);
    for (0..2 * (corner_rows + 1)) |row| {
        const y = if (row <= corner_rows)
            r * @as(f32, @floatFromInt(row)) / corner_rows
        else
            rect.h - r + r * @as(f32, @floatFromInt(row - corner_rows - 1)) / corner_rows;
        const inset = laser.cornerInset(r, @max(r - y, y - (rect.h - r)));
        const v = mesh_offset + y / rect.h;
        push(m, .{ rect.x + inset, rect.y + y, inset / rect.w, v });
        push(m, .{ rect.x + rect.w - inset, rect.y + y, 1 - inset / rect.w, v });
    }
    g.enclose();
    return g;
}

fn push(m: *ribbon.Mesh, vertex: [4]f32) void {
    std.debug.assert(m.count < m.vertices.len);
    m.vertices[m.count] = vertex;
    m.count += 1;
}

test {
    _ = @import("popup_material_tests.zig");
}
