//! Connect the exact bundled cursor registry to the host-independent drag geometry.
//! Keep this bridge outside src/ui so either module can be tested standalone.
const std = @import("std");
const variants = @import("cursor_variants.zig");
const preview = @import("ui/drag_preview.zig");

pub fn handForTheme(id: []const u8) preview.Hand {
    return switch (variants.handFor(id)) {
        .right => .right,
        .left => .left,
    };
}

test "registry and preview agree on handedness" {
    try std.testing.expectEqual(preview.Hand.left, handForTheme("phinger-cursors-dark-left"));
    try std.testing.expectEqual(preview.Hand.left, handForTheme("phinger-cursors-neumorph-light-left"));
    try std.testing.expectEqual(preview.Hand.right, handForTheme("phinger-cursors-dark"));
    try std.testing.expectEqual(preview.Hand.right, handForTheme("phinger-cursors-dark-left-custom"));
    try std.testing.expectEqual(preview.Hand.right, handForTheme(""));
}

/// Use the installed native theme, not a requested native theme that failed.
/// The companion is authoritative when no native theme is installed.
pub fn activeHand(companion_id: []const u8, native_id: ?[]const u8) preview.Hand {
    return handForTheme(native_id orelse companion_id);
}

test "active native theme takes precedence over companion" {
    try std.testing.expectEqual(preview.Hand.left, activeHand("phinger-cursors-dark", "phinger-cursors-dark-left"));
    try std.testing.expectEqual(preview.Hand.right, activeHand("phinger-cursors-dark-left", "custom-native"));
    try std.testing.expectEqual(preview.Hand.left, activeHand("phinger-cursors-dark-left", null));
    try std.testing.expectEqual(preview.Hand.right, activeHand("phinger-cursors-dark", null));
}
