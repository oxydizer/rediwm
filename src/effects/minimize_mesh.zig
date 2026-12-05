//! A sheet pulled from its near edge into a narrow, curved tongue. UVs stay
//! attached to the sheet, so the actual window bends with the flame.
const std = @import("std");
const ribbon = @import("ribbon.zig");
pub const Box = struct { x: f32, y: f32, width: f32, height: f32 };

pub fn mesh(source: Box, target: ribbon.Point, progress: f32, preset: ribbon.Preset) ribbon.Geometry {
    const amount = std.math.clamp(progress, 0, 1);
    var result: ribbon.Geometry = .{};
    if (amount >= 1) return result;
    result.mesh.edge = 2;
    result.mesh.setColors(preset);
    const above = target.y < source.y + source.height / 2;
    result.mesh.fade = .{ amount, if (above) 1 else 0 };
    const rows: usize = switch (preset.quality) {
        .low => 24,
        .balanced => 48,
        .high => 64,
    };
    for (0..rows) |row| {
        const v_fraction = @as(f32, @floatFromInt(row)) / @as(f32, @floatFromInt(rows - 1));
        const uv_y = if (above) 1 - v_fraction else v_fraction;
        const pull = smooth((amount * 1.5 - (1 - v_fraction) * 0.58) / 0.92);
        const remaining = 1 - pull;
        const original_y = source.y + source.height * uv_y;
        const y = original_y + (target.y - original_y) * pull;
        const center = source.x + source.width / 2;
        const curl = @sin(pull * 2 * std.math.pi) * @sin(amount * std.math.pi) *
            @min(source.width * 0.28, 160) * (0.7 + preset.turbulence);
        const x = center + (target.x - center) * pull + curl;
        // The vertex shader uses this width ratio for perspective-correct UVs.
        const width = source.width * (remaining * remaining + 0.015 * pull * (1 - amount));
        for (0..2) |side| {
            const u: f32 = if (side == 0) -0.035 else 1.035;
            result.mesh.vertices[result.mesh.count] = .{ x + (u - 0.5) * width, y, u, uv_y };
            result.mesh.count += 1;
        }
    }
    result.enclose();
    return result;
}

fn smooth(value: f32) f32 {
    const amount = std.math.clamp(value, 0, 1);
    return amount * amount * (3 - 2 * amount);
}

test {
    _ = @import("minimize_mesh_tests.zig");
}
