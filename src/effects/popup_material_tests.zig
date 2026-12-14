const std = @import("std");
const CompositorConfig = @import("config").loader.CompositorConfig;
const material = @import("popup_material.zig");
const laser = @import("laser.zig");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApprox = std.testing.expectApproxEqAbs;

const tint_rgb = [3]f32{ 0.1, 0.12, 0.15 };
const smoke_rgb = [3]f32{ 0.8, 0.6, 0.3 };
const rect: laser.Rect = .{ .x = 30, .y = 400, .w = 300, .h = 200 };

fn worldPoint(g: anytype, v: [4]f32) laser.Point {
    return .{
        @as(f32, @floatFromInt(g.x)) + v[0] * @as(f32, @floatFromInt(g.width)),
        @as(f32, @floatFromInt(g.y)) + v[1] * @as(f32, @floatFromInt(g.height)),
    };
}

test "presets: smoke drifts, frosted blurs, clear draws nothing" {
    const smoke = material.look(.{ .preset = .smoke, .intensity = 1 }, true);
    try expect(smoke.smoke > 0 and smoke.moving and smoke.blur == 0 and smoke.drawn());
    const frosted = material.look(.{ .preset = .frosted, .intensity = 1 }, true);
    try expect(frosted.tint > smoke.tint and frosted.blur > 0 and frosted.smoke == 0 and !frosted.moving);
    const clear = material.look(.{ .preset = .clear, .intensity = 1 }, true);
    try expect(!clear.drawn() and !clear.moving and clear.blur == 0);
    // Intensity scales every preset between its two ends.
    const faint = material.look(.{ .preset = .frosted, .intensity = 0 }, true);
    try expect(faint.tint < frosted.tint and faint.blur < frosted.blur and faint.blur > 0);
    try expectEqual(@as(f32, 0), material.look(.{ .preset = .smoke, .intensity = 0 }, true).smoke);
}

test "smoke holds still when not animated or under reduced motion" {
    try expect(!material.look(.{ .preset = .smoke, .animated = false }, true).moving);
    try expect(!material.look(.{ .preset = .smoke }, false).moving);
    // Still drawn, only still.
    try expect(material.look(.{ .preset = .smoke }, false).drawn());
}

test "configuration: off keeps the theme, on works with or without projection" {
    var config: CompositorConfig = .{};
    // Defaults: off, smoke at 0.65, animated.
    const settings: material.Settings = .from(config);
    try expect(!settings.enabled and settings.animated);
    try expectEqual(material.Preset.smoke, settings.preset);
    try expectEqual(@as(f32, 0.65), settings.intensity);
    try expect(material.resolve(config, true, true) == null);
    config.popup_material_enabled = true;
    config.popup_material = .frosted;
    config.popup_material_intensity = 2;
    const look = material.resolve(config, true, true).?;
    try expectEqual(material.Preset.frosted, look.preset);
    try expectEqual(material.look(.{ .preset = .frosted, .intensity = 1 }, true), look);
    // No ribbon program: every popup falls back to its own background.
    try expect(material.resolve(config, false, true) == null);
    // Turned off, the chosen preset stays in the configuration.
    config.popup_material_enabled = false;
    try expect(material.resolve(config, true, true) == null);
    try expectEqual(@import("config").types.PopupMaterial.frosted, config.popup_material);
}

test "smoke only with popup background effects: off, popups are solid and the beam clear" {
    var config: CompositorConfig = .{};
    config.projection_haze = 0.5;
    // Off: no material over any popup, projected or not, and no beam smoke.
    try expect(material.resolve(config, true, true) == null);
    try expectEqual(@as(f32, 0), material.beamHaze(config));
    // On: the material, and projection_haze is smoke in the beam.
    config.popup_material_enabled = true;
    try expectEqual(material.Preset.smoke, material.resolve(config, true, true).?.preset);
    try expectEqual(@as(f32, 0.5), material.beamHaze(config));
    config.projection_haze = 3;
    try expectEqual(@as(f32, 1), material.beamHaze(config));
}

