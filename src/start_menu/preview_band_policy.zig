//! Preview adapter for the one shared control-band intent table. Hosts still
//! revalidate the target and execute the ordinary window command.
const std = @import("std");
const commands = @import("../window_command_model.zig");
pub const Intent = enum { minimize, restore, maximize, tile };

pub fn intent(minimized: bool, slot: anytype) ?Intent {
    const action = commands.intent(minimized, slot) orelse return null;
    return switch (action) {
        .minimize => .minimize,
        .restore => .restore,
        .layout => |layout| switch (layout) {
            .maximized => .maximize,
            .tiled => .tile,
            else => null,
        },
    };
}

pub fn tileFor(slot: anytype, comptime Tile: type) ?Tile {
    const action = commands.intent(false, slot) orelse return null;
    if (action != .layout or action.layout != .tiled) return null;
    return switch (action.layout.tiled) {
        inline else => |edge| @field(Tile, @tagName(edge)),
    };
}

test "minimized cards accept only bottom restore; all six tile intents map by name" {
    const Slot = enum { top_left, top, top_right, left, center, right, bottom_left, bottom, bottom_right };
    const Tile = enum { left, right, top_left, top_right, bottom_left, bottom_right };
    for (std.enums.values(Slot)) |slot| {
        try std.testing.expectEqual(slot == .bottom, intent(true, slot) == .restore);
        const action = intent(false, slot);
        const tile = tileFor(slot, Tile);
        try std.testing.expectEqual(action == .tile, tile != null);
        if (tile) |value| try std.testing.expectEqualStrings(@tagName(slot), @tagName(value));
    }
    try std.testing.expectEqual(@as(?Intent, .maximize), intent(false, Slot.top));
    try std.testing.expectEqual(@as(?Intent, .minimize), intent(false, Slot.bottom));
    try std.testing.expectEqual(@as(?Intent, null), intent(false, Slot.center));
}
