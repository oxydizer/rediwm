//! Embedded fallback packs. Filesystem discovery and metadata parsing live
//! in config/theme_pack.zig, keeping shared UI independent of configuration.

pub const Preset = struct {
    id: []const u8 = "",
    name: []const u8,
    bytes: []const u8,
};

pub const bundled = [_]Preset{
    .{ .id = "rediwm-dark", .name = "RediWM Dark", .bytes = @embedFile("theme-rediwm-dark") },
    .{ .id = "monolith", .name = "MONOLITH", .bytes = @embedFile("theme-monolith") },
    .{ .id = "rediwm-light", .name = "RediWM Light", .bytes = @embedFile("theme-rediwm-light") },
    .{ .id = "redi-blue", .name = "Redi Blue", .bytes = @embedFile("theme-redi-blue") },
    .{ .id = "redi-mocha", .name = "Redi-Mocha", .bytes = @embedFile("theme-redi-mocha") },
    // Hidden from the picker until the theme is ready.
    // .{ .id = "chamfer-blue", .name = "Chamfer Blue", .bytes = @embedFile("theme-chamfer-blue") },
    .{ .id = "gold", .name = "Gold", .bytes = @embedFile("theme-gold") },
    .{ .id = "blackout", .name = "Blackout", .bytes = @embedFile("theme-blackout") },
    .{ .id = "amber-dawn", .name = "Amber Dawn", .bytes = @embedFile("theme-amber-dawn") },
    .{ .id = "amber-dusk", .name = "Amber Dusk", .bytes = @embedFile("theme-amber-dusk") },
    .{ .id = "arctic-blue", .name = "Arctic Blue", .bytes = @embedFile("theme-arctic-blue") },
    .{ .id = "candy-arcade", .name = "Candy Arcade", .bytes = @embedFile("theme-candy-arcade") },
    .{ .id = "classic-95", .name = "Classic 95", .bytes = @embedFile("theme-classic-95") },
    .{ .id = "graphite-amber", .name = "Graphite Amber", .bytes = @embedFile("theme-graphite-amber") },
    .{ .id = "graphite-scarlet", .name = "Graphite Scarlet", .bytes = @embedFile("theme-graphite-scarlet") },
    .{ .id = "gruvbox-ember", .name = "Gruvbox Ember", .bytes = @embedFile("theme-gruvbox-ember") },
    .{ .id = "lime-dusk", .name = "Lime Dusk", .bytes = @embedFile("theme-lime-dusk") },
    .{ .id = "paper-slate", .name = "Paper Slate", .bytes = @embedFile("theme-paper-slate") },
    .{ .id = "rose-dusk", .name = "Rose Dusk", .bytes = @embedFile("theme-rose-dusk") },
    .{ .id = "teal-dusk", .name = "Teal Dusk", .bytes = @embedFile("theme-teal-dusk") },
};
