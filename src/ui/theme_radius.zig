//! Radius presets for Appearance.
const std = @import("std");
const Theme = @import("theme.zig").Theme;

/// Appearance presets write ordinary numeric theme tokens, so hand-edited
/// radii remain the source of truth and repeated picks never compound.
pub const RadiusPreset = enum { square, sharp, default, round };

/// Whether a token is one the Square/Sharp/Default/Round presets rescale. The
/// taskbar's corner radius is a shape of its own (its square default has
/// nothing to scale), so a preset must neither reset nor be undone by it.
fn presetRadius(comptime name: []const u8) bool {
    if (@FieldType(Theme, name) != f32) return false;
    if (!std.mem.startsWith(u8, name, "radius") and !std.mem.endsWith(u8, name, "_radius")) return false;
    return !std.mem.eql(u8, name, "taskbar_radius");
}

pub fn applyRadiusPreset(theme: *Theme, preset: RadiusPreset) void {
    @setEvalBranchQuota(10000);
    const defaults: Theme = .{};
    inline for (@typeInfo(Theme).@"struct".field_names) |field_name| {
        if (comptime presetRadius(field_name)) {
            const base = @field(defaults, field_name);
            @field(theme, field_name) = switch (preset) {
                .square => 0,
                .sharp => @min(base, 4),
                .default => base,
                .round => base * 1.3,
            };
        }
    }
}

/// Custom numeric radii need not match any preset: show no selected segment
/// so choosing Default can restore every radius, even when `radius` is still 5.
pub fn radiusPreset(theme: Theme) ?RadiusPreset {
    @setEvalBranchQuota(10000);
    for ([_]RadiusPreset{ .square, .sharp, .default, .round }) |preset| {
        var candidate: Theme = .{};
        applyRadiusPreset(&candidate, preset);
        var matches = true;
        inline for (@typeInfo(Theme).@"struct".field_names) |field_name| {
            if (comptime presetRadius(field_name)) {
                if (@abs(@field(theme, field_name) - @field(candidate, field_name)) > 0.001) matches = false;
            }
        }
        if (matches) return preset;
    }
    return null;
}
