//! Embedded fallback packs: RediWM Dark and Light. Every other theme is an
//! installed pack (share/rediwm/themes/<id>/theme.toml). Filesystem discovery
//! and metadata parsing live in config/theme_pack.zig, keeping shared UI
//! independent of configuration.

pub const Preset = struct {
    id: []const u8 = "",
    name: []const u8,
    bytes: []const u8,
};

pub const bundled = [_]Preset{
    .{ .id = "rediwm-dark", .name = "RediWM Dark", .bytes = @embedFile("theme-rediwm-dark") },
    .{ .id = "rediwm-light", .name = "RediWM Light", .bytes = @embedFile("theme-rediwm-light") },
};

/// The fallback for a missing or broken pack: Light when the user asked for
/// a light desktop, otherwise Dark.
pub fn fallback(dark: bool) Preset {
    return bundled[if (dark) 0 else 1];
}

/// Every shipped theme, embedded or installed, for tests that check them all
/// (names are the IDs). Empty outside tests.
pub const every: []const Preset = if (@import("builtin").is_test) blk: {
    const all = @import("theme-packs-all").packs;
    var out: [all.len]Preset = undefined;
    for (all, 0..) |pack, i| out[i] = .{ .id = pack[0], .name = pack[0], .bytes = pack[1] };
    const final = out;
    break :blk &final;
} else &.{};
