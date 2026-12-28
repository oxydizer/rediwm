//! Backend-neutral intent; the host still decides whether a concrete window
//! can execute the action and uses its ordinary command/transaction path.
const std = @import("std");
pub const Intent = enum { minimize, restore, maximize, tile };

pub fn intent(minimized: bool, slot: anytype) ?Intent {
    if (minimized) return if (slot == .bottom) .restore else null;
    return switch (slot) {
        .center => null,
        .bottom => .minimize,
        .top => .maximize,
        else => .tile,
    };
}

pub fn tileFor(slot: anytype, comptime Tile: type) ?Tile {
    return switch (slot) {
        .top, .center, .bottom => null,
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