test "the material covers the rounded surface as one strip behind the controls" {
    const radius: f32 = 12;
    const look = material.look(.{ .preset = .smoke }, true);
    const g = material.geometry(rect, radius, look, tint_rgb, smoke_rgb, 1.5, 1).?;
    try expectEqual(@as(u32, 4 * (material.corner_rows + 1)), g.mesh.count);
    try expectEqual(laser.beam_mode, g.mesh.edge);
    try expectEqual([4]f32{ tint_rgb[0], tint_rgb[1], tint_rgb[2], look.tint }, g.mesh.color);
    try expectEqual([4]f32{ smoke_rgb[0], smoke_rgb[1], smoke_rgb[2], look.smoke }, g.mesh.core_color);
    try expectEqual([2]f32{ 1, 1.5 }, g.mesh.fade);
    const centre: laser.Point = .{ rect.x + radius, rect.y + radius };
    for (g.mesh.vertices[0..g.mesh.count]) |v| {
        // Only material rows: never a beam, rim, smoke-overlay or scan row.
        try expect(v[3] >= 12 and v[3] <= 13);
        try expect(v[2] >= 0 and v[2] <= 1);
        const p = worldPoint(g, v);
        try expect(p[0] >= rect.x - 0.01 and p[0] <= rect.x + rect.w + 0.01);
        try expect(p[1] >= rect.y - 0.01 and p[1] <= rect.y + rect.h + 0.01);
        // Clipped to the rounded corner, not the square one.
        if (p[0] < centre[0] and p[1] < centre[1]) try expect(std.math.hypot(p[0] - centre[0], p[1] - centre[1]) <= radius + 0.05);
    }
    // The full-height middle: rows on the ends of both arcs, full width.
    const top = 2 * material.corner_rows;
    try expectApprox(rect.y + radius, worldPoint(g, g.mesh.vertices[top])[1], 0.01);
    try expectApprox(rect.x, worldPoint(g, g.mesh.vertices[top])[0], 0.01);
    try expectApprox(rect.y + rect.h - radius, worldPoint(g, g.mesh.vertices[top + 2])[1], 0.01);
    try expectApprox(rect.y + rect.h, worldPoint(g, g.mesh.vertices[g.mesh.count - 1])[1], 0.01);
    // v is fixed to the surface: a grown surface keeps its smoke coordinates.
    const grown = material.geometry(.{ .x = 0, .y = 0, .w = 600, .h = 400 }, radius * 2, look, tint_rgb, smoke_rgb, 1.5, 1).?;
    for (g.mesh.vertices[0..g.mesh.count], grown.mesh.vertices[0..grown.mesh.count]) |a, b| try expectApprox(a[3], b[3], 0.0001);
}

test "nothing to draw: clear air, a hidden popup, an empty surface" {
    const smoke = material.look(.{ .preset = .smoke }, true);
    try expect(material.geometry(rect, 12, material.look(.{ .preset = .clear }, true), tint_rgb, smoke_rgb, 0, 1) == null);
    try expect(material.geometry(rect, 12, smoke, tint_rgb, smoke_rgb, 0, 0) == null);
    try expect(material.geometry(.{ .x = 0, .y = 0, .w = 0, .h = 10 }, 12, smoke, tint_rgb, smoke_rgb, 0, 1) == null);
    // A fading popup fades its material with it.
    try expectEqual(@as(f32, 0.25), material.geometry(rect, 12, smoke, tint_rgb, smoke_rgb, 0, 0.25).?.mesh.fade[0]);
    // An oversized radius is clamped to the surface.
    const pill = material.geometry(.{ .x = 0, .y = 0, .w = 100, .h = 20 }, 50, smoke, tint_rgb, smoke_rgb, 0, 1).?;
    try expect(pill.mesh.count <= pill.mesh.vertices.len);
}

test "foreground and background stay apart: the scan line never uses material rows" {
    const ap = laser.aperture(.{ .x = 100, .y = 1040, .w = 40, .h = 34 }, .bottom);
    const line = laser.scanOverlay(ap, rect, .{ .color = .{ 1, 1, 1 }, .radius = 12, .pass = .{ .scan = 0.3, .strength = 1 } }, 1).?;
    for (line.mesh.vertices[0..line.mesh.count]) |v| try expect(v[3] < 12);
    const beam = laser.beam(ap, rect, .{ .color = .{ 1, 1, 1 }, .radius = 12, .pass = .{ .scan = 0.3, .trace = 0.4, .strength = 1 } }, 1).?;
    for (beam.mesh.vertices[0..beam.mesh.count]) |v| try expect(v[3] < 12);
}


test "taskbar material resolution is independent and static" {
    var config: @import("config").loader.CompositorConfig = .{};
    config.taskbar_material_enabled = true;
    config.taskbar_material = .frosted;
    config.taskbar_material_intensity = 0.25;
    config.popup_material = .smoke;
    config.popup_material_intensity = 1;
    config.popup_material_animated = true;
    const initial = material.resolveTaskbar(config, true).?;
    try expectEqual(material.Preset.frosted, initial.preset);
    try expectEqual(material.look(.{ .preset = .frosted, .intensity = 0.25, .animated = false }, false), initial);
    try expect(!initial.moving and initial.smoke == 0);
    config.popup_material_enabled = true;
    try expectEqual(initial, material.resolveTaskbar(config, true).?);
    try expect(material.resolve(config, true, true).?.moving);
    config.taskbar_material = .clear;
    const clear = material.resolveTaskbar(config, true).?;
    try expectEqual(material.Preset.clear, clear.preset);
    try expect(!clear.drawn() and !clear.moving);
    try expect(material.resolveTaskbar(config, false) == null);
    config.taskbar_material_enabled = false;
    try expect(material.resolveTaskbar(config, true) == null);
    try expect(material.resolve(config, true, true).?.moving);
}
